import 'dart:convert';
import 'package:decimal/decimal.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import '../auth/auth_session.dart';

class LiveExchange {
  const LiveExchange(this.usdToKhr);
  final Decimal usdToKhr;

  static const _storage = FlutterSecureStorage();
  static String _key(AuthSession session, String company) =>
      'bcn_pos_exchange_v1:${jsonEncode([session.client.options.baseUrl, session.user, company])}';

  static Future<LiveExchange?> loadCached(AuthSession session, String company) async {
    final raw = await _storage.read(key: _key(session, company));
    if (raw == null) return null;
    final data = jsonDecode(raw);
    if (data is! Map) return null;
    final savedAt = DateTime.tryParse(data['saved_at'].toString());
    if (savedAt == null || DateTime.now().difference(savedAt).isNegative ||
        DateTime.now().difference(savedAt) >= const Duration(hours: 24)) {
      return null;
    }
    try {
      final value = Decimal.parse(data['rate'].toString());
      return value > Decimal.zero ? LiveExchange(value) : null;
    } on FormatException {
      return null;
    }
  }

  static Future<LiveExchange> load(AuthSession session, {String? company}) async {
    final response = await session.client.get<Map<String, dynamic>>(
      'api/method/erpnext.setup.utils.get_exchange_rate',
      queryParameters: {
        'from_currency': 'USD',
        'to_currency': 'KHR',
        'args': 'for_selling',
      },
    );
    final value = response.data?['message'];
    final number = num.tryParse(value.toString());
    if (number == null || !number.isFinite || number <= 0) {
      throw const FormatException('No valid USD/KHR selling exchange rate.');
    }
    final exchange = LiveExchange(Decimal.parse(value.toString()));
    if (company != null) {
      try {
        await _storage.write(key: _key(session, company), value: jsonEncode({
          'saved_at': DateTime.now().toIso8601String(),
          'rate': exchange.usdToKhr.toString(),
        }));
      } catch (_) {
        // A cache failure must not prevent online transactions.
      }
    }
    return exchange;
  }

  static bool supports(String currency) => currency == 'USD' || currency == 'KHR';

  Decimal? convert(Decimal amount, String from, String to) {
    if (from == to) return amount;
    if (from == 'USD' && to == 'KHR') return amount * usdToKhr;
    if (from == 'KHR' && to == 'USD') {
      return (amount / usdToKhr).toDecimal(scaleOnInfinitePrecision: 12);
    }
    return null;
  }
}
