import 'dart:convert';
import 'package:intl/intl.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import '../auth/auth_session.dart';
import 'live_catalog.dart';
import 'models.dart';
import 'pos_bootstrap.dart';

typedef HeldLine = ({LiveItem item, int qty});

class HeldSale {
  HeldSale({required this.id, required this.created, required this.customer,
    required this.lines, required this.total, this.remark = '', this.number = '', this.totalCurrency = '',
    this.offlineRecallSafe = false});
  final String id, created, total, remark, number, totalCurrency;
  // Legacy holds and any hold with an attempted online checkout require
  // a fresh server status check before offline recall/payment is allowed.
  final bool offlineRecallSafe;
  String get displayNumber => number.isNotEmpty ? number :
      'HOLD-${id.substring(0, id.length < 8 ? id.length : 8).toUpperCase()}';

  HeldSale withNumber(String value) => HeldSale(id: id, created: created,
    customer: customer, lines: lines, total: total, remark: remark, number: value,
    totalCurrency: totalCurrency, offlineRecallSafe: offlineRecallSafe);

  HeldSale withOfflineRecallSafe(bool value) => HeldSale(id: id, created: created,
    customer: customer, lines: lines, total: total, remark: remark, number: number,
    totalCurrency: totalCurrency, offlineRecallSafe: value);
  final Customer customer;
  final List<HeldLine> lines;

  Map<String, dynamic> toMap() => {
    'id': id, 'created': created, 'total': total, 'total_currency': totalCurrency, 'remark': remark, 'number': number,
    'offline_recall_safe': offlineRecallSafe,
    'customer': {
      'code': customer.code, 'name': customer.name, 'phone': customer.phone,
      'currency': customer.currency, 'group': customer.group, 'qr': customer.qr,
    },
    'lines': [for (final row in lines) {
      'item_code': row.item.code, 'item_name': row.item.name,
      'uom': row.item.uom, 'currency': row.item.currency,
      'price_list_rate': row.item.rate, 'actual_qty': row.item.stock,
      'prices': row.item.prices,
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
      totalCurrency: data['total_currency']?.toString() ?? '',
      offlineRecallSafe: data['offline_recall_safe'] == true,
      remark: data['remark'] is String ? data['remark'] as String : '',
      number: data['number'] is String ? data['number'] as String : '',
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

  // A separate persistent counter survives cancellation and payment.
  // Scope matches the local held-cart store; UUID remains the payment key.
  Future<String> nextNumber(DateTime date, List<HeldSale> sales) async {
    final day = DateFormat('yyMMdd', 'en_US').format(date.toLocal());
    final prefix = 'HOLD-$day';
    final counterKey = '$_key:sequence:$day';
    final raw = await _storage.read(key: counterKey);
    var high = raw == null ? 0 : int.parse(raw);
    if (high < 0) throw const FormatException('Invalid hold sequence');
    for (final sale in sales) {
      if (!sale.number.startsWith(prefix)) continue;
      final n = int.tryParse(sale.number.substring(prefix.length));
      if (n != null && n > high) high = n;
    }
    final next = high + 1;
    await _storage.write(key: counterKey, value: next.toString());
    return '$prefix${next.toString().padLeft(3, '0')}';
  }

  Future<List<HeldSale>> load() async {
    final raw = await _storage.read(key: _key);
    if (raw == null) return [];
    final data = jsonDecode(raw);
    if (data is! List) throw const FormatException('Invalid held sales storage');
    final sales = data.map((row) => HeldSale.fromMap(Map<String, dynamic>.from(row as Map))).toList();
    if (sales.map((sale) => sale.id).toSet().length != sales.length) {
      throw const FormatException('Duplicate held sale IDs');
    }
    // Migrate existing active holds in creation order without changing UUIDs.
    final ordered = List<HeldSale>.of(sales)..sort((a, b) => a.created.compareTo(b.created));
    var changed = false;
    for (final sale in ordered) {
      if (sale.number.isNotEmpty) continue;
      final date = DateTime.tryParse(sale.created) ?? DateTime.now();
      final number = await nextNumber(date, sales);
      sales[sales.indexOf(sale)] = sale.withNumber(number);
      changed = true;
    }
    if (changed) await save(sales);
    return sales;
  }

  Future<void> save(List<HeldSale> sales) async {
    await _storage.write(key: _key, value: jsonEncode(sales.map((s) => s.toMap()).toList()));
  }
}
