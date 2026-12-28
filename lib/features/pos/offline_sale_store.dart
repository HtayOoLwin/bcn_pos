import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:path_provider/path_provider.dart';
import 'package:sqlite3/sqlite3.dart';
import '../auth/auth_session.dart';
import 'pos_bootstrap.dart';

/// Durable outbox. A request ID is never replaced after payment is accepted.
class OfflineSaleStore {
  OfflineSaleStore(this.session, this.setup);
  final AuthSession session;
  final PosBootstrap setup;

  String get _scope => jsonEncode([
    session.client.options.baseUrl, session.user, setup.company, setup.profile,
  ]);

  Future<Database> _open() async {
    final directory = await getApplicationSupportDirectory();
    final folder = Directory('${directory.path}/offline');
    await folder.create(recursive: true);
    final db = sqlite3.open('${folder.path}/sales_v1.sqlite');
    try {
      db.execute('PRAGMA busy_timeout=5000');
      db.execute('PRAGMA journal_mode=WAL');
      db.execute('PRAGMA synchronous=FULL');
      db.execute('CREATE TABLE IF NOT EXISTS offline_sales (scope TEXT NOT NULL, request_id TEXT NOT NULL, opening_entry TEXT NOT NULL, created_at TEXT NOT NULL, payload TEXT NOT NULL, status TEXT NOT NULL, invoice_name TEXT, last_error TEXT, PRIMARY KEY(scope,request_id))');
      db.execute('CREATE TABLE IF NOT EXISTS offline_receipt_config (scope TEXT PRIMARY KEY, payload TEXT NOT NULL)');
      db.execute('CREATE TABLE IF NOT EXISTS offline_receipt_pdf (scope TEXT NOT NULL, request_id TEXT NOT NULL, paper INTEGER NOT NULL, variant TEXT NOT NULL, pdf BLOB NOT NULL, PRIMARY KEY(scope,request_id,paper,variant))');
      return db;
    } catch (_) {
      db.close();
      rethrow;
    }
  }

  Future<Map<String, dynamic>?> readReceiptConfig() async {
    final db = await _open();
    try {
      final rows = db.select('SELECT payload FROM offline_receipt_config WHERE scope=?', [_scope]);
      return rows.isEmpty ? null : Map<String, dynamic>.from(jsonDecode(rows.single['payload'] as String) as Map);
    } finally {
      db.close();
    }
  }

  Future<void> saveReceiptConfig(Map<String, dynamic> data) async {
    if (data['company'] != setup.company || data['pos_profile'] != setup.profile ||
        data['user'] != session.user) {
      throw const FormatException('Receipt configuration scope differs.');
    }
    final db = await _open();
    try {
      db.execute('INSERT OR REPLACE INTO offline_receipt_config(scope,payload) VALUES (?,?)',
        [_scope, jsonEncode(data)]);
    } finally {
      db.close();
    }
  }

  Future<Uint8List?> readReceiptPdf(String id, int paper, String variant) async {
    final db = await _open();
    try {
      final rows = db.select('SELECT pdf FROM offline_receipt_pdf WHERE scope=? AND request_id=? AND paper=? AND variant=?',
        [_scope, id, paper, variant]);
      if (rows.isEmpty) return null;
      final bytes = Uint8List.fromList(rows.single['pdf'] as List<int>);
      if (bytes.length < 5 || ascii.decode(bytes.take(5).toList(), allowInvalid: true) != '%PDF-') {
        throw const FormatException('Invalid archived receipt PDF.');
      }
      return bytes;
    } finally {
      db.close();
    }
  }

  /// Keep the first generated PDF per sale/paper/copy variant. Never replace
  /// an archived receipt or create a PDF for an unsaved payment.
  Future<void> saveReceiptPdf(String id, int paper, String variant, Uint8List pdf) async {
    if (pdf.length < 5 || ascii.decode(pdf.take(5).toList(), allowInvalid: true) != '%PDF-') {
      throw const FormatException('Invalid local receipt PDF.');
    }
    final db = await _open();
    try {
      db.execute('INSERT OR IGNORE INTO offline_receipt_pdf(scope,request_id,paper,variant,pdf) SELECT ?,?,?,?,? WHERE EXISTS (SELECT 1 FROM offline_sales WHERE scope=? AND request_id=?)',
        [_scope, id, paper, variant, pdf, _scope, id]);
    } finally {
      db.close();
    }
  }

  Future<void> enqueue(Map<String, dynamic> payload) async {
    final id = payload['request_id'];
    final opening = setup.openingEntry;
    if (id is! String || id.length != 36 || opening == null ||
        payload['opening_entry'] != opening ||
        payload['pos_profile'] != setup.profile ||
        payload['posting_date'] is! String ||
        payload['posting_time'] is! String ||
        payload['expected_currency'] == null ||
        payload['expected_total'] == null ||
        payload['expected_rate'] == null ||
        payload['expected_snapshot'] == null ||
        payload['tenders'] == null || payload['items'] == null) {
      throw const FormatException('Incomplete offline sale snapshot.');
    }
    final encoded = jsonEncode(payload);
    final db = await _open();
    try {
      db.execute('BEGIN IMMEDIATE');
      try {
        final existing = db.select(
          'SELECT payload FROM offline_sales WHERE scope=? AND request_id=?', [_scope, id]);
        if (existing.isEmpty) {
          db.execute('INSERT INTO offline_sales VALUES (?,?,?,?,?,?,NULL,NULL)',
            [_scope, id, opening, DateTime.now().toUtc().toIso8601String(), encoded, 'Pending']);
        } else if (existing.single['payload'] != encoded) {
          throw const FormatException('Offline request ID already has a different sale.');
        }
        db.execute('COMMIT');
      } catch (_) {
        db.execute('ROLLBACK');
        rethrow;
      }
    } finally {
      db.close();
    }
  }

  /// Includes Pending, Failed and Synced sales. A recorded request must never
  /// be recalled for another payment, even after it leaves the pending queue.
  Future<Set<String>> recordedRequestIds() async {
    final db = await _open();
    try {
      return db.select('SELECT request_id FROM offline_sales WHERE scope=?',
        [_scope]).map((row) => row['request_id'] as String).toSet();
    } finally {
      db.close();
    }
  }

  Future<bool> hasRequest(String id) async {
    final db = await _open();
    try {
      return db.select('SELECT 1 FROM offline_sales WHERE scope=? AND request_id=?',
        [_scope, id]).isNotEmpty;
    } finally {
      db.close();
    }
  }

  Future<List<Map<String, dynamic>>> pending() async {
    final db = await _open();
    try {
      return db.select(
        'SELECT request_id,opening_entry,created_at,payload,status,last_error FROM offline_sales WHERE scope=? AND status<>? ORDER BY created_at,request_id',
        [_scope, 'Synced']).map((row) => Map<String, dynamic>.from(row)).toList();
    } finally {
      db.close();
    }
  }

  /// The most recent durable sale in the current shift, even after sync.
  Future<Map<String, dynamic>?> latestForShift() async {
    final opening = setup.openingEntry;
    if (opening == null) return null;
    final db = await _open();
    try {
      final rows = db.select(
        'SELECT request_id,payload,status,invoice_name FROM offline_sales WHERE scope=? AND opening_entry=? ORDER BY created_at DESC,request_id DESC LIMIT 1',
        [_scope, opening]);
      return rows.isEmpty ? null : Map<String, dynamic>.from(rows.single);
    } finally {
      db.close();
    }
  }

  /// Current-shift history also includes synced receipts, without affecting
  /// the pending-sale count or checkout eligibility.
  Future<List<Map<String, dynamic>>> receiptHistory() async {
    final opening = setup.openingEntry;
    if (opening == null) return [];
    final db = await _open();
    try {
      return db.select(
        'SELECT request_id,payload,status,invoice_name,created_at FROM offline_sales WHERE scope=? AND opening_entry=? ORDER BY created_at DESC,request_id DESC LIMIT 100',
        [_scope, opening]).map((row) => Map<String, dynamic>.from(row)).toList();
    } finally {
      db.close();
    }
  }

  Future<Map<String, dynamic>?> receiptById(String id) async {
    final db = await _open();
    try {
      final rows = db.select(
        'SELECT request_id,payload,status,invoice_name FROM offline_sales WHERE scope=? AND request_id=?',
        [_scope, id]);
      return rows.isEmpty ? null : Map<String, dynamic>.from(rows.single);
    } finally {
      db.close();
    }
  }

  Future<void> markSynced(String id, String invoice) async {
    if (invoice.trim().isEmpty) {
      throw const FormatException('Missing verified ERPNext invoice number.');
    }
    final db = await _open();
    try {
      db.execute('UPDATE offline_sales SET status=?, invoice_name=?, last_error=NULL WHERE scope=? AND request_id=?',
        ['Synced', invoice, _scope, id]);
    } finally {
      db.close();
    }
  }

  Future<void> markFailed(String id, String error) async {
    final db = await _open();
    try {
      db.execute('UPDATE offline_sales SET status=?, last_error=? WHERE scope=? AND request_id=? AND status<>?',
        ['Failed', error, _scope, id, 'Synced']);
    } finally {
      db.close();
    }
  }
}
