import 'package:flutter_test/flutter_test.dart';
import 'package:bcn_pos/features/pos/offline_sync_progress.dart';

void main() {
  test('known total shows checked items and percentage', () {
    const progress = OfflineSyncProgress(processed: 50000, total: 200000, pages: 1000);
    expect(progress.fraction, 0.25);
    expect(progress.percentageLabel, '25.0%');
    expect(progress.label, contains('50,000 / 200,000'));
  });

  test('scanning all items does not claim cache commit is complete', () {
    const progress = OfflineSyncProgress(processed: 100, total: 100, pages: 2);
    expect(progress.fraction, lessThan(1.0));
    expect(progress.percentageLabel, '99.9%');
  });

  test('older servers or changed totals show indeterminate progress', () {
    const old = OfflineSyncProgress(pages: 2);
    expect(old.fraction, isNull);
    expect(old.label, contains('2 pages received'));
    const changed = OfflineSyncProgress(processed: 101, total: 100, pages: 3);
    expect(changed.fraction, isNull);
    expect(changed.label, contains('101 checked'));
  });
}
