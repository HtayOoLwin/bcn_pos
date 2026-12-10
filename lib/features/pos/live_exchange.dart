import 'package:decimal/decimal.dart';
import '../auth/auth_session.dart';

class LiveExchange {
  const LiveExchange(this.usdToKhr);
  final Decimal usdToKhr;

  static Future<LiveExchange> load(AuthSession session) async {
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
    return LiveExchange(Decimal.parse(value.toString()));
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
