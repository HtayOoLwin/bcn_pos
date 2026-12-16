import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:printing/printing.dart';

class ReceiptPrinterSettings {
  const ReceiptPrinterSettings({this.type = 'USB', this.printer = '',
    this.host = '', this.port = 9100, this.paper = 80,
    this.autoPrint = true, this.cut = true, this.copies = 1});
  final String type, printer, host;
  final int port, paper, copies;
  final bool autoPrint, cut;
  static const _storage = FlutterSecureStorage();
  static const _key = 'bcn_receipt_printer_v1';

  static Future<ReceiptPrinterSettings> load() async {
    final raw = await _storage.read(key: _key);
    if (raw == null) return const ReceiptPrinterSettings();
    final m = jsonDecode(raw) as Map<String, dynamic>;
    return ReceiptPrinterSettings(type: m['type'] as String, printer: m['printer'] as String,
      host: m['host'] as String, port: m['port'] as int, paper: m['paper'] as int,
      autoPrint: m['autoPrint'] as bool, cut: m['cut'] as bool, copies: m['copies'] as int);
  }

  Future<void> save() => _storage.write(key: _key, value: jsonEncode({
    'type': type, 'printer': printer, 'host': host, 'port': port,
    'paper': paper, 'autoPrint': autoPrint, 'cut': cut, 'copies': copies,
  }));
}

class ReceiptPrinterService {
  static Future<bool> printPdf(Uint8List bytes, String name,
      ReceiptPrinterSettings settings) async {
    // USB and paired Bluetooth printers use OS-installed printer queues.
    // An unconfigured workstation retains the existing print dialog.
    if (settings.type != 'Wi-Fi') {
      if (settings.printer.isEmpty) {
        return Printing.layoutPdf(name: name, dynamicLayout: false,
          onLayout: (_) async => bytes);
      }
      final printers = await Printing.listPrinters();
      final matches = printers.where((p) => p.url == settings.printer);
      if (matches.isEmpty) throw StateError('Saved printer is unavailable. Open Printer Settings.');
      for (var i = 0; i < settings.copies; i++) {
        if (!await Printing.directPrintPdf(printer: matches.first,
          name: name, dynamicLayout: false, onLayout: (_) async => bytes)) {
          return false;
        }
      }
      return true;
    }
    // ESC/POS raster printing preserves glyphs already rendered by ERPNext.
    final width = settings.paper == 58 ? 384 : 576;
    final dpi = 72.0 * width / (settings.paper / 25.4 * 72);
    final socket = await Socket.connect(settings.host, settings.port,
      timeout: const Duration(seconds: 5));
    try {
      for (var copy = 0; copy < settings.copies; copy++) {
        socket.add([27, 64, 27, 97, 0]);
        await for (final page in Printing.raster(bytes, dpi: dpi)) {
          final pixels = page.pixels;
          final stride = (width + 7) ~/ 8;
          // Send bands rather than exceeding printer raster buffer limits.
          for (var top = 0; top < page.height; top += 128) {
            final rows = (page.height - top).clamp(0, 128).toInt();
            final band = Uint8List(stride * rows);
            for (var y = 0; y < rows; y++) {
              for (var x = 0; x < width && x < page.width; x++) {
                final i = ((top + y) * page.width + x) * 4;
                final alpha = pixels[i + 3];
                final gray = (pixels[i] * 299 + pixels[i + 1] * 587 + pixels[i + 2] * 114) ~/ 1000;
                if ((gray * alpha + 255 * (255 - alpha)) ~/ 255 < 160) {
                  band[y * stride + (x ~/ 8)] |= 128 >> (x % 8);
                }
              }
            }
            socket.add([29, 118, 48, 0, stride & 255, stride >> 8, rows & 255, rows >> 8]);
            socket.add(band);
            await socket.flush().timeout(const Duration(seconds: 10));
          }
        }
        socket.add([10, 10, 10]);
        if (settings.cut) socket.add([29, 86, 0]);
        await socket.flush().timeout(const Duration(seconds: 10));
      }
      return true; // transport acceptance, not physical paper confirmation
    } finally {
      socket.destroy();
    }
  }
}
