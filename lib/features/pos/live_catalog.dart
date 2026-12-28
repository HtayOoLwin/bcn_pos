import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import '../auth/auth_session.dart';
import 'pos_bootstrap.dart';
import 'local_catalog.dart';

class LiveItem {
  const LiveItem({
    required this.code,
    required this.name,
    required this.uom,
    required this.rate,
    required this.currency,
    required this.stock,
    required this.barcode,
    this.prices = const {},
    this.khmerName = '',
  });

  final String code, name, uom, currency, barcode, khmerName;
  final num? rate, stock;
  final Map<String, num> prices;

  num? priceFor(String target) => target == currency ? rate : prices[target];

  static Map<String, num> parsePrices(Object? raw) {
    final result = <String, num>{};
    if (raw is Map) {
      for (final entry in raw.entries) {
        final value = num.tryParse(entry.value.toString());
        if (entry.key is String && value != null && value.isFinite && value >= 0) {
          result[entry.key as String] = value;
        }
      }
    }
    return Map.unmodifiable(result);
  }

  factory LiveItem.fromMap(Map<dynamic, dynamic> row) => LiveItem(
    code: row['item_code']?.toString() ?? '',
    name: row['item_name']?.toString() ?? '',
    khmerName: row['item_name_km']?.toString() ?? '',
    uom: (row['uom'] ?? row['stock_uom'])?.toString() ?? '',
    currency: row['currency']?.toString() ?? '',
    barcode: row['barcode']?.toString() ?? '',
    rate: num.tryParse(row['price_list_rate']?.toString() ?? ''),
    stock: num.tryParse(row['actual_qty']?.toString() ?? ''),
    prices: parsePrices(row['prices']),
  );
}

class LiveCatalog {
  LiveCatalog(this.session, this.setup);
  final AuthSession session;
  final PosBootstrap setup;
  late final LocalCatalog local = LocalCatalog(session, setup);
  // Set only after a failed authenticated server connectivity probe.
  bool localOnly = false;
  static const pageSize = 15;
  static const _cacheLifetime = Duration(seconds: 60);
  static const _cacheCapacity = 5000;

  void clearExactCache() => _exactCache.clear();
  final _exactCache = <String, ({LiveItem item, DateTime expires})>{};

  static String scanTerm(String value) {
    final term = value.trim();
    final digits = term.runes;
    if (!digits.every((digit) =>
        (digit >= 0x30 && digit <= 0x39) ||
        (digit >= 0x1040 && digit <= 0x1049))) {
      return term;
    }
    return String.fromCharCodes(digits.map(
      (digit) => digit >= 0x1040 && digit <= 0x1049
          ? digit - 0x1040 + 0x30
          : digit,
    ));
  }

  static String normalize(String value) =>
      scanTerm(value).replaceAll(RegExp(r'\s+'), ' ').toLowerCase();

  LiveItem? cachedExact(String term) {
    final key = normalize(term);
    final entry = _exactCache[key];
    if (entry == null) return null;
    if (DateTime.now().isAfter(entry.expires)) {
      _exactCache.remove(key);
      return null;
    }
    // Refresh LRU position, but do not extend the price TTL.
    _exactCache.remove(key);
    _exactCache[key] = entry;
    return entry.item;
  }

  LiveItem? exactMatch(String term, List<LiveItem> rows) {
    final key = normalize(term);
    if (key.isEmpty) return null;
    final identifiers = rows.where((item) =>
        normalize(item.code) == key || normalize(item.barcode) == key).toList();
    if (identifiers.length == 1) return identifiers.single;
    if (identifiers.isNotEmpty) return null;
    final names = rows.where((item) => normalize(item.name) == key).toList();
    return names.length == 1 ? names.single : null;
  }

  void rememberExact(String term, LiveItem item) {
    final key = normalize(term);
    if (key.isEmpty) return;
    _exactCache.remove(key);
    if (_exactCache.length >= _cacheCapacity) {
      _exactCache.remove(_exactCache.keys.first);
    }
    _exactCache[key] = (item: item, expires: DateTime.now().add(_cacheLifetime));
  }

  Future<List<LiveItem>> search(String term, {int offset = 0}) async {
    final watch = Stopwatch()..start();
    if (offset == 0 && term.trim().isNotEmpty) {
      final normalized = scanTerm(term);
      try {
        final barcodeRows = local.lookupBarcode(normalized);
        if (barcodeRows.length == 1) {
          final item = LiveItem.fromMap(barcodeRows.single);
          if (item.rate != null && item.rate!.isFinite && item.rate! >= 0 &&
              item.currency == setup.currency && item.uom.isNotEmpty) {
            if (kDebugMode) debugPrint('POS_SCAN source=sqlite_barcode elapsed_ms=${watch.elapsedMicroseconds / 1000}');
            return [item];
          }
        }
        if (localOnly && barcodeRows.isNotEmpty) {
          // Keep ambiguous or unpriced barcode hits visible for the cashier.
          // Do not auto-select a different item through text search.
          return barcodeRows.map(LiveItem.fromMap).toList();
        }
        // Preserve the online fallback for ambiguous barcodes or items
        // requiring special UOM/price handling.
        if (barcodeRows.isEmpty) {
          final rows = local.lookup(normalized);
          if (rows.length == 1) {
            final item = LiveItem.fromMap(rows.single);
            if (item.rate != null && item.currency == setup.currency) {
              if (kDebugMode) debugPrint('POS_SCAN source=sqlite_exact elapsed_ms=${watch.elapsedMicroseconds / 1000}');
              return [item];
            }
          }
        }
        if (kDebugMode) debugPrint('POS_SCAN source=sqlite_miss ready=${local.ready} barcode_matches=${barcodeRows.length} elapsed_ms=${watch.elapsedMicroseconds / 1000}');
      } catch (error) {
        if (kDebugMode) debugPrint('POS_SCAN local_lookup_failed=${error.runtimeType}; online fallback');
      }
    }
    if (localOnly) {
      if (!local.ready) {
        throw const FormatException('Local catalog unavailable or expired. Reconnect and sync items.');
      }
      final rows = await local.searchAsync(scanTerm(term), offset: offset);
      // Preserve the full page, including unpriced items shown as disabled
      // by the existing result dialog. Filtering after OFFSET would skip pages.
      return rows.map(LiveItem.fromMap).toList();
    }
    final onlineWatch = Stopwatch()..start();
    final response = await session.client.get<Map<String, dynamic>>(
      'api/method/erpnext.selling.page.point_of_sale.point_of_sale.get_items',
      queryParameters: {
        'start': offset,
        'page_length': pageSize,
        'price_list': setup.priceList,
        'item_group': '',
        'pos_profile': setup.profile,
        'search_term': scanTerm(term),
      },
    );
    if (kDebugMode) debugPrint('POS_SCAN source=erpnext_api elapsed_ms=${onlineWatch.elapsedMicroseconds / 1000} total_ms=${watch.elapsedMicroseconds / 1000}');
    final message = response.data?['message'];
    if (message is List && message.isEmpty) return [];
    if (message is! Map || message['items'] is! List) {
      throw const FormatException('Invalid ERPNext item response.');
    }
    final rows = message['items'] as List;
    final items = rows.whereType<Map>().map(LiveItem.fromMap)
        .where((item) => item.code.isNotEmpty).toList();
    // Use the synced catalog when available; never infer another list's price.
    return items.map(withLocalPrices).toList();
  }

  LiveItem withLocalPrices(LiveItem item) {
    final matches = local.lookup(item.code).where((row) =>
        row['item_code'] == item.code && row['uom'] == item.uom).toList();
    if (matches.length != 1) return item;
    return LiveItem(code: item.code, name: item.name, uom: item.uom,
      rate: item.rate, currency: item.currency, stock: item.stock,
      barcode: item.barcode, prices: LiveItem.parsePrices(matches.single['prices']),
      khmerName: matches.single['item_name'] == item.name
          ? matches.single['item_name_km']?.toString() ?? '' : item.khmerName);
  }

  Future<List<LiveItem>> suggestions(String term) async {
    final rows = await local.suggestionsAsync(scanTerm(term));
    return rows.map(LiveItem.fromMap).where((item) =>
        item.rate != null && item.currency == setup.currency).toList();
  }

  static String describe(Object error) {
    if (error is DioException) {
      final status = error.response?.statusCode;
      if (status == 401) return 'Session expired. Sign in again.';
      if (status == 403) return 'Permission denied. Check POS Profile access.';
      return 'ERPNext item request failed (HTTP ${status ?? "network"}).';
    }
    if (error is FormatException) return error.message.toString();
    return 'Unable to search items.';
  }
}
