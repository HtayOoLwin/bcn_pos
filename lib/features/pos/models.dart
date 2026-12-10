class Item {
  const Item(
    this.code,
    this.name,
    this.barcode,
    this.uom,
    this.cents,
    this.group, [
    this.tracking = '',
  ]);
  final String code, name, barcode, uom, group, tracking;
  final int cents;
}

class Customer {
  const Customer(
    this.code,
    this.name,
    this.phone,
    this.currency,
    this.group,
    this.qr,
  );
  final String code, name, phone, currency, group, qr;
}

class CartLine {
  const CartLine(this.item, this.qty, [this.reference = '']);
  final Item item;
  final int qty;
  final String reference;
  int get amount => item.cents * qty;
  CartLine withQty(int value) => CartLine(item, value, reference);
}

class Basket {
  Basket(Iterable<CartLine> lines, this.customer, this.discount, this.note)
    : lines = List.unmodifiable(lines);
  final List<CartLine> lines;
  final Customer customer;
  final int discount;
  final String note;
  int get total =>
      lines.fold<int>(0, (sum, row) => sum + row.amount) - discount;
}
