import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'services/storage_service.dart';
import 'services/ble_service.dart';
import 'models/orientation_model.dart';
import 'screens/bluetooth_scan_screen.dart';

final GlobalKey<NavigatorState> navigatorKey = GlobalKey<NavigatorState>();

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  
  final storageService = StorageService();
  await storageService.init();

  final bleService = BleService();
  final orientationModel = OrientationModel();

  // Listen for BLE data and update orientation model
  bleService.dataStream.listen((data) {
    // Convert List<int> to Hex String
    String hex = data.map((e) => e.toRadixString(16).padLeft(2, '0')).join();
    orientationModel.updateFromHex(
      hex,
      storageService.orientation,
      storageService.unit,
      storageService.tempUnit,
      storageService.width,
      storageService.height,
    );
  });

  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider.value(value: bleService),
        ChangeNotifierProvider.value(value: orientationModel),
        Provider.value(value: storageService),
      ],
      child: const CarmtekApp(),
    ),
  );
}

class CarmtekApp extends StatefulWidget {
  const CarmtekApp({super.key});

  @override
  State<CarmtekApp> createState() => _CarmtekAppState();
}

class _CarmtekAppState extends State<CarmtekApp> {
  StreamSubscription<void>? _disconnectSubscription;
  bool _isDialogShowing = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final bleService = Provider.of<BleService>(context, listen: false);
      final storageService = Provider.of<StorageService>(context, listen: false);

      _disconnectSubscription = bleService.disconnectStream.listen((_) {
        _showDisconnectDialog(storageService);
      });
    });
  }

  @override
  void dispose() {
    _disconnectSubscription?.cancel();
    super.dispose();
  }

  void _showDisconnectDialog(StorageService storageService) {
    if (_isDialogShowing) return;

    final navContext = navigatorKey.currentContext;
    if (navContext == null) return;

    _isDialogShowing = true;
    storageService.deviceId = null;

    final isZh = WidgetsBinding.instance.platformDispatcher.locale.languageCode.startsWith('zh');

    showDialog(
      context: navContext,
      barrierDismissible: false,
      builder: (dialogCtx) {
        return PopScope(
          canPop: false,
          child: AlertDialog(
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(12),
            ),
            title: Row(
              children: [
                const Icon(Icons.bluetooth_disabled, color: Color(0xFFD97B1B)),
                const SizedBox(width: 8),
                Text(isZh ? '蓝牙连接断开' : 'Device Disconnected'),
              ],
            ),
            content: Text(
              isZh
                  ? '蓝牙连接已断开，请重新搜索并连接设备。'
                  : 'Bluetooth connection has been disconnected. Please reconnect your device.',
              style: const TextStyle(fontSize: 16),
            ),
            actions: [
              TextButton(
                style: TextButton.styleFrom(
                  foregroundColor: const Color(0xFFD97B1B),
                ),
                onPressed: () {
                  _isDialogShowing = false;
                  Navigator.of(dialogCtx).pop();
                  navigatorKey.currentState?.pushAndRemoveUntil(
                    MaterialPageRoute(
                      builder: (context) => const BluetoothScanScreen(),
                    ),
                    (route) => false,
                  );
                },
                child: Text(
                  isZh ? '确定' : 'Confirm',
                  style: const TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: 16,
                  ),
                ),
              ),
            ],
          ),
        );
      },
    ).then((_) {
      _isDialogShowing = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    // Set status bar to transparent and icons to dark (matching original app)
    SystemChrome.setSystemUIOverlayStyle(const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
      statusBarIconBrightness: Brightness.dark,
    ));

    return MaterialApp(
      navigatorKey: navigatorKey,
      title: 'Carmtek',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        primarySwatch: Colors.orange,
        fontFamily: 'Arial',
      ),
      home: const BluetoothScanScreen(),
    );
  }
}
