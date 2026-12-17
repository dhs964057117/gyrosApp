import 'dart:async';
import 'dart:io';
import 'package:flutter/widgets.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';

class BleService extends ChangeNotifier with WidgetsBindingObserver {
  BluetoothDevice? _connectedDevice;
  StreamSubscription<List<int>>? _valueSubscription;
  StreamSubscription<OnConnectionStateChangedEvent>? _connectionStateSubscription;

  bool _isConnected = false;
  bool get isConnected => _isConnected;

  bool _isScanning = false;
  bool get isScanning => _isScanning;

  BluetoothAdapterState _adapterState = BluetoothAdapterState.unknown;
  BluetoothAdapterState get adapterState => _adapterState;

  List<ScanResult> _scanResults = [];
  List<ScanResult> get scanResults => _scanResults;

  BluetoothDevice? get connectedDevice => _connectedDevice;

  final StreamController<List<int>> _dataController = StreamController<List<int>>.broadcast();
  Stream<List<int>> get dataStream => _dataController.stream;

  final StreamController<void> _disconnectController = StreamController<void>.broadcast();
  Stream<void> get disconnectStream => _disconnectController.stream;

  // Watchdog & Heartbeat for fast disconnection detection without iOS false positives
  Timer? _watchdogTimer;
  DateTime? _lastDataReceivedTime;
  DateTime? _lastProbeAttemptTime;
  bool _isProbing = false;
  bool _isWriting = false;
  int _consecutiveProbeFailures = 0;
  bool _isAppInForeground = true;

  BleService() {
    WidgetsBinding.instance.addObserver(this);
    final currentLifecycle = WidgetsBinding.instance.lifecycleState;
    if (currentLifecycle != null) {
      _isAppInForeground = currentLifecycle == AppLifecycleState.resumed;
    }

    FlutterBluePlus.adapterState.listen((state) {
      _adapterState = state;
      // Only treat explicit Bluetooth OFF as disconnect (ignore transient unknown/turningOn on iOS)
      if ((state == BluetoothAdapterState.off || state == BluetoothAdapterState.turningOff) &&
          (_isConnected || _connectedDevice != null)) {
        _handleDisconnect();
      }
      notifyListeners();
    });

    FlutterBluePlus.isScanning.listen((scanning) {
      _isScanning = scanning;
      notifyListeners();
    });

    FlutterBluePlus.scanResults.listen((results) {
      _scanResults = results;
      notifyListeners();
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final wasInForeground = _isAppInForeground;
    _isAppInForeground = state == AppLifecycleState.resumed;

    if (!_isAppInForeground) {
      // On iOS, backgrounding / screen lock / Control Center suspends BLE callbacks & timers.
      // Reset failure count so background duration is never treated as device silence.
      _consecutiveProbeFailures = 0;
    } else if (!wasInForeground && _isConnected && _connectedDevice != null) {
      if (_connectedDevice!.isDisconnected) {
        debugPrint('BleService: Device already disconnected upon app resume.');
        _handleDisconnect();
      } else {
        // Give a fresh grace window after returning to foreground
        _lastDataReceivedTime = DateTime.now();
        _lastProbeAttemptTime = null;
        _consecutiveProbeFailures = 0;
      }
    }
  }

  Future<void> startScan() async {
    if (_isScanning) return;
    if (_adapterState != BluetoothAdapterState.on) {
      debugPrint('Warning: Attempting to scan when adapter is not ON: $_adapterState');
      return;
    }
    _scanResults = [];
    await FlutterBluePlus.startScan(timeout: const Duration(seconds: 15));
  }

  Future<void> stopScan() async {
    await FlutterBluePlus.stopScan();
  }

  BluetoothCharacteristic? _notifyCharacteristic;
  BluetoothCharacteristic? _writeCharacteristic;

  Future<void> connect(BluetoothDevice device) async {
    debugPrint('Connecting to device: ${device.remoteId}');

    // Reset any stale subscriptions or characteristics from a prior session
    _watchdogTimer?.cancel();
    _watchdogTimer = null;
    _connectionStateSubscription?.cancel();
    _connectionStateSubscription = null;
    _valueSubscription?.cancel();
    _valueSubscription = null;
    _notifyCharacteristic = null;
    _writeCharacteristic = null;
    _isProbing = false;
    _consecutiveProbeFailures = 0;
    _lastProbeAttemptTime = null;

    await device.connect();
    _connectedDevice = device;
    _isConnected = true;

    // Request high connection priority on Android to reduce supervision timeout
    if (Platform.isAndroid) {
      try {
        await device.requestConnectionPriority(
          connectionPriorityRequest: ConnectionPriority.high,
        );
        debugPrint('BleService: Requested ConnectionPriority.high');
      } catch (e) {
        debugPrint('BleService: requestConnectionPriority error: $e');
      }
    }

    // Listen only to real native connection state change events (avoid stale initial value replay)
    _connectionStateSubscription = FlutterBluePlus.events.onConnectionStateChanged.listen((event) {
      if (event.device.remoteId == device.remoteId) {
        debugPrint('Device connection state changed: ${event.connectionState}');
        if (event.connectionState == BluetoothConnectionState.disconnected) {
          _handleDisconnect();
        }
      }
    });

    try {
      // Discover services
      List<BluetoothService> services = await device.discoverServices();
      for (var service in services) {
        String serviceUuid = service.uuid.toString().toLowerCase();
        // Standard FFE0 service for serial modules
        if (serviceUuid.contains('ffe0') || serviceUuid.contains('fff0')) {
          debugPrint('Found serial service $serviceUuid');

          for (var characteristic in service.characteristics) {
            String charUuid = characteristic.uuid.toString().toLowerCase();
            final hasNotify = characteristic.properties.notify;
            final hasWrite = characteristic.properties.write ||
                characteristic.properties.writeWithoutResponse;

            debugPrint('Checking characteristic $charUuid (Notify: $hasNotify, Write: $hasWrite)');

            // Priority 1: Pick characteristic that has BOTH notify and write (Standard Data Pipe)
            // If we already found one, only override if current is specifically FFE1/FFF1
            if (hasNotify && hasWrite) {
              if (_notifyCharacteristic == null || charUuid.contains('ffe1') || charUuid.contains('fff1')) {
                debugPrint('Selecting as main data pipe: $charUuid');
                _notifyCharacteristic = characteristic;
                _writeCharacteristic = characteristic;
              }
            }
            // Priority 2: Just notify or just write (Fallback)
            else {
              if (hasNotify && _notifyCharacteristic == null) {
                _notifyCharacteristic = characteristic;
              }
              if (hasWrite && _writeCharacteristic == null) {
                _writeCharacteristic = characteristic;
              }
            }
          }
        }
      }

      // Process notification subscription if found
      if (_notifyCharacteristic != null) {
        await _notifyCharacteristic!.setNotifyValue(true);
        _valueSubscription = _notifyCharacteristic!.onValueReceived.listen((value) {
          _lastDataReceivedTime = DateTime.now();
          _consecutiveProbeFailures = 0;
          _dataController.add(value);
        });
      }

      // Fallback: If no dedicated write characteristic, try using notify one
      if (_writeCharacteristic == null && _notifyCharacteristic != null) {
        _writeCharacteristic = _notifyCharacteristic;
      }

      // Start heartbeat watchdog to detect device power-off quickly without false positives
      _startWatchdog();

      notifyListeners();
    } catch (e) {
      // Clean up partial connection state on failure during discovery/notify setup
      _connectionStateSubscription?.cancel();
      _connectionStateSubscription = null;
      _valueSubscription?.cancel();
      _valueSubscription = null;
      _isConnected = false;
      _connectedDevice = null;
      _notifyCharacteristic = null;
      _writeCharacteristic = null;
      rethrow;
    }
  }

  void _startWatchdog() {
    _watchdogTimer?.cancel();
    _lastDataReceivedTime = DateTime.now();
    _lastProbeAttemptTime = null;
    _isProbing = false;
    _consecutiveProbeFailures = 0;

    // Platform-tuned parameters:
    // - Android has ConnectionPriority.high so readRssi completes quickly (~50ms).
    // - iOS controls its own connection interval & slave latency, so allow a wider
    //   silence window & probe timeout and require 2 consecutive failures.
    const silenceThreshold = Duration(seconds: 4);
    final probeTimeoutSeconds = Platform.isIOS ? 3 : 2;
    const minRetryGap = Duration(seconds: 2);
    const int maxConsecutiveFailures = 2;

    _watchdogTimer = Timer.periodic(const Duration(seconds: 1), (timer) async {
      final device = _connectedDevice;
      if (!_isConnected || device == null) {
        timer.cancel();
        return;
      }

      // Do not probe or time out while app is inactive/backgrounded (especially on iOS)
      if (!_isAppInForeground) {
        return;
      }

      // If OS already marked device as disconnected, notify immediately
      if (device.isDisconnected) {
        debugPrint('BleService: Watchdog detected OS disconnected state.');
        timer.cancel();
        _handleDisconnect();
        return;
      }

      // Avoid overlapping probes or contending with writeValue on FBP's global mutex
      if (_isProbing || _isWriting) {
        return;
      }

      final now = DateTime.now();
      _lastDataReceivedTime ??= now;

      final elapsed = now.difference(_lastDataReceivedTime!);
      if (elapsed < silenceThreshold) {
        return;
      }

      // Enforce minimum spacing between consecutive probes after a fast transient error
      if (_lastProbeAttemptTime != null &&
          now.difference(_lastProbeAttemptTime!) < minRetryGap) {
        return;
      }

      _isProbing = true;
      final probeStartTime = DateTime.now();
      _lastProbeAttemptTime = probeStartTime;

      try {
        debugPrint(
          'BleService: Silence for ${elapsed.inSeconds}s, probing with readRssi (timeout: ${probeTimeoutSeconds}s)...',
        );
        final rssi = await device.readRssi(timeout: probeTimeoutSeconds);

        // Discard result if connection changed or app went to background mid-probe
        if (!_isConnected || _connectedDevice != device || !_isAppInForeground) {
          return;
        }

        // If real data arrived during the probe, device is definitely alive
        if (_lastDataReceivedTime != null &&
            _lastDataReceivedTime!.isAfter(probeStartTime)) {
          _consecutiveProbeFailures = 0;
          return;
        }

        // Per Bluetooth HCI spec, RSSI == 127 (0x7F) means unavailable
        if (rssi == 127) {
          _consecutiveProbeFailures++;
          debugPrint(
            'BleService: Watchdog probe returned unavailable RSSI (127), failure $_consecutiveProbeFailures/$maxConsecutiveFailures',
          );
          if (_consecutiveProbeFailures >= maxConsecutiveFailures) {
            timer.cancel();
            _handleDisconnect();
          }
          return;
        }

        // Valid RSSI response -> link is healthy
        debugPrint('BleService: Watchdog probe succeeded (RSSI: $rssi).');
        _consecutiveProbeFailures = 0;
        _lastDataReceivedTime = DateTime.now();
      } catch (e) {
        if (!_isConnected || _connectedDevice != device || !_isAppInForeground) {
          return;
        }

        // If real data arrived while probing, ignore the transient probe error
        if (_lastDataReceivedTime != null &&
            _lastDataReceivedTime!.isAfter(probeStartTime)) {
          debugPrint('BleService: Probe threw ($e), but data arrived during probe — ignoring.');
          _consecutiveProbeFailures = 0;
          return;
        }

        // If OS explicitly confirms disconnection, don't wait for a retry
        if (device.isDisconnected) {
          debugPrint('BleService: Device disconnected during probe ($e).');
          timer.cancel();
          _handleDisconnect();
          return;
        }

        _consecutiveProbeFailures++;
        debugPrint(
          'BleService: Watchdog probe failed ($e), failure $_consecutiveProbeFailures/$maxConsecutiveFailures',
        );

        if (_consecutiveProbeFailures >= maxConsecutiveFailures) {
          debugPrint('BleService: Consecutive probe failures reached limit, disconnecting.');
          timer.cancel();
          _handleDisconnect();
        }
      } finally {
        if (_connectedDevice == device) {
          _isProbing = false;
        }
      }
    });
  }

  Future<void> writeValue(List<int> value) async {
    if (_writeCharacteristic != null) {
      _isWriting = true;
      try {
        // Try standard write with response
        await _writeCharacteristic!.write(value, withoutResponse: false);
      } catch (e) {
        debugPrint('Standard write failed, trying without response: $e');
        try {
          await _writeCharacteristic!.write(value, withoutResponse: true);
        } catch (e2) {
          debugPrint('Write failed completely: $e2');
        }
      } finally {
        _isWriting = false;
      }
    } else {
      debugPrint('Error: No write characteristic found.');
    }
  }

  void _handleDisconnect() {
    if (!_isConnected && _connectedDevice == null) return;
    debugPrint('BleService: Device disconnected!');

    final dev = _connectedDevice;
    _isConnected = false;
    _connectedDevice = null;
    _connectionStateSubscription?.cancel();
    _connectionStateSubscription = null;
    _watchdogTimer?.cancel();
    _watchdogTimer = null;
    _lastDataReceivedTime = null;
    _lastProbeAttemptTime = null;
    _isProbing = false;
    _consecutiveProbeFailures = 0;
    _valueSubscription?.cancel();
    _valueSubscription = null;
    _notifyCharacteristic = null;
    _writeCharacteristic = null;

    if (dev != null) {
      dev.disconnect().catchError((e) {
        debugPrint('BleService: Cleanup disconnect error: $e');
      });
    }

    notifyListeners();
    _disconnectController.add(null);
  }

  Future<void> disconnect() async {
    _connectionStateSubscription?.cancel();
    _connectionStateSubscription = null;
    _watchdogTimer?.cancel();
    _watchdogTimer = null;
    if (_connectedDevice != null) {
      try {
        await _connectedDevice!.disconnect();
      } catch (e) {
        debugPrint('Error disconnecting device: $e');
      }
    }
    _handleDisconnect();
  }

  // Recovery Tool: Brute force name change across potential config characteristics
  Future<void> recoveryWrite(String newName) async {
    if (_connectedDevice == null) return;

    List<BluetoothService> services = await _connectedDevice!.discoverServices();
    for (var service in services) {
      String serviceUuid = service.uuid.toString().toLowerCase();
      // Target the serial service
      if (serviceUuid.contains('ffe0') || serviceUuid.contains('fff0')) {
        for (var characteristic in service.characteristics) {
          // We target any characteristic that IS NOT our main data pipe
          if (characteristic.uuid != _notifyCharacteristic?.uuid) {
            final hasWrite = characteristic.properties.write || characteristic.properties.writeWithoutResponse;
            if (hasWrite) {
              debugPrint('Attempting recovery on ${characteristic.uuid}');

              // Try different common command formats
              List<String> commands = [
                'AT+NAME$newName',    // Standard JDY-10/HM-10
                newName,              // Some raw modules
                newName,     // Older iterations
              ];

              for (var cmd in commands) {
                try {
                  List<int> bytes = cmd.codeUnits;
                  await characteristic.write(bytes, withoutResponse: false);
                  await characteristic.write(bytes, withoutResponse: true);
                  // Brief delay between protocol attempts
                  await Future.delayed(const Duration(milliseconds: 200));
                } catch (e) {
                  debugPrint('Recovery write failed for $cmd on ${characteristic.uuid}: $e');
                }
              }
            }
          }
        }
      }
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _watchdogTimer?.cancel();
    _connectionStateSubscription?.cancel();
    _disconnectController.close();
    _dataController.close();
    _valueSubscription?.cancel();
    super.dispose();
  }
}
