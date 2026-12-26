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
    this.priceLists = const {},
    required this.customer,
    required this.payments,
    required this.openingEntry,
    this.openingDate,
    this.shiftCloseReason,
  });

  final String user, profile, company, warehouse, currency, priceList, customer;
  final Map<String, String> priceLists;
  final List<String> payments;
  final String? openingEntry, openingDate, shiftCloseReason;
  bool get requiresShiftClose => openingEntry != null && shiftCloseReason != null;

  // Compare calendar dates, not elapsed hours. The site date is preferred;
  // older bootstrap scripts already return period_start_date.
  static String? closeReason({required String? openingDate,
      required String? serverDate, required String? serverReason, required DateTime now}) {
    if (serverReason != null && serverReason.trim().isNotEmpty) return serverReason;
    if (openingDate == null) return null;
    final start = DateTime.tryParse(openingDate);
    final today = serverDate == null ? now : DateTime.tryParse(serverDate);
    if (start == null || today == null) return null;
    final startDay = DateTime(start.year, start.month, start.day);
    final currentDay = DateTime(today.year, today.month, today.day);
    return startDay.isBefore(currentDay)
        ? "Previous day shift is still open. Close it before starting sales."
        : null;
  }

  static Future<PosBootstrapResult> load(AuthSession session, {String? profileName}) async {
    try {
      final response = await session.client.get<Map<String, dynamic>>(
        'api/method/bcn_pos_bootstrap',
        queryParameters: {'pos_profile': ?profileName},
      );
      final data = response.data?['message'];
      if (data is! Map || data['user'] != session.user) {
        throw const FormatException('Invalid POS configuration or user session.');
      }
      if (data['requires_profile_selection'] == true) {
        final rows = data['profiles'];
        if (profileName != null || rows is! List) {
          throw const FormatException('Invalid POS Profile selection response.');
        }
        final options = rows.whereType<Map>().map(PosProfileOption.fromMap).toList();
        if (options.isEmpty || options.any((item) => item.name.isEmpty || item.company.isEmpty) ||
            options.map((item) => item.name).toSet().length != options.length) {
          throw const FormatException('Invalid assigned POS Profiles.');
        }
        final active = data['active_profile'];
        final opening = data['active_opening_entry'];
        if ((active == null) != (opening == null) ||
            (active != null && (active is! String || opening is! String ||
                opening.isEmpty || !options.any((item) => item.name == active)))) {
          throw const FormatException('Invalid active POS shift information.');
        }
        return PosBootstrapResult(
          options: options,
          activeProfile: active as String?,
          activeOpeningEntry: opening as String?,
        );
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
      if (profileName != null && profile != profileName) {
        throw const FormatException('POS Profile changed. Sign in again.');
      }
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
      String? openingName, openingDate;
      if (opening != null) {
        if (opening is! Map || opening['pos_profile'] != profile ||
            opening['company'] != company || opening['name'] is! String ||
            (opening['name'] as String).isEmpty) {
          throw const FormatException('Invalid POS Opening Entry.');
        }
        openingName = opening['name'] as String;
        final start = opening['period_start_date']?.toString();
        if (start != null && start.length >= 10) openingDate = start.substring(0, 10);
      }
      final requiredOpening = data['requires_opening_entry'];
      if (requiredOpening != (openingName == null)) {
        throw const FormatException('Inconsistent POS Opening Entry status.');
      }
      final currency = requiredField('currency');
      final priceList = requiredField('selling_price_list');
      final priceLists = <String, String>{currency: priceList};
      final configured = data['price_lists'];
      if (configured is Map) {
        for (final entry in configured.entries) {
          if (entry.key is String && entry.value is String &&
              (entry.value as String).isNotEmpty) {
            priceLists[entry.key as String] = entry.value as String;
          }
        }
      }
      if (priceLists[currency] != priceList) {
        throw const FormatException('Inconsistent default Price List.');
      }
      return PosBootstrapResult(setup: PosBootstrap(
        user: session.user,
        profile: profile,
        company: company,
        warehouse: requiredField('warehouse'),
        currency: currency,
        priceList: priceList,
        priceLists: Map.unmodifiable(priceLists),
        customer: data['customer']?.toString() ?? '',
        payments: List.unmodifiable(payments),
        openingEntry: openingName,
        openingDate: openingDate,
        shiftCloseReason: openingName == null ? null : closeReason(
          openingDate: openingDate,
          serverDate: data['server_date']?.toString(),
          serverReason: data['shift_close_reason']?.toString(),
          now: DateTime.now(),
        ),
      ));
    } on DioException catch (error) {
      final status = error.response?.statusCode;
      if (status == 401 || status == 403) {
        throw FormatException('POS setup access denied (HTTP $status). Check user permissions.');
      }
      if (status == 404) {
        throw const FormatException('Install the bcn_pos_bootstrap API on this ERPNext site.');
      }
      final body = error.response?.data;
      if (status == 417 && body is Map &&
          body['_server_messages'].toString().contains('This POS Profile is already open by another cashier')) {
        throw const FormatException('This POS Profile is occupied. Refresh profile status.');
      }
      throw FormatException('POS setup failed (HTTP ${status ?? "network"}). Check the API and POS Profile.');
    }
  }
}

class PosProfileOption {
  const PosProfileOption({
    required this.name,
    required this.company,
    required this.warehouse,
    required this.isDefault,
    this.occupied = false,
  });

  final String name, company, warehouse;
  final bool isDefault, occupied;

  factory PosProfileOption.fromMap(Map<dynamic, dynamic> data) => PosProfileOption(
    name: data['name']?.toString() ?? '',
    company: data['company']?.toString() ?? '',
    warehouse: data['warehouse']?.toString() ?? '',
    isDefault: data['default'] == 1 || data['default'] == true,
    occupied: data['occupied'] == true || data['occupied'] == 1,
  );
}

class PosBootstrapResult {
  const PosBootstrapResult({this.setup, this.options = const [], this.activeProfile, this.activeOpeningEntry});
  final String? activeProfile, activeOpeningEntry;
  final PosBootstrap? setup;
  final List<PosProfileOption> options;
}
