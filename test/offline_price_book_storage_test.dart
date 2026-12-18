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
  test('bulk rejection removes usable and staged data and persists across reopening', () async {
    final dir = await Directory.systemTemp.createTemp('pos-price-reject-');
    try {
      final path = '${dir.path}/books.sqlite';
      final store = OfflinePriceBookDiskStore(path);
      await store.write('USD', example(DateTime.now()));
      await store.rejectBulk('USD');
      final reopened = OfflinePriceBookDiskStore(path);
      expect(await reopened.bulkRejected('USD'), isTrue);
      expect(await reopened.read('USD'), isNull);
      expect(await reopened.bulkRejected('KHR'), isFalse);
    } finally {
      await dir.delete(recursive: true);
    }
  });
  test('full snapshot comparison rejects matching total with a different item rate', () {
    expect(OfflinePriceBook.sameSnapshot({'payable': 10, 'items': [{'rate': 5}]},
      {'items': [{'rate': 5.0}], 'payable': 10.0}), isTrue);
    expect(OfflinePriceBook.sameSnapshot({'payable': 10, 'items': [{'rate': 5}]},
      {'payable': 10, 'items': [{'rate': 4}]}), isFalse);
  });

  test('each page and cursor survive reopening; staging is not a ready book', () async {
    final dir = await Directory.systemTemp.createTemp('pos-price-resume-');
    try {
      final path = '${dir.path}/books.sqlite';
      final store = OfflinePriceBookDiskStore(path);
      final receivedAt = DateTime.now().millisecondsSinceEpoch;
      await store.saveCheckpoint('KHR', {'received_at': receivedAt, 'after': 'ITEM-001'},
        [['ITEM-001', 'Nos', '4000']]);
      final reopened = OfflinePriceBookDiskStore(path);
      expect(await reopened.read('KHR'), isNull);
      final saved = await reopened.readCheckpoint('KHR');
      expect(saved?.metadata['after'], 'ITEM-001');
      expect(saved?.rows.length, 1);
      await reopened.saveCheckpoint('KHR', {'received_at': receivedAt, 'after': 'ITEM-002'},
        [['ITEM-002', 'Nos', '8000']]);
      final next = await reopened.readCheckpoint('KHR');
      expect(next?.metadata['after'], 'ITEM-002');
      expect(next?.rows.length, 2);
      expect(await reopened.readCheckpoint('USD'), isNull);
      await expectLater(reopened.saveCheckpoint('KHR',
        {'received_at': receivedAt, 'after': 'ITEM-003'},
        [['ITEM-001', 'Nos', '4000']]), throwsA(anything));
      expect((await reopened.readCheckpoint('KHR'))?.metadata['after'], 'ITEM-002');
      await reopened.clearCheckpoint('KHR');
      expect(await reopened.readCheckpoint('KHR'), isNull);
    } finally {
      await dir.delete(recursive: true);
    }
  });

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
