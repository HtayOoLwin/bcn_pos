import 'package:bcn_pos/features/pos/offline_receipt_config.dart';
import 'package:bcn_pos/features/pos/pos_bootstrap.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const setup = PosBootstrap(user: 'cashier@example.com', profile: 'Shop2',
    company: 'Super D', warehouse: 'Store', currency: 'USD',
    priceList: 'Retail', customer: 'Walk In USD', payments: ['Cash USD'],
    openingEntry: 'OPEN-1');

  test('receipt config cannot cross user, company or profile', () {
    final data = <String, dynamic>{
      'version': 1, 'renderer': 'bcn_thermal_v1', 'user': setup.user,
      'pos_profile': setup.profile, 'company': setup.company,
      'company_name': 'Super D', 'print_format': '80mm',
      'synced_at': '2026-12-28T10:00:00Z',
    };
    expect(OfflineReceiptConfig.validFor(data, setup), isTrue);
    for (final key in ['user', 'company', 'pos_profile', 'renderer']) {
      expect(OfflineReceiptConfig.validFor({...data, key: 'Other'}, setup), isFalse);
    }
  });

  test('logo is restricted to same-site PNG or JPEG', () {
    expect(OfflineReceiptConfig.safeLogoPath('/files/logo.png'), isTrue);
    expect(OfflineReceiptConfig.safeLogoPath('/private/files/logo.jpg'), isTrue);
    for (final path in ['https://example.com/logo.png', '//example.com/logo.png',
      '/api/method/secret', '/files/../private/logo.png', '/files/a.png?x=1']) {
      expect(OfflineReceiptConfig.safeLogoPath(path), isFalse, reason: path);
    }
    expect(OfflineReceiptConfig.supportedLogo([137,80,78,71,13,10,26,10]), isTrue);
    expect(OfflineReceiptConfig.supportedLogo([0,1,2,3,4,5,6,7]), isFalse);
  });
}
