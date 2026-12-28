import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import '../printer/printer_service.dart';

import '../auth/auth_session.dart';

class LivePaymentService {
  LivePaymentService(this.session, this.profile);
  final AuthSession session;
  final String profile;
  final _storage = const FlutterSecureStorage();

  // Keep an unresolved request across application restarts. Never create a
  // second request for an uncertain payment on the same site/user/profile.
  String get _key => 'bcn_pos_pending_payment:${session.client.options.baseUrl}:${session.user}:$profile';

  Future<Map<String, dynamic>?> pending() async {
    final raw = await _storage.read(key: _key);
    if (raw == null) return null;
    final data = jsonDecode(raw);
    if (data is! Map<String, dynamic> || data['request_id'] is! String ||
        data['pos_profile'] != profile) {
      throw const FormatException('Invalid local pending payment. Contact administrator.');
    }
    return data;
  }

  Future<void> _clear() async {
    await _storage.delete(key: _key);
  }

  Future<Map<String, dynamic>> _request(Map<String, dynamic> payload, String action) async {
    final response = await session.client.post<Map<String, dynamic>>(
      'api/method/bcn_pos_complete_payment',
      data: {...payload, 'action': action},
      options: Options(contentType: Headers.jsonContentType),
    );
    final raw = response.data?['message'];
    if (raw is! Map || raw['request_id'] != payload['request_id']) {
      throw const FormatException('Unverified payment response. Check the pending payment.');
    }
    final result = Map<String, dynamic>.from(raw);
    if (result['status'] == 'Submitted' &&
        (result['name'] is! String || (result['name'] as String).isEmpty)) {
      throw const FormatException('Missing invoice number. Check the pending payment.');
    }
    return result;
  }

  Future<Map<String, dynamic>> _accepted(Map<String, dynamic> result) async {
    if (result['status'] != 'Submitted') {
      throw const FormatException('Payment not confirmed. Review the pending request in ERPNext.');
    }
    // A storage failure after submission must not turn a successful sale into
    // a new payment attempt. Any surviving request remains idempotent.
    try {
      await _clear();
    } catch (_) {
      // The next recovery will retrieve the same submitted invoice.
    }
    return result;
  }

  Future<Map<String, dynamic>> submit(Map<String, dynamic> payload) async {
    if (await pending() != null) {
      throw const FormatException('Resolve the previous payment first.');
    }
    await _storage.write(key: _key, value: jsonEncode(payload));
    try {
      return await _accepted(await _request(payload, 'complete'));
    } on DioException catch (error) {
      // Check whether the server actually submitted the document before
      // exposing a failed payment to the cashier.
      Map<String, dynamic>? status;
      try {
        status = await _request(payload, 'status');
      } catch (_) {
        // Unknown network state: retain the same request ID.
      }
      if (status != null && status['status'] == 'Submitted') return _accepted(status);
      final code = error.response?.statusCode;
      final rejected = code == 401 || code == 403 || code == 404 ||
          code == 417 || code == 422;
      // For a first request with a definite ERPNext rejection, permit a
      // corrected payment if no invoice exists. Never do this on retry.
      if (rejected && status?['status'] == 'Missing') {
        await _clear();
      }
      rethrow;
    }
  }

  Future<Map<String, dynamic>> checkStatus(Map<String, dynamic> payload) =>
      _request(payload, 'status');

  Future<Map<String, dynamic>> resume(Map<String, dynamic> payload, {bool allowRetry = true}) async {
    final status = await _request(payload, 'status');
    if (status['status'] == 'Submitted') return _accepted(status);
    if (status['status'] != 'Missing' || !allowRetry) {
      throw const FormatException('Existing invoice needs administrator review.');
    }
    // The cashier explicitly chose to retry. Reuse the exact original request.
    return _accepted(await _request(payload, 'complete'));
  }

  Future<bool> printReceipt(Map<String, dynamic> receipt) async {
    final name = receipt['name'] as String;
    final response = await session.client.get<List<int>>(
      'api/method/frappe.utils.print_format.download_pdf',
      queryParameters: {
        'doctype': 'POS Invoice',
        'name': name,
        'format': receipt['print_format'] ?? 'Standard',
      },
      options: Options(responseType: ResponseType.bytes),
    );
    final data = response.data;
    if (data == null || data.length < 5 ||
        ascii.decode(data.take(5).toList(), allowInvalid: true) != '%PDF-') {
      throw const FormatException('ERPNext did not return a receipt PDF.');
    }
    final bytes = Uint8List.fromList(data);
    return ReceiptPrinterService.printPdf(bytes, name, await ReceiptPrinterSettings.load());
  }

  static String? _shortServerMessage(Object? value) {
    if (value is! String) return null;
    final clean = value.replaceAll(RegExp(r'<[^>]+>'), '')
        .replaceAll(RegExp(r'\s+'), ' ').trim();
    if (clean.isEmpty) return null;
    return clean.length > 360 ? '${clean.substring(0, 360)}…' : clean;
  }

  static String describe(Object error) {
    if (error is FormatException) return error.message.toString();
    if (error is DioException) {
      Object? body = error.response?.data;
      if (body is String) {
        try {
          body = jsonDecode(body);
        } catch (_) {
          // Do not show arbitrary HTTP/HTML responses to cashiers.
        }
      }
      if (body is Map) {
        try {
          final raw = body['_server_messages'];
          final messages = raw is String ? jsonDecode(raw) : raw;
          if (messages is List) {
            for (final rawItem in messages) {
              final item = rawItem is String ? jsonDecode(rawItem) : rawItem;
              if (item is Map) {
                final message = _shortServerMessage(item['message']);
                if (message != null) return message;
              }
            }
          }
        } catch (_) {
          // Fall back to Frappe's exception fields.
        }
        final exception = _shortServerMessage(body['exception']);
        final type = _shortServerMessage(body['exc_type']);
        if (exception != null) {
          return 'Payment request failed (HTTP ${error.response?.statusCode ?? "network"}): $exception';
        }
        if (type != null) {
          return 'Payment request failed (HTTP ${error.response?.statusCode ?? "network"}): $type';
        }
      }
      return 'Payment request failed (HTTP ${error.response?.statusCode ?? "network"}).';
    }
    return 'Payment could not be verified. Check ERPNext before retrying.';
  }
}
