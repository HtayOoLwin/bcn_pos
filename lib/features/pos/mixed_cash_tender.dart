import 'package:decimal/decimal.dart';

/// The server independently checks these values and never trusts local totals.
class MixedCashTender {
  static const usdMode = 'Cash USD';
  static const khrMode = 'Cash KHR';
  static final cent = Decimal.parse('0.01');
  static final half = Decimal.parse('0.5');

  static Decimal n(Object? value) => Decimal.parse(value.toString());
  static Decimal ratio(Decimal a, Decimal b) =>
      (a / b).toDecimal(scaleOnInfinitePrecision: 16);
  static bool validMode(Object? mode, Object? detail, String currency) =>
      mode is String && detail is Map && detail['enabled'] == true &&
      detail['type'] == 'Cash' && detail['account'] is String &&
      (detail['account'] as String).isNotEmpty &&
      (detail['currency'] == currency ||
       (detail['mixed_cash'] == true && detail['clearing_account'] is String &&
        (detail['clearing_account'] as String).isNotEmpty &&
        (mode == usdMode && detail['currency'] == 'USD' ||
         mode == khrMode && detail['currency'] == 'KHR')));

  static Map<String, String>? accounts(Map<String, dynamic> details) {
    final usd = details[usdMode], khr = details[khrMode];
    if (usd is! Map || khr is! Map || usd['mixed_cash'] != true ||
        khr['mixed_cash'] != true || !validMode(usdMode, usd, 'USD') ||
        !validMode(khrMode, khr, 'KHR') || usd['currency'] != 'USD' ||
        khr['currency'] != 'KHR' || usd['clearing_account'] is! String ||
        usd['clearing_account'] != khr['clearing_account']) return null;
    final result = <String, String>{usdMode: usd['account'] as String,
      khrMode: khr['account'] as String, 'BCN POS Clearing': usd['clearing_account'] as String};
    return result.values.toSet().length == 3 && result.values.every((v) => v.isNotEmpty)
        ? result : null;
  }

  static bool exact(Decimal amount, String currency) {
    final scaled = amount * Decimal.fromInt(currency == 'USD' ? 100 : 1);
    return !scaled.toString().contains('.') ||
        scaled.toString().split('.').last.runes.every((r) => r == 48);
  }

  static Decimal round(Decimal value, String currency) {
    final factor = currency == 'USD' ? Decimal.fromInt(100) : Decimal.fromInt(1);
    final scaled = value * factor;
    final whole = BigInt.parse(scaled.toString().split('.').first);
    final remainder = scaled - Decimal.parse(whole.toString());
    if (remainder == half) throw const FormatException('Use exact payment to avoid midpoint rounding.');
    return ratio(Decimal.parse((whole + (remainder > half ? BigInt.one : BigInt.zero)).toString()), factor);
  }

  /// Exact cent-convertible untaxed KHR rows are required for the mixed-cash
  /// consolidation pilot. USD invoices already use the company currency.
  static bool eligible(String currency, Decimal rate, Map<String, dynamic> snapshot) {
    if (currency == 'USD') return true;
    if (currency != 'KHR' || rate <= Decimal.zero) return false;
    try {
      final total = n(snapshot['payable']);
      if ((snapshot['taxes'] as List).isNotEmpty || n(snapshot['discount']) != Decimal.zero ||
          total != n(snapshot['grand_total'])) return false;
      bool exactBase(Decimal amount) => round(ratio(amount, rate), 'USD') * rate == amount;
      return exactBase(total) && (snapshot['items'] as List).every((row) => exactBase(n(row['net_amount'])));
    } catch (_) { return false; }
  }

  /// Returns the change in the chosen native denomination. No drawer
  /// withdrawal beyond cash received in that currency; no silent short pay.
  static Decimal calculate(Map tenders, String currency, Decimal total,
      Decimal rate, String changeCurrency) {
    if (currency != 'USD' && currency != 'KHR' || changeCurrency != 'USD' &&
        changeCurrency != 'KHR' || total <= Decimal.zero || rate <= Decimal.zero ||
        tenders.isEmpty || tenders.keys.any((key) => key != usdMode && key != khrMode)) {
      throw const FormatException('Invalid mixed cash configuration.');
    }
    final usd = n(tenders[usdMode] ?? 0), khr = n(tenders[khrMode] ?? 0);
    final maximum = Decimal.parse('1000000000000');
    for (final entry in tenders.entries) {
      final amount = n(entry.value);
      if (amount <= Decimal.zero || amount > maximum ||
          !exact(amount, entry.key == usdMode ? 'USD' : 'KHR')) {
        throw const FormatException('Invalid native cash amount.');
      }
    }
    final excess = usd * rate + khr - (currency == 'USD' ? total * rate : total);
    if (excess < Decimal.zero) throw const FormatException('Insufficient payment.');
    final change = round(changeCurrency == 'USD' ? ratio(excess, rate) : excess, changeCurrency);
    if (change > (changeCurrency == 'USD' ? usd : khr)) {
      throw const FormatException('Choose change currency with enough received cash.');
    }
    final netUsd = usd - (changeCurrency == 'USD' ? change : Decimal.zero);
    final netKhr = khr - (changeCurrency == 'KHR' ? change : Decimal.zero);
    final base = currency == 'USD' ? total : round(ratio(total, rate), 'USD');
    if (netUsd + round(ratio(netKhr, rate), 'USD') != base ||
        round(currency == 'USD' ? netUsd + ratio(netKhr, rate) : netUsd * rate + netKhr, currency) != total) {
      throw const FormatException('Payment rounding does not balance. Use exact payment.');
    }
    return change;
  }
}
