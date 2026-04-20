import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import '../constants/app_constants.dart';

class QRScannerScreen extends StatefulWidget {
  const QRScannerScreen({super.key});

  @override
  State<QRScannerScreen> createState() => _QRScannerScreenState();
}

class _QRScannerScreenState extends State<QRScannerScreen> {
  late final MobileScannerController _controller;
  bool _scanned = false;
  bool _showManual = false;
  final _manualCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _controller = MobileScannerController(
      detectionSpeed: DetectionSpeed.normal,
      facing: CameraFacing.back,
      torchEnabled: false,
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    _manualCtrl.dispose();
    super.dispose();
  }

  void _onDetect(BarcodeCapture capture) {
    if (_scanned) return;
    for (final barcode in capture.barcodes) {
      final code = barcode.rawValue ?? barcode.displayValue;
      if (code != null && code.trim().isNotEmpty) {
        _scanned = true;
        _controller.stop();
        debugPrint('[QR Scanner] detected: $code');
        Navigator.pop(context, code.trim());
        return;
      }
    }
  }

  void _submitManual() {
    final val = _manualCtrl.text.trim();
    if (val.isEmpty) return;
    Navigator.pop(context, val);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        title: const Text('Scan Device QR', style: TextStyle(color: Colors.white)),
        leading: IconButton(
          icon: const Icon(Icons.arrow_back, color: Colors.white),
          onPressed: () => Navigator.pop(context),
        ),
        actions: [
          IconButton(
            icon: const Icon(Icons.flash_off, color: Colors.white),
            onPressed: () => _controller.toggleTorch(),
          ),
          IconButton(
            icon: const Icon(Icons.flip_camera_ios, color: Colors.white),
            onPressed: () => _controller.switchCamera(),
          ),
          IconButton(
            icon: const Icon(Icons.keyboard, color: Colors.white),
            tooltip: 'Enter manually',
            onPressed: () => setState(() => _showManual = !_showManual),
          ),
        ],
      ),
      body: Stack(
        children: [
          // Camera
          MobileScanner(
            controller: _controller,
            onDetect: _onDetect,
          ),

          // Scan frame overlay
          Center(
            child: Container(
              width: 280,
              height: 280,
              decoration: BoxDecoration(
                border: Border.all(color: AppColors.primary, width: 3),
                borderRadius: BorderRadius.circular(16),
              ),
              child: Stack(children: [
                // Corner accents
                _corner(top: 0, left: 0),
                _corner(top: 0, right: 0, flipH: true),
                _corner(bottom: 0, left: 0, flipV: true),
                _corner(bottom: 0, right: 0, flipH: true, flipV: true),
              ]),
            ),
          ),

          // Hint text
          const Positioned(
            bottom: 100,
            left: 0,
            right: 0,
            child: Text(
              'Point camera at the device QR code',
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.white, fontSize: 14,
                  fontWeight: FontWeight.w500),
            ),
          ),

          // Manual entry panel
          if (_showManual)
            Positioned(
              bottom: 0, left: 0, right: 0,
              child: Container(
                padding: const EdgeInsets.fromLTRB(20, 16, 20, 32),
                decoration: const BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('Enter QR content manually',
                        style: TextStyle(color: AppColors.primaryDark,
                            fontSize: 15, fontWeight: FontWeight.w700)),
                    const SizedBox(height: 4),
                    const Text(
                      'Paste the full QR string from the device label',
                      style: TextStyle(color: AppColors.textLight, fontSize: 12),
                    ),
                    const SizedBox(height: 12),
                    TextField(
                      controller: _manualCtrl,
                      autofocus: true,
                      style: const TextStyle(
                          color: AppColors.primaryMid,
                          fontSize: 13,
                          fontFamily: 'monospace'),
                      decoration: const InputDecoration(
                        hintText: 'APSISSMARTHOME:C8478C428849:...',
                        hintStyle: TextStyle(color: AppColors.grey, fontSize: 11),
                        border: OutlineInputBorder(),
                        focusedBorder: OutlineInputBorder(
                          borderSide: BorderSide(color: AppColors.primary, width: 2),
                        ),
                        contentPadding: EdgeInsets.symmetric(
                            horizontal: 12, vertical: 10),
                      ),
                      maxLines: 3,
                      onSubmitted: (_) => _submitManual(),
                    ),
                    const SizedBox(height: 12),
                    SizedBox(
                      width: double.infinity,
                      child: ElevatedButton(
                        onPressed: _submitManual,
                        style: ElevatedButton.styleFrom(
                          backgroundColor: AppColors.primary,
                          shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(12)),
                        ),
                        child: const Text('Use This',
                            style: TextStyle(color: Colors.white)),
                      ),
                    ),
                  ],
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _corner({
    double? top, double? bottom, double? left, double? right,
    bool flipH = false, bool flipV = false,
  }) {
    return Positioned(
      top: top, bottom: bottom, left: left, right: right,
      child: Transform(
        alignment: Alignment.center,
        transform: Matrix4.diagonal3Values(
            flipH ? -1.0 : 1.0, flipV ? -1.0 : 1.0, 1.0),
        child: Container(
          width: 24, height: 24,
          decoration: const BoxDecoration(
            border: Border(
              top: BorderSide(color: AppColors.primary, width: 4),
              left: BorderSide(color: AppColors.primary, width: 4),
            ),
          ),
        ),
      ),
    );
  }
}
