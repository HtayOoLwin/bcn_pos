import 'package:bcn_pos/features/pos/mixed_cash_tender.dart';
import 'package:decimal/decimal.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final modes = <String, dynamic>{
    'USD till': {'currency': 'USD', 'type': 'Cash', 'account': 'USD Cash'},
    'ABA': {'currency': 'USD', 'type': 'Bank', 'account': 'ABA USD'},
    'KHQR': {'currency': 'KHR', 'type': 'General', 'account': 'KHQR KHR'},
  };
  Decimal n(String value) => Decimal.parse(value);

  test('profile methods split across currencies and same currency', () {
    expect(ProfileSplitTender.calculate(
      {'USD till': 20, 'ABA': 60, 'KHQR': 82000}, modes,
      'USD', n('100'), n('4100'), ''), Decimal.zero);
    expect(ProfileSplitTender.calculate(
      {'USD till': 20, 'ABA': 80}, {'USD till': modes['USD till'], 'ABA': modes['ABA']},
      'USD', n('100'), n('4100'), ''), Decimal.zero);
  });

  test('change requires a received cash method', () {
    final tender = {'USD till': 25, 'ABA': 80};
    final selected = {'USD till': modes['USD till'], 'ABA': modes['ABA']};
    expect(ProfileSplitTender.calculate(tender, selected, 'USD', n('100'),
      n('4100'), 'USD till'), n('5'));
    expect(() => ProfileSplitTender.calculate(tender, selected, 'USD', n('100'),
      n('4100'), 'ABA'), throwsFormatException);
  });
  test('base-neutral rounded USD change for KHR invoice', () {
    final cash = {
      'Cash USD': {'currency': 'USD', 'type': 'Cash', 'account': 'USD'},
      'Cash KHR': {'currency': 'KHR', 'type': 'Cash', 'account': 'KHR'},
    };
    final tender = {'Cash USD': 10, 'Cash KHR': 4500};
    expect(ProfileSplitTender.calculate(tender, cash, 'KHR', n('45100'),
      n('4100'), 'Cash USD', allowDrawerChange: true, allowRoundedChange: true), n('0.10'));
    expect(() => ProfileSplitTender.calculate(tender, cash, 'KHR', n('45100'),
      n('4100'), 'Cash USD', allowDrawerChange: true, allowRoundedChange: true,
      maxRoundingKhr: n('9')), throwsFormatException);
    expect(() => ProfileSplitTender.calculate(tender, cash, 'KHR', n('45100'),
      n('4100'), 'Cash USD', allowDrawerChange: true), throwsFormatException);
  });
}

