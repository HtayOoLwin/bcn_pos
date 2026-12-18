import 'dart:io';
import 'package:bcn_pos/features/pos/offline_price_book.dart';
import 'package:decimal/decimal.dart';
import 'package:flutter_test/flutter_test.dart';

OfflinePriceBook example(DateTime now, {String currency = 'USD'}) => OfflinePriceBook(
  customer: 'Walk In $currency', currency: currency, priceList: 'Selling $currency',
  receivedAt: now, serverTime: now.toUtc(),
  prices: {('ITEM-001', 'Nos'): Decimal.parse('2.50')},
  policy: {'currency': currency, 'usd_to_khr': 4100, 'conversion_rate': 1,
    'rounding_increment': 0, 'modes': ['Cash'],
    'mode_details': {'Cash': {'type': 'Cash', 'enabled': true,
      'currency': currency, 'account': 'Cash USD'}}, 'taxes': []},
);

void main() {
  test('storage round trip preserves the original expiry and decimal rates', () {
    final now = DateTime.now();
    final source = example(now);
    final restored = OfflinePriceBook.fromStorage(source.toStorage());
    expect(restored.customer, source.customer);
    expect(restored.prices[('ITEM-001', 'Nos')], Decimal.parse('2.50'));
    expect(restored.receivedAt.millisecondsSinceEpoch, now.millisecondsSinceEpoch);
    expect(restored.serverTime, now.toUtc());
    expect(restored.validAt(now.add(const Duration(hours: 8))), isFalse);
  });

  test('completed book persists across store instances, isolated by scope', () async {
    final dir = await Directory.systemTemp.createTemp('pos-price-cache-');
    try {
      final path = '${dir.path}/books.sqlite';
      final store = OfflinePriceBookDiskStore(path);
      await store.write('site-user-shift-USD', example(DateTime.now()));
      final reopened = OfflinePriceBookDiskStore(path);
      expect((await reopened.read('site-user-shift-USD'))?.prices.length, 1);
      expect(await reopened.read('other-shift-USD'), isNull);
      await reopened.remove('site-user-shift-USD');
      expect(await store.read('site-user-shift-USD'), isNull);
    } finally {
      await dir.delete(recursive: true);
    }
  });
}
