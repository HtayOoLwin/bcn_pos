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
      (ProfileSplitTender.valid(detail)) || (mode is String && detail is Map && detail['enabled'] == true &&
      detail['type'] == 'Cash' && detail['account'] is String &&
      (detail['account'] as String).isNotEmpty &&
      (detail['currency'] == currency ||
       (detail['mixed_cash'] == true && detail['clearing_account'] is String &&
        (detail['clearing_account'] as String).isNotEmpty &&
        (mode == usdMode && detail['currency'] == 'USD' ||
         mode == khrMode && detail['currency'] == 'KHR'))));

  static Map<String, String>? accounts(Map<String, dynamic> details) {
    final usd = details[usdMode], khr = details[khrMode];
    if (usd is! Map || khr is! Map || usd['mixed_cash'] != true ||
        khr['mixed_cash'] != true || !validMode(usdMode, usd, 'USD') ||
        !validMode(khrMode, khr, 'KHR') || usd['currency'] != 'USD' ||
        khr['currency'] != 'KHR' || usd['clearing_account'] is! String ||
        usd['clearing_account'] != khr['clearing_account']) {
      return null;
    }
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
          total != n(snapshot['grand_total'])) {
        return false;
      }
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


/// POS Profile-driven split. Existing v1 cash payloads remain unchanged.
class ProfileSplitTender {
  static bool valid(Object? raw) => raw is Map &&
      raw['profile_split'] == true && raw['enabled'] == true &&
      (raw['currency'] == 'USD' || raw['currency'] == 'KHR') &&
      const ['Cash', 'Bank', 'General'].contains(raw['type']) &&
      raw['account'] is String && (raw['account'] as String).isNotEmpty;

  static Map<String, dynamic> selected(Map tenders, Map details, {String? changeMode}) {
    final result = <String, dynamic>{};
    final modes = {...tenders.keys};
    if (changeMode != null && changeMode.isNotEmpty && !modes.contains(changeMode)) {
      if (!tenders.keys.every((mode) => details[mode]?['drawer_change'] == true) ||
          details[changeMode]?['drawer_change'] != true || details[changeMode]?['type'] != 'Cash') {
        throw const FormatException('Change drawer configuration unavailable.');
      }
      modes.add(changeMode);
    }
    for (final mode in modes) {
      if (mode is! String || !valid(details[mode])) {
        throw const FormatException('Invalid configured payment method.');
      }
      result[mode] = {
        'account': details[mode]['account'],
        'currency': details[mode]['currency'],
        'type': details[mode]['type'],
      };
    }
    return result;
  }

  static bool usesClearing(Map tenders, Map modes, String currency,
      String changeMode, Decimal change) =>
      modes.values.any((mode) => mode['currency'] != currency) ||
      change > nOrZero(tenders[changeMode]);

  static Decimal nOrZero(Object? value) => MixedCashTender.n(value ?? 0);

  static bool manual(Map modes) => modes.values.any((m) => m['type'] != 'Cash');

  static Decimal calculate(Map tenders, Map modes, String currency, Decimal total,
      Decimal rate, String changeMode, {bool allowDrawerChange = false, bool allowRoundedChange = false, Decimal? maxRoundingKhr}) {
    if (tenders.isEmpty || currency != 'USD' && currency != 'KHR' ||
        rate <= Decimal.zero || total <= Decimal.zero ||
        tenders.keys.any((mode) => !modes.containsKey(mode))) {
      throw const FormatException('Invalid split payment.');
    }
    final received = <String, Decimal>{};
    var equivalent = Decimal.zero;
    for (final entry in tenders.entries) {
      final mode = entry.key.toString();
      final unit = modes[mode]['currency'].toString();
      final amount = MixedCashTender.n(entry.value);
      if (!const ['USD', 'KHR'].contains(unit) ||
          amount <= Decimal.zero || amount > Decimal.parse('1000000000000') ||
          !MixedCashTender.exact(amount, unit)) {
        throw const FormatException('Invalid tender amount.');
      }
      received[mode] = amount;
      equivalent += unit == 'USD' ? amount * rate : amount;
    }
    final excess = equivalent - (currency == 'USD' ? total * rate : total);
    if (excess < Decimal.zero) throw const FormatException('Insufficient payment.');
    final net = Map<String, Decimal>.from(received);
    var change = Decimal.zero;
    var rounded = false;
    if (excess > Decimal.zero) {
      final info = modes[changeMode];
      if (info == null || info['type'] != 'Cash' || (!net.containsKey(changeMode) && !allowDrawerChange)) {
        throw const FormatException('Select a received cash method for change.');
      }
      final unit = info['currency'].toString();
      change = MixedCashTender.round(unit == 'USD' ? MixedCashTender.ratio(excess, rate) : excess, unit);
      final receivedInMode = net[changeMode] ?? Decimal.zero;
      if (change > receivedInMode &&
          (!allowDrawerChange || !tenders.keys.every((mode) => modes[mode]['type'] == 'Cash'))) {
        throw const FormatException('Drawer change requires cash tenders and enabled drawer settlement.');
      }
      final difference = excess - (unit == 'USD' ? change * rate : change);
      final halfQuantum = unit == 'USD' ? MixedCashTender.ratio(rate, Decimal.fromInt(200)) : MixedCashTender.half;
      rounded = change > Decimal.zero && difference != Decimal.zero &&
          difference > -halfQuantum && difference < Decimal.zero &&
          -difference <= (maxRoundingKhr ?? Decimal.fromInt(20)) && allowDrawerChange &&
          allowRoundedChange && tenders.keys.every((mode) => modes[mode]['type'] == 'Cash');
      if (allowDrawerChange && !rounded &&
          (unit == 'USD' ? change * rate : change) != excess) {
        throw const FormatException('Change denomination cannot return the exact amount; choose another cash currency.');
      }
      net[changeMode] = receivedInMode - change;
    }
    var base = Decimal.zero;
    var actual = Decimal.zero;
    final cross = modes.values.any((m) => m['currency'] != currency) || net.values.any((value) => value < Decimal.zero);
    if (cross && modes.values.map((m) => m['account']).toSet().length != modes.length) {
      throw const FormatException('Cross-currency methods need distinct accounts.');
    }
    for (final entry in net.entries) {
      final unit = modes[entry.key]['currency'].toString();
      final converted = unit == 'USD' ? entry.value : MixedCashTender.ratio(entry.value, rate);
      final rounded = converted < Decimal.zero ? -MixedCashTender.round(-converted, 'USD') : MixedCashTender.round(converted, 'USD');
      base += rounded;
      actual += unit == currency ? entry.value :
          currency == 'KHR' ? entry.value * rate : MixedCashTender.ratio(entry.value, rate);
    }
    final expected = currency == 'USD' ? total : MixedCashTender.round(MixedCashTender.ratio(total, rate), 'USD');
    if (base != expected || (rounded && !cross) || (!rounded && MixedCashTender.round(actual, currency) != total)) {
      throw const FormatException('Split does not balance. Use exact payment.');
    }
    return change;
  }
}

