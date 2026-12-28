import 'dart:convert';

import 'package:bcn_pos/features/pos/offline_receipt.dart';
import 'package:bcn_pos/features/printer/printer_service.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> sale(String currency) {
  final khr = currency == 'KHR';
  final rate = khr ? 3100 : 1.25;
  final total = rate * 2;
  return {
    'request_id': '0319640c-0124-47e7-8f2a-ad996862136d',
    'pos_profile': 'Shop2',
    'customer': 'Walk In $currency',
    'posting_date': '2026-12-18',
    'posting_time': '13:43:18',
    'expected_currency': currency,
    'expected_total': total.toString(),
    'expected_rate': '4100',
    'expected_snapshot': jsonEncode({
      'subtotal': total, 'discount': 0, 'grand_total': total, 'payable': total,
      'items': [
        {'item_code': 'A', 'qty': 2, 'uom': 'Nos', 'rate': rate, 'amount': total},
        {'item_code': 'A', 'qty': 1, 'uom': 'Nos', 'rate': 0, 'amount': 0},
      ],
      'taxes': [],
    }),
    'tenders': jsonEncode({'Cash $currency': total + (khr ? 800 : 0.5)}),
    'change_currency': currency,
    'change_amount': khr ? 800 : 0.5,
    'local_receipt': {
      'company': 'Super Duper',
      'customer_name': 'Walk In $currency',
      'item_names': {'A': 'Apple'},
    },
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('KHR receipt preserves Item Price and prints free row and cash change', () {
    final lines = OfflineReceipt(sale('KHR'), company: 'Fallback').receiptLines;
    expect(lines, contains(equals(['2 Nos', '3,100', '6,200'])));
    expect(lines, contains(equals(['Apple (A) - FREE'])));
    expect(lines, contains(equals(['TOTAL KHR', '6,200'])));
    expect(lines, contains(equals(['Received (Cash KHR)', '7,000'])));
    expect(lines, contains(equals(['Change KHR', '800'])));
  });

  test('USD receipt and older sale without display metadata', () {
    final payload = sale('USD')..remove('local_receipt');
    final lines = OfflineReceipt(payload, company: 'Fallback', copy: true)
        .receiptLines;
    expect(lines.first, ['Fallback']);
    expect(lines, contains(equals(['OFFLINE CASH RECEIPT - COPY'])));
    expect(lines, contains(equals(['A'])));
    expect(lines, contains(equals(['TOTAL USD', '2.50'])));
    expect(lines, contains(equals(['Change USD', '0.50'])));
  });

  test('mixed payment prints both actual native tenders and native change', () {
    final payload = sale('USD')
      ..['tenders'] = jsonEncode({'Cash USD': 1.5, 'Cash KHR': 4500})
      ..['expected_accounts'] = jsonEncode({'Cash USD': 'USD', 'Cash KHR': 'KHR', 'BCN POS Clearing': 'Clearing'})
      ..['change_currency'] = 'KHR'
      ..['change_amount'] = 400;
    final lines = OfflineReceipt(payload, company: 'Fallback').receiptLines;
    expect(lines, contains(equals(['Received (Cash USD)', '1.50'])));
    expect(lines, contains(equals(['Received (Cash KHR)', '4,500'])));
    expect(lines, contains(equals(['Change KHR', '400'])));
  });

  test('inconsistent saved tender is rejected', () {
    final payload = sale('KHR')..['change_amount'] = 1;
    expect(() => OfflineReceipt(payload, company: 'Fallback').receiptLines,
        throwsFormatException);
  });

  test('local copy includes saved cashier and synced invoice reference', () {
    final payload = sale('KHR')..['opening_entry'] = 'OPEN-1';
    (payload['local_receipt'] as Map)['cashier'] = 'Cashier A';
    final lines = OfflineReceipt(payload, company: 'Fallback', copy: true,
      linkedInvoice: 'POS-INV-1').receiptLines;
    expect(lines, contains(equals(['OFFLINE CASH RECEIPT - COPY'])));
    expect(lines, contains(equals(['Synced POS Invoice: POS-INV-1'])));
    expect(lines, contains(equals(['Cashier: Cashier A'])));
    expect(lines, contains(equals(['Shift: OPEN-1'])));
    expect(lines, contains(equals(['TOTAL KHR', '6,200'])));
  });

  test('profile split prints named payment currency and rejects wrong change unit', () {
    final payload = sale('USD')
      ..['tenders'] = jsonEncode({'Till': 1.50, 'Riel cash': 4500})
      ..['expected_modes'] = jsonEncode({
        'Till': {'currency': 'USD', 'type': 'Cash', 'account': 'USD'},
        'Riel cash': {'currency': 'KHR', 'type': 'Cash', 'account': 'KHR'},
      })
      ..['change_mode'] = 'Riel cash'
      ..['change_currency'] = 'KHR'
      ..['change_amount'] = 400;
    final lines = OfflineReceipt(payload, company: 'Fallback').receiptLines;
    expect(lines, contains(equals(['Received (Till) USD', '1.50'])));
    expect(lines, contains(equals(['Received (Riel cash) KHR', '4,500'])));
    expect(lines, contains(equals(['Change KHR', '400'])));
    payload['change_currency'] = 'USD';
    expect(() => OfflineReceipt(payload, company: 'Fallback').receiptLines,
      throwsFormatException);
  });

  test('receipt prints original saved branding, never another profile config', () {
    final payload = sale('KHR');
    final local = payload['local_receipt'] as Map;
    local['receipt_config'] = {
      'version': 1, 'renderer': 'bcn_thermal_v1',
      'company': 'Super Duper', 'pos_profile': 'Shop2',
      'company_name': 'Original Store', 'phone': '12345', 'tax_id': 'TAX-1',
    };
    final receipt = OfflineReceipt(payload, company: 'Changed name', copy: true);
    expect(receipt.receiptLines.first, ['Original Store']);
    expect(receipt.receiptLines, contains(equals(['Tel: 12345'])));
    expect(receipt.receiptLines, contains(equals(['Tax ID: TAX-1'])));
    (local['receipt_config'] as Map)['pos_profile'] = 'Shop3';
    expect(receipt.receiptLines.first, ['Super Duper']);
  });

  Map<String, dynamic> configuredSale(String currency) {
    final payload = sale(currency);
    final local = payload['local_receipt'] as Map;
    local['receipt_config'] = {
      'version': 1, 'renderer': 'bcn_thermal_v1',
      'company': 'Super Duper', 'pos_profile': 'Shop2',
      'print_format': 'POS Slip - KHR Khmer and USD',
    };
    local['item_names_km'] = {'A': 'ផ្លែប៉ោម'};
    final snapshot = jsonDecode(payload['expected_snapshot'] as String) as Map;
    snapshot['base_payable'] = currency == 'KHR' ? 1.51 : 2.50;
    payload['expected_snapshot'] = jsonEncode(snapshot);
    return payload;
  }

  test('configured KHR slip uses four columns, Khmer names and recorded USD total', () {
    final payload = configuredSale('KHR');
    final receipt = OfflineReceipt(payload, company: 'Fallback');
    expect(receipt.matchesKhmerSlip, isTrue);
    expect(receipt.receiptLines, contains(equals(['ទំនិញ', 'ចំនួន', 'តម្លៃ', 'សរុប'])));
    expect(receipt.receiptLines, contains(equals(['ផ្លែប៉ោម', '2.0 Nos', '៛ 3,100.00', '៛ 6,200.00'])));
    expect(receipt.receiptLines, contains(equals(['សរុបជា រៀល (KHR)', '៛ 6,200.00'])));
    expect(receipt.receiptLines, contains(equals(['សរុបជាដុល្លារអាមេរិក (USD)', r'$ 1.51'])));
    expect(receipt.receiptLines, contains(equals(['អាប់ប្រាក់', '៛ 800.00'])));
    expect(receipt.receiptLines, contains(equals(['Local payment record - not an ERPNext invoice'])));
  });

  test('configured USD slip stays English and preserves native change', () {
    final lines = OfflineReceipt(configuredSale('USD'), company: 'Fallback').receiptLines;
    expect(lines, contains(equals(['Item', 'Qty', 'Rate', 'Amount'])));
    expect(lines, contains(equals(['Apple', '2.0 Nos', r'$ 1.25', r'$ 2.50'])));
    expect(lines, contains(equals(['Grand Total', r'$ 2.50'])));
    expect(lines, contains(equals(['Change', r'$ 0.50'])));
  });

  test('configured KHR slip handles untranslated old names and verified synced copy', () {
    final payload = configuredSale('KHR');
    (payload['local_receipt'] as Map).remove('item_names_km');
    final lines = OfflineReceipt(payload, company: 'Fallback', copy: true,
      linkedInvoice: 'POS-INV-1').receiptLines;
    expect(lines, contains(equals(['Apple', '2.0 Nos', '៛ 3,100.00', '៛ 6,200.00'])));
    expect(lines, contains(equals(['វិក្កយបត្រ: POS-INV-1'])));
    expect(lines, contains(equals(['វិក្កយបត្រ POS · OFFLINE - COPY'])));
  });

  test('configured layout follows CSS proportions and reference KHR cells', () {
    final layout = KhmerSlipLayout(552, narrow: false);
    expect(KhmerSlipLayout.itemColumns, [0.36, 0.16, 0.24, 0.24]);
    expect(layout.px(15) / layout.px(10), closeTo(1.5, 0.0001));
    expect(layout.px(11) / layout.px(10), closeTo(1.1, 0.0001));
    expect(layout.font(10) / layout.px(10), closeTo(1.40, 0.0001));
    expect(layout.font(15, company: true) / layout.px(15), closeTo(1.15, 0.0001));
    expect(KhmerSlipLayout.quantity(1, 'Nos'), '1.0 Nos');
    expect(KhmerSlipLayout.quantity(1.25, 'Kg'), '1.25 Kg');
    expect(KhmerSlipLayout.itemCell('1.0 Nos', 1, khr: true), '1.0\nNos');
    expect(KhmerSlipLayout.itemCell('៛ 3,100.00', 2, khr: true), '៛\n3,100.00');
    expect(KhmerSlipLayout.itemCell(r'$ 1.25', 2, khr: false), r'$ 1.25');
    expect(KhmerSlipLayout.itemCell('Long item name', 0, khr: true), 'Long item name');
  });

  test('configured renderer creates both paper widths', () async {
    for (final paper in [58, 80]) {
      final receipt = OfflineReceipt(configuredSale('KHR'), company: 'Fallback');
      final pdf = await receipt.buildPdf(ReceiptPrinterSettings(paper: paper));
      expect(ascii.decode(pdf.take(5).toList()), '%PDF-');
    }
  });

  test('creates local PDF for both paper widths', () async {
    for (final paper in [58, 80]) {
      final receipt = OfflineReceipt(sale('KHR'), company: 'Fallback');
      final pdf = await receipt.buildPdf(ReceiptPrinterSettings(paper: paper));
      expect(ascii.decode(pdf.take(5).toList()), '%PDF-');
      expect(pdf.length, greaterThan(1000));
    }
  });
}

