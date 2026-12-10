import 'package:dio/dio.dart';
import '../auth/auth_session.dart';

class PosBootstrap {
  const PosBootstrap({
    required this.user,
    required this.profile,
    required this.company,
    required this.warehouse,
    required this.currency,
    required this.priceList,
    required this.customer,
    required this.payments,
    required this.openingEntry,
  });

  final String user, profile, company, warehouse, currency, priceList, customer;
  final List<String> payments;
  final String? openingEntry;

  static Future<PosBootstrap> load(AuthSession session) async {
    try {
      final response = await session.client.get<Map<String, dynamic>>(
        'api/method/bcn_pos_bootstrap',
      );
      final data = response.data?['message'];
      if (data is! Map || data['user'] != session.user) {
        throw const FormatException('Invalid POS configuration or user session.');
      }
      String requiredField(String key) {
        final value = data[key];
        if (value is! String || value.trim().isEmpty) {
          throw FormatException('POS Profile configuration missing: $key.');
        }
        return value;
      }
      final profile = requiredField('pos_profile');
      final company = requiredField('company');
      final rows = data['payments'];
      if (rows is! List) {
        throw const FormatException('Invalid POS payment configuration.');
      }
      final payments = rows.whereType<Map>().map((row) => row['mode_of_payment'])
          .whereType<String>().where((name) => name.isNotEmpty).toList();
      if (payments.isEmpty) {
        throw const FormatException('Configure payment methods in POS Profile.');
      }
      final opening = data['opening_entry'];
      String? openingName;
      if (opening != null) {
        if (opening is! Map || opening['pos_profile'] != profile ||
            opening['company'] != company || opening['name'] is! String ||
            (opening['name'] as String).isEmpty) {
          throw const FormatException('Invalid POS Opening Entry.');
        }
        openingName = opening['name'] as String;
      }
      final requiredOpening = data['requires_opening_entry'];
      if (requiredOpening != (openingName == null)) {
        throw const FormatException('Inconsistent POS Opening Entry status.');
      }
      return PosBootstrap(
        user: session.user,
        profile: profile,
        company: company,
        warehouse: requiredField('warehouse'),
        currency: requiredField('currency'),
        priceList: requiredField('selling_price_list'),
        customer: data['customer']?.toString() ?? '',
        payments: List.unmodifiable(payments),
        openingEntry: openingName,
      );
    } on DioException catch (error) {
      final status = error.response?.statusCode;
      if (status == 401 || status == 403) {
        throw FormatException('POS setup access denied (HTTP $status). Check user permissions.');
      }
      if (status == 404) {
        throw const FormatException('Install the bcn_pos_bootstrap API on this ERPNext site.');
      }
      throw FormatException('POS setup failed (HTTP ${status ?? "network"}). Check the API and POS Profile.');
    }
  }
}
