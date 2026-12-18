import 'package:intl/intl.dart';

/// A sync may scan more items than it can safely export as eligible prices.
/// The first-page total is informational; only the committed cache is Ready.
class OfflineSyncProgress {
  const OfflineSyncProgress({this.processed, this.total, this.pages = 0});
  final int? processed, total;
  final int pages;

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
    final format = NumberFormat.decimalPattern('en_US');
    final done = processed;
    final count = total;
    final value = fraction;
    if (done == null) return '$pages pages received · total unavailable';
    if (value == null || count == null) {
      return '${format.format(done)} checked · $pages pages · total unavailable';
    }
    return '${format.format(done)} / ${format.format(count)} checked '
        '· ${(value * 100).toStringAsFixed(1)}% · $pages pages';
  }
}
