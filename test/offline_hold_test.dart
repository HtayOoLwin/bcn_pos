import 'package:flutter_test/flutter_test.dart';
import 'package:bcn_pos/features/pos/live_catalog.dart';
import 'package:bcn_pos/features/pos/live_hold_service.dart';
import 'package:bcn_pos/features/pos/models.dart';

HeldSale example({bool offlineRecallSafe = false, String total = '10.00'}) =>
    HeldSale(
      id: 'd777c885-1876-4a5a-9900-eaafbe000001',
      created: '2026-12-18T09:00:00',
      customer: Customer('Walk In USD', 'Walk In USD', '', 'USD', '', ''),
      lines: [(item: const LiveItem(code: 'ITEM-001', name: 'Item',
        uom: 'Nos', rate: 5, currency: 'USD', stock: null, barcode: ''), qty: 2)],
      total: total, totalCurrency: 'USD', number: 'HOLD-261218001',
      offlineRecallSafe: offlineRecallSafe,
    );

void main() {
  test('legacy hold is not trusted for offline recall', () {
    final data = example().toMap()..remove('offline_recall_safe');
    expect(HeldSale.fromMap(data).offlineRecallSafe, isFalse);
  });

  test('fresh hold keeps its ID and offline eligibility across reload', () {
    final sale = example(offlineRecallSafe: true, total: '');
    final restored = HeldSale.fromMap(sale.toMap());
    expect(restored.id, sale.id);
    expect(restored.offlineRecallSafe, isTrue);
    expect(restored.total, isEmpty);
    expect(restored.lines.single.qty, 2);
    expect(restored.withNumber('HOLD-261218002').offlineRecallSafe, isTrue);
  });

  test('online attempt guard remains false after persistence', () {
    final sale = example(offlineRecallSafe: true).withOfflineRecallSafe(false);
    final restored = HeldSale.fromMap(sale.toMap());
    expect(restored.offlineRecallSafe, isFalse);
    expect(restored.id, sale.id);
  });
}
