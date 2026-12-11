import 'dart:convert';
import 'dart:io';
import 'package:path_provider/path_provider.dart';
import 'package:sqlite3/sqlite3.dart';
import '../auth/auth_session.dart';
import 'pos_bootstrap.dart';

class LocalCatalog {
  LocalCatalog(this.session, this.setup);
  final AuthSession session;
  final PosBootstrap setup;
  Database? _db;
  bool _closed = false;
  bool _syncing = false;
  bool _ready = false;
  DateTime? _validUntil;
  static const maxAge = Duration(hours: 24);

  bool get ready => _ready && !_closed &&
      (_validUntil?.isAfter(DateTime.now()) ?? false);

  Future<void> open() async {
    if (_closed || _db != null) return;
    final directory = await getApplicationSupportDirectory();
    if (_closed) return;
    final folder = Directory('${directory.path}/catalog');
    await folder.create(recursive: true);
    if (_closed) return;
    final db = sqlite3.open('${folder.path}/catalog_v1.sqlite');
    _db = db;
    db.execute('PRAGMA journal_mode=WAL');
    db.execute('CREATE TABLE IF NOT EXISTS catalog_meta (scope TEXT PRIMARY KEY, generation TEXT NOT NULL, completed_at INTEGER NOT NULL)');
    db.execute('CREATE TABLE IF NOT EXISTS catalog_items (scope TEXT NOT NULL, generation TEXT NOT NULL, code TEXT NOT NULL, code_key TEXT NOT NULL, name TEXT NOT NULL, name_key TEXT NOT NULL, uom TEXT NOT NULL, currency TEXT NOT NULL, rate TEXT, PRIMARY KEY(scope,generation,code))');
    db.execute('CREATE TABLE IF NOT EXISTS catalog_barcodes (scope TEXT NOT NULL, generation TEXT NOT NULL, barcode TEXT NOT NULL, code TEXT NOT NULL, PRIMARY KEY(scope,generation,barcode,code))');
    db.execute('CREATE INDEX IF NOT EXISTS catalog_code_idx ON catalog_items(scope,generation,code_key)');
    db.execute('CREATE INDEX IF NOT EXISTS catalog_name_idx ON catalog_items(scope,generation,name_key)');
    final meta = db.select('SELECT completed_at FROM catalog_meta WHERE scope = ?', [_scope]);
    if (meta.isNotEmpty) {
      _validUntil = DateTime.fromMillisecondsSinceEpoch(meta.first['completed_at'] as int).add(maxAge);
      _ready = true;
    }
  }

  String get _scope => jsonEncode([
    session.client.options.baseUrl, session.user, setup.company,
    setup.profile, setup.warehouse, setup.priceList, setup.currency,
  ]);

  static String key(String value) => value.trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase();

  Future<void> sync(void Function(int count) onProgress, {bool force = false}) async {
    if (_closed || _syncing) return;
    _syncing = true;
    String? generation;
    try {
      await open();
      if (_closed || _db == null || (ready && !force)) return;
      final db = _db!;
      generation = DateTime.now().microsecondsSinceEpoch.toString();
      final started = DateTime.now();
      String after = '';
      int count = 0;
      bool done = false;
      while (!done && !_closed) {
        final response = await session.client.get<Map<String, dynamic>>(
          'api/method/bcn_pos_sync_items',
          queryParameters: {'pos_profile': setup.profile, 'after': after, 'page_size': 500},
        );
        if (_closed) return;
        final data = response.data?['message'];
        if (data is! Map || data['pos_profile'] != setup.profile ||
            data['price_list'] != setup.priceList || data['warehouse'] != setup.warehouse ||
            data['currency'] != setup.currency || data['rows'] is! List ||
            data['done'] is! bool || data['next_after'] is! String) {
          throw const FormatException('Invalid catalog sync response.');
        }
        final rows = data['rows'] as List;
        done = data['done'] as bool;
        final next = data['next_after'] as String;
        if (!done && (next == after || rows.isEmpty)) {
          throw const FormatException('Catalog cursor did not advance.');
        }
        db.execute('BEGIN');
        try {
          for (final raw in rows) {
            if (raw is! Map || raw['item_code'] is! String ||
                raw['item_name'] is! String || raw['uom'] is! String ||
                raw['currency'] != setup.currency || raw['barcodes'] is! List) {
              throw const FormatException('Invalid catalog item.');
            }
            final code = raw['item_code'] as String;
            final name = raw['item_name'] as String;
            final rate = raw['price_list_rate'];
            db.execute('INSERT INTO catalog_items VALUES (?,?,?,?,?,?,?,?,?)', [
              _scope, generation, code, key(code), name, key(name),
              raw['uom'], raw['currency'], rate?.toString(),
            ]);
            for (final barcode in (raw['barcodes'] as List).whereType<String>()) {
              db.execute('INSERT OR IGNORE INTO catalog_barcodes VALUES (?,?,?,?)',
                [_scope, generation, barcode.trim(), code]);
            }
          }
          db.execute('COMMIT');
        } catch (_) {
          db.execute('ROLLBACK');
          rethrow;
        }
        count += rows.length;
        after = next;
        onProgress(count);
        await Future<void>.delayed(Duration.zero);
      }
      if (_closed) return;
      db.execute('BEGIN');
      try {
        db.execute('INSERT OR REPLACE INTO catalog_meta VALUES (?,?,?)',
          [_scope, generation, started.millisecondsSinceEpoch]);
        db.execute('DELETE FROM catalog_items WHERE scope=? AND generation<>?', [_scope,generation]);
        db.execute('DELETE FROM catalog_barcodes WHERE scope=? AND generation<>?', [_scope,generation]);
        db.execute('COMMIT');
      } catch (_) {
        db.execute('ROLLBACK');
        rethrow;
      }
      _ready = true;
      _validUntil = started.add(maxAge);
    } catch (_) {
      final db = _db;
      if (!_closed && db != null && generation != null) {
        db.execute('DELETE FROM catalog_items WHERE scope=? AND generation=?', [_scope,generation]);
        db.execute('DELETE FROM catalog_barcodes WHERE scope=? AND generation=?', [_scope,generation]);
      }
      rethrow;
    } finally {
      _syncing = false;
    }
  }

  List<Map<String, Object?>> lookup(String term, {bool prefix = false, int offset = 0}) {
    final db = _db;
    if (!ready || db == null || term.trim().isEmpty) return [];
    final meta = db.select('SELECT generation FROM catalog_meta WHERE scope=?', [_scope]);
    if (meta.isEmpty) return [];
    final generation = meta.first['generation'];
    final normalized = key(term);
    final upper = '$normalized\u{10ffff}';
    final results = prefix
        ? db.select(
            'SELECT * FROM (SELECT * FROM catalog_items WHERE scope=? AND generation=? AND name_key>=? AND name_key<? UNION SELECT * FROM catalog_items WHERE scope=? AND generation=? AND code_key>=? AND code_key<?) ORDER BY name_key LIMIT 15 OFFSET ?',
            [_scope,generation,normalized,upper,_scope,generation,normalized,upper,offset],
          )
        : db.select(
            'SELECT * FROM catalog_items WHERE scope=? AND generation=? AND code_key=? UNION SELECT * FROM catalog_items WHERE scope=? AND generation=? AND name_key=? UNION SELECT i.* FROM catalog_barcodes b JOIN catalog_items i ON i.scope=b.scope AND i.generation=b.generation AND i.code=b.code WHERE b.scope=? AND b.generation=? AND b.barcode=? LIMIT 2',
            [_scope,generation,normalized,_scope,generation,normalized,_scope,generation,term.trim()],
          );
    return results.map((row) => <String,Object?>{
      'item_code': row['code'],
      'item_name': row['name'],
      'uom': row['uom'],
      'currency': row['currency'],
      'price_list_rate': row['rate'],
      if (!prefix && db.select(
        'SELECT 1 FROM catalog_barcodes WHERE scope=? AND generation=? AND barcode=? AND code=?',
        [_scope,generation,term.trim(),row['code']],
      ).isNotEmpty) 'barcode': term.trim(),
    }).toList();
  }

  void close() {
    _closed = true;
    _db?.dispose();
    _db = null;
  }
}
