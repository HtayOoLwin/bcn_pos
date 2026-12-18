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
