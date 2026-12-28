import 'offline_sync_progress.dart';
import 'catalog_text_search.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'package:path_provider/path_provider.dart';
import 'package:sqlite3/sqlite3.dart';
import '../auth/auth_session.dart';
import 'pos_bootstrap.dart';

class LocalCatalog {
  LocalCatalog(this.session, this.setup);
  final AuthSession session;
  final PosBootstrap setup;
  Database? _db;
  String? _dbPath;
  bool _closed = false;
  bool _syncing = false;
  bool _ready = false;
  DateTime? _validUntil;
  int _cachedCount = 0;
  // 0 = pre-translation catalog; 1 = all API rows include the field;
  // -1 = server response did not include it. No sales data is changed.
  int _receiptNamesState = 0;
  bool get receiptNamesCached => ready && _receiptNamesState == 1;
  int get cachedCount => _cachedCount;
  DateTime? get validUntil => _validUntil;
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
    final dbPath = '${folder.path}/catalog_v2.sqlite';
    final db = sqlite3.open(dbPath);
    _dbPath = dbPath;
    _db = db;
    db.execute('PRAGMA journal_mode=WAL');
    db.execute('PRAGMA busy_timeout=5000');
    db.execute('CREATE TABLE IF NOT EXISTS catalog_meta (scope TEXT PRIMARY KEY, generation TEXT NOT NULL, completed_at INTEGER NOT NULL)');
    if (!db.select('PRAGMA table_info(catalog_meta)').any((row) => row['name'] == 'receipt_names_state')) {
      db.execute('ALTER TABLE catalog_meta ADD COLUMN receipt_names_state INTEGER NOT NULL DEFAULT 0');
    }
    db.execute('CREATE TABLE IF NOT EXISTS catalog_items (scope TEXT NOT NULL, generation TEXT NOT NULL, code TEXT NOT NULL, code_key TEXT NOT NULL, name TEXT NOT NULL, name_key TEXT NOT NULL, uom TEXT NOT NULL, currency TEXT NOT NULL, rate TEXT, prices TEXT NOT NULL, PRIMARY KEY(scope,generation,code))');
    // Non-destructive migration: old cached items remain usable; the next
    // complete sync stores the authoritative Khmer display names.
    if (!db.select('PRAGMA table_info(catalog_items)').any((row) => row['name'] == 'name_km')) {
      db.execute("ALTER TABLE catalog_items ADD COLUMN name_km TEXT NOT NULL DEFAULT ''");
    }
    db.execute('CREATE TABLE IF NOT EXISTS catalog_barcodes (scope TEXT NOT NULL, generation TEXT NOT NULL, barcode TEXT NOT NULL, code TEXT NOT NULL, PRIMARY KEY(scope,generation,barcode,code))');
    db.execute('CREATE INDEX IF NOT EXISTS catalog_code_idx ON catalog_items(scope,generation,code_key)');
    db.execute('CREATE INDEX IF NOT EXISTS catalog_name_idx ON catalog_items(scope,generation,name_key)');
    final meta = db.select('SELECT completed_at, receipt_names_state FROM catalog_meta WHERE scope = ?', [_scope]);
    if (meta.isNotEmpty) {
      _receiptNamesState = meta.first['receipt_names_state'] as int;
      _validUntil = DateTime.fromMillisecondsSinceEpoch(meta.first['completed_at'] as int).add(maxAge);
      _cachedCount = db.select('SELECT COUNT(*) AS n FROM catalog_items i JOIN catalog_meta m ON i.scope=m.scope AND i.generation=m.generation WHERE m.scope=?', [_scope]).single['n'] as int;
      _ready = true;
      warmUpBarcode();
    }
    // Build the optional search index from the existing on-disk items. No
    // catalog API call/re-download is needed and the UI isolate stays free.
    try {
      await _prepareTextIndex(dbPath);
    } catch (_) {
      // Optional acceleration: exact and substring search still work.
    }
  }

  String get _scope => jsonEncode([
    session.client.options.baseUrl, session.user, setup.company,
    setup.profile, setup.warehouse, setup.priceList, setup.currency,
    for (final key in (setup.priceLists.keys.toList()..sort()))
      [key, setup.priceLists[key]],
  ]);

  static String key(String value) => value.trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase();

  Future<void> sync(void Function(int count) onProgress, {bool force = false,
      void Function(OfflineSyncProgress progress)? onScanProgress}) async {
    if (_closed || _syncing) return;
    _syncing = true;
    String? generation;
    try {
      await open();
      if (_closed || _db == null || (ready && !force && _receiptNamesState != 0)) return;
      final db = _db!;
      generation = DateTime.now().microsecondsSinceEpoch.toString();
      final started = DateTime.now();
      String after = '';
      int count = 0;
      int? total;
      int pages = 0;
      bool done = false;
      bool hasReceiptNamesField = true;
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
        final reportedTotal = data['total_items'];
        if (pages == 0 && reportedTotal is int && reportedTotal >= 0) {
          total = reportedTotal;
        }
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
            if (raw['item_name_km'] is! String) hasReceiptNamesField = false;
            final code = raw['item_code'] as String;
            final name = raw['item_name'] as String;
            final rate = raw['price_list_rate'];
            db.execute('INSERT INTO catalog_items(scope,generation,code,code_key,name,name_key,uom,currency,rate,prices,name_km) VALUES (?,?,?,?,?,?,?,?,?,?,?)', [
              _scope, generation, code, key(code), name, key(name),
              raw['uom'], raw['currency'], rate?.toString(),
              jsonEncode(raw['prices'] is Map ? raw['prices'] : {}),
              raw['item_name_km'] is String ? raw['item_name_km'] : '',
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
        pages++;
        onScanProgress?.call(OfflineSyncProgress(
          processed: count, total: total, pages: pages));
        await Future<void>.delayed(Duration.zero);
      }
      if (_closed) return;
      db.execute('BEGIN');
      try {
        db.execute('INSERT OR REPLACE INTO catalog_meta(scope,generation,completed_at,receipt_names_state) VALUES (?,?,?,?)',
          [_scope, generation, started.millisecondsSinceEpoch, hasReceiptNamesField ? 1 : -1]);
        db.execute('DELETE FROM catalog_items WHERE scope=? AND generation<>?', [_scope,generation]);
        db.execute('DELETE FROM catalog_barcodes WHERE scope=? AND generation<>?', [_scope,generation]);
        db.execute('COMMIT');
      } catch (_) {
        db.execute('ROLLBACK');
        rethrow;
      }
      _ready = true;
      _validUntil = started.add(maxAge);
      _cachedCount = count;
      _receiptNamesState = hasReceiptNamesField ? 1 : -1;
      warmUpBarcode();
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

  // Warm only the indexed barcode path; never preload the entire catalog.
  void warmUpBarcode() {
    final db = _db;
    if (!ready || db == null) return;
    try {
      final sample = db.select(
        'SELECT b.barcode FROM catalog_meta m JOIN catalog_barcodes b ON b.scope=m.scope AND b.generation=m.generation WHERE m.scope=? LIMIT 1',
        [_scope],
      );
      if (sample.isNotEmpty) lookupBarcode(sample.first['barcode'] as String);
    } catch (_) {
      // A failed warm-up must not prevent selling or syncing.
    }
  }

  List<Map<String, Object?>> lookupBarcode(String barcode) {
    final db = _db;
    final term = barcode.trim();
    if (!ready || db == null || term.isEmpty) return [];
    // Use the composite primary key on (scope, generation, barcode, code).
    // Two matches are sufficient to detect ambiguity; never choose one blindly.
    final meta = db.select('SELECT generation FROM catalog_meta WHERE scope=?', [_scope]);
    if (meta.isEmpty) return [];
    final generation = meta.first['generation'];
    final matches = db.select(
      'SELECT code FROM catalog_barcodes WHERE scope=? AND generation=? AND barcode=? LIMIT 2',
      [_scope, generation, term],
    );
    final result = <Map<String, Object?>>[];
    for (final match in matches) {
      final rows = db.select(
        'SELECT code, name, name_km, uom, currency, rate, prices FROM catalog_items WHERE scope=? AND generation=? AND code=? LIMIT 1',
        [_scope, generation, match['code']],
      );
      if (rows.isNotEmpty) {
        final row = rows.first;
        result.add({
          'item_code': row['code'], 'item_name': row['name'], 'item_name_km': row['name_km'],
          'uom': row['uom'], 'currency': row['currency'],
          'price_list_rate': row['rate'], 'barcode': term,
          'prices': jsonDecode(row['prices'] as String),
        });
      }
    }
    return result;
  }

  /// Exact item identity for archived receipt names; never use a fuzzy
  /// match (another item's name can equal this code).
  Map<String, Object?>? lookupReceiptName(String code) {
    final db = _db;
    if (!ready || db == null || code.isEmpty) return null;
    final rows = db.select(
      'SELECT i.code, i.name, i.name_km FROM catalog_meta m JOIN catalog_items i ON i.scope=m.scope AND i.generation=m.generation WHERE m.scope=? AND i.code=? LIMIT 1',
      [_scope, code],
    );
    return rows.isEmpty ? null : Map<String, Object?>.from(rows.single);
  }

  List<Map<String, Object?>> lookup(String term, {bool prefix = false, int offset = 0}) {
    final db = _db;
    if (!ready || db == null) return [];
    return _lookupCatalog(db, _scope, term, prefix: prefix, offset: offset);
  }

  Future<List<Map<String, Object?>>> searchAsync(String term, {int offset = 0}) async {
    final path = _dbPath;
    if (!ready || path == null) return [];
    // A substring scan (including short terms without a trigram index) must
    // never block the barcode scanner or UI thread.
    return _backgroundSearch(path, _scope, term, offset);
  }

  Future<List<Map<String, Object?>>> suggestionsAsync(String term) async {
    if (term.trim().isEmpty) return [];
    return searchAsync(term);
  }

  void close() {
    _closed = true;
    _db?.close();
    _db = null;
  }
}

List<Map<String, Object?>> _lookupCatalog(Database db, String scope, String term, {bool prefix = false, int offset = 0}) {
    if (!prefix && term.trim().isEmpty) return [];
    final meta = db.select('SELECT generation FROM catalog_meta WHERE scope=?', [scope]);
    if (meta.isEmpty) return [];
    final generation = meta.first['generation'];
    final normalized = LocalCatalog.key(term);
    final List<Row> results;
    if (prefix) {
      // The former prefix-only search now matches any part of Item Code/Name.
      results = CatalogTextSearch.find(db, scope, generation as String, normalized,
        offset: offset);
    } else {
      // Separate bounded index probes avoid the compound UNION planner
      // choosing a full catalog scan, especially for a missing barcode.
      final byCode = db.select(
        'SELECT * FROM catalog_items INDEXED BY catalog_code_idx WHERE scope=? AND generation=? AND code_key=? LIMIT 2',
        [scope, generation, normalized],
      );
      final byName = db.select(
        'SELECT * FROM catalog_items INDEXED BY catalog_name_idx WHERE scope=? AND generation=? AND name_key=? LIMIT 2',
        [scope, generation, normalized],
      );
      final unique = <String, Row>{};
      for (final row in byCode.followedBy(byName)) {
        unique[row['code'] as String] = row;
      }
      if (unique.length < 2) {
        final barcodes = db.select(
          'SELECT code FROM catalog_barcodes WHERE scope=? AND generation=? AND barcode=? LIMIT 2',
          [scope, generation, term.trim()],
        );
        for (final barcode in barcodes) {
          final rows = db.select(
            'SELECT * FROM catalog_items WHERE scope=? AND generation=? AND code=? LIMIT 1',
            [scope, generation, barcode['code']],
          );
          for (final row in rows) {
            unique[row['code'] as String] = row;
          }
        }
      }
      results = unique.values.take(2).toList();
    }
    return results.map((row) => <String,Object?>{
      'item_code': row['code'],
      'item_name': row['name'], 'item_name_km': row['name_km'],
      'uom': row['uom'],
      'currency': row['currency'],
      'price_list_rate': row['rate'],
      'prices': jsonDecode(row['prices'] as String),
      if (!prefix && db.select(
        'SELECT 1 FROM catalog_barcodes WHERE scope=? AND generation=? AND barcode=? AND code=?',
        [scope,generation,term.trim(),row['code']],
      ).isNotEmpty) 'barcode': term.trim(),
    }).toList();
  }


Future<void> _prepareTextIndex(String path) => Isolate.run(() {
  final db = sqlite3.open(path);
  try {
    db.execute('PRAGMA busy_timeout=5000');
    CatalogTextSearch.install(db);
  } finally {
    db.close();
  }
});

Future<List<Map<String, Object?>>> _backgroundSearch(String path, String scope, String term, int offset) =>
    Isolate.run(() {
      final db = sqlite3.open(path, mode: OpenMode.readOnly);
      try {
        db.execute('PRAGMA busy_timeout=1000');
        db.execute('BEGIN');
        try {
          final rows = _lookupCatalog(db, scope, term, prefix: true, offset: offset);
          db.execute('COMMIT');
          return rows;
        } catch (_) {
          db.execute('ROLLBACK');
          rethrow;
        }
      } finally {
        db.close();
      }
    });
