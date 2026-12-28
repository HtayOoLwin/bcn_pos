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
import 'mixed_cash_tender.dart';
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

  Map? _promotion(String code, String uom, int qty) {
    final quotes = policy['promotion_quotes'];
    if (quotes is! Map) return null;
    final entry = quotes[code];
    if (entry is! Map || entry['uom'] != uom || entry['quantities'] is! Map) return null;
    if (qty < 1 || qty > 1000000) return null;
    final exact = (entry['quantities'] as Map)[qty.toString()];
    if (exact is Map) return exact;
    final recursive = entry['recursive'];
    if (recursive is! Map) return null;
    final every = recursive['every'] as int;
    final freeQty = (qty ~/ every) * (recursive['free_qty'] as int);
    if (freeQty > 1000000) return null;
    return {
      'rate': recursive['rate'],
      'conversion_rate': recursive['conversion_rate'],
      'free_rows': [
        if (freeQty > 0)
          {...Map<String, dynamic>.from(recursive['free_row'] as Map), 'qty': freeQty},
      ],
    };
  }

  Decimal? preparedRate(String code, String uom, int qty) {
    if (!requiresPromotionQuote(code)) return prices[(code, uom)];
    final entry = _promotion(code, uom, qty);
    return entry == null ? null : number(entry['rate']);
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
    final promotions = policy['promotion_quotes'];
    if (promotions != null) {
      final excluded = policy['excluded_promotion_items'];
      if (promotions is! Map || excluded is! List || promotions.length > 3) {
        throw const FormatException('Invalid promotion quotes.');
      }
      for (final entry in promotions.entries) {
        final code = entry.key;
        final info = entry.value;
        if (code is! String || !excluded.contains(code) || info is! Map ||
            info['uom'] is! String || info['quantities'] is! Map) {
          throw const FormatException('Invalid promotion item.');
        }
        final quantities = info['quantities'] as Map;
        final recursive = info['recursive'];
        if (recursive != null) {
          if (recursive is! Map || recursive['every'] is! int ||
              (recursive['every'] as int) < 1 || (recursive['every'] as int) > 6 ||
              recursive['free_qty'] is! int || (recursive['free_qty'] as int) <= 0 ||
              number(recursive['rate']) <= Decimal.zero ||
              number(recursive['conversion_rate']) != number(policy['conversion_rate']) ||
              recursive['free_row'] is! Map || quantities.length != 12) {
            throw const FormatException('Invalid recursive promotion rule.');
          }
          final template = Map<String, dynamic>.from(recursive['free_row'] as Map);
          if (template.length != 8 || template.containsKey('qty')) {
            throw const FormatException('Invalid recursive promotion row.');
          }
          final every = recursive['every'] as int;
          final freePer = recursive['free_qty'] as int;
          for (var qty = 1; qty <= 12; qty++) {
            final sample = quantities[qty.toString()];
            final freeQty = (qty ~/ every) * freePer;
            if (sample is! Map ||
                number(sample['rate']) != number(recursive['rate']) ||
                !sameSnapshot(sample['free_rows'], [
                  if (freeQty > 0) {...template, 'qty': freeQty},
                ])) {
              throw const FormatException('Recursive promotion does not match verified quantities.');
            }
          }
        }
        for (final row in quantities.entries) {
          final qty = int.tryParse(row.key.toString());
          final value = row.value;
          if (qty == null || qty < 1 || qty > 12 || value is! Map ||
              number(value['rate']) <= Decimal.zero ||
              number(value['conversion_rate']) != number(policy['conversion_rate']) ||
              value['free_rows'] is! List ||
              (value['free_rows'] as List).length > 1) {
            throw const FormatException('Invalid promotion quantity.');
          }
          for (final free in value['free_rows'] as List) {
            if (free is! Map || free['item_code'] != code || free['uom'] != info['uom'] ||
                free['qty'] is! int || (free['qty'] as int) <= 0 ||
                free['rate'] != 0 || free['amount'] != 0 || free['net_amount'] != 0 ||
                free['conversion_factor'] != 1 || free['discount_percentage'] is! num ||
                free['discount_amount'] is! num || free.length != 9) {
              throw const FormatException('Invalid free item snapshot.');
            }
          }
        }
      }
    }
    for (final mode in policy['modes'] as List) {
      final info = (policy['mode_details'] as Map)[mode];
      if (!MixedCashTender.validMode(mode, info, currency)) {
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

  // Server sync compares the full price/tax snapshot, not only totals.
  static bool sameSnapshot(Object? left, Object? right) {
    if (left is Map && right is Map) {
      return left.length == right.length && left.keys.every((key) =>
        right.containsKey(key) && sameSnapshot(left[key], right[key]));
    }
    if (left is List && right is List) {
      if (left.length != right.length) return false;
      for (var i = 0; i < left.length; i++) {
        if (!sameSnapshot(left[i], right[i])) return false;
      }
      return true;
    }
    return left == right;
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
      final freeRows = <Map<String, dynamic>>[];
      var hasPromotion = false;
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
          final entry = _promotion(code, uom, qty);
          if (entry == null || hasPromotion || (policy['taxes'] as List).isNotEmpty) {
            final diagnostics = policy['promotion_diagnostics'];
            final reason = diagnostics is Map ? diagnostics[code] : null;
            throw FormatException('Promotion item $code qty $qty requires a verified exact online cart quote. ${reason ?? "Promotion data not prepared; refresh prices online."}');
          }
          hasPromotion = true;
          for (final free in entry['free_rows'] as List) {
            freeRows.add(Map<String, dynamic>.from(free as Map));
          }
        }
        final unit = preparedRate(code, uom, qty);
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
      // ERPNext appends generated free rows after the purchased rows.
      lines.addAll(freeRows);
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
      db.execute('CREATE TABLE IF NOT EXISTS price_downloads (scope TEXT PRIMARY KEY, expires_at INTEGER NOT NULL, metadata TEXT NOT NULL)');
      db.execute('CREATE TABLE IF NOT EXISTS price_download_rows (scope TEXT NOT NULL, code TEXT NOT NULL, uom TEXT NOT NULL, rate TEXT NOT NULL, PRIMARY KEY(scope,code,uom))');
      db.execute('CREATE TABLE IF NOT EXISTS price_bulk_rejected (scope TEXT PRIMARY KEY)');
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

  Future<({Map<String, dynamic> metadata, List<List<String>> rows})?> readCheckpoint(String scope) =>
      _readCheckpoint(path, scope);
  static Future<({Map<String, dynamic> metadata, List<List<String>> rows})?> _readCheckpoint(
      String path, String scope) => Isolate.run(() {
    final db = _open(path);
    try {
      // Remove expired generations, including their staging rows.
      final now = DateTime.now().millisecondsSinceEpoch;
      db.execute('BEGIN IMMEDIATE');
      try {
        db.execute('DELETE FROM price_download_rows WHERE scope IN (SELECT scope FROM price_downloads WHERE expires_at<=?)', [now]);
        db.execute('DELETE FROM price_downloads WHERE expires_at<=?', [now]);
        db.execute('COMMIT');
      } catch (_) {
        db.execute('ROLLBACK');
        rethrow;
      }
      final meta = db.select('SELECT metadata FROM price_downloads WHERE scope=?', [scope]);
      if (meta.isEmpty) return null;
      final rows = db.select('SELECT code,uom,rate FROM price_download_rows WHERE scope=?', [scope]);
      return (metadata: Map<String, dynamic>.from(jsonDecode(meta.single['metadata'] as String) as Map),
        rows: [for (final row in rows) [row['code'] as String, row['uom'] as String, row['rate'] as String]]);
    } finally {
      db.close();
    }
  });

  Future<void> saveCheckpoint(String scope, Map<String, dynamic> metadata,
      List<List<String>> rows) => _saveCheckpoint(path, scope, metadata, rows);
  static Future<void> _saveCheckpoint(String path, String scope, Map<String, dynamic> metadata,
      List<List<String>> rows) => Isolate.run(() {
    final db = _open(path);
    try {
      db.execute('BEGIN IMMEDIATE');
      try {
        for (final row in rows) {
          db.execute('INSERT INTO price_download_rows VALUES (?,?,?,?)', [scope, ...row]);
        }
        db.execute('INSERT OR REPLACE INTO price_downloads VALUES (?,?,?)', [
          scope, (metadata['received_at'] as int) + OfflinePriceBook.lifetime.inMilliseconds,
          jsonEncode(metadata),
        ]);
        db.execute('COMMIT');
      } catch (_) {
        db.execute('ROLLBACK');
        rethrow;
      }
    } finally {
      db.close();
    }
  });

  Future<void> clearCheckpoint(String scope) => _clearCheckpoint(path, scope);
  static Future<void> _clearCheckpoint(String path, String scope) => Isolate.run(() {
    final db = _open(path);
    try {
      db.execute('BEGIN IMMEDIATE');
      try {
        db.execute('DELETE FROM price_download_rows WHERE scope=?', [scope]);
        db.execute('DELETE FROM price_downloads WHERE scope=?', [scope]);
        db.execute('COMMIT');
      } catch (_) {
        db.execute('ROLLBACK');
        rethrow;
      }
    } finally {
      db.close();
    }
  });

  Future<bool> bulkRejected(String scope) => _bulkRejectedOnDisk(path, scope);
  static Future<bool> _bulkRejectedOnDisk(String path, String scope) => Isolate.run(() {
    final db = _open(path);
    try {
      return db.select('SELECT scope FROM price_bulk_rejected WHERE scope=?', [scope]).isNotEmpty;
    } finally {
      db.close();
    }
  });

  Future<void> rejectBulk(String scope) => _rejectBulk(path, scope);
  static Future<void> _rejectBulk(String path, String scope) => Isolate.run(() {
    final db = _open(path);
    try {
      db.execute('BEGIN IMMEDIATE');
      try {
        db.execute('INSERT OR IGNORE INTO price_bulk_rejected VALUES (?)', [scope]);
        db.execute('DELETE FROM price_books WHERE scope=?', [scope]);
        db.execute('DELETE FROM price_downloads WHERE scope=?', [scope]);
        db.execute('DELETE FROM price_download_rows WHERE scope=?', [scope]);
        db.execute('COMMIT');
      } catch (_) {
        db.execute('ROLLBACK');
        rethrow;
      }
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

class _BulkPriceUnsupported implements Exception {
  const _BulkPriceUnsupported();
}

class OfflinePriceBookService {
  OfflinePriceBookService(this.session, this.setup);
  final AuthSession session;
  final PosBootstrap setup;
  final _books = <(String, String), OfflinePriceBook>{};
  final _restores = <(String, String), Future<OfflinePriceBook?>>{};
  final _refreshing = <(String, String)>{};
  final _diskLoaded = <(String, String)>{};
  final _bulkRejected = <(String, String)>{};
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

  /// A proven mismatch disables the bulk book for this shift/customer.
  /// Exact quotes remain usable; subsequent downloads use the strict path.
  Future<bool> rejectIfDifferent(String customer, String currency, String key,
      String items, OfflineQuote exact) async {
    final scope = (customer, currency);
    final current = book(customer, currency);
    if (current == null || current.policy['price_sync_mode'] != 'bulk_simple_v2') return false;
    final local = current.quote(key, items, DateTime.now());
    if (local == null || OfflinePriceBook.sameSnapshot(local.snapshot, exact.snapshot)) {
      return false;
    }
    _bulkRejected.add(scope);
    _books.remove(scope);
    _diskLoaded.remove(scope);
    try {
      final disk = await _disk;
      await disk.rejectBulk(_scope(customer, currency));
    } catch (_) {
      // The current session must still reject the mismatching book.
      rethrow;
    }
    return true;
  }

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
      if (saved?.policy['price_sync_mode'] == 'bulk_simple_v2' &&
          (_bulkRejected.contains((customer, currency)) ||
              await disk.bulkRejected(_scope(customer, currency)))) {
        return null;
      }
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

  /// Refresh isolated promotion metadata without downloading ordinary prices
  /// again. Keep the original book age; never extend its validity.
  Future<void> refreshPromotions(String customer, String currency,
      {required bool Function() continueSync}) async {
    final scope = (customer, currency);
    final current = await restore(customer, currency);
    if (current == null) {
      throw const FormatException('Complete the customer price book first.');
    }
    if (!continueSync() || _refreshing.contains(scope)) return;
    _refreshing.add(scope);
    try {
      final id = const Uuid().v4();
      final response = await session.client.post<Map<String, dynamic>>(
        'api/method/bcn_pos_offline_price_book',
        data: {'request_id': id, 'mixed_cash_version': 1, 'profile_split_version': 2, 'pos_profile': setup.profile,
          'opening_entry': setup.openingEntry, 'customer': customer,
          'promotion_only': 1, 'include_promotion_quotes': 1,
          'price_sync_mode': current.policy['price_sync_mode'] ?? 'verified_v1'},
        options: Options(contentType: Headers.jsonContentType,
          receiveTimeout: const Duration(seconds: 90)),
      );
      if (!continueSync()) return;
      final data = response.data?['message'];
      if (data is! Map || data['promotion_only'] != true ||
          data['promotion_quotes'] is! Map || data['promotion_diagnostics'] is! Map) {
        throw const FormatException('Update ERPNext bcn_pos_offline_price_book first.');
      }
      if (data['request_id'] != id || data['status'] != 'Ready' ||
          data['customer'] != customer || data['currency'] != currency ||
          data['opening_entry'] != setup.openingEntry || data['pos_profile'] != setup.profile ||
          data['price_list'] != current.priceList ||
          data['posting_date'] != current.serverTime.toIso8601String().substring(0, 10) ||
          data['price_sync_mode'] != (current.policy['price_sync_mode'] ?? 'verified_v1') ||
          OfflinePriceBook.number(data['usd_to_khr']) !=
              OfflinePriceBook.number(current.policy['usd_to_khr']) ||
          !OfflinePriceBook.sameSnapshot(data['excluded_promotion_items'],
              current.policy['excluded_promotion_items'])) {
        // A confirmed scope change invalidates the old local price book.
        _books.remove(scope);
        _diskLoaded.remove(scope);
        final disk = await _disk;
        await disk.remove(_scope(customer, currency));
        throw const FormatException('Price/rule scope changed; run Full price refresh.');
      }
      final candidate = OfflinePriceBook(customer: customer, currency: currency,
        policy: {...current.policy, 'promotion_quotes': data['promotion_quotes'],
          'promotion_diagnostics': data['promotion_diagnostics']},
        prices: current.prices, receivedAt: current.receivedAt,
        serverTime: current.serverTime, priceList: current.priceList);
      OfflinePriceBook.validatePolicy(candidate.policy, currency);
      if (!identical(book(customer, currency), current) || !candidate.validAt(DateTime.now())) {
        throw const FormatException('Price book expired or was replaced; refresh all prices.');
      }
      final disk = await _disk;
      if (!continueSync() || !identical(book(customer, currency), current)) return;
      await disk.write(_scope(customer, currency), candidate);
      if (identical(book(customer, currency), current)) {
        _remember(candidate);
        _diskLoaded.remove(scope);
      }
    } finally {
      _refreshing.remove(scope);
    }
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
        await disk.clearCheckpoint(_scope(customer, currency));
      }
      if (!continueSync()) return 0;
      try {
        try {
          final preferBulk = !_bulkRejected.contains(key) &&
              !(await disk.bulkRejected(_scope(customer, currency)));
          return await _download(customer, currency, continueSync: continueSync,
            onProgress: onProgress, onScanProgress: onScanProgress, disk: disk,
            preferBulk: preferBulk);
        } on _BulkPriceUnsupported {
          // Never mix sampled bulk rows with exhaustively verified rows.
          _bulkRejected.add(key);
          await disk.rejectBulk(_scope(customer, currency));
          if (!continueSync()) return 0;
          return await _download(customer, currency, continueSync: continueSync,
            onProgress: onProgress, onScanProgress: onScanProgress, disk: disk,
            preferBulk: false);
        }
      } on FormatException {
        // Invalid or changed generation: do not resume its old rows.
        await disk.clearCheckpoint(_scope(customer, currency));
        rethrow;
      }
    } finally {
      _refreshing.remove(key);
    }
  }

  Future<int> _download(String customer, String currency, {
      required bool Function() continueSync,
      void Function(int count)? onProgress,
      void Function(OfflineSyncProgress progress)? onScanProgress,
      required OfflinePriceBookDiskStore disk, bool preferBulk = true}) async {
    final id = const Uuid().v4();
    var receivedAt = DateTime.now();
    DateTime? serverTime;
    String? postingDate, policyJson, priceList, promotionScopeJson;
    Map<String, dynamic>? policy;
    final prices = <(String, String), Decimal>{};
    var after = '';
    int? total, processed = 0;
    int pages = 0;
    // Use the API's existing maximum. Reduce the batch only when the server
    // times out; retry the same cursor because this endpoint is read-only.
    var pageSize = preferBulk ? OfflinePriceBatch.sizes.first : 500;
    var requestedMode = preferBulk ? 'bulk_simple_v2' : 'verified_v1';
    String? actualMode;
    final cacheScope = _scope(customer, currency);
    String? revision;
    bool resumed = false;
    bool checkRevision = true;
    final saved = await disk.readCheckpoint(cacheScope);
    if (saved != null) {
      try {
        final meta = saved.metadata;
        final original = DateTime.fromMillisecondsSinceEpoch(meta['received_at'] as int);
        final originalServer = DateTime.parse(meta['server_time'] as String);
        final age = DateTime.now().difference(original);
        final siteTime = originalServer.add(age);
        if (age.isNegative || age >= OfflinePriceBook.lifetime ||
            siteTime.year != originalServer.year || siteTime.month != originalServer.month ||
            siteTime.day != originalServer.day ||
            meta['revision'] is! String || (meta['revision'] as String).isEmpty ||
            meta['after'] is! String || (meta['after'] as String).isEmpty ||
            meta['eligible'] != saved.rows.length) {
          throw const FormatException('Checkpoint expired or invalid.');
        }
        final savedPolicy = meta['policy'] == null ? null :
            Map<String, dynamic>.from(meta['policy'] as Map);
        if (savedPolicy != null) OfflinePriceBook.validatePolicy(savedPolicy, currency);
        if (saved.rows.isNotEmpty && savedPolicy == null) {
          throw const FormatException('Checkpoint has no pricing policy.');
        }
        final restored = <(String, String), Decimal>{};
        for (final row in saved.rows) {
          final key = (row[0], row[1]);
          final rate = OfflinePriceBook.number(row[2]);
          final excluded = savedPolicy?['excluded_promotion_items'];
          if (key.$1.isEmpty || key.$2.isEmpty || rate <= Decimal.zero ||
              restored.containsKey(key) || (excluded is List && excluded.contains(key.$1))) {
            throw const FormatException('Invalid checkpoint row.');
          }
          restored[key] = rate;
        }
        final savedMode = meta['price_sync_mode'];
        final savedRequestMode = meta['request_mode'];
        if ((savedMode != 'bulk_simple_v2' && savedMode != 'verified_v1') ||
            (savedRequestMode != 'bulk_simple_v2' && savedRequestMode != 'verified_v1') ||
            (savedRequestMode == 'verified_v1' && savedMode != 'verified_v1') ||
            (!preferBulk && savedMode != 'verified_v1') ||
            (savedPolicy != null && (savedPolicy['price_sync_mode'] ?? 'verified_v1') != savedMode)) {
          throw const FormatException('Checkpoint pricing mode changed.');
        }
        final restoredPages = meta['pages'] as int;
        final restoredSize = meta['page_size'] as int;
        if (restoredPages <= 0 || !OfflinePriceBatch.sizes.contains(restoredSize)) {
          throw const FormatException('Invalid checkpoint progress.');
        }
        final restoredDate = meta['posting_date'] as String;
        final restoredPriceList = meta['price_list'] as String;
        final restoredScope = meta['promotion_scope'] as String;
        final restoredTotal = meta['total'] as int?;
        final restoredProcessed = meta['processed'] as int?;
        final restoredRevision = meta['revision'] as String;
        final restoredAfter = meta['after'] as String;
        receivedAt = original;
        serverTime = originalServer;
        postingDate = restoredDate;
        priceList = restoredPriceList;
        promotionScopeJson = restoredScope;
        policy = savedPolicy;
        policyJson = savedPolicy == null ? null : jsonEncode(savedPolicy);
        prices.addAll(restored);
        after = restoredAfter;
        revision = restoredRevision;
        total = restoredTotal;
        processed = restoredProcessed;
        pages = restoredPages;
        pageSize = restoredSize;
        requestedMode = savedRequestMode as String;
        actualMode = savedMode as String;
        resumed = true;
      } catch (_) {
        await disk.clearCheckpoint(cacheScope);
      }
    } else {
      // Remove orphan rows if an earlier operation was interrupted.
      await disk.clearCheckpoint(cacheScope);
    }
    onProgress?.call(prices.length);
    onScanProgress?.call(OfflineSyncProgress(
      processed: processed, total: total, pages: pages, batchSize: pageSize,
      resumed: resumed, pricingMode: actualMode ?? requestedMode));
    while (continueSync()) {
      Response<Map<String, dynamic>> response;
      try {
        response = await session.client.post<Map<String, dynamic>>(
          'api/method/bcn_pos_offline_price_book',
          data: {'request_id': id, 'mixed_cash_version': 1, 'profile_split_version': 2, 'pos_profile': setup.profile,
            'opening_entry': setup.openingEntry, 'customer': customer,
            'after': after, 'page_size': pageSize,
            'check_revision': checkRevision ? 1 : 0,
            'include_promotion_quotes': 1,
            'price_sync_mode': requestedMode},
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
            total: total, pages: pages, batchSize: pageSize, retrying: true,
            resumed: resumed, pricingMode: actualMode ?? requestedMode));
          continue;
        }
        rethrow;
      }
      if (!continueSync()) return 0;
      final data = response.data?['message'];
      if (data is Map && data['request_id'] == id &&
          data['status'] == 'BulkUnsupported' && requestedMode == 'bulk_simple_v2') {
        throw const _BulkPriceUnsupported();
      }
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
      final mode = data['price_sync_mode'] ?? 'verified_v1';
      if ((mode != 'bulk_simple_v2' && mode != 'verified_v1') ||
          (requestedMode == 'verified_v1' && mode != 'verified_v1') ||
          (actualMode != null && actualMode != mode)) {
        throw const FormatException('Offline pricing mode changed during sync.');
      }
      actualMode = mode as String;
      final batchUsed = pageSize;
      if (actualMode == 'verified_v1' && pageSize > 500) pageSize = 500;
      final reportedRevision = data['data_revision'];
      final nextCursor = data['next_after'] as String;
      final eof = data['done'] == true && nextCursor == after &&
          (data['rows'] as List).isEmpty &&
          (data['scanned_items'] == null || data['scanned_items'] == 0);
      if (checkRevision || eof) {
        if (revision != null && reportedRevision != revision) {
          throw const FormatException('Price data changed or revision unavailable. Sync again to restart safely.');
        }
        if (reportedRevision is String && reportedRevision.isNotEmpty) {
          revision ??= reportedRevision;
        }
        checkRevision = false;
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
        if ((incoming['price_sync_mode'] ?? 'verified_v1') != actualMode) {
          throw const FormatException('Pricing policy mode differs from response.');
        }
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
      final pageRows = <List<String>>[];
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
        pageRows.add([key.$1, key.$2, rate.toString()]);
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
      pages++;
      final next = nextCursor;
      if (!eof && (next.isEmpty || next == after)) {
        throw const FormatException('Offline price book cursor did not advance.');
      }
      // Commit a whole validated page and its cursor together. No checkpoint
      // is exposed as a completed/usable price book.
      if (!eof && revision != null) {
        if (policy != null) OfflinePriceBook.validatePolicy(policy, currency);
        await disk.saveCheckpoint(cacheScope, <String, dynamic>{
          'received_at': receivedAt.millisecondsSinceEpoch,
          'server_time': serverTime.toIso8601String(),
          'posting_date': postingDate, 'price_list': priceList,
          'promotion_scope': promotionScopeJson, 'policy': policy,
          'revision': revision, 'after': next, 'pages': pages,
          'page_size': pageSize, 'total': total, 'processed': processed,
          'price_sync_mode': actualMode, 'request_mode': requestedMode,
          'eligible': prices.length,
        }, pageRows);
      }
      onProgress?.call(prices.length);
      final serverBatch = data['page_size'];
      onScanProgress?.call(OfflineSyncProgress(
        processed: processed, total: total, pages: pages, batchSize: batchUsed,
        serverBatchSize: serverBatch is int && serverBatch > 0 ? serverBatch : null,
        scannedThisPage: scanned is int && scanned >= 0 ? scanned : null,
        eligibleThisPage: (data['rows'] as List).length,
        resumed: resumed, checkpointEnabled: revision != null, pricingMode: actualMode));
      if (eof) {
        // EOF uses the same verified customer, date, rule scope and price
        // policy as the completed generation. A missing revision watermark
        // only disables resume, not fresh server-calculated promotions.
        if (policy != null && data['promotion_quotes'] != null) {
          policy = {...policy, 'promotion_quotes': data['promotion_quotes'],
            'promotion_diagnostics': data['promotion_diagnostics']};
          OfflinePriceBook.validatePolicy(policy, currency);
        }
        break;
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
    await disk.write(cacheScope, book);
    await disk.clearCheckpoint(cacheScope);
    if (!book.validAt(DateTime.now())) {
      throw const FormatException('Offline price book expired while saving.');
    }
    _remember(book);
    return prices.length;
  }
}

