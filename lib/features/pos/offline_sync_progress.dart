import 'package:intl/intl.dart';

/// Independent batch schedule for each customer/currency sync.
class OfflinePriceBatch {
  static const sizes = [2000, 1000, 500, 250, 125, 50, 25];

  static int? smaller(int current) {
    final index = sizes.indexOf(current);
    return index >= 0 && index + 1 < sizes.length ? sizes[index + 1] : null;
  }
}

/// A sync may scan more items than it can safely export as eligible prices.
/// The first-page total is informational; only the committed cache is Ready.
class OfflineSyncProgress {
  const OfflineSyncProgress({this.processed, this.total, this.pages = 0,
    this.batchSize, this.serverBatchSize, this.scannedThisPage,
    this.eligibleThisPage, this.retrying = false,
    this.resumed = false, this.checkpointEnabled, this.pricingMode});
  final int? processed, total, batchSize, serverBatchSize, scannedThisPage, eligibleThisPage;
  final int pages;
  final bool retrying, resumed;
  final bool? checkpointEnabled;
  final String? pricingMode;

  double? get fraction {
    final done = processed;
    final count = total;
    if (done == null || count == null || count <= 0 || done > count) {
      return null;
    }
    // The final cache validation/commit can still fail.
    return (done / count).clamp(0.0, 0.999).toDouble();
  }

  String? get percentageLabel {
    final value = fraction;
    return value == null ? null : '${(value * 100).toStringAsFixed(1)}%';
  }

  String get label {
    final batch = batchSize == null ? '' : [
      ' · ${retrying ? 'Retrying with batch' : 'Requested batch'} $batchSize',
      if (serverBatchSize != null) ' · Server batch $serverBatchSize',
      if (pages > 0 && serverBatchSize == null && !retrying)
        ' · Server batch not reported',
      if (scannedThisPage != null) ' · Last page: $scannedThisPage checked',
      if (eligibleThisPage != null) ', $eligibleThisPage eligible',
      if (pricingMode != null) ' · $pricingMode',
      if (resumed) ' · Resuming saved download',
      if (checkpointEnabled == true) ' · Checkpoint saved',
      if (checkpointEnabled == false) ' · Resume unavailable (server revision missing)',
    ].join();
    final format = NumberFormat.decimalPattern('en_US');
    final done = processed;
    final count = total;
    final value = fraction;
    if (done == null) return '$pages pages received · total unavailable$batch';
    if (value == null || count == null) {
      return '${format.format(done)} checked · $pages pages · total unavailable$batch';
    }
    return '${format.format(done)} / ${format.format(count)} checked '
        '· ${(value * 100).toStringAsFixed(1)}% · $pages pages$batch';
  }
}
