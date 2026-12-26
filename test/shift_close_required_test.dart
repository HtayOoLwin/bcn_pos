import 'package:bcn_pos/features/pos/pos_bootstrap.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final now = DateTime(2026, 12, 26, 10);

  test('previous date requires closure even if less than 24 hours old', () {
    expect(PosBootstrap.closeReason(openingDate: '2026-12-25',
      serverDate: '2026-12-26', serverReason: null, now: now), isNotNull);
  });

  test('same site date can resume even on a different device date', () {
    expect(PosBootstrap.closeReason(openingDate: '2026-12-25',
      serverDate: '2026-12-25', serverReason: null, now: now), isNull);
  });

  test('server closing reason overrides date', () {
    expect(PosBootstrap.closeReason(openingDate: '2026-12-26',
      serverDate: '2026-12-26', serverReason: 'Closing started', now: now),
      'Closing started');
  });

  test('older bootstrap uses workstation date and no shift is unrestricted', () {
    expect(PosBootstrap.closeReason(openingDate: '2026-12-25',
      serverDate: null, serverReason: null, now: now), isNotNull);
    expect(PosBootstrap.closeReason(openingDate: null,
      serverDate: null, serverReason: null, now: now), isNull);
  });
}
