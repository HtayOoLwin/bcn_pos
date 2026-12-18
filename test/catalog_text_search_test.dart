import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:bcn_pos/features/pos/catalog_text_search.dart';

void main() {
  late Database db;
  setUp(() {
    db = sqlite3.openInMemory();
    db.execute('CREATE TABLE catalog_items (scope TEXT, generation TEXT, '
      'code TEXT, code_key TEXT, name_key TEXT, PRIMARY KEY(scope,generation,code))');
    db.execute("INSERT INTO catalog_items VALUES ('a','g','AA-01','aa-01','coca cola 330ml')");
    db.execute("INSERT INTO catalog_items VALUES ('a','g','BB-02','bb-02','pepsi cola 500ml')");
    db.execute("INSERT INTO catalog_items VALUES ('a','old','CC','cc','cola')");
    db.execute("INSERT INTO catalog_items VALUES ('b','g','DD','dd','cola')");
    db.execute("INSERT INTO catalog_items VALUES ('a','g','EE','ee','100% sugar_free')");
  });
  tearDown(() => db.close());

  List<String> codes(String term, {int offset = 0, int limit = 15}) =>
      CatalogTextSearch.find(db, 'a', 'g', term, offset: offset, limit: limit)
          .map((row) => row['code'] as String).toList();

  test('substring fallback handles item code/name, literals, scope and pagination', () {
    expect(codes('cola'), ['AA-01', 'BB-02']);
    expect(codes('330ml'), ['AA-01']);
    expect(codes('01'), ['AA-01']);
    expect(codes('sugar_'), ['EE']);
    expect(codes('%'), ['EE']);
    expect(codes('cola', limit: 1, offset: 1), ['BB-02']);
    expect(codes(''), ['AA-01', 'BB-02', 'EE']);
    expect(codes('absent'), isEmpty);
  });

  test('optional FTS5 covers existing catalog and subsequent inserts, updates, deletes', () {
    final available = CatalogTextSearch.install(db);
    expect(codes('cola'), ['AA-01', 'BB-02']);
    expect(codes('330ml'), ['AA-01']);
    expect(codes('01'), ['AA-01']);
    expect(codes('sugar_'), ['EE']);
    db.execute("INSERT INTO catalog_items VALUES ('a','g','FF','ff','cola fresh')");
    expect(codes('cola'), ['AA-01', 'BB-02', 'FF']);
    db.execute("UPDATE catalog_items SET name_key='apple juice' WHERE code='FF'");
    expect(codes('cola'), ['AA-01', 'BB-02']);
    expect(codes('juice'), ['FF']);
    db.execute("DELETE FROM catalog_items WHERE code='AA-01'");
    expect(codes('cola'), ['BB-02']);
    if (available) {
      expect(CatalogTextSearch.install(db), isTrue);
      expect(codes('juice'), ['FF']);
    }
  });
}
