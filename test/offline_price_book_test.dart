import 'dart:convert';
import 'package:decimal/decimal.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:bcn_pos/features/pos/offline_price_book.dart';

void main() {
  final now = DateTime.utc(2026, 12, 18, 9);
  OfflinePriceBook book(String currency, String rate, {bool tax = false, List<String> excluded = const []}) => OfflinePriceBook(
    customer: 'Walk In $currency', currency: currency,
    receivedAt: now, serverTime: now,
    prices: {('ITEM-001', 'Nos'): Decimal.parse(rate)},
    policy: {'currency': currency, 'usd_to_khr': 4000,
      'conversion_rate': currency == 'USD' ? 1 : 0.00025,
      'rounding_increment': 0, 'modes': ['Cash'],
      'excluded_promotion_items': excluded,
      'mode_details': {'Cash': {'enabled': true, 'type': 'Cash',
        'currency': currency, 'account': 'Cash $currency'}},
      'taxes': tax ? [{'account_head': 'Tax', 'charge_type': 'On Net Total',
        'rate': 10, 'included_in_print_rate': 0, 'precision': 2}] : []});
  String cart(int qty, [String code = 'ITEM-001']) => jsonEncode([
    {'item_code': code, 'uom': 'Nos', 'qty': qty},
  ]);
  test('new USD cart calculates quantity and simple tax', () {
    final quote = book('USD', '2.50', tax: true).quote('usd', cart(3), now)!;
    expect(quote.total, Decimal.parse('8.25'));
    expect(quote.snapshot['subtotal'], 7.5);
    expect(quote.snapshot['taxes'].single['tax_amount'], 0.75);
    expect(quote.snapshot['items'].single['net_amount'], 7.5);
  });
  test('new KHR cart uses KHR price, not converted USD item price', () {
    final quote = book('KHR', '11000').quote('khr', cart(2), now)!;
    expect(quote.total, Decimal.parse('22000'));
    expect(quote.snapshot['base_payable'], 5.5);
  });
  test('multiple separate local quotes, expired and unknown prices', () {
    final usd = book('USD', '2.50');
    expect(usd.quote('first', cart(1), now)!.total, Decimal.parse('2.50'));
    expect(usd.quote('next', cart(4), now)!.total, Decimal.parse('10'));
    expect(usd.quote('missing', cart(1, 'unknown'), now), isNull);
    expect(usd.quote('expired', cart(1), now.add(const Duration(hours: 8))), isNull);
  });
  test('promotion item cannot use a general price even when a rate exists', () {
    final usd = book('USD', '2.50', excluded: ['ITEM-001']);
    final result = usd.evaluate('promotion', cart(2), now);
    expect(result.quote, isNull);
    expect(result.issue, contains('Promotion item ITEM-001'));
    expect(result.issue, contains('exact online cart quote'));
  });
  test('a different promotion does not block a normal cart', () {
    final usd = book('USD', '2.50', excluded: ['LOAD-000002']);
    expect(usd.evaluate('normal', cart(2), now).quote!.total, Decimal.parse('5'));
    expect(usd.evaluate('promo', cart(2, 'LOAD-000002'), now).issue,
      contains('Promotion item LOAD-000002'));
  });
  test('prepared recursive promotion uses verified quantity and zero-rate free row', () {
    final usd = book('USD', '2.50', excluded: ['LOAD-000002']);
    usd.policy['promotion_quotes'] = {
      'LOAD-000002': {'uom': 'Nos', 'quantities': {
        '1': {'rate': 3, 'conversion_rate': 1, 'free_rows': []},
        '2': {'rate': 3, 'conversion_rate': 1, 'free_rows': [
          {'item_code': 'LOAD-000002', 'uom': 'Nos', 'qty': 1,
            'rate': 0, 'amount': 0, 'net_amount': 0, 'conversion_factor': 1,
            'discount_percentage': 0, 'discount_amount': 0},
        ]},
        '4': {'rate': 3, 'conversion_rate': 1, 'free_rows': [
          {'item_code': 'LOAD-000002', 'uom': 'Nos', 'qty': 2,
            'rate': 0, 'amount': 0, 'net_amount': 0, 'conversion_factor': 1,
            'discount_percentage': 0, 'discount_amount': 0},
        ]},
      }},
    };
    final restored = OfflinePriceBook.fromStorage(usd.toStorage());
    expect(restored.quote('one', cart(1, 'LOAD-000002'), now)!.snapshot['items'].length, 1);
    final two = restored.quote('two', cart(2, 'LOAD-000002'), now)!;
    expect(two.total, Decimal.fromInt(6));
    expect(two.snapshot['items'].last['qty'], 1);
    expect(two.snapshot['items'].last['rate'], 0);
    final four = restored.quote('four', cart(4, 'LOAD-000002'), now)!;
    expect(four.total, Decimal.fromInt(12));
    expect(four.snapshot['items'].last['qty'], 2);
    expect(restored.quote('not prepared', cart(3, 'LOAD-000002'), now), isNull);
    final mixed = jsonEncode([
      {'item_code': 'LOAD-000002', 'uom': 'Nos', 'qty': 2},
      {'item_code': 'ITEM-001', 'uom': 'Nos', 'qty': 1},
    ]);
    final mixedQuote = restored.quote('mixed', mixed, now)!;
    expect(mixedQuote.total, Decimal.parse('8.50'));
    expect(mixedQuote.snapshot['items'][1]['item_code'], 'ITEM-001');
    expect(mixedQuote.snapshot['items'].last['rate'], 0);
  });
  test('KHR promotion uses the separately verified KHR rate', () {
    final khr = book('KHR', '11000', excluded: ['LOAD-000002']);
    khr.policy['promotion_quotes'] = {
      'LOAD-000002': {'uom': 'Nos', 'quantities': {
        '2': {'rate': 12300, 'conversion_rate': 0.00025, 'free_rows': [
          {'item_code': 'LOAD-000002', 'uom': 'Nos', 'qty': 1,
            'rate': 0, 'amount': 0, 'net_amount': 0, 'conversion_factor': 1,
            'discount_percentage': 0, 'discount_amount': 0},
        ]},
      }},
    };
    final quote = OfflinePriceBook.fromStorage(khr.toStorage())
        .quote('khr-promo', cart(2, 'LOAD-000002'), now)!;
    expect(quote.total, Decimal.fromInt(24600));
    expect(quote.snapshot['items'].last['qty'], 1);
    expect(quote.snapshot['base_payable'], 6.15);
  });
  test('verified recursive KHR promotion handles all odd and even quantities beyond 12', () {
    final khr = book('KHR', '11000', excluded: ['LOAD-000002']);
    khr.policy['usd_to_khr'] = 4100;
    khr.policy['conversion_rate'] = 0.000243902;
    final template = <String, dynamic>{
      'item_code': 'LOAD-000002', 'uom': 'Nos', 'rate': 0,
      'amount': 0, 'net_amount': 0, 'conversion_factor': 1,
      'discount_percentage': 0, 'discount_amount': 0,
    };
    final quantities = <String, dynamic>{
      for (var qty = 1; qty <= 12; qty++)
        qty.toString(): {'rate': 12300, 'conversion_rate': 0.000243902,
          'free_rows': [if (qty >= 2) {...template, 'qty': qty ~/ 2}]},
    };
    khr.policy['promotion_quotes'] = {
      'LOAD-000002': {'uom': 'Nos', 'quantities': quantities,
        'recursive': {'every': 2, 'free_qty': 1, 'rate': 12300,
          'conversion_rate': 0.000243902, 'free_row': template}},
    };
    final restored = OfflinePriceBook.fromStorage(khr.toStorage());
    for (var qty = 1; qty <= 100; qty++) {
      final quote = restored.quote('promo-$qty', cart(qty, 'LOAD-000002'), now)!;
      expect(quote.total, Decimal.fromInt(12300 * qty), reason: 'qty $qty');
      expect(quote.snapshot['base_payable'], qty * 3, reason: 'qty $qty');
      final rows = quote.snapshot['items'] as List;
      expect(rows.length, qty == 1 ? 1 : 2);
      expect(rows.first['qty'], qty);
      if (qty >= 2) {
        expect(rows.last['qty'], qty ~/ 2);
        expect(rows.last['rate'], 0);
      }
    }
    // A mismatched sample must never enable an extrapolated formula.
    quantities['4'] = {'rate': 12300, 'conversion_rate': 0.000243902,
      'free_rows': [{...template, 'qty': 1}]};
    expect(() => OfflinePriceBook.fromStorage(khr.toStorage()), throwsFormatException);
  });
  test('diagnostic gives exact missing item and expiry reasons', () {
    final usd = book('USD', '2.50');
    final missing = usd.evaluate('missing', cart(1, 'UNKNOWN-001'), now);
    expect(missing.quote, isNull);
    expect(missing.issue, contains('UNKNOWN-001 (Nos)'));
    final expired = usd.evaluate('expired', cart(1), now.add(const Duration(hours: 8)));
    expect(expired.quote, isNull);
    expect(expired.issue, contains('expired'));
    expect(usd.evaluate('ok', cart(2), now).issue, isNull);
  });
}
