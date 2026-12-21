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
      ReceiptPrinterSettings settings, {bool preserveWidth = false}) async {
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
    final width = settings.paper == 58 ? 384 : 576;
    final bands = <Uint8List>[];
    await for (final page in Printing.raster(bytes, dpi: 203.0)) {
      final pixels = page.pixels;
      final sourceWidth = page.width;
      final sourceHeight = page.height;
      if (sourceWidth <= 0 || sourceHeight <= 0 ||
          pixels.length != sourceWidth * sourceHeight * 4) {
        throw StateError('Invalid receipt raster.');
      }

      int grayAt(int x, int y) {
        final i = (y * sourceWidth + x) * 4;
        final alpha = pixels[i + 3];
        final gray = (pixels[i] * 299 + pixels[i + 1] * 587 +
            pixels[i + 2] * 114) ~/ 1000;
        return (gray * alpha + 255 * (255 - alpha)) ~/ 255;
      }

      var left = sourceWidth;
      var right = -1;
      var first = sourceHeight;
      var last = -1;
      for (var y = 0; y < sourceHeight; y++) {
        for (var x = 0; x < sourceWidth; x++) {
          if (grayAt(x, y) < 200) {
            if (x < left) left = x;
            if (x > right) right = x;
            if (y < first) first = y;
            if (y > last) last = y;
          }
        }
      }
      if (right < left || last < first) continue;

      // Locally generated thermal pages already have the right width.
      // Do not magnify a narrow last page or change its column alignment.
      left = preserveWidth ? 0 : (left - 3).clamp(0, sourceWidth - 1).toInt();
      right = preserveWidth ? sourceWidth - 1 : (right + 3).clamp(0, sourceWidth - 1).toInt();
      first = (first - 3).clamp(0, sourceHeight - 1).toInt();
      last = (last + 3).clamp(0, sourceHeight - 1).toInt();
      final cropWidth = right - left + 1;
      final cropHeight = last - first + 1;
      final targetWidth = width - 8;
      final targetHeight = (cropHeight * targetWidth / cropWidth)
          .round().clamp(1, 1000000).toInt();
      final stride = width ~/ 8;

      for (var top = 0; top < targetHeight; top += 128) {
        final rows = (targetHeight - top).clamp(0, 128).toInt();
        final band = Uint8List(8 + stride * rows);
        band.setAll(0, [29, 118, 48, 0, stride & 255,
          stride >> 8, rows & 255, rows >> 8]);
        for (var y = 0; y < rows; y++) {
          final sy = first + ((top + y) * cropHeight ~/ targetHeight);
          for (var x = 0; x < targetWidth; x++) {
            final sx = left + (x * cropWidth ~/ targetWidth);
            if (grayAt(sx, sy) < 200) {
              final dx = x + 4;
              band[8 + y * stride + (dx ~/ 8)] |= 128 >> (dx % 8);
            }
          }
        }
        bands.add(band);
      }
    }
    if (bands.isEmpty) {
      throw StateError('Receipt PDF has no printable content.');
    }

    final socket = await Socket.connect(settings.host, settings.port,
      timeout: const Duration(seconds: 5));
    try {
      for (var copy = 0; copy < settings.copies; copy++) {
        socket.add([27, 64, 27, 97, 0]);
        for (final band in bands) {
          socket.add(band);
          await socket.flush().timeout(const Duration(seconds: 10));
        }
        socket.add([27, 100, 6]);
        await socket.flush().timeout(const Duration(seconds: 10));
        if (settings.cut) {
          socket.add([29, 86, 0]);
          await socket.flush().timeout(const Duration(seconds: 10));
        }
      }
      await socket.close().timeout(const Duration(seconds: 10));
      return true;
    } finally {
      socket.destroy();
    }
  }
}
