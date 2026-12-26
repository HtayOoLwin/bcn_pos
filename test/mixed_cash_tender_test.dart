import 'package:bcn_pos/features/pos/mixed_cash_tender.dart';
import 'package:bcn_pos/features/pos/offline_checkout_service.dart';
import 'package:decimal/decimal.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final rate = Decimal.fromInt(4100);
  final usdTotal = Decimal.fromInt(10);
  final khrTotal = Decimal.fromInt(41000);
  test('USD and KHR split settles either invoice currency', () {
    final tender = {'Cash USD': 5, 'Cash KHR': 20500};
    expect(MixedCashTender.calculate(tender, 'USD', usdTotal, rate, 'USD'), Decimal.zero);
    expect(MixedCashTender.calculate(tender, 'KHR', khrTotal, rate, 'KHR'), Decimal.zero);
    expect(MixedCashTender.calculate({'Cash KHR': 41000}, 'USD', usdTotal, rate, 'KHR'), Decimal.zero);
    expect(MixedCashTender.calculate({'Cash USD': 10}, 'KHR', khrTotal, rate, 'USD'), Decimal.zero);
  });
  test('native change and insufficient tender', () {
    expect(MixedCashTender.calculate({'Cash USD': 5, 'Cash KHR': 25000},
      'USD', usdTotal, rate, 'KHR'), Decimal.fromInt(4500));
    expect(() => MixedCashTender.calculate({'Cash USD': 4, 'Cash KHR': 20500},
      'USD', usdTotal, rate, 'USD'), throwsFormatException);
    expect(() => MixedCashTender.calculate({'Cash USD': 11},
      'USD', usdTotal, rate, 'KHR'), throwsFormatException);
  });
  test('KHR price book does not authorize mixed cash for rounded rows', () {
    final now = DateTime.now();
    final details = <String, dynamic>{
      'Cash USD': {'enabled': true, 'type': 'Cash', 'currency': 'USD',
        'account': 'USD cash', 'clearing_account': 'Clearing', 'mixed_cash': true},
      'Cash KHR': {'enabled': true, 'type': 'Cash', 'currency': 'KHR',
        'account': 'KHR cash', 'clearing_account': 'Clearing', 'mixed_cash': true},
    };
    OfflineQuote quote(int total) => OfflineQuote('cart', {
      'currency': 'KHR', 'payable': total, 'usd_to_khr': 4100,
      'modes': ['Cash USD', 'Cash KHR'], 'mode_details': details,
      'snapshot': {'payable': total, 'grand_total': total, 'discount': 0,
        'taxes': [], 'items': [{'net_amount': total}]},
    }, now, now);
    expect(quote(41000).modes, ['Cash USD', 'Cash KHR']);
    expect(quote(3100).modes, ['Cash KHR']);
  });
}
