import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:decimal/decimal.dart';
import 'mixed_cash_tender.dart';
import 'package:flutter/painting.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import '../printer/printer_service.dart';

/// Geometry of POS Slip - KHR Khmer and USD. CSS pixels are scaled
/// together with the 74mm HTML slip rather than using arbitrary PDF sizes.
class KhmerSlipLayout {
  KhmerSlipLayout(double contentWidth, {required bool narrow})
      : scale = (narrow ? contentWidth * 1.5 : contentWidth) /
            (74 * 96 / 25.4);

  final double scale;
  static const itemColumns = [0.36, 0.16, 0.24, 0.24];
  double px(double value) => value * scale;

  // Photo calibration against the actual 80mm ERPNext receipt: the
  // server/driver renders the body about 40% larger than nominal CSS px.
  // The company heading needs less enlargement than the body.
  static const bodyPrintScale = 1.40;
  static const companyPrintScale = 1.15;
  double font(double cssSize, {bool company = false}) =>
      px(cssSize) * (company ? companyPrintScale : bodyPrintScale);

  static String quantity(Object qty, Object? uom) {
    final value = Decimal.parse(qty.toString()).toString();
    return '${value.contains('.') ? value : '$value.0'} ${uom ?? ''}'.trim();
  }

  // Match the narrow KHR item cells of the printed ERPNext reference:
  // quantity above UOM; currency symbol above the numeric rate/amount.
  // USD uses the original compact inline value and ordinary wrapping.
  static String itemCell(String value, int column, {required bool khr}) {
    if (!khr || column == 0) return value;
    final separator = value.indexOf(' ');
    if (separator < 0) return value;
    return '${value.substring(0, separator)}\n${value.substring(separator + 1)}';
  }
}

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

  /// Match the verified local renderer to the configured Jinja format only.
  bool get matchesKhmerSlip =>
      receiptConfig['print_format'] == 'POS Slip - KHR Khmer and USD';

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
    if (matchesKhmerSlip) {
      final km = currency == 'KHR';
      final translations = local['item_names_km'] is Map
          ? _map(local['item_names_km']) : <String, dynamic>{};
      String tr(String khmer, String english) => km ? khmer : english;
      String cash(Object? amount, String unit) {
        final parts = _number(amount).toString().split('.');
        final whole = parts.first.replaceAllMapped(
            RegExp(r'\B(?=(\d{3})+(?!\d))'), (_) => ',');
        final fraction = (parts.length == 2 ? parts[1] : '').padRight(2, '0');
        return '${unit == 'KHR' ? '៛' : r'$'} $whole.$fraction';
      }
      final date = payload['posting_date']?.toString() ?? '';
      final parsed = DateTime.tryParse(date);
      final displayDate = parsed == null ? date :
          '${parsed.day.toString().padLeft(2, '0')}-${parsed.month.toString().padLeft(2, '0')}-${parsed.year}';
      final grand = _number(snapshot['grand_total']);
      final lines = <List<String>>[
        [local['company']?.toString() ?? company],
        ['${tr('វិក្កយបត្រ POS', 'POS Receipt')} · OFFLINE${copy ? ' - COPY' : ''}'],
        ['Local payment record - not an ERPNext invoice'],
        ['---'],
        ['${tr('វិក្កយបត្រ', 'Invoice')}: ${linkedInvoice?.trim().isNotEmpty == true ? linkedInvoice : 'OFFLINE'}'],
        ['Request: $id'],
        ['${tr('កាលបរិច្ឆេទ', 'Date')}: $displayDate'],
        ['${tr('អតិថិជន', 'Customer')}: ${local['customer_name'] ?? payload['customer']}'],
        ['---'],
        [tr('ទំនិញ', 'Item'), tr('ចំនួន', 'Qty'), tr('តម្លៃ', 'Rate'), tr('សរុប', 'Amount')],
      ];
      for (final raw in rows) {
        final row = _map(raw);
        final code = row['item_code'].toString();
        final name = names[code]?.toString().trim() ?? '';
        final translated = translations[code]?.toString().trim() ?? '';
        final displayName = km && translated.isNotEmpty ? translated : name.isNotEmpty ? name : code;
        lines.add([
          displayName,
          KhmerSlipLayout.quantity(row['qty'], row['uom']),
          cash(row['rate'], currency),
          cash(row['amount'], currency),
        ]);
      }
      lines.add(['---']);
      if (_number(snapshot['discount']) != Decimal.zero) {
        lines.add([tr('បញ្ចុះតម្លៃ', 'Discount'), cash(snapshot['discount'], currency)]);
      }
      var taxTotal = Decimal.zero;
      for (final raw in taxes) {
        taxTotal += _number(_map(raw)['tax_amount']);
      }
      if (taxTotal != Decimal.zero) {
        lines.add([tr('ពន្ធ', 'Tax'), cash(taxTotal, currency)]);
      }
      lines.add([tr('សរុបជា រៀល (KHR)', 'Grand Total'), cash(grand, currency)]);
      if (km && grand == payable && snapshot['base_payable'] != null) {
        lines.add(['សរុបជាដុល្លារអាមេរិក (USD)', cash(snapshot['base_payable'], 'USD')]);
      }
      if (grand != payable) {
        lines.add([tr('បង្គត់', 'Rounding'), cash(payable - grand, currency)]);
        lines.add([tr('សរុបត្រូវបង់ (KHR)', 'Total Payable'), cash(payable, currency)]);
        if (km && snapshot['base_payable'] != null) {
          lines.add(['ត្រូវបង់ (USD)', cash(snapshot['base_payable'], 'USD')]);
        }
      }
      lines.add(['---']);
      for (final entry in tenders.entries) {
        final unit = dynamicModes != null ? dynamicModes[entry.key]['currency'].toString()
            : mixed ? entry.key.substring(entry.key.length - 3) : currency;
        // The local record uses actual tender and native currency, not an
        // invented clearing payment or a current exchange rate.
        lines.add(['${tr('បានបង់', 'Paid')} — ${entry.key}', cash(entry.value, unit)]);
      }
      if (change > Decimal.zero) {
        lines.add([tr('អាប់ប្រាក់', 'Change'), cash(change, changeCurrency)]);
      }
      lines.add([tr('សូមអរគុណ!', 'Thank you!')]);
      return lines;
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
    final parity = matchesKhmerSlip;
    final padding = narrow ? 8.0 : 12.0;
    final size = narrow ? 18.0 : 22.0;
    final contentWidth = width - 2 * padding;
    final slip = KhmerSlipLayout(contentWidth, narrow: narrow);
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
    if (!parity && logo is String && logo.length <= 700000) {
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
    var seenItemHeader = false;
    for (var i = 0; i < lines.length; i++) {
      final row = lines[i];
      if (parity && row.length == 1 && row.first == '---') {
        final ruleHeight = slip.px(13); // 6px margin + 1px border + 6px margin
        if (y + ruleHeight + padding > maxHeight && y > padding) await finishPage();
        final rule = ui.Paint()
          ..color = const ui.Color(0xff777777)
          ..strokeWidth = slip.px(1);
        for (double x = padding; x < width - padding; x += slip.px(6)) {
          final end = (x + slip.px(3.5)).clamp(padding, width - padding).toDouble();
          canvas.drawLine(ui.Offset(x, y + slip.px(6.5)),
              ui.Offset(end, y + slip.px(6.5)), rule);
        }
        y += ruleHeight;
        continue;
      }
      final total = row.first.startsWith('TOTAL ') ||
          (parity && row.length == 2 &&
            const ['សរុបជា រៀល (KHR)', 'សរុបជាដុល្លារអាមេរិក (USD)',
              'សរុបត្រូវបង់ (KHR)', 'ត្រូវបង់ (USD)', 'Grand Total', 'Total Payable'].contains(row.first));
      final itemHeader = (row.length == 3 && row.first == 'Qty / UOM') ||
          (parity && row.length == 4 && !seenItemHeader);
      if (itemHeader) seenItemHeader = true;
      final itemCell = parity && row.length == 4;
      final thanks = i == lines.length - 1;
      final centered = i < 3 || thanks;
      final fontSize = parity
          ? slip.font(i == 0 ? 15 : total ? 11 : i == 2 ? 7 : i == 5 ? 8 : 10, company: i == 0)
          : total || i == 0 ? size + 3 : size;
      final style = TextStyle(
        color: const ui.Color(0xff000000),
        fontSize: fontSize,
        fontWeight: (parity
            ? total || (itemHeader && currency != 'KHR') || thanks
            : total || i < 2 || itemHeader)
            ? ui.FontWeight.bold : ui.FontWeight.normal,
        height: parity ? (i >= 4 && i <= 7 ? 1.5 : 1.35) : null,
        fontFamily: parity ? 'Noto Sans Khmer' : null,
        fontFamilyFallback: const [
          'Khmer OS System', 'Khmer UI', 'Noto Sans Khmer', 'Leelawadee UI', 'Noto Sans Myanmar',
        ],
      );
      // The HTML totals use flex/space-between, not fixed-width columns.
      // Measure the amount so the label can occupy the remaining space.
      final flexGap = parity && row.length == 2 ? slip.px(4) : 0.0;
      var rightWidth = contentWidth * 0.36;
      if (parity && row.length == 2) {
        final measure = TextPainter(
          text: TextSpan(text: row[1], style: style),
          textDirection: ui.TextDirection.ltr,
          maxLines: 1,
        )..layout();
        rightWidth = measure.width.ceilToDouble().clamp(
            contentWidth * 0.20, contentWidth * 0.55).toDouble();
        measure.dispose();
      }
      final cellWidths = switch (row.length) {
        4 => KhmerSlipLayout.itemColumns.map((f) => contentWidth * f).toList(),
        3 => [0.32, 0.33, 0.35].map((f) => contentWidth * f).toList(),
        2 => parity
            ? [contentWidth - rightWidth - flexGap, rightWidth]
            : [contentWidth * 0.53, contentWidth * 0.47],
        _ => [contentWidth],
      };
      final cellPadding = itemCell ? slip.px(1) : parity ? 0.0 : 1.5;
      final topGap = parity
          ? slip.px(itemCell ? 2 : thanks ? 9 : row.length == 2 ? 3 : 0)
          : 0.0;
      final bottomGap = parity
          ? slip.px(itemCell ? 2 : i == 0 ? 3 : 0)
          : itemHeader || total ? 10.0 : 5.0;
      final painters = <TextPainter>[];
      var height = 0.0;
      try {
        for (var j = 0; j < row.length; j++) {
          final cellText = itemCell && !itemHeader
              ? KhmerSlipLayout.itemCell(row[j], j, khr: currency == 'KHR')
              : row[j];
          final availableWidth = cellWidths[j] - 2 * cellPadding;
          var cellStyle = style;
          if (itemCell && !itemHeader && j >= 2) {
            // Prefer the complete amount on one line. Only a large amount
            // that exceeds this cell is allowed to use a smaller font.
            final measure = TextPainter(
              text: TextSpan(text: cellText, style: style),
              textDirection: ui.TextDirection.ltr,
            )..layout();
            final naturalWidth = measure.width;
            measure.dispose();
            if (naturalWidth > availableWidth) {
              cellStyle = style.copyWith(fontSize: fontSize *
                  (availableWidth / naturalWidth).clamp(0.80, 1.0).toDouble());
            }
          }
          final painter = TextPainter(
            text: TextSpan(text: cellText, style: cellStyle),
            textAlign: centered ? ui.TextAlign.center :
                j == 0 ? ui.TextAlign.left : ui.TextAlign.right,
            textDirection: ui.TextDirection.ltr,
          )..layout(
            minWidth: cellWidths[j] - 2 * cellPadding,
            maxWidth: cellWidths[j] - 2 * cellPadding,
          );
          painters.add(painter);
          if (painter.height > height) height = painter.height;
        }
        if (y + height + topGap + bottomGap + padding > maxHeight && y > padding) {
          await finishPage();
        }
        if (!parity && (itemHeader || total)) {
          canvas.drawLine(ui.Offset(padding, y + 1),
              ui.Offset(width - padding, y + 1),
              ui.Paint()..color = const ui.Color(0xff000000));
          y += 5;
        }
        var x = padding;
        for (var j = 0; j < painters.length; j++) {
          painters[j].paint(canvas, ui.Offset(x + (parity ? cellPadding : 0), y + topGap));
          x += cellWidths[j] + flexGap;
        }
        y += height + topGap + bottomGap;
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


