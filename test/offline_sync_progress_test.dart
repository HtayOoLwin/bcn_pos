import 'package:flutter_test/flutter_test.dart';
import 'package:bcn_pos/features/pos/offline_sync_progress.dart';

void main() {
  test('requested, accepted, checked and eligible batch counts are distinct', () {
    const progress = OfflineSyncProgress(processed: 500, total: 1000,
      pages: 1, batchSize: 500, serverBatchSize: 500,
      scannedThisPage: 500, eligibleThisPage: 100);
    expect(progress.label, contains('Requested batch 500'));
    expect(progress.label, contains('Server batch 500'));
    expect(progress.label, contains('500 checked, 100 eligible'));
    const capped = OfflineSyncProgress(processed: 100, total: 1000,
      pages: 1, batchSize: 500, serverBatchSize: 100, scannedThisPage: 100,
      eligibleThisPage: 80);
    expect(capped.label, contains('Server batch 100'));
    expect(capped.label, contains('100 checked, 80 eligible'));
  });

  test('old API does not invent the server batch cap', () {
    const progress = OfflineSyncProgress(processed: 100, total: 1000,
      pages: 1, batchSize: 500, scannedThisPage: 100);
    expect(progress.label, contains('Server batch not reported'));
  });

  test('adaptive batch sizes decrease to 25 without going below it', () {
    expect(OfflinePriceBatch.sizes, [2000, 1000, 500, 250, 125, 50, 25]);
    for (var i = 0; i < OfflinePriceBatch.sizes.length - 1; i++) {
      expect(OfflinePriceBatch.smaller(OfflinePriceBatch.sizes[i]),
        OfflinePriceBatch.sizes[i + 1]);
    }
    expect(OfflinePriceBatch.smaller(25), isNull);
    expect(OfflinePriceBatch.smaller(999), isNull);
  });

  test('retry displays reduced batch without resetting progress', () {
    const progress = OfflineSyncProgress(processed: 500, total: 2000,
      pages: 1, batchSize: 250, retrying: true);
    expect(progress.fraction, 0.25);
    expect(progress.label, contains('Retrying with batch 250'));
  });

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
