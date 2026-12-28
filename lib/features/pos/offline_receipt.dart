import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:decimal/decimal.dart';
import 'mixed_cash_tender.dart';
import 'package:flutter/painting.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import '../printer/printer_service.dart';

/// A receipt is always derived from the durable checkout snapshot, never
/// from current cart prices or a fresh exchange rate.
class OfflineReceipt {
  OfflineReceipt(this.payload, {required this.company, this.copy = false,
    this.linkedInvoice});

  final Map<String, dynamic> payload;
  final String company;
  final bool copy;
  /// Only supplied from the verified local sync record, never inferred.
  final String? linkedInvoice;

  static Map<String, dynamic> _map(Object? raw) {
    if (raw is String) raw = jsonDecode(raw);
    if (raw is! Map) throw const FormatException('Missing receipt data.');
    return Map<String, dynamic>.from(raw);
  }

  static Decimal _number(Object? raw) => Decimal.parse(raw.toString());

  String get id => payload['request_id'].toString();
  String get currency => payload['expected_currency'].toString();

  Map get receiptConfig {
    final local = payload['local_receipt'];
    final config = local is Map ? local['receipt_config'] : null;
    return config is Map && config['version'] == 1 &&
        config['renderer'] == 'bcn_thermal_v1' &&
        config['company'] == local['company'] && config['pos_profile'] == payload['pos_profile']
      ? config : const {};
  }

  /// Exposed as text for tests and layout; the recorded transaction currency
  /// and values are never converted to the company currency for the receipt.
  List<List<String>> get receiptLines {
    final snapshot = _map(payload['expected_snapshot']);
    final tenders = _map(payload['tenders']);
    final local = payload['local_receipt'] is Map
        ? _map(payload['local_receipt']) : <String, dynamic>{};
    final names = local['item_names'] is Map
        ? _map(local['item_names']) : <String, dynamic>{};
    final payable = _number(snapshot['payable']);
    final change = _number(payload['change_amount']);
    final changeCurrency = payload['change_currency']?.toString() ?? '';
    final mixed = payload['expected_accounts'] != null;
    final dynamicModes = payload['expected_modes'] == null ? null : _map(payload['expected_modes']);
    if ((currency != 'KHR' && currency != 'USD') ||
        payable != _number(payload['expected_total']) || payable <= Decimal.zero ||
        tenders.isEmpty || !const ['USD', 'KHR'].contains(changeCurrency) ||
        change < Decimal.zero) {
      throw const FormatException('Stored receipt payment amounts do not match.');
    }
    if (dynamicModes != null) {
      final changeMode = payload['change_mode']?.toString() ?? '';
      if (change > Decimal.zero && dynamicModes[changeMode]?['currency'] != changeCurrency) {
        throw const FormatException('Stored change currency does not match payment method.');
      }
      if (ProfileSplitTender.manual(dynamicModes) && payload['manual_confirmed'] != 1 ||
          ProfileSplitTender.calculate(tenders, dynamicModes, currency, payable,
            _number(payload['expected_rate']), payload['change_mode']?.toString() ?? '') != change) {
        throw const FormatException('Stored profile split payment does not match.');
      }
    } else if (mixed) {
      if (MixedCashTender.calculate(tenders, currency, payable,
          _number(payload['expected_rate']), changeCurrency) != change) {
        throw const FormatException('Stored mixed payment does not match.');
      }
    } else {
      final received = tenders.length == 1 ? _number(tenders.values.single) : Decimal.zero;
      if (changeCurrency != currency || tenders.length != 1 || received < payable || change != received - payable) {
        throw const FormatException('Stored receipt payment amounts do not match.');
      }
    }
    String money(Object? value, [String? unit]) {
      // Keep fractional tax/rate values if the stored snapshot has them,
      // rather than silently rounding them for display.
      final parts = _number(value).toString().split('.');
      final whole = parts.first.replaceAllMapped(
          RegExp(r'\B(?=(\d{3})+(?!\d))'), (_) => ',');
      final fraction = (parts.length == 2 ? parts[1] : '')
          .padRight((unit ?? currency) == 'USD' ? 2 : 0, '0');
      return fraction.isEmpty ? whole : '$whole.$fraction';
    }
    final rows = snapshot['items'];
    final taxes = snapshot['taxes'];
    if (rows is! List || rows.isEmpty || taxes is! List) {
      throw const FormatException('Missing stored receipt items or taxes.');
    }
    final lines = <List<String>>[
      [receiptConfig['company_name']?.toString() ?? local['company']?.toString() ?? company],
      ['OFFLINE ${dynamicModes != null ? "PAYMENT" : "CASH"} RECEIPT${copy ? " - COPY" : ""}'],
      ['Local payment record - not an ERPNext invoice'],
      for (final field in ['phone', 'email', 'website', 'tax_id'])
        if (receiptConfig[field]?.toString().trim().isNotEmpty == true)
          ['${field == 'tax_id' ? 'Tax ID' : field == 'phone' ? 'Tel' : field == 'email' ? 'Email' : 'Web'}: ${receiptConfig[field]}'],
      ['Request: $id'],
      if (linkedInvoice != null && linkedInvoice!.trim().isNotEmpty)
        ['Synced POS Invoice: $linkedInvoice'],
      ['${payload["posting_date"]}  ${payload["posting_time"]}'],
      ['POS: ${payload["pos_profile"]}'],
      if (local['cashier']?.toString().trim().isNotEmpty == true)
        ['Cashier: ${local["cashier"]}'],
      if (payload['opening_entry']?.toString().trim().isNotEmpty == true)
        ['Shift: ${payload["opening_entry"]}'],
      ['Customer: ${local["customer_name"] ?? payload["customer"]}'],
      ['Currency: $currency'],
      ['Qty / UOM', 'Rate', 'Amount'],
    ];
    for (final raw in rows) {
      final row = _map(raw);
      final code = row['item_code'].toString();
      final name = names[code]?.toString().trim() ?? '';
      final free = _number(row['rate']) == Decimal.zero &&
          _number(row['amount']) == Decimal.zero;
      lines.add([
        '${name.isNotEmpty && name != code ? "$name ($code)" : code}${free ? " - FREE" : ""}',
      ]);
      lines.add([
        '${_number(row["qty"])} ${row["uom"] ?? ""}',
        money(row['rate']),
        money(row['amount']),
      ]);
    }
    lines.add(['Subtotal', money(snapshot['subtotal'])]);
    if (_number(snapshot['discount']) != Decimal.zero) {
      lines.add(['Discount', money(snapshot['discount'])]);
    }
    for (final raw in taxes) {
      final tax = _map(raw);
      lines.add([tax['account_head'].toString(), money(tax['tax_amount'])]);
    }
    final rounding = payable - _number(snapshot['grand_total']);
    if (rounding != Decimal.zero) {
      lines.add(['Rounding', money(rounding)]);
    }
    final receivedLines = <List<String>>[];
    for (final entry in tenders.entries) {
      final unit = dynamicModes != null ? dynamicModes[entry.key]['currency'].toString()
          : mixed ? entry.key.substring(entry.key.length - 3) : currency;
      final label = 'Received (${entry.key})';
      receivedLines.add([entry.key.endsWith(' $unit') ? label : '$label $unit', money(entry.value, unit)]);
    }
    lines.addAll([
      ['TOTAL $currency', money(payable)],
      ...receivedLines,
      ['Change $changeCurrency', money(change, changeCurrency)],
      if (mixed || dynamicModes != null) ['Rate USD/KHR', payload['expected_rate'].toString()],
      ['Thank you'],
    ]);
    return lines;
  }

  /// Render through Flutter's text engine for platform font fallback and
  /// complex-script shaping, then embed the images in a locally created PDF.
  /// There is no remote font, PDF, logo, or ERPNext request.
  Future<Uint8List> buildPdf(ReceiptPrinterSettings settings) async {
    final narrow = settings.paper == 58;
    final width = narrow ? 384 : 576;
    final padding = narrow ? 8.0 : 12.0;
    final size = narrow ? 18.0 : 22.0;
    final contentWidth = width - 2 * padding;
    const maxHeight = 2000.0;
    final doc = pw.Document();
    var recorder = ui.PictureRecorder();
    var canvas = ui.Canvas(recorder)
      ..drawColor(const ui.Color(0xffffffff), ui.BlendMode.src);
    var y = padding;

    Future<void> finishPage() async {
      if (y <= padding) return;
      final height = (y + padding).ceil();
      final picture = recorder.endRecording();
      final image = await picture.toImage(width, height);
      picture.dispose();
      try {
        final png = await image.toByteData(format: ui.ImageByteFormat.png);
        if (png == null) throw StateError('Receipt image could not be generated.');
        final memory = pw.MemoryImage(png.buffer.asUint8List(
            png.offsetInBytes, png.lengthInBytes));
        final pageWidth = (narrow ? 48 : 72) * PdfPageFormat.mm;
        doc.addPage(pw.Page(
          pageFormat: PdfPageFormat(pageWidth, height * pageWidth / width),
          margin: pw.EdgeInsets.zero,
          build: (_) => pw.Image(memory, fit: pw.BoxFit.fill),
        ));
      } finally {
        image.dispose();
      }
      recorder = ui.PictureRecorder();
      canvas = ui.Canvas(recorder)
        ..drawColor(const ui.Color(0xffffffff), ui.BlendMode.src);
      y = padding;
    }

    final lines = receiptLines;
    final logo = receiptConfig['logo_base64'];
    if (logo is String && logo.length <= 700000) {
      ui.Codec? codec;
      ui.Image? image;
      try {
        codec = await ui.instantiateImageCodec(base64Decode(logo),
          targetWidth: (contentWidth / 2).round());
        image = (await codec.getNextFrame()).image;
        final scale = (100.0 / image.height).clamp(0.0, 1.0).toDouble();
        final w = image.width * scale, h = image.height * scale;
        canvas.drawImageRect(image, ui.Rect.fromLTWH(0, 0,
          image.width.toDouble(), image.height.toDouble()),
          ui.Rect.fromLTWH((width - w) / 2, y, w, h), ui.Paint());
        y += h + 8;
      } catch (_) {
        // Corrupt/unsupported historic logos must not prevent cash receipt print.
      } finally {
        image?.dispose();
        codec?.dispose();
      }
    }
    for (var i = 0; i < lines.length; i++) {
      final row = lines[i];
      final total = row.first.startsWith('TOTAL ');
      final itemHeader = row.length == 3 && row.first == 'Qty / UOM';
      final centered = i < 3 || i == lines.length - 1;
      final fractions = switch (row.length) {
        3 => [0.32, 0.33, 0.35],
        2 => [0.53, 0.47],
        _ => [1.0],
      };
      final painters = <TextPainter>[];
      var height = 0.0;
      try {
        for (var j = 0; j < row.length; j++) {
          final painter = TextPainter(
            text: TextSpan(
              text: row[j],
              style: TextStyle(
                color: const ui.Color(0xff000000),
                fontSize: total || i == 0 ? size + 3 : size,
                fontWeight: total || i < 2 || itemHeader
                    ? ui.FontWeight.bold : ui.FontWeight.normal,
                fontFamilyFallback: const [
                  'Khmer UI', 'Noto Sans Khmer', 'Leelawadee UI', 'Noto Sans Myanmar',
                ],
              ),
            ),
            textAlign: centered ? ui.TextAlign.center :
                j == 0 ? ui.TextAlign.left : ui.TextAlign.right,
            textDirection: ui.TextDirection.ltr,
          )..layout(
            minWidth: contentWidth * fractions[j] - 3,
            maxWidth: contentWidth * fractions[j] - 3,
          );
          painters.add(painter);
          if (painter.height > height) height = painter.height;
        }
        final gap = itemHeader || total ? 10.0 : 5.0;
        if (y + height + gap + padding > maxHeight && y > padding) {
          await finishPage();
        }
        if (itemHeader || total) {
          canvas.drawLine(ui.Offset(padding, y + 1),
              ui.Offset(width - padding, y + 1),
              ui.Paint()..color = const ui.Color(0xff000000));
          y += 5;
        }
        var x = padding;
        for (var j = 0; j < painters.length; j++) {
          painters[j].paint(canvas, ui.Offset(x, y));
          x += contentWidth * fractions[j];
        }
        y += height + gap;
      } finally {
        for (final painter in painters) {
          painter.dispose();
        }
      }
    }
    await finishPage();
    // Release the final empty recording after the last page.
    recorder.endRecording().dispose();
    return doc.save();
  }

  Future<bool> print(ReceiptPrinterSettings settings) async =>
      ReceiptPrinterService.printPdf(await buildPdf(settings),
          'Offline receipt $id', settings, preserveWidth: true);
}

