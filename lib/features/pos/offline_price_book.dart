import 'offline_sync_progress.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'package:path_provider/path_provider.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:decimal/decimal.dart';
import 'package:dio/dio.dart';
import 'package:uuid/uuid.dart';
import '../auth/auth_session.dart';
import 'offline_checkout_service.dart';
import 'pos_bootstrap.dart';

/// Server-validated rates for one customer and an opening shift. Exact
/// decimal arithmetic; ambiguous tax/rounding cases require a server quote.
class OfflinePriceBook {
  OfflinePriceBook({
    required this.customer, required this.currency, required this.policy,
    required this.prices, required this.receivedAt, required this.serverTime,
    this.priceList = '',
  });
  final String customer, currency, priceList;
  final Map<String, dynamic> policy;
  final Map<(String, String), Decimal> prices;
  final DateTime receivedAt, serverTime;
  static const lifetime = Duration(hours: 8);

  bool requiresPromotionQuote(String code) {
    final excluded = policy['excluded_promotion_items'];
    return excluded is List && excluded.contains(code);
  }

  bool validAt(DateTime now) {
    final age = now.difference(receivedAt);
    if (age.isNegative || age >= lifetime) return false;
    final time = serverTime.add(age);
    return time.year == serverTime.year && time.month == serverTime.month &&
        time.day == serverTime.day;
  }

  Map<String, dynamic> toStorage() => {
    'customer': customer, 'currency': currency, 'price_list': priceList,
    'received_at': receivedAt.millisecondsSinceEpoch,
    'server_time': serverTime.toIso8601String(), 'policy': policy,
    'prices': [for (final entry in prices.entries)
      [entry.key.$1, entry.key.$2, entry.value.toString()]],
  };

  static OfflinePriceBook fromStorage(Map<String, dynamic> data) {
    final prices = <(String, String), Decimal>{};
    final policy = Map<String, dynamic>.from(data['policy'] as Map);
    final excluded = policy['excluded_promotion_items'];
    for (final raw in data['prices'] as List) {
      final row = raw as List;
      final code = row[0] as String;
      final uom = row[1] as String;
      final rate = number(row[2]);
      if (code.isEmpty || uom.isEmpty || rate <= Decimal.zero ||
          prices.containsKey((code, uom)) ||
          (excluded is List && excluded.contains(code))) {
        throw const FormatException('Invalid stored price row.');
      }
      prices[(code, uom)] = rate;
    }
    final currency = data['currency'] as String;
    validatePolicy(policy, currency);
    if (prices.isEmpty) throw const FormatException('Empty stored price book.');
    return OfflinePriceBook(
      customer: data['customer'] as String, currency: currency,
      priceList: data['price_list'] as String, policy: policy,
      receivedAt: DateTime.fromMillisecondsSinceEpoch(data['received_at'] as int),
      serverTime: DateTime.parse(data['server_time'] as String), prices: prices,
    );
  }

  static void validatePolicy(Map<String, dynamic> policy, String currency) {
    if (policy['currency'] != currency || policy['modes'] is! List ||
        (policy['modes'] as List).isEmpty || policy['mode_details'] is! Map ||
        policy['taxes'] is! List || number(policy['usd_to_khr']) <= Decimal.zero ||
        number(policy['conversion_rate']) <= Decimal.zero ||
        number(policy['rounding_increment']) < Decimal.zero) {
      throw const FormatException('Invalid offline price book policy.');
    }
    for (final mode in policy['modes'] as List) {
      final info = (policy['mode_details'] as Map)[mode];
      if (mode is! String || info is! Map || info['type'] != 'Cash' ||
          info['enabled'] != true || info['currency'] != currency || info['account'] is! String) {
        throw const FormatException('Invalid offline cash mode.');
      }
    }
    for (final tax in policy['taxes'] as List) {
      if (tax is! Map || tax['charge_type'] != 'On Net Total' ||
          tax['included_in_print_rate'] != 0 || tax['account_head'] is! String ||
          number(tax['rate']) < Decimal.zero) {
        throw const FormatException('Unsupported offline tax.');
      }
    }
  }

  static Decimal number(Object? value) => Decimal.parse(value.toString());
  static Decimal ratio(Decimal a, Decimal b) =>
      (a / b).toDecimal(scaleOnInfinitePrecision: 16);

  static bool whole(Decimal value) {
    final parts = value.toString().split('.');
    return parts.length == 1 || !parts.last.runes.any((digit) => digit != 48);
  }

  // Strict money precision: no guessed subtotal/tax rounding.
  static bool exactMoney(Decimal value, int decimals) =>
      whole(value * Decimal.fromInt(decimals == 0 ? 1 : 100));

  static Decimal roundToIncrement(Decimal amount, Decimal increment) {
    if (increment <= Decimal.zero) return amount;
    final scaled = ratio(amount, increment);
    final integer = BigInt.parse(scaled.toString().split('.').first);
    final remainder = scaled - Decimal.parse(integer.toString());
    final half = Decimal.parse('0.5');
    // Frappe rounding settings can differ at exact half-cents.
    if (remainder == half) {
      throw const FormatException('Ambiguous midpoint rounding requires an online quote.');
    }
    final rounded = integer + (remainder > half ? BigInt.one : BigInt.zero);
    return Decimal.parse(rounded.toString()) * increment;
  }

  static Decimal baseMoney(Decimal amount) =>
      roundToIncrement(amount, Decimal.parse('0.01'));

  OfflineQuote? quote(String key, String items, DateTime now) =>
      evaluate(key, items, now).quote;

  ({OfflineQuote? quote, String? issue}) evaluate(String key, String items, DateTime now) {
    if (!validAt(now)) {
      return (quote: null, issue: 'Customer price book expired (8 hours or server date changed).');
    }
    try {
      final cart = jsonDecode(items);
      if (cart is! List || cart.isEmpty || cart.length > 500) {
        throw const FormatException('Cart is empty or exceeds 500 lines.');
      }
      final precision = currency == 'KHR' ? 0 : 2;
      final lines = <Map<String, dynamic>>[];
      final seen = <(String, String)>{};
      var subtotal = Decimal.zero;
      for (final raw in cart) {
        if (raw is! Map || raw['item_code'] is! String || raw['uom'] is! String ||
            raw['qty'] is! int) {
          throw const FormatException('Invalid item code, UOM or quantity in cart.');
        }
        final code = raw['item_code'] as String;
        final uom = raw['uom'] as String;
        final qty = raw['qty'] as int;
        if (requiresPromotionQuote(code)) {
          throw FormatException('Promotion item $code requires a verified exact online cart quote.');
        }
        final unit = prices[(code, uom)];
        if (unit == null) {
          throw FormatException('Missing prepared price: $code ($uom) in $currency.');
        }
        if (qty <= 0 || qty > 1000000 || !seen.add((code, uom))) {
          throw FormatException('Invalid or duplicate cart quantity: $code ($uom).');
        }
        final amount = unit * Decimal.fromInt(qty);
        if (!exactMoney(amount, precision)) {
          throw FormatException('Unsupported amount precision: $code ($uom) in $currency.');
        }
        subtotal += amount;
        lines.add({'item_code': code, 'uom': uom, 'qty': qty,
          'rate': unit.toString(), 'amount': amount.toString(),
          'net_amount': amount.toString(), 'discount_percentage': 0,
          'discount_amount': 0, 'conversion_factor': 1});
      }
      final taxes = <Map<String, dynamic>>[];
      var grand = subtotal;
      for (final raw in policy['taxes'] as List) {
        final tax = Map<String, dynamic>.from(raw as Map);
        final rawAmount = ratio(subtotal * number(tax['rate']), Decimal.fromInt(100));
        // Precision is exported from the same ERPNext tax row.
        final taxScale = tax.remove('precision');
        if (taxScale is! int || taxScale < 0 || taxScale > 6) {
          throw FormatException('Invalid tax precision: ${tax['account_head']}.');
        }
        final quantum = Decimal.parse(taxScale == 0 ? '1' : '0.${List.filled(taxScale - 1, '0').join()}1');
        final amount = roundToIncrement(rawAmount, quantum);
        grand += amount;
        taxes.add({...tax, 'tax_amount': amount.toString()});
      }
      final increment = number(policy['rounding_increment']);
      final rounded = roundToIncrement(grand, increment);
      final payable = rounded == Decimal.zero ? grand : rounded;
      if (payable <= Decimal.zero || payable > Decimal.parse('1000000000000') ||
          !exactMoney(payable, precision)) {
        throw FormatException('Payable amount $payable is not valid for $currency.');
      }
      final conversion = number(policy['conversion_rate']);
      final fx = number(policy['usd_to_khr']);
      final base = baseMoney(payable * conversion);
      if (base != baseMoney(currency == 'USD' ? payable : ratio(payable, fx))) {
        throw const FormatException('Invoice conversion rate and USD/KHR base amount do not match.');
      }
      // Python's strict server snapshot comparison expects JSON numbers,
      // not strings. Convert only after all exact decimal calculations.
      num numeric(Decimal n) => num.parse(n.toString());
      for (final line in lines) {
        for (final field in ['rate', 'amount', 'net_amount']) {
          line[field] = numeric(number(line[field]));
        }
      }
      for (final tax in taxes) {
        tax['tax_amount'] = numeric(number(tax['tax_amount']));
      }
      final snapshot = <String, dynamic>{
        'subtotal': numeric(subtotal), 'discount': 0,
        'grand_total': numeric(grand), 'payable': numeric(payable),
        'base_payable': numeric(base), 'conversion_rate': numeric(conversion),
        'items': lines, 'taxes': taxes,
      };
      return (quote: OfflineQuote(key, {
        'currency': currency, 'payable': numeric(payable), 'usd_to_khr': numeric(fx),
        'snapshot': snapshot, 'modes': policy['modes'], 'mode_details': policy['mode_details'],
      }, receivedAt, serverTime, maxAge: lifetime), issue: null);
    } on FormatException catch (error) {
      return (quote: null, issue: error.message.toString());
    } catch (error) {
      return (quote: null, issue: 'Offline calculation failed: ${error.runtimeType}.');
    }
  }
}

/// Completed generations only. A single SQLite transaction replaces a book;
/// interrupted downloads can never be mistaken for verified prices.
class OfflinePriceBookDiskStore {
  const OfflinePriceBookDiskStore(this.path);
  final String path;

  static Database _open(String path) {
    final db = sqlite3.open(path);
    try {
      db.execute('PRAGMA busy_timeout=5000');
      db.execute('CREATE TABLE IF NOT EXISTS price_books (scope TEXT PRIMARY KEY, expires_at INTEGER NOT NULL, payload TEXT NOT NULL)');
      return db;
    } catch (_) {
      db.close();
      rethrow;
    }
  }

  Future<OfflinePriceBook?> read(String scope) => _read(path, scope);
  static Future<OfflinePriceBook?> _read(String path, String scope) =>
      Isolate.run(() {
        final db = _open(path);
        try {
          final result = db.select('SELECT payload FROM price_books WHERE scope=? AND expires_at>?',
            [scope, DateTime.now().millisecondsSinceEpoch]);
          if (result.isEmpty) return null;
          return OfflinePriceBook.fromStorage(Map<String, dynamic>.from(
            jsonDecode(result.single['payload'] as String) as Map));
        } finally {
          db.close();
        }
      });

  Future<void> write(String scope, OfflinePriceBook book) => _write(path, scope, book);
  static Future<void> _write(String path, String scope, OfflinePriceBook book) =>
      Isolate.run(() {
        final db = _open(path);
        try {
          db.execute('INSERT OR REPLACE INTO price_books VALUES (?,?,?)', [
            scope, book.receivedAt.add(OfflinePriceBook.lifetime).millisecondsSinceEpoch,
            jsonEncode(book.toStorage()),
          ]);
          db.execute('DELETE FROM price_books WHERE expires_at<=?',
            [DateTime.now().millisecondsSinceEpoch]);
        } finally {
          db.close();
        }
      });

  Future<void> remove(String scope) => _remove(path, scope);
  static Future<void> _remove(String path, String scope) => Isolate.run(() {
    final db = _open(path);
    try {
      db.execute('DELETE FROM price_books WHERE scope=?', [scope]);
    } finally {
      db.close();
    }
  });
}

class OfflinePriceBookService {
  OfflinePriceBookService(this.session, this.setup);
  final AuthSession session;
  final PosBootstrap setup;
  final _books = <(String, String), OfflinePriceBook>{};
  final _restores = <(String, String), Future<OfflinePriceBook?>>{};
  final _refreshing = <(String, String)>{};
  final _diskLoaded = <(String, String)>{};
  late final Future<OfflinePriceBookDiskStore> _disk = _openDisk();

  Future<OfflinePriceBookDiskStore> _openDisk() async {
    final directory = await getApplicationSupportDirectory();
    final folder = Directory('${directory.path}/offline_prices');
    await folder.create(recursive: true);
    return OfflinePriceBookDiskStore('${folder.path}/price_books_v1.sqlite');
  }

  String _scope(String customer, String currency) => jsonEncode([
    session.client.options.baseUrl, session.user, setup.company, setup.profile,
    setup.openingEntry, setup.warehouse, setup.priceList, setup.currency,
    for (final key in (setup.priceLists.keys.toList()..sort()))
      [key, setup.priceLists[key]],
    customer, currency,
  ]);

  bool loadedFromDisk(String customer, String currency) =>
      _diskLoaded.contains((customer, currency));

  Future<OfflinePriceBook?> restore(String customer, String currency) async {
    final key = (customer, currency);
    if (_refreshing.contains(key) || setup.openingEntry == null) return null;
    final existing = book(customer, currency);
    if (existing != null) return existing;
    final pending = _restores[key];
    if (pending != null) return pending;
    final job = _restore(customer, currency);
    _restores[key] = job;
    try {
      return await job;
    } finally {
      _restores.remove(key);
    }
  }

  Future<OfflinePriceBook?> _restore(String customer, String currency) async {
    try {
      final disk = await _disk;
      final saved = await disk.read(_scope(customer, currency));
      if (saved == null || saved.customer != customer || saved.currency != currency ||
          !saved.validAt(DateTime.now()) || _refreshing.contains((customer, currency))) {
        return null;
      }
      final existing = book(customer, currency);
      if (existing != null) return existing;
      _remember(saved);
      _diskLoaded.add((customer, currency));
      return saved;
    } catch (_) {
      // Unreadable or invalid data must never authorize an offline payment.
      return null;
    }
  }

  void _remember(OfflinePriceBook book) {
    if (_books.length >= 6) {
      final oldest = _books.keys.first;
      _books.remove(oldest);
      _diskLoaded.remove(oldest);
    }
    _books[(book.customer, book.currency)] = book;
  }

  OfflinePriceBook? cachedBook(String customer, String currency) => _books[(customer, currency)];

  OfflinePriceBook? book(String customer, String currency) {
    final value = cachedBook(customer, currency);
    return value?.validAt(DateTime.now()) == true ? value : null;
  }

  Future<int> sync(String customer, String currency, {required bool Function() continueSync,
      void Function(int count)? onProgress,
      void Function(OfflineSyncProgress progress)? onScanProgress,
      bool forceRefresh = false}) async {
    final key = (customer, currency);
    final existing = await restore(customer, currency);
    if (!continueSync()) return 0;
    if (!forceRefresh && existing != null) {
      onProgress?.call(existing.prices.length);
      return existing.prices.length;
    }
    _refreshing.add(key);
    try {
      final disk = await _disk;
      // Explicit refresh invalidates the old generation before downloading.
      if (forceRefresh) {
        _books.remove(key);
        _diskLoaded.remove(key);
        await disk.remove(_scope(customer, currency));
      }
      if (!continueSync()) return 0;
      return await _download(customer, currency, continueSync: continueSync,
        onProgress: onProgress, onScanProgress: onScanProgress, disk: disk);
    } finally {
      _refreshing.remove(key);
    }
  }

  Future<int> _download(String customer, String currency, {
      required bool Function() continueSync,
      void Function(int count)? onProgress,
      void Function(OfflineSyncProgress progress)? onScanProgress,
      required OfflinePriceBookDiskStore disk}) async {
    final id = const Uuid().v4();
    final receivedAt = DateTime.now();
    DateTime? serverTime;
    String? postingDate, policyJson, priceList, promotionScopeJson;
    Map<String, dynamic>? policy;
    final prices = <(String, String), Decimal>{};
    var after = '';
    int? total, processed = 0;
    int pages = 0;
    // Use the API's existing maximum. Reduce the batch only when the server
    // times out; retry the same cursor because this endpoint is read-only.
    var pageSize = OfflinePriceBatch.sizes.first;
    onScanProgress?.call(OfflineSyncProgress(
      processed: processed, total: total, pages: pages, batchSize: pageSize));
    while (continueSync()) {
      Response<Map<String, dynamic>> response;
      try {
        response = await session.client.post<Map<String, dynamic>>(
          'api/method/bcn_pos_offline_price_book',
          data: {'request_id': id, 'pos_profile': setup.profile,
            'opening_entry': setup.openingEntry, 'customer': customer,
            'after': after, 'page_size': pageSize},
          options: Options(contentType: Headers.jsonContentType,
            receiveTimeout: const Duration(seconds: 60)),
        );
      } on DioException catch (error) {
        if (!continueSync()) return 0;
        final code = error.response?.statusCode;
        final smaller = OfflinePriceBatch.smaller(pageSize);
        if (smaller != null &&
            (error.type == DioExceptionType.receiveTimeout ||
             code == 502 || code == 504)) {
          pageSize = smaller;
          onScanProgress?.call(OfflineSyncProgress(processed: processed,
            total: total, pages: pages, batchSize: pageSize, retrying: true));
          continue;
        }
        rethrow;
      }
      if (!continueSync()) return 0;
      final data = response.data?['message'];
      if (data is Map && data['currency'] != currency) {
        throw FormatException('Customer currency mismatch: expected $currency, ERPNext returned ${data['currency']}.');
      }
      if (data is! Map || data['status'] != 'Ready' || data['request_id'] != id ||
          data['customer'] != customer || data['currency'] != currency ||
          data['opening_entry'] != setup.openingEntry || data['pos_profile'] != setup.profile ||
          data['rows'] is! List || data['done'] is! bool || data['next_after'] is! String ||
          data['price_list'] is! String || data['posting_date'] is! String) {
        throw const FormatException('Invalid offline price book response.');
      }
      postingDate ??= data['posting_date'] as String;
      priceList ??= data['price_list'] as String;
      serverTime ??= DateTime.parse('${data['posting_date']}T${data['posting_time']}Z');
      if (postingDate != data['posting_date'] || priceList != data['price_list']) {
        throw const FormatException('Offline price configuration changed during sync.');
      }
      final excluded = data['excluded_promotion_items'];
      final rules = data['promotion_rules'];
      if (excluded != null && (excluded is! List ||
          excluded.any((code) => code is! String || code.isEmpty))) {
        throw const FormatException('Invalid promotion exclusion list.');
      }
      final scope = jsonEncode([excluded, rules]);
      if (promotionScopeJson != null && promotionScopeJson != scope) {
        throw const FormatException('Pricing Rules changed during price sync.');
      }
      promotionScopeJson = scope;
      final rawPolicy = data['policy'];
      if (rawPolicy != null) {
        if (rawPolicy is! Map) throw const FormatException('Invalid offline pricing policy.');
        final incoming = Map<String, dynamic>.from(rawPolicy);
        if (jsonEncode(incoming['excluded_promotion_items']) != jsonEncode(excluded)) {
          throw const FormatException('Pricing Rule exclusions differ from policy.');
        }
        final encoded = jsonEncode(incoming);
        if (policyJson != null && policyJson != encoded) {
          throw const FormatException('Offline tax, currency or payment setup changed.');
        }
        policyJson = encoded;
        policy = incoming;
      }
      for (final row in data['rows'] as List) {
        if (policy == null || row is! Map || row['item_code'] is! String || row['uom'] is! String) {
          throw const FormatException('Invalid offline price row.');
        }
        final key = (row['item_code'] as String, row['uom'] as String);
        final rate = OfflinePriceBook.number(row['rate']);
        if (rate <= Decimal.zero || prices.containsKey(key) ||
            (excluded is List && excluded.contains(key.$1))) {
          throw const FormatException('Duplicate or invalid offline item price.');
        }
        prices[key] = rate;
      }
      final reportedTotal = data['total_items'];
      if (pages == 0 && reportedTotal is int && reportedTotal >= 0) {
        total = reportedTotal;
      }
      final scanned = data['scanned_items'];
      if (processed != null && scanned is int && scanned >= 0) {
        processed += scanned;
      } else {
        processed = null;
      }
      onProgress?.call(prices.length);
      pages++;
      final serverBatch = data['page_size'];
      onScanProgress?.call(OfflineSyncProgress(
        processed: processed, total: total, pages: pages, batchSize: pageSize,
        serverBatchSize: serverBatch is int && serverBatch > 0 ? serverBatch : null,
        scannedThisPage: scanned is int && scanned >= 0 ? scanned : null,
        eligibleThisPage: (data['rows'] as List).length));
      final next = data['next_after'] as String;
      // Older APIs may claim "done" on a short but nonempty page. Confirm
      // exhaustion using the next cursor; never commit an incomplete book.
      if (data['done'] == true && next == after &&
          (data['rows'] as List).isEmpty && (scanned == null || scanned == 0)) {
        break;
      }
      if (next.isEmpty || next == after) {
        throw const FormatException('Offline price book cursor did not advance.');
      }
      after = next;
    }
    if (!continueSync()) return 0;
    if (prices.isEmpty || policy == null || serverTime == null) {
      throw const FormatException('No eligible offline prices for this customer.');
    }
    OfflinePriceBook.validatePolicy(policy, currency);
    final book = OfflinePriceBook(customer: customer, currency: currency,
      policy: policy, prices: prices, receivedAt: receivedAt, serverTime: serverTime,
      priceList: priceList ?? '');
    if (!book.validAt(DateTime.now())) throw const FormatException('Offline price book already expired.');
    // Persist atomically before exposing a completed generation in memory.
    await disk.write(_scope(customer, currency), book);
    if (!book.validAt(DateTime.now())) {
      throw const FormatException('Offline price book expired while saving.');
    }
    _remember(book);
    return prices.length;
  }
}
