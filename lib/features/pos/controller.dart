import 'dart:math' as math;
import 'package:flutter/foundation.dart';
import 'models.dart';
import 'catalog.dart';

class PosController extends ChangeNotifier {
  PosController(this.catalog) : customer = catalog.customers.first;
  final Catalog catalog;
  final List<CartLine> _lines = [];
  final List<Basket> held = [], history = [];
  List<CartLine> get lines => List.unmodifiable(_lines);
  Customer customer;
  int discount = 0, selected = -1, page = 0, pageSize = 5;
  int get subtotal => _lines.fold(0, (sum, row) => sum + row.amount);
  int get total => subtotal - discount;
  int get qty => _lines.fold(0, (sum, row) => sum + row.qty);
  int get pages => math.max(1, (_lines.length / pageSize).ceil());
  void changed() {
    discount = discount.clamp(0, subtotal).toInt();
    page = page.clamp(0, pages - 1).toInt();
    notifyListeners();
  }

  bool add(Item item, [String ref = '']) {
    if (item.tracking.isNotEmpty && ref.isEmpty) return false;
    if (item.tracking == 'serial' &&
        [
          ..._lines,
          for (final basket in [...held, ...history]) ...basket.lines,
        ].any((r) => r.reference == ref)) {
      return false;
    }
    final i = _lines.indexWhere(
      (r) => r.item.code == item.code && r.reference == ref,
    );
    final row = i < 0 ? CartLine(item, 1, ref) : _lines.removeAt(i);
    _lines.insert(0, i < 0 ? row : row.withQty(row.qty + 1));
    selected = 0;
    page = 0;
    changed();
    return true;
  }

  void select(int i) {
    selected = i;
    changed();
  }

  void setQty(int i, int qty) {
    if (i < 0 || i >= _lines.length) return;
    if (qty <= 0) {
      _lines.removeAt(i);
      selected = -1;
    } else {
      final row = _lines[i];
      _lines[i] = row.withQty(row.item.tracking == 'serial' ? 1 : qty);
      selected = i;
    }
    changed();
  }

  void setCustomer(Customer value) {
    customer = value;
    changed();
  }

  void setDiscount(int value) {
    discount = value;
    changed();
  }

  void setPage(int value) {
    page = value;
    changed();
  }

  void setPageSize(int value) {
    pageSize = value;
    page = 0;
    changed();
  }

  void clear() {
    _lines.clear();
    customer = catalog.customers.first;
    discount = 0;
    selected = -1;
    page = 0;
    changed();
  }

  void hold(String note) {
    if (_lines.isEmpty) return;
    held.add(Basket(_lines, customer, discount, note));
    clear();
  }

  bool recall(int index) {
    if (_lines.isNotEmpty) return false;
    final basket = held.removeAt(index);
    _lines.addAll(basket.lines);
    customer = basket.customer;
    discount = basket.discount;
    changed();
    return true;
  }

  Basket complete() {
    final basket = Basket(
      _lines,
      customer,
      discount,
      'Demo sale ${history.length + 1}',
    );
    history.add(basket);
    clear();
    return basket;
  }
}
