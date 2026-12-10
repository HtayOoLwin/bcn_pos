import 'dart:convert';
import '../auth/auth_session.dart';

class PosProfile {
  const PosProfile({
    required this.name,
    required this.company,
    required this.warehouse,
    required this.currency,
    required this.priceList,
  });

  final String name;
  final String company;
  final String warehouse;
  final String currency;
  final String priceList;

  factory PosProfile.fromMap(Map<dynamic, dynamic> data) => PosProfile(
    name: data['name']?.toString() ?? '',
    company: data['company']?.toString() ?? '',
    warehouse: data['warehouse']?.toString() ?? '',
    currency: data['currency']?.toString() ?? '',
    priceList: data['selling_price_list']?.toString() ?? '',
  );
}

class PosProfileService {
  PosProfileService(this.session);
  final AuthSession session;
  static const _pos = 'api/method/erpnext.selling.page.point_of_sale.point_of_sale';

  Future<List<String>> companies() async {
    final names = <String>[];
    const size = 100;
    for (var offset = 0; ; offset += size) {
      final response = await session.client.get<Map<String, dynamic>>(
        'api/resource/Company',
        queryParameters: {
          'fields': jsonEncode(['name']),
          'limit_start': offset,
          'limit_page_length': size,
          'order_by': 'name asc',
        },
      );
      final rows = response.data?['data'];
      if (rows is! List) {
        throw const FormatException('Invalid company response.');
      }
      for (final row in rows.whereType<Map>()) {
        final name = row['name'];
        if (name is String && name.isNotEmpty) names.add(name);
      }
      if (rows.length < size) break;
    }
    return names;
  }

  Future<List<PosProfile>> profiles(String company) async {
    final response = await session.client.get<Map<String, dynamic>>(
      'api/method/erpnext.accounts.doctype.pos_profile.pos_profile.pos_profile_query',
      queryParameters: {
        'doctype': 'POS Profile',
        'txt': '',
        'searchfield': 'name',
        'start': 0,
        'page_len': 10000,
        'filters': jsonEncode({'company': company}),
      },
    );
    final rows = response.data?['message'];
    if (rows is Map && rows.isEmpty) return [];
    if (rows is! List) {
      throw const FormatException('Invalid POS Profile response.');
    }
    final names = <String>{};
    for (final row in rows) {
      if (row is List && row.isNotEmpty && row.first is String) {
        names.add(row.first as String);
      }
    }
    final result = <PosProfile>[];
    for (final name in names) {
      final profile = await session.client.get<Map<String, dynamic>>(
        '$_pos.get_pos_profile_data',
        queryParameters: {'pos_profile': name},
      );
      final data = profile.data?['message'];
      if (data is! Map) {
        throw const FormatException('Invalid POS Profile details.');
      }
      final users = data['applicable_for_users'];
      if (users is! List) {
        throw const FormatException('POS Profile user assignments unavailable.');
      }
      final assigned = users.whereType<Map>().map((row) => row['user'])
          .whereType<String>().where((user) => user.isNotEmpty).toSet();
      if (assigned.isNotEmpty && !assigned.contains(session.user)) continue;
      final value = PosProfile.fromMap(data);
      if (value.name == name && value.company == company &&
          (data['disabled'] == 0 || data['disabled'] == false)) {
        result.add(value);
      }
    }
    result.sort((a, b) => a.name.compareTo(b.name));
    return result;
  }

  Future<List<Map<String, dynamic>>> openingEntries() async {
    final response = await session.client.get<Map<String, dynamic>>(
      '$_pos.check_opening_entry',
      queryParameters: {'user': session.user},
    );
    final rows = response.data?['message'];
    if (rows is! List) {
      throw const FormatException('Invalid POS Opening Entry response.');
    }
    return rows.whereType<Map>().map((row) => Map<String, dynamic>.from(row)).toList();
  }
}
