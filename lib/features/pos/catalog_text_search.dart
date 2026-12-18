import 'package:sqlite3/sqlite3.dart';

/// Offline text search: ERPNext-style substring matching, scoped to the
/// completed catalog generation. Barcode lookup remains a separate exact path.
class CatalogTextSearch {
  static const _index = 'catalog_text_fts_v1';

  /// Optional acceleration for SQLite builds with the FTS5 trigram tokenizer.
  /// The original catalog is the source of truth and needs no re-download.
  /// The caller should run this migration on a background isolate.
  static bool install(Database db) {
    try {
      db.execute('BEGIN IMMEDIATE');
      try {
        final exists = db.select(
          'SELECT 1 FROM sqlite_master WHERE type = ? AND name = ?',
          ['table', _index],
        ).isNotEmpty;
        db.execute("""
          CREATE VIRTUAL TABLE IF NOT EXISTS catalog_text_fts_v1
          USING fts5(code_key, name_key, content='catalog_items',
            content_rowid='rowid', tokenize='trigram')
          """);
        db.execute("""
          CREATE TRIGGER IF NOT EXISTS catalog_text_fts_v1_insert
          AFTER INSERT ON catalog_items BEGIN
            INSERT INTO catalog_text_fts_v1(rowid, code_key, name_key)
              VALUES (new.rowid, new.code_key, new.name_key);
          END
          """);
        db.execute("""
          CREATE TRIGGER IF NOT EXISTS catalog_text_fts_v1_delete
          AFTER DELETE ON catalog_items BEGIN
            INSERT INTO catalog_text_fts_v1(catalog_text_fts_v1, rowid, code_key, name_key)
              VALUES ('delete', old.rowid, old.code_key, old.name_key);
          END
          """);
        db.execute("""
          CREATE TRIGGER IF NOT EXISTS catalog_text_fts_v1_update
          AFTER UPDATE OF code_key, name_key ON catalog_items BEGIN
            INSERT INTO catalog_text_fts_v1(catalog_text_fts_v1, rowid, code_key, name_key)
              VALUES ('delete', old.rowid, old.code_key, old.name_key);
            INSERT INTO catalog_text_fts_v1(rowid, code_key, name_key)
              VALUES (new.rowid, new.code_key, new.name_key);
          END
          """);
        if (!exists) {
          db.execute("INSERT INTO catalog_text_fts_v1(catalog_text_fts_v1) VALUES ('rebuild')");
        }
        db.execute('COMMIT');
        return true;
      } catch (_) {
        db.execute('ROLLBACK');
        rethrow;
      }
    } on SqliteException {
      // Unsupported tokenizer/extension or temporary lock: search still works
      // with the literal substring query, without corrupting the catalog.
      return false;
    }
  }

  /// Parameterized literal substring filtering; '%' and '_' are not interpreted
  /// as SQL wildcards. Return stable item-code order with real OFFSET pagination.
  static List<Row> find(Database db, String scope, String generation,
      String normalized, {int offset = 0, int limit = 15}) {
    if (offset < 0 || limit <= 0) return [];
    if (normalized.isEmpty) {
      return db.select(
        'SELECT * FROM catalog_items WHERE scope=? AND generation=? '
        'ORDER BY code LIMIT ? OFFSET ?',
        [scope, generation, limit, offset],
      );
    }
    if (normalized.runes.length >= 3) {
      try {
        final phrase = '"${normalized.replaceAll('"', '""')}"';
        return db.select(
          'SELECT i.* FROM catalog_text_fts_v1 '
          'JOIN catalog_items i ON i.rowid=catalog_text_fts_v1.rowid '
          'WHERE catalog_text_fts_v1 MATCH ? AND i.scope=? AND i.generation=? '
          'AND (instr(i.code_key, ?) > 0 OR instr(i.name_key, ?) > 0) '
          'ORDER BY i.code LIMIT ? OFFSET ?',
          [phrase, scope, generation, normalized, normalized, limit, offset],
        );
      } on SqliteException {
        // FTS5 is optional. Fall back to the same exact substring semantics.
      }
    }
    // Short search terms cannot use a trigram index. This fallback runs in a
    // read-only worker isolate for search results and suggestions.
    return db.select(
      'SELECT * FROM catalog_items WHERE scope=? AND generation=? '
      'AND (instr(code_key, ?) > 0 OR instr(name_key, ?) > 0) '
      'ORDER BY code LIMIT ? OFFSET ?',
      [scope, generation, normalized, normalized, limit, offset],
    );
  }
}
