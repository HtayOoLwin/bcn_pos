import 'package:flutter_test/flutter_test.dart';
import 'package:bcn_pos/features/pos/offline_checkout_service.dart';

import 'package:decimal/decimal.dart';
import 'package:bcn_pos/features/pos/live_cart_page.dart';

void main() {
  final received = DateTime.utc(2026, 12, 18, 2, 30);

  OfflineQuote quoteAt(DateTime server) =>
      OfflineQuote('cart', <String, dynamic>{}, received, server);

  test('uses server wall time plus elapsed time', () {
    final quote = quoteAt(DateTime.utc(2026, 12, 18, 9));
    expect(quote.postingTime(received.add(const Duration(minutes: 5))),
        DateTime.utc(2026, 12, 18, 9, 5));
  });

  test('rejects expired or backwards clock', () {
    final quote = quoteAt(DateTime.utc(2026, 12, 18, 9));
    expect(quote.postingTime(received.add(const Duration(minutes: 30))), isNull);
    expect(quote.postingTime(received.subtract(const Duration(seconds: 1))), isNull);
  });

  test('rejects a quote when the server posting date changes', () {
    final quote = quoteAt(DateTime.utc(2026, 12, 18, 23, 55));
    expect(quote.postingTime(received.add(const Duration(minutes: 6))), isNull);
  });

  group('promotion preview rates', () {
    final requested = [
      {'item_code': 'LOAD-000002', 'uom': 'Nos', 'qty': 5},
    ];
    final paid = {
      ...requested.single, 'rate': 2, 'amount': 10,
    };
    final free = {
      ...requested.single, 'qty': 1, 'rate': 0, 'amount': 0,
    };

    test('keeps paid rate when ERPNext adds same-item free row', () {
      final rates = verifiedPreviewRates(requested, [paid, free]);
      expect(rates[('LOAD-000002', 'Nos')], Decimal.fromInt(2));
      expect(rates.length, 1);
    });

    test('exposes separate free quantity without changing paid rate or qty', () {
      final pricing = verifiedPreviewPricing(requested, [paid, {...free, 'qty': 2}]);
      expect(pricing.rates[('LOAD-000002', 'Nos')], Decimal.fromInt(2));
      expect(pricing.freeQuantities[('LOAD-000002', 'Nos')], Decimal.fromInt(2));
      expect(requested.single['qty'], 5);
      expect(verifiedPreviewPricing(requested, [paid]).freeQuantities, isEmpty);
    });

    test('groups same-item free rows and preserves rates for mixed carts', () {
      final other = {'item_code': 'OTHER', 'uom': 'Nos', 'qty': 1};
      final pricing = verifiedPreviewPricing(
        [...requested, other],
        [paid, {...other, 'rate': 5, 'amount': 5}, free, {...free, 'qty': 2}],
      );
      expect(pricing.freeQuantities, {('LOAD-000002', 'Nos'): Decimal.fromInt(3)});
      expect(pricing.rates[('OTHER', 'Nos')], Decimal.fromInt(5));
    });

    test('normal cart still works without promotion', () {
      expect(verifiedPreviewRates(requested, [paid]).values.single,
          Decimal.fromInt(2));
    });

    test('rejects changed purchased quantity', () {
      expect(() => verifiedPreviewRates(requested, [{...paid, 'qty': 6}]),
          throwsFormatException);
    });

    test('rejects unexpected charged or unrelated extra rows', () {
      expect(() => verifiedPreviewRates(requested, [paid, {...free, 'amount': 1}]),
          throwsFormatException);
      expect(() => verifiedPreviewRates(requested, [paid, {...free, 'item_code': 'OTHER'}]),
          throwsFormatException);
    });
  });
}
