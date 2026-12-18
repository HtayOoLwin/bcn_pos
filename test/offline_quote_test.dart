import 'package:flutter_test/flutter_test.dart';
import 'package:bcn_pos/features/pos/offline_checkout_service.dart';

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
}
