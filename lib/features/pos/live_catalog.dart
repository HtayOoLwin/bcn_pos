import 'package:dio/dio.dart';
import '../auth/auth_session.dart';
import 'pos_bootstrap.dart';

class LiveItem {
  const LiveItem({
    required this.code,
    required this.name,
    required this.uom,
    required this.rate,
    required this.currency,
    required this.stock,
    required this.barcode,
  });

  final String code, name, uom, currency, barcode;
  final num? rate, stock;

  factory LiveItem.fromMap(Map<dynamic, dynamic> row) => LiveItem(
    code: row['item_code']?.toString() ?? '',
    name: row['item_name']?.toString() ?? '',
    uom: (row['uom'] ?? row['stock_uom'])?.toString() ?? '',
    currency: row['currency']?.toString() ?? '',
    barcode: row['barcode']?.toString() ?? '',
    rate: num.tryParse(row['price_list_rate']?.toString() ?? ''),
    stock: num.tryParse(row['actual_qty']?.toString() ?? ''),
  );
}

class LiveCatalog {
  LiveCatalog(this.session, this.setup);
  final AuthSession session;
  final PosBootstrap setup;

  Future<List<LiveItem>> search(String term, {int offset = 0}) async {
    final response = await session.client.get<Map<String, dynamic>>(
      'api/method/erpnext.selling.page.point_of_sale.point_of_sale.get_items',
      queryParameters: {
        'start': offset,
        'page_length': 30,
        'price_list': setup.priceList,
        'item_group': '',
        'pos_profile': setup.profile,
        'search_term': term.trim(),
      },
    );
    final message = response.data?['message'];
    if (message is List && message.isEmpty) return [];
    if (message is! Map || message['items'] is! List) {
      throw const FormatException('Invalid ERPNext item response.');
    }
    final rows = message['items'] as List;
    return rows.whereType<Map>().map(LiveItem.fromMap)
        .where((item) => item.code.isNotEmpty).toList();
  }

  static String describe(Object error) {
    if (error is DioException) {
      final status = error.response?.statusCode;
      if (status == 401) return 'Session expired. Sign in again.';
      if (status == 403) return 'Permission denied. Check POS Profile access.';
      return 'ERPNext item request failed (HTTP ${status ?? "network"}).';
    }
    if (error is FormatException) return error.message.toString();
    return 'Unable to search items.';
  }
}
