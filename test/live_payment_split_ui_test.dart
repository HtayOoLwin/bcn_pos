import 'package:bcn_pos/features/pos/live_exchange.dart';
import 'package:bcn_pos/features/pos/live_payment_dialog.dart';
import 'package:decimal/decimal.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const details = <String, dynamic>{
  'Cash USD': {'enabled': true, 'profile_split': true, 'type': 'Cash', 'currency': 'USD', 'account': 'USD Cash'},
  'Cash KHR': {'enabled': true, 'profile_split': true, 'type': 'Cash', 'currency': 'KHR', 'account': 'KHR Cash'},
  'KHQR': {'enabled': true, 'profile_split': true, 'type': 'Bank', 'currency': 'KHR', 'account': 'KHR Bank'},
};

Finder amount(String mode) => find.byKey(ValueKey('split-amount-$mode'));
final addPayment = find.byKey(const ValueKey('split-add-payment'));

List<String?> methodChoices(WidgetTester tester, String mode) {
  final finder = find.byKey(ValueKey('split-method-$mode'));
  final menu = tester.widget<PopupMenuButton<String>>(finder);
  return menu.itemBuilder(tester.element(finder))
      .whereType<PopupMenuItem<String>>().map((item) => item.value).toList();
}

Future<void> openPayment(WidgetTester tester, {
  Map<String, dynamic>? previous,
  num total = 10250,
  String currency = 'KHR',
  bool drawerChange = false,
  int roundingLimit = 0,
  required ValueChanged<Object?> onResult,
}) async {
  await tester.binding.setSurfaceSize(const Size(1000, 900));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(MaterialApp(home: Scaffold(body: Builder(
    builder: (context) => TextButton(
      child: const Text('Pay'),
      onPressed: () async {
        final result = await showDialog<Object?>(context: context, builder: (_) =>
          LivePaymentDialog(
            customer: 'Walk In $currency', currency: currency,
            total: Decimal.parse(total.toString()),
            modes: details.keys.toList(),
            exchange: LiveExchange(Decimal.fromInt(4100)),
            modeDetails: drawerChange ? {for (final entry in details.entries)
              entry.key: {...(entry.value as Map<String, dynamic>), 'drawer_change': true, 'rounded_change': roundingLimit > 0,
                'change_rounding_max_khr': roundingLimit}} : details,
            previousTender: previous,
          ));
        onResult(result);
      },
    ),
  ))));
  await tester.tap(find.text('Pay'));
  await tester.pumpAndSettle();
}

Future<void> tapVisible(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('single payment remains unchanged; split adds unique removable rows', (tester) async {
    // Keep the formatting exercise below the bill amount; the dedicated
    // change test covers overpayment and return-change selection.
    await openPayment(tester, total: 10000000, onResult: (_) {});
    expect(find.text('Received (KHR)'), findsOneWidget);
    expect(addPayment, findsNothing);

    await tapVisible(tester, find.text('Split Payment'));
    expect(find.byKey(const ValueKey('payment-mode-Cash USD')), findsOneWidget);
    expect(find.byKey(const ValueKey('payment-mode-KHQR')), findsOneWidget);
    expect(amount('Cash KHR'), findsOneWidget);
    expect(amount('Cash USD'), findsNothing);
    expect(amount('KHQR'), findsNothing);
    await tester.ensureVisible(amount('Cash KHR'));
    await tester.enterText(amount('Cash KHR'), '1234567');
    await tester.pump();
    final khr = tester.widget<TextField>(amount('Cash KHR'));
    expect(khr.controller!.text, '1,234,567');
    expect(khr.textAlign, TextAlign.right);
    await tester.enterText(amount('Cash KHR'), '1234.56');
    await tester.pump();
    expect(khr.controller!.text, '1,234,567');

    await tapVisible(tester, addPayment);
    expect(amount('Cash USD'), findsOneWidget);
    expect(methodChoices(tester, 'Cash KHR'), isNot(contains('Cash USD')));
    await tester.ensureVisible(amount('Cash USD'));
    await tester.enterText(amount('Cash USD'), '1234.50');
    await tester.pump();
    final usd = tester.widget<TextField>(amount('Cash USD'));
    expect(usd.controller!.text, '1,234.50');
    expect(usd.textAlign, TextAlign.right);
    await tapVisible(tester, addPayment);
    expect(amount('KHQR'), findsOneWidget);
    expect(tester.widget<OutlinedButton>(addPayment).onPressed, isNull);

    await tapVisible(tester, find.byKey(const ValueKey('split-remove-Cash USD')));
    expect(amount('Cash USD'), findsNothing);
    expect(methodChoices(tester, 'Cash KHR'), contains('Cash USD'));
    expect(methodChoices(tester, 'KHQR'), contains('Cash USD'));
    await tapVisible(tester, addPayment);
    expect(tester.widget<TextField>(amount('Cash USD')).controller!.text, isEmpty);

    expect(find.text('Single Payment'), findsNothing);
    await tapVisible(tester, find.byKey(const ValueKey('payment-mode-Cash KHR')));
    expect(find.text('Received (KHR)'), findsOneWidget);
    expect(addPayment, findsNothing);
  });

  testWidgets('split method popup replaces selection without stale tender amounts', (tester) async {
    await openPayment(tester, onResult: (_) {});
    await tapVisible(tester, find.text('Split Payment'));
    await tester.enterText(amount('Cash KHR'), '4100');
    await tester.pumpAndSettle();
    await tapVisible(tester, find.byKey(const ValueKey('split-method-Cash KHR')));
    await tapVisible(tester, find.text('KHQR (KHR)'));
    expect(amount('Cash KHR'), findsNothing);
    expect(amount('KHQR'), findsOneWidget);
    expect(tester.widget<TextField>(amount('KHQR')).controller!.text, isEmpty);
    expect(methodChoices(tester, 'KHQR'), contains('Cash KHR'));
  });

  testWidgets('retry restores split rows and completing acknowledges QR without a checkbox', (tester) async {
    Object? result;
    await openPayment(tester, previous: {
      'tenders': {'Cash KHR': 4100, 'KHQR': 6150},
      'change_currency': 'KHR',
    }, onResult: (value) => result = value);
    expect(tester.widget<TextField>(amount('Cash KHR')).controller!.text, '4,100');
    expect(tester.widget<TextField>(amount('KHQR')).controller!.text, '6,150');
    expect(amount('Cash USD'), findsNothing);
    final complete = find.widgetWithText(FilledButton, 'Complete & Print');
    expect(find.byType(CheckboxListTile), findsNothing);
    expect(tester.widget<FilledButton>(complete).onPressed, isNotNull);

    // Insufficient payment must remain blocked even without a checkbox.
    await tester.enterText(amount('KHQR'), '6149');
    await tester.pumpAndSettle();
    expect(tester.widget<FilledButton>(complete).onPressed, isNull);
    await tester.enterText(amount('KHQR'), '6150');
    await tester.pumpAndSettle();
    expect(tester.widget<FilledButton>(complete).onPressed, isNotNull);
    tester.widget<TextField>(amount('KHQR')).onSubmitted?.call('6150');
    await tester.pumpAndSettle();
    expect(result, isNull);
    await tapVisible(tester, complete);
    await tester.pumpAndSettle();
    expect(result, isA<Map<String, dynamic>>());
    final payload = result as Map<String, dynamic>;
    expect(payload['tenders'], {'Cash KHR': 4100.0, 'KHQR': 6150.0});
    expect(payload['profile_split_version'], 2);
    expect(payload['manual_confirmed'], 1);
    expect(payload['change_amount'], 0.0);
  });

  testWidgets('return change shows received cash methods and keeps API payload', (tester) async {
    Object? result;
    await openPayment(tester, previous: {
      'tenders': {'Cash USD': 0.5, 'Cash KHR': 10250},
      'change_currency': 'KHR',
      'change_mode': 'Cash KHR',
    }, onResult: (value) => result = value);
    expect(find.text('Return Change Using'), findsOneWidget);
    final usdChange = find.byKey(const ValueKey('split-change-Cash USD'));
    final khrChange = find.byKey(const ValueKey('split-change-Cash KHR'));
    expect(usdChange, findsOneWidget);
    expect(khrChange, findsOneWidget);
    expect(find.byKey(const ValueKey('split-change-KHQR')), findsNothing);
    expect(find.descendant(of: usdChange, matching: find.text(r'$0.50')), findsOneWidget);
    expect(tester.widget<OutlinedButton>(usdChange).onPressed, isNotNull);
    await tester.ensureVisible(usdChange);
    await tester.tap(usdChange);
    await tester.pumpAndSettle();
    final complete = find.widgetWithText(FilledButton, 'Complete & Print');
    expect(tester.widget<FilledButton>(complete).onPressed, isNotNull);
    await tester.ensureVisible(complete);
    await tester.tap(complete);
    await tester.pumpAndSettle();
    final payload = result as Map<String, dynamic>;
    expect(payload['tenders'], {'Cash USD': 0.5, 'Cash KHR': 10250.0});
    expect(payload['change_mode'], 'Cash USD');
    expect(payload['change_currency'], 'USD');
    expect(payload['change_amount'], 0.5);
  });

  testWidgets('switching to split retains the same dialog shell and actions', (tester) async {
    await openPayment(tester, onResult: (_) {});
    final frame = find.byKey(const ValueKey('payment-dialog-frame'));
    final header = find.byKey(const ValueKey('payment-dialog-header'));
    final amountDue = find.byKey(const ValueKey('payment-amount-due'));
    final toggle = find.byKey(const ValueKey('payment-split-toggle'));
    final complete = find.byKey(const ValueKey('payment-complete'));
    final frameWidth = tester.getSize(frame).width;
    final headerSize = tester.getSize(header);
    final dueSize = tester.getSize(amountDue);
    final headerColor = tester.widget<Container>(header).color;
    final dueText = find.descendant(of: amountDue, matching: find.text('៛10,250'));
    final dueColor = tester.widget<Text>(dueText).style?.color;
    final actionSize = tester.getSize(complete);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    expect(tester.getSize(frame).width, frameWidth);
    expect(tester.getSize(header), headerSize);
    expect(tester.getSize(amountDue), dueSize);
    expect(tester.widget<Container>(header).color, headerColor);
    expect(tester.widget<Text>(dueText).style?.color, dueColor);
    expect(tester.getSize(complete), actionSize);
    expect(find.byKey(const ValueKey('payment-mode-Cash KHR')), findsOneWidget);
    expect(addPayment, findsOneWidget);
  });

  testWidgets('KHR sale receives USD and returns KHR from another drawer', (tester) async {
    Object? result;
    await openPayment(tester, total: 3100, drawerChange: true, onResult: (v) => result = v);
    await tapVisible(tester, find.byKey(const ValueKey('payment-mode-Cash USD')));
    await tester.enterText(find.byKey(const ValueKey('Cash USD')), '1');
    await tester.pumpAndSettle();
    final khrChange = find.byKey(const ValueKey('split-change-Cash KHR'));
    final usdChange = find.byKey(const ValueKey('split-change-Cash USD'));
    expect(find.descendant(of: khrChange, matching: find.text('៛1,000')), findsOneWidget);
    expect(tester.widget<OutlinedButton>(usdChange).onPressed, isNull);
    await tapVisible(tester, find.byKey(const ValueKey('payment-complete')));
    final payload = result as Map<String, dynamic>;
    expect(payload['tenders'], {'Cash USD': 1.0});
    expect(payload['change_mode'], 'Cash KHR');
    expect(payload['change_amount'], 1000.0);
    expect(payload['change_currency'], 'KHR');
  });

  testWidgets('USD sale receives KHR and returns USD from another drawer', (tester) async {
    Object? result;
    await openPayment(tester, total: 0.75, currency: 'USD', drawerChange: true, onResult: (v) => result = v);
    await tapVisible(tester, find.byKey(const ValueKey('payment-mode-Cash KHR')));
    await tester.enterText(find.byKey(const ValueKey('Cash KHR')), '4100');
    await tester.pumpAndSettle();
    final usdChange = find.byKey(const ValueKey('split-change-Cash USD'));
    expect(find.descendant(of: usdChange, matching: find.text(r'$0.25')), findsOneWidget);
    await tapVisible(tester, find.byKey(const ValueKey('payment-complete')));
    final payload = result as Map<String, dynamic>;
    expect(payload['tenders'], {'Cash KHR': 4100.0});
    expect(payload['change_mode'], 'Cash USD');
    expect(payload['change_amount'], 0.25);
    expect(payload['change_currency'], 'USD');
  });

  testWidgets('rounded USD change is available only within configured limit', (tester) async {
    Object? result;
    await openPayment(tester, total: 45100, drawerChange: true, roundingLimit: 20,
      previous: {
        'tenders': {'Cash USD': 10, 'Cash KHR': 4500},
        'change_currency': 'KHR',
        'change_mode': 'Cash KHR',
      }, onResult: (v) => result = v);
    final usd = find.byKey(const ValueKey('split-change-Cash USD'));
    final khr = find.byKey(const ValueKey('split-change-Cash KHR'));
    expect(find.descendant(of: khr, matching: find.text('៛400')), findsOneWidget);
    expect(find.descendant(of: usd, matching: find.text(r'$0.10')), findsOneWidget);
    expect(find.descendant(of: usd, matching: find.text('Extra change +៛10')), findsOneWidget);
    await tapVisible(tester, usd);
    await tapVisible(tester, find.byKey(const ValueKey('payment-complete')));
    final payload = result as Map<String, dynamic>;
    expect(payload['change_mode'], 'Cash USD');
    expect(payload['change_amount'], 0.10);
    expect(payload['change_currency'], 'USD');
  });

  testWidgets('rounded USD change remains disabled by default', (tester) async {
    await openPayment(tester, total: 45100, drawerChange: true, previous: {
      'tenders': {'Cash USD': 10, 'Cash KHR': 4500},
      'change_currency': 'KHR',
      'change_mode': 'Cash KHR',
    }, onResult: (_) {});
    final usd = find.byKey(const ValueKey('split-change-Cash USD'));
    expect(tester.widget<OutlinedButton>(usd).onPressed, isNull);
  });

}
