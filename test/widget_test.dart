import 'package:flutter_test/flutter_test.dart';
import 'package:bcn_pos/features/pos/catalog.dart';
import 'package:bcn_pos/features/pos/controller.dart';

void main() {
  test('Repeat scan increments quantity and moves item to top', () {
    final catalog = DemoCatalog();
    final pos = PosController(catalog);
    pos.add(catalog.items[0]);
    pos.add(catalog.items[1]);
    pos.add(catalog.items[0]);
    expect(pos.lines.first.item.code, catalog.items[0].code);
    expect(pos.lines.first.qty, 2);
    expect(pos.total, 950);
    pos.dispose();
  });
  test('Hold and recall preserve totals', () {
    final catalog = DemoCatalog();
    final pos = PosController(catalog);
    pos.add(catalog.items.first);
    pos.setDiscount(5);
    pos.hold('test');
    expect(pos.lines, isEmpty);
    expect(pos.recall(0), isTrue);
    expect(pos.total, 70);
    pos.dispose();
  });
}
