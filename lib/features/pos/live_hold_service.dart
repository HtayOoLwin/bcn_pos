import 'dart:convert';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import '../auth/auth_session.dart';
import 'live_catalog.dart';
import 'models.dart';
import 'pos_bootstrap.dart';

typedef HeldLine = ({LiveItem item, int qty});

class HeldSale {
  HeldSale({required this.id, required this.created, required this.customer,
    required this.lines, required this.total, this.remark = ''});
  final String id, created, total, remark;
  final Customer customer;
  final List<HeldLine> lines;

  Map<String, dynamic> toMap() => {
    'id': id, 'created': created, 'total': total, 'remark': remark,
    'customer': {
      'code': customer.code, 'name': customer.name, 'phone': customer.phone,
      'currency': customer.currency, 'group': customer.group, 'qr': customer.qr,
    },
    'lines': [for (final row in lines) {
      'item_code': row.item.code, 'item_name': row.item.name,
      'uom': row.item.uom, 'currency': row.item.currency,
      'price_list_rate': row.item.rate, 'actual_qty': row.item.stock,
      'barcode': row.item.barcode, 'qty': row.qty,
    }],
  };

  factory HeldSale.fromMap(Map<String, dynamic> data) {
    final c = Map<String, dynamic>.from(data['customer'] as Map);
    final lines = (data['lines'] as List).map((raw) {
      final row = Map<String, dynamic>.from(raw as Map);
      final item = LiveItem.fromMap(row);
      final qty = row['qty'] as int;
      if (qty <= 0 || item.code.isEmpty || item.uom.isEmpty ||
          item.rate == null || !item.rate!.isFinite || item.rate! < 0) {
        throw const FormatException('Invalid saved cart item');
      }
      return (item: item, qty: qty);
    }).toList();
    if (lines.isEmpty) throw const FormatException('Empty held sale');
    return HeldSale(id: data['id'] as String, created: data['created'] as String,
      total: data['total'] as String, lines: lines,
      remark: data['remark'] is String ? data['remark'] as String : '',
      customer: Customer(c['code'] as String, c['name'] as String,
        c['phone'] as String, c['currency'] as String, c['group'] as String, c['qr'] as String));
  }
}

/// Local, device-specific unpaid carts. A recalled cart remains saved until
/// explicitly discarded or confirmed paid; payment request ID is its ID.
class LiveHoldService {
  LiveHoldService(this.session, this.setup);
  final AuthSession session;
  final PosBootstrap setup;
  final _storage = const FlutterSecureStorage();
  String get _key => 'bcn_pos_holds_v1:${jsonEncode([
    session.client.options.baseUrl, session.user, setup.company, setup.profile,
    setup.warehouse, setup.priceList, setup.currency
  ])}';

  Future<List<HeldSale>> load() async {
    final raw = await _storage.read(key: _key);
    if (raw == null) return [];
    final data = jsonDecode(raw);
    if (data is! List) throw const FormatException('Invalid held sales storage');
    final sales = data.map((row) => HeldSale.fromMap(Map<String, dynamic>.from(row as Map))).toList();
    if (sales.map((sale) => sale.id).toSet().length != sales.length) {
      throw const FormatException('Duplicate held sale IDs');
    }
    return sales;
  }

  Future<void> save(List<HeldSale> sales) async {
    await _storage.write(key: _key, value: jsonEncode(sales.map((s) => s.toMap()).toList()));
  }
}
