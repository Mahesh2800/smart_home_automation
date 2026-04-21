import 'dart:async';

import 'package:flutter/material.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:permission_handler/permission_handler.dart';
import '../constants/app_constants.dart';
import '../models/app_store.dart';
import 'add_channel_wifi_screen.dart';
import '../services/firestore_service.dart';
import 'qr_scanner_screen.dart';
import '../widgets/welcome_tour.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});
  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  final _store = AppStore.instance;
  late final Timer _clockTimer;
  late final Timer _bleRefreshTimer;
  DateTime _now = DateTime.now();

  static const String _serviceShort = '33ff';
  static const String _charShort    = '11ff';

  String _btStatus = '';

  @override
  void initState() {
    super.initState();
    _clockTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() => _now = DateTime.now());
    });
    _bleRefreshTimer = Timer.periodic(const Duration(seconds: 3), (_) {
      if (mounted) _store.refreshBleStatus();
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      WelcomeTour.showIfNeeded(context);
    });
  }

  @override
  void dispose() {
    _clockTimer.cancel();
    _bleRefreshTimer.cancel();
    super.dispose();
  }

  // -- ADD CHANNEL: Step 1 - Scan QR to get MAC
  Future<void> _startAddChannel() async {
    final camStatus = await Permission.camera.request();
    if (!camStatus.isGranted) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Camera permission required to scan QR.')));
      return;
    }

    if (!mounted) return;

    final qrResult = await Navigator.push<String>(
      context,
      MaterialPageRoute(builder: (_) => const QRScannerScreen()),
    );

    if (!mounted || qrResult == null || qrResult.trim().isEmpty) {
      if (mounted && qrResult != null) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('QR scan returned empty. Try again.')));
      }
      return;
    }

    setState(() => _btStatus = 'Reading QR code...');

    final raw = qrResult.trim();
    debugPrint('[QR] Raw: $raw');
    final apsisInfo = _parseApsisQr(raw);
    debugPrint('[QR] APSIS parsed mac: ${apsisInfo?.mac}');
    debugPrint('[QR] APSIS expiry: ${apsisInfo?.expiry}');

    // Validate expiry if APSIS QR
    if (apsisInfo != null && apsisInfo.expiry != null &&
        DateTime.now().isAfter(apsisInfo.expiry!)) {
      setState(() => _btStatus = '');
      if (!mounted) return;
      showDialog<void>(
        context: context,
        builder: (_) => AlertDialog(
          title: const Row(children: [
            Icon(Icons.warning_amber_rounded, color: AppColors.orange, size: 22),
            SizedBox(width: 8),
            Text('Device Expired'),
          ]),
          content: Text(
            'This device\'s validity expired on '
            '${apsisInfo.expiry!.month}/${apsisInfo.expiry!.year}.\n\n'
            'Please contact Apsis Solutions for a replacement.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('OK'),
            ),
          ],
        ),
      );
      return;
    }

    final mac = _extractMac(raw);

    if (mac == null) {
      setState(() => _btStatus = '');
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not read MAC from QR. Please try again.'),
              backgroundColor: AppColors.red));
      return;
    }

    setState(() => _btStatus = 'QR scanned. Checking device ownership...');

    final homeId = _store.homeId;
    if (homeId != null) {
      final ownerHomeId = await FirestoreService.instance.getDeviceOwnerHomeId(mac);
      if (!mounted) return;

      if (ownerHomeId != null && ownerHomeId != homeId) {
        setState(() => _btStatus = '');
        showDialog<void>(
          context: context,
          builder: (_) => AlertDialog(
            title: const Row(children: [
              Icon(Icons.lock, color: AppColors.red, size: 22),
              SizedBox(width: 8),
              Text('Device Already Registered'),
            ]),
            content: const Text(
              'This device is already registered to another account. '
              'Only the original owner can use this device.\n\n'
              'If you believe this is an error, contact the device owner.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('OK'),
              ),
            ],
          ),
        );
        return;
      }
    }

    setState(() => _btStatus = 'Enabling Bluetooth...');

    if (await FlutterBluePlus.adapterState.first != BluetoothAdapterState.on) {
      try { await FlutterBluePlus.turnOn(); } catch (_) {}
      await Future.delayed(const Duration(seconds: 2));
    }

    if (await FlutterBluePlus.adapterState.first != BluetoothAdapterState.on) {
      setState(() => _btStatus = '');
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Please enable Bluetooth and try again.')));
      return;
    }

    setState(() => _btStatus = 'Scanning for device $mac...');

    final device = await _findDeviceByMac(mac);

    if (!mounted) return;

    if (device == null) {
      setState(() => _btStatus = '');
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Device $mac not found nearby. Make sure it is powered on.'),
              backgroundColor: AppColors.red));
      return;
    }

    await _connectAndGoToWifi(device, wifiMac: mac);
  }

  // -- Scan BLE for up to 10s, return device matching MAC
  // ESP32 BLE MAC = WiFi MAC + 2, so we try WiFi MAC, +1, and +2
  Future<BluetoothDevice?> _findDeviceByMac(String mac) async {
    final base = mac.toUpperCase().replaceAll(':', '').replaceAll('-', '');
    final targets = _macVariants(base);
    BluetoothDevice? found;
    final completer = Completer<BluetoothDevice?>();
    StreamSubscription? sub;
    await FlutterBluePlus.startScan(timeout: const Duration(seconds: 10));
    sub = FlutterBluePlus.scanResults.listen((results) {
      for (final r in results) {
        final deviceMac = r.device.remoteId.str
            .toUpperCase().replaceAll(':', '').replaceAll('-', '');
        if (targets.contains(deviceMac)) {
          found = r.device;
          if (!completer.isCompleted) completer.complete(r.device);
          break;
        }
      }
    });
    FlutterBluePlus.isScanning.listen((scanning) {
      if (!scanning && !completer.isCompleted) completer.complete(found);
    });
    final result = await completer.future;
    await sub.cancel();
    await FlutterBluePlus.stopScan();
    return result;
  }

  // Returns WiFi MAC and BLE MAC variants (WiFi+1, WiFi+2)
  Set<String> _macVariants(String hexMac) {
    final base = int.tryParse(hexMac, radix: 16);
    if (base == null) return {hexMac};
    return {
      hexMac,
      (base + 1).toRadixString(16).toUpperCase().padLeft(12, '0'),
      (base + 2).toRadixString(16).toUpperCase().padLeft(12, '0'),
    };
  }

  // -- Connect to device and navigate to WiFi screen
  Future<void> _connectAndGoToWifi(BluetoothDevice device, {String? wifiMac}) async {
    setState(() => _btStatus =
        'Connecting to ${device.platformName.isNotEmpty ? device.platformName : device.remoteId}...');

    try {
      await device.connect(timeout: const Duration(seconds: 15));
      final services = await device.discoverServices();

      BluetoothCharacteristic? found;
      for (var svc in services) {
        if (svc.serviceUuid.toString().toLowerCase()
            .replaceAll('-', '').contains(_serviceShort)) {
          for (var c in svc.characteristics) {
            if (c.characteristicUuid.toString().toLowerCase()
                .replaceAll('-', '').contains(_charShort)) {
              found = c;
              break;
            }
          }
        }
        if (found != null) break;
      }

      if (found == null) {
        for (var svc in services) {
          for (var c in svc.characteristics) {
            if (c.properties.write || c.properties.writeWithoutResponse) {
              found = c;
              break;
            }
          }
          if (found != null) break;
        }
      }

      setState(() => _btStatus = '');
      if (!mounted) return;

      if (found == null) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('Connected but no writable characteristic found.'),
          backgroundColor: Colors.orange,
        ));
        return;
      }

      _store.connectBle(device);

      // Use WiFi MAC from QR (not BLE MAC) — firmware MQTT topic uses WiFi MAC
      final registrationMac = wifiMac ?? device.remoteId.str;
      final homeId = _store.homeId;
      if (homeId != null && registrationMac.isNotEmpty) {
        final channelName = device.platformName.isNotEmpty
            ? device.platformName
            : registrationMac;
        FirestoreService.instance.registerDeviceWithChannel(
            homeId, registrationMac, channelName);
        final normalized = registrationMac.toUpperCase().replaceAll(':', '').replaceAll('-', '');
        _store.updateMacCache(normalized, channelName);
      }

      Navigator.pushNamed(
        context,
        '/add-channel-wifi',
        arguments: AddChannelWifiArgs(device: device, characteristic: found),
      );
    } catch (e) {
      setState(() => _btStatus = '');
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Failed to connect: $e'),
              backgroundColor: Colors.red));
    }
  }

  // -- Reconnect BLE using already-registered MACs (no QR needed)
  Future<void> _connectBleForControl() async {
    if (await FlutterBluePlus.adapterState.first != BluetoothAdapterState.on) {
      try { await FlutterBluePlus.turnOn(); } catch (_) {}
      await Future.delayed(const Duration(seconds: 2));
    }
    if (!mounted) return;

    final homeId = _store.homeId;
    if (homeId == null) return;

    setState(() => _btStatus = 'Looking up registered devices...');
    final macs = await FirestoreService.instance.getRegisteredMacs(homeId);
    if (!mounted) return;

    if (macs.isEmpty) {
      setState(() => _btStatus = '');
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('No registered devices found. Scan QR to add one.')));
      return;
    }

    setState(() => _btStatus = 'Scanning for known devices...');
    final device = await _findAnyRegisteredDevice(macs);
    setState(() => _btStatus = '');
    if (!mounted) return;

    if (device == null) {
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('No registered devices found nearby.'),
              backgroundColor: AppColors.red));
      return;
    }

    final ok = await _store.connectBle(device);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(ok ? 'Connected to ${device.platformName}' : 'Failed to connect'),
      backgroundColor: ok ? AppColors.green : AppColors.red,
    ));
  }

  // -- Scan BLE and return first device matching any registered MAC
  Future<BluetoothDevice?> _findAnyRegisteredDevice(List<String> macs) async {
    final targets = macs
        .map((m) => m.toUpperCase().replaceAll(':', '').replaceAll('-', ''))
        .toSet();
    BluetoothDevice? found;
    final completer = Completer<BluetoothDevice?>();
    await FlutterBluePlus.startScan(timeout: const Duration(seconds: 10));
    final sub = FlutterBluePlus.scanResults.listen((results) {
      for (final r in results) {
        final id = r.device.remoteId.str
            .toUpperCase().replaceAll(':', '').replaceAll('-', '');
        if (targets.contains(id)) {
          found = r.device;
          if (!completer.isCompleted) completer.complete(r.device);
          break;
        }
      }
    });
    FlutterBluePlus.isScanning.listen((scanning) {
      if (!scanning && !completer.isCompleted) completer.complete(found);
    });
    final result = await completer.future;
    await sub.cancel();
    await FlutterBluePlus.stopScan();
    return result;
  }

  // -- Parse APSIS QR format
  // APSISSMARTHOME:C8478C428849:APSISSOLUTIONS:042026:042027:12:VERH,APSIS_1.0.0:...
  _QrDeviceInfo? _parseApsisQr(String raw) {
    final normalized = raw.trim().replaceAll(RegExp(r'\s+'), '');
    final parts = normalized.split(':');
    if (parts.length < 5) return null;
    if (parts[0].toUpperCase() != 'APSISSMARTHOME') return null;
    final macRaw = parts[1].trim().toUpperCase();
    if (macRaw.length != 12) return null;
    if (!RegExp(r'^[0-9A-F]{12}$').hasMatch(macRaw)) return null;

    // Format MAC: AABBCCDDEEFF → AA:BB:CC:DD:EE:FF
    final mac = '${macRaw.substring(0,2)}:${macRaw.substring(2,4)}:'
                '${macRaw.substring(4,6)}:${macRaw.substring(6,8)}:'
                '${macRaw.substring(8,10)}:${macRaw.substring(10,12)}';

    // Parse expiry date MMYYYY
    DateTime? expiry;
    if (parts.length > 4) {
      final exp = parts[4].trim();
      if (exp.length == 6) {
        final month = int.tryParse(exp.substring(0, 2));
        final year  = int.tryParse(exp.substring(2, 6));
        if (month != null && year != null) {
          expiry = DateTime(year, month + 1, 1);
        }
      }
    }

    // Parse version fields
    String? hwVersion, fwVersion;
    for (final part in parts.skip(6)) {
      if (part.startsWith('VERH,')) hwVersion = part.substring(5);
      if (part.startsWith('VERF,')) fwVersion = part.substring(5);
    }

    return _QrDeviceInfo(
      mac: mac,
      manufacturer: parts.length > 2 ? parts[2] : '',
      expiry: expiry,
      hwVersion: hwVersion,
      fwVersion: fwVersion,
    );
  }

  // -- Extract MAC from any QR format (APSIS or legacy)
  String? _extractMac(String raw) {
    // Try APSIS format first
    final apsis = _parseApsisQr(raw);
    if (apsis != null) return apsis.mac;

    // If string looks like APSIS but parser failed, try extracting MAC directly
    // by finding any 12 consecutive hex chars in the string
    final hexInString = RegExp(r'[^0-9A-Fa-f]([0-9A-Fa-f]{12})[^0-9A-Fa-f]')
        .firstMatch(':${raw.toUpperCase()}:');
    if (hexInString != null) {
      final m = hexInString.group(1)!;
      return '${m.substring(0,2)}:${m.substring(2,4)}:${m.substring(4,6)}'
             ':${m.substring(6,8)}:${m.substring(8,10)}:${m.substring(10,12)}';
    }

    // Legacy: standard MAC with colons/dashes
    final macRegex = RegExp(r'([0-9A-Fa-f]{2}[:\-]){5}[0-9A-Fa-f]{2}');
    final match = macRegex.firstMatch(raw);
    if (match != null) return match.group(0)!.toUpperCase();

    // Legacy: entire string is 12 hex chars
    final hexRegex = RegExp(r'^[0-9A-Fa-f]{12}$');
    if (hexRegex.hasMatch(raw.trim())) {
      final m = raw.trim().toUpperCase();
      return '${m.substring(0,2)}:${m.substring(2,4)}:${m.substring(4,6)}'
             ':${m.substring(6,8)}:${m.substring(8,10)}:${m.substring(10,12)}';
    }

    debugPrint('[QR] Could not extract MAC from: $raw');
    return null;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFFF7F8FC),
      body: SafeArea(
        bottom: false,
        child: ValueListenableBuilder<List<ChannelItem>>(
          valueListenable: _store.channels,
          builder: (context, _, __) {
            final channels = _store.permittedChannels;
            final scenes = _store.scenes.value;

            return Stack(children: [
              SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(18, 12, 18, 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [

                    // Top bar
                    Row(children: [
                      const SizedBox(width: 40),
                      const Expanded(
                        child: Center(
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(Icons.home_outlined, color: AppColors.primaryMid, size: 22),
                              SizedBox(width: 6),
                              Text('Home', style: TextStyle(
                                  color: AppColors.primaryMid,
                                  fontSize: 20, fontWeight: FontWeight.w700)),
                            ],
                          ),
                        ),
                      ),
                      const ProfileAvatar(),
                      const SizedBox(width: 4),
                    ]),
                    const SizedBox(height: 16),

                    // BLE status banner
                    if (_btStatus.isNotEmpty) ...[
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                        margin: const EdgeInsets.only(bottom: 12),
                        decoration: BoxDecoration(
                          color: const Color(0xFFF08A2A).withOpacity(0.12),
                          borderRadius: BorderRadius.circular(12),
                          border: Border.all(color: const Color(0xFFF08A2A)),
                        ),
                        child: Row(children: [
                          const SizedBox(width: 16, height: 16,
                              child: CircularProgressIndicator(
                                  strokeWidth: 2, color: Color(0xFFF08A2A))),
                          const SizedBox(width: 10),
                          Expanded(child: Text(_btStatus,
                              style: const TextStyle(
                                  color: Color(0xFFF08A2A),
                                  fontSize: 13, fontWeight: FontWeight.w600))),
                        ]),
                      ),
                    ],

                    // Connection mode embedded in channel cards — banner removed

                    // Greeting card
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
                      decoration: BoxDecoration(
                        color: AppColors.primaryMid,
                        borderRadius: BorderRadius.circular(18),
                        boxShadow: const [BoxShadow(
                            color: Color(0x26000000),
                            blurRadius: 8, offset: Offset(0, 4))],
                      ),
                      child: Row(children: [
                        Expanded(child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(_greeting(), style: const TextStyle(
                                color: Colors.white, fontSize: 16,
                                fontWeight: FontWeight.w700)),
                            const SizedBox(height: 4),
                            Text(_displayName(), style: const TextStyle(
                                color: Colors.white, fontSize: 14)),
                          ],
                        )),
                        Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                          Text(_formatDate(_now), style: const TextStyle(
                              color: Colors.white, fontSize: 16,
                              fontWeight: FontWeight.w700)),
                          const SizedBox(height: 4),
                          Text(_formatTime(_now), style: const TextStyle(
                              color: Colors.white, fontSize: 14)),
                        ]),
                      ]),
                    ),
                    const SizedBox(height: 24),

                    // My Channels
                    _sectionHeader(
                      'My Channels', 'View All',
                      () => Navigator.pushNamed(context, '/my-channels'),
                      icon: Icons.grid_view_rounded,
                    ),
                    const Text('List of existing channels',
                        style: TextStyle(color: AppColors.textLight,
                            fontSize: 12, fontStyle: FontStyle.italic)),
                    const SizedBox(height: 12),

                    if (channels.isEmpty)
                      _emptyState(
                        'No channels yet. Scan the QR on your device to add one.',
                        Icons.qr_code_scanner,
                        'Scan & Add Channel',
                        _startAddChannel,
                      )
                    else
                      SizedBox(
                        height: 136,
                        child: ListView.separated(
                          scrollDirection: Axis.horizontal,
                          itemCount: channels.length,
                          separatorBuilder: (_, __) => const SizedBox(width: 12),
                          itemBuilder: (_, i) => _channelChip(channels[i]),
                        ),
                      ),
                    const SizedBox(height: 24),

                    // My Scenes
                    _sectionHeader(
                      'My Scenes', 'View All',
                      () => Navigator.pushNamed(context, '/my-scenes'),
                      icon: Icons.nightlight_round,
                    ),
                    const SizedBox(height: 12),

                    if (scenes.isEmpty)
                      _emptyState(
                        'No scenes yet. Create a custom scene.',
                        Icons.wb_twilight,
                        'Add Scene',
                        () => Navigator.pushNamed(context, '/my-scenes'),
                      )
                    else
                      SizedBox(
                        height: 136,
                        child: ListView.separated(
                          scrollDirection: Axis.horizontal,
                          itemCount: scenes.length,
                          separatorBuilder: (_, __) => const SizedBox(width: 12),
                          itemBuilder: (_, i) => _sceneChip(scenes[i], i),
                        ),
                      ),
                  ],
                ),
              ),
            ]);
          },
        ),
      ),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceAround,
            children: [
              _miniBtn(Icons.home_outlined, AppColors.primary, () {}),
              _miniBtn(Icons.grid_view_rounded, AppColors.primaryDark, () => Navigator.pushNamed(context, '/my-channels')),
              _miniBtn(Icons.power_outlined, AppColors.primaryDark, () => Navigator.pushNamed(context, '/my-devices')),
              _miniBtn(Icons.nightlight_round, AppColors.primaryDark, () => Navigator.pushNamed(context, '/my-scenes')),
              _miniBtn(Icons.people_outline, AppColors.primaryDark, () => Navigator.pushNamed(context, '/users')),
            ],
          ),
        ),
      ),
    );
  }

  Widget _sectionHeader(String title, String? btnLabel, VoidCallback? onBtnTap,
      {required IconData icon}) {
    return Row(children: [
      Icon(icon, color: AppColors.primaryDark, size: 18),
      const SizedBox(width: 6),
      Text(title, style: const TextStyle(color: AppColors.primaryDark,
          fontSize: 17, fontWeight: FontWeight.w700)),
      const Spacer(),
      if (btnLabel != null && onBtnTap != null)
        OutlinedButton.icon(
          onPressed: onBtnTap,
          style: OutlinedButton.styleFrom(
              side: const BorderSide(color: AppColors.textPurple, width: 1.5),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              visualDensity: VisualDensity.compact),
          icon: const Icon(Icons.arrow_forward, color: AppColors.textPurple, size: 14),
          label: Text(btnLabel, style: const TextStyle(
              color: AppColors.textPurple, fontSize: 11)),
          iconAlignment: IconAlignment.end,
        ),
    ]);
  }

  Widget _channelChip(ChannelItem ch) {
    return GestureDetector(
      onTap: () => Navigator.pushNamed(context, '/my-channels'),
      child: ValueListenableBuilder<bool>(
        valueListenable: _store.isBleConnected,
        builder: (context, bleOn, _) => Container(
          width: 140,
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
              color: const Color(0xFFECEBFF),
              borderRadius: BorderRadius.circular(16)),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              const Icon(Icons.grid_view_rounded, color: AppColors.primaryMid, size: 18),
              const Spacer(),
              PowerButton(
                isOn: ch.isOn,
                onTap: () => _store.toggleChannelByName(ch.name),
                size: 32,
              ),
            ]),
            const SizedBox(height: 6),
            Text(ch.name, style: const TextStyle(
                color: AppColors.primaryMid, fontSize: 13,
                fontWeight: FontWeight.w700)),
            const SizedBox(height: 4),
            Text(ch.devicesLabel, style: const TextStyle(
                color: AppColors.orange, fontSize: 11,
                fontWeight: FontWeight.w600)),
            const SizedBox(height: 6),
            // Connection status pill
            GestureDetector(
              onTap: bleOn
                  ? () async { await _store.disconnectBle(); setState(() {}); }
                  : _connectBleForControl,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                decoration: BoxDecoration(
                  color: bleOn
                      ? AppColors.green.withOpacity(0.12)
                      : AppColors.primary.withOpacity(0.10),
                  borderRadius: BorderRadius.circular(20),
                  border: Border.all(
                    color: bleOn ? AppColors.green : AppColors.primary,
                    width: 1,
                  ),
                ),
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  Icon(
                    bleOn ? Icons.bluetooth_connected : Icons.wifi,
                    size: 10,
                    color: bleOn ? AppColors.green : AppColors.primary,
                  ),
                  const SizedBox(width: 4),
                  Text(
                    bleOn ? 'BLE' : 'WiFi',
                    style: TextStyle(
                      fontSize: 9,
                      fontWeight: FontWeight.w700,
                      color: bleOn ? AppColors.green : AppColors.primary,
                    ),
                  ),
                ]),
              ),
            ),
          ]),
        ),
      ),
    );
  }

  Widget _sceneChip(SceneItem scene, int idx) {
    return ValueListenableBuilder<Map<String, int>>(
      valueListenable: _store.sceneCountdowns,
      builder: (context, countdowns, _) {
        final countdown = countdowns[scene.name];
        final hasCountdown = countdown != null && countdown > 0;
        final Color c = scene.isOn ? AppColors.green : AppColors.grey;
        return GestureDetector(
          onTap: () => _store.toggleScene(idx),
          child: Container(
            width: 140,
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
                color: const Color(0xFFECEBFF),
                borderRadius: BorderRadius.circular(16)),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                const Icon(Icons.nightlight_round, color: AppColors.primaryMid, size: 18),
                const Spacer(),
                PowerButton(isOn: scene.isOn, onTap: () => _store.toggleScene(idx), size: 32),
              ]),
              const SizedBox(height: 6),
              Text(scene.name, style: const TextStyle(
                  color: AppColors.primaryMid, fontSize: 13,
                  fontWeight: FontWeight.w700),
                  maxLines: 1, overflow: TextOverflow.ellipsis),
              const SizedBox(height: 4),
              Text(
                scene.timerMinutes > 0
                    ? '${scene.timerMinutes} min timer'
                    : scene.hasSchedule
                        ? 'Scheduled'
                        : '${scene.deviceCount} device${scene.deviceCount == 1 ? '' : 's'}',
                style: const TextStyle(
                    color: AppColors.orange, fontSize: 11,
                    fontWeight: FontWeight.w600)),
              const SizedBox(height: 6),
              if (hasCountdown)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                  decoration: BoxDecoration(
                    color: AppColors.orange.withOpacity(0.12),
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(color: AppColors.orange, width: 1),
                  ),
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    const Icon(Icons.timer, size: 10, color: AppColors.orange),
                    const SizedBox(width: 4),
                    Text(_store.formatCountdown(countdown),
                        style: const TextStyle(fontSize: 9, fontWeight: FontWeight.w700,
                            color: AppColors.orange, fontFamily: 'monospace')),
                  ]),
                )
              else
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
                  decoration: BoxDecoration(
                    color: c.withOpacity(0.12),
                    borderRadius: BorderRadius.circular(20),
                    border: Border.all(color: c, width: 1),
                  ),
                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                    Icon(Icons.power_settings_new, size: 10, color: c),
                    const SizedBox(width: 4),
                    Text(scene.isOn ? 'ON' : 'OFF',
                        style: TextStyle(fontSize: 9, fontWeight: FontWeight.w700, color: c)),
                  ]),
                ),
            ]),
          ),
        );
      },
    );
  }

  Widget _emptyState(String text, IconData icon,
      String btnLabel, VoidCallback onTap) {
    return Column(children: [
      const SizedBox(height: 8),
      Text(text, textAlign: TextAlign.center,
          style: const TextStyle(color: AppColors.textLight,
              fontSize: 13, height: 1.4)),
      const SizedBox(height: 12),
      Center(
        child: Container(
          width: 236,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(24),
            boxShadow: const [
              BoxShadow(
                color: Color(0x12070B72),
                blurRadius: 14,
                offset: Offset(0, 6),
              ),
            ],
          ),
          child: OutlinedButton.icon(
            onPressed: onTap,
            style: OutlinedButton.styleFrom(
                backgroundColor: Colors.white.withOpacity(0.92),
                side: const BorderSide(color: AppColors.primary, width: 1.5),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
                minimumSize: const Size(236, 46),
                padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12)),
            icon: Container(
              padding: const EdgeInsets.all(6),
              decoration: BoxDecoration(
                color: AppColors.primary.withOpacity(0.10),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Icon(icon, color: AppColors.primary, size: 16),
            ),
            label: Text(btnLabel,
                style: const TextStyle(
                    color: AppColors.primary,
                    fontSize: 14,
                    fontWeight: FontWeight.w600)),
          ),
        ),
      ),
      const SizedBox(height: 8),
    ]);
  }

  Widget _miniBtn(IconData icon, Color color, VoidCallback onTap) {
    final isActive = color == AppColors.primary;
    return GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 200),
        padding: const EdgeInsets.all(8),
        decoration: BoxDecoration(
          color: isActive ? AppColors.primary.withOpacity(0.12) : Colors.transparent,
          borderRadius: BorderRadius.circular(12),
        ),
        child: Icon(icon, color: color, size: 26),
      ),
    );
  }

  String _displayName() {
    final user = FirebaseAuth.instance.currentUser;
    if (user?.displayName != null && user!.displayName!.trim().isNotEmpty) {
      return user.displayName!.trim();
    }
    final email = user?.email ?? '';
    if (email.isEmpty) return 'User';
    final local = email.split('@').first.trim();
    return local.isEmpty ? 'User' : local[0].toUpperCase() + local.substring(1);
  }

  String _greeting() {
    final h = DateTime.now().hour;
    if (h < 12) return 'Good Morning!';
    if (h < 17) return 'Good Afternoon!';
    return 'Good Evening!';
  }

  String _formatDate(DateTime dt) {
    const months = ['Jan','Feb','Mar','Apr','May','Jun',
                    'Jul','Aug','Sep','Oct','Nov','Dec'];
    return '${months[dt.month - 1]} ${dt.day}';
  }

  String _formatTime(DateTime dt) {
    final h = dt.hour % 12 == 0 ? 12 : dt.hour % 12;
    final m = dt.minute.toString().padLeft(2, '0');
    return '$h:$m ${dt.hour >= 12 ? 'PM' : 'AM'}';
  }
}

class _QrDeviceInfo {
  final String mac;
  final String manufacturer;
  final DateTime? expiry;
  final String? hwVersion;
  final String? fwVersion;
  const _QrDeviceInfo({
    required this.mac,
    required this.manufacturer,
    this.expiry,
    this.hwVersion,
    this.fwVersion,
  });
}
