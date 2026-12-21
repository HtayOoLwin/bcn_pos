import 'dart:convert';
import 'package:decimal/decimal.dart';
import 'package:dio/dio.dart';
import 'package:uuid/uuid.dart';
import '../auth/auth_session.dart';
import 'live_payment_service.dart';
import 'offline_sale_store.dart';
import 'pos_bootstrap.dart';

/// A quote is tied to the exact customer, shift, currency and ordered cart.
/// No local estimate (including cached item prices) may authorize payment.
class OfflineQuote {
  OfflineQuote(this.key, this.data, this.receivedAt, this.serverTime,
      {this.maxAge = const Duration(minutes: 30)});
  final String key;
  final Map<String, dynamic> data;
  final DateTime receivedAt, serverTime;
  final Duration maxAge;
  Map<String, dynamic> get snapshot =>
      Map<String, dynamic>.from(data['snapshot'] as Map);
  String get currency => data['currency'] as String;
  Decimal get total => Decimal.parse(data['payable'].toString());
  Decimal get rate => Decimal.parse(data['usd_to_khr'].toString());
  List<String> get modes => List<String>.from(data['modes'] as List);
  Map<String, dynamic> get modeDetails =>
      Map<String, dynamic>.from(data['mode_details'] as Map);

  DateTime? postingTime(DateTime now) {
    final age = now.difference(receivedAt);
    if (age.isNegative || age >= maxAge) return null;
    final time = serverTime.add(age);
    // Never reuse yesterday's price or FX snapshot.
    if (time.year != serverTime.year || time.month != serverTime.month ||
        time.day != serverTime.day) {
      return null;
    }
    return time;
  }
}

class OfflineCheckoutService {
  OfflineCheckoutService(this.session, this.setup);
  final AuthSession session;
  final PosBootstrap setup;
  late final store = OfflineSaleStore(session, setup);
  final _quotes = <String, OfflineQuote>{};

  String key(String customer, String currency, String items) =>
      jsonEncode([setup.openingEntry, customer, currency, items]);

  OfflineQuote? cached(String key) {
    final quote = _quotes[key];
    if (quote == null || quote.postingTime(DateTime.now()) == null) {
      _quotes.remove(key);
      return null;
    }
    return quote;
  }

  Future<Map<String, dynamic>> _request(
      Map<String, dynamic> payload, String action) async {
    final serverPayload = Map<String, dynamic>.from(payload)
      ..remove('local_receipt');
    final response = await session.client.post<Map<String, dynamic>>(
      'api/method/bcn_pos_sync_offline_sales',
      data: {...serverPayload, 'action': action},
      options: Options(contentType: Headers.jsonContentType,
        sendTimeout: const Duration(seconds: 15),
        receiveTimeout: const Duration(seconds: 30)),
    );
    final raw = response.data?['message'];
    if (raw is! Map || raw['request_id'] != payload['request_id']) {
      throw const FormatException('Unverified offline checkout response.');
    }
    return Map<String, dynamic>.from(raw);
  }

  Future<OfflineQuote> prepare(String customer, String currency, String items) async {
    if (setup.openingEntry == null) {
      throw const FormatException('Open shift required.');
    }
    final quoteKey = key(customer, currency, items);
    final result = await _request({
      'request_id': const Uuid().v4(),
      'pos_profile': setup.profile,
      'opening_entry': setup.openingEntry,
      'customer': customer,
      'items': items,
    }, 'quote');
    if (result['status'] != 'Ready' || result['currency'] != currency ||
        result['snapshot'] is! Map || result['modes'] is! List ||
        result['mode_details'] is! Map) {
      throw const FormatException('Invalid offline pricing snapshot.');
    }
    final now = DateTime.now();
    // Treat the site's wall clock as UTC for elapsed-time arithmetic only.
    final serverTime = DateTime.parse(
        '${result['posting_date']}T${result['posting_time']}Z');
    final quote = OfflineQuote(quoteKey, result, now, serverTime);
    final snapshot = quote.snapshot;
    final rows = snapshot['items'];
    final requested = jsonDecode(items);
    if (quote.total <= Decimal.zero || quote.rate <= Decimal.zero ||
        quote.total != Decimal.parse(snapshot['payable'].toString()) ||
        rows is! List || requested is! List || rows.length < requested.length ||
        snapshot['taxes'] is! List || quote.modes.isEmpty) {
      throw const FormatException('Incomplete offline pricing snapshot.');
    }
    for (var i = 0; i < requested.length; i++) {
      final row = rows[i];
      final original = requested[i];
      if (row is! Map || original is! Map ||
          row['item_code'] != original['item_code'] ||
          row['uom'] != original['uom'] ||
          row['qty'] != original['qty']) {
        throw const FormatException('Offline quote does not match the cart.');
      }
    }
    // Allow only appended, zero-value same-item promotion rows.
    for (final raw in rows.skip(requested.length)) {
      if (raw is! Map ||
          !requested.any((original) => original is Map &&
              original['item_code'] == raw['item_code'] &&
              original['uom'] == raw['uom']) ||
          Decimal.parse(raw['qty'].toString()) <= Decimal.zero ||
          ['rate', 'amount', 'net_amount'].any((field) =>
              Decimal.parse(raw[field].toString()) != Decimal.zero)) {
        throw const FormatException('Unsupported additional promotion row.');
      }
    }
    for (final mode in quote.modes) {
      final info = quote.modeDetails[mode];
      if (info is! Map || info['enabled'] != true || info['type'] != 'Cash' ||
          info['currency'] != currency || info['account'] is! String ||
          (info['account'] as String).isEmpty) {
        throw const FormatException('Invalid offline cash configuration.');
      }
    }
    if (_quotes.length >= 100 && !_quotes.containsKey(quoteKey)) {
      _quotes.remove(_quotes.keys.first);
    }
    _quotes[quoteKey] = quote;
    return quote;
  }

  Map<String, dynamic> payload({
    required String id, required OfflineQuote quote, required String customer,
    required String items, required Map<String, dynamic> tender,
  }) {
    final posting = quote.postingTime(DateTime.now());
    if (posting == null || quote.key != key(customer, quote.currency, items)) {
      throw const FormatException('Offline quote expired or cart changed.');
    }
    final tenders = tender['tenders'];
    if (tenders is! Map || tenders.length != 1) {
      throw const FormatException('Select one cash payment method.');
    }
    final mode = tenders.keys.single;
    if (!quote.modes.contains(mode) || tender['change_currency'] != quote.currency) {
      throw const FormatException('Offline payment requires same-currency cash.');
    }
    final received = Decimal.parse(tenders.values.single.toString());
    final change = Decimal.parse(tender['change_amount'].toString());
    if (received < quote.total || change != received - quote.total) {
      throw const FormatException('Invalid cash payment or change.');
    }
    final timestamp = posting.toIso8601String();
    return {
      'request_id': id, 'pos_profile': setup.profile,
      'opening_entry': setup.openingEntry, 'customer': customer,
      'items': items, 'posting_date': timestamp.substring(0, 10),
      'posting_time': timestamp.substring(11, 19),
      'expected_currency': quote.currency,
      'expected_total': quote.total.toString(),
      'expected_rate': quote.rate.toString(),
      'expected_snapshot': jsonEncode(quote.snapshot),
      'expected_account': quote.modeDetails[mode]['account'],
      'tenders': jsonEncode(tenders),
      'change_currency': quote.currency, 'change_amount': tender['change_amount'],
      'remark': tender['remark'] ?? '',
    };
  }

  /// Check status first even after a timeout or restart. Never issue a new ID.
  /// Stop on the first error to preserve sale ordering.
  Future<void> sync({bool Function()? shouldContinue}) async {
    for (final row in await store.pending()) {
      if (shouldContinue != null && !shouldContinue()) return;
      final id = row['request_id'] as String;
      try {
        final payload = Map<String, dynamic>.from(jsonDecode(row['payload'] as String) as Map);
        if (payload['request_id'] != id || payload['opening_entry'] != row['opening_entry'] ||
            payload['pos_profile'] != setup.profile) {
          throw const FormatException('Local sale identity mismatch.');
        }
        var result = await _request(payload, 'status');
        if (result['status'] == 'Missing') {
          result = await _request(payload, 'complete');
        }
        if (result['status'] != 'Submitted' || result['currency'] != payload['expected_currency'] ||
            result['name'] is! String || (result['name'] as String).trim().isEmpty) {
          throw const FormatException('Offline invoice requires administrator review.');
        }
        await store.markSynced(id, result['name'] as String);
      } catch (error) {
        await store.markFailed(id, LivePaymentService.describe(error));
        rethrow;
      }
    }
  }
}
