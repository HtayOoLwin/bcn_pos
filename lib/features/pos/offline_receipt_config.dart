import 'dart:convert';
import 'package:dio/dio.dart';
import '../auth/auth_session.dart';
import 'pos_bootstrap.dart';

/// Only declarative branding and the online format reference are cached.
/// ERPNext Jinja/HTML is never executed by the offline renderer.
class OfflineReceiptConfig {
  OfflineReceiptConfig(this.data);
  final Map<String, dynamic> data;
  static const maxLogoBytes = 512 * 1024;

  static bool validFor(Map data, PosBootstrap setup) =>
      data['version'] == 1 && data['renderer'] == 'bcn_thermal_v1' &&
      data['user'] == setup.user && data['pos_profile'] == setup.profile &&
      data['company'] == setup.company && data['company_name'] is String &&
      (data['company_name'] as String).trim().isNotEmpty &&
      data['print_format'] is String &&
      (data['print_format'] as String).trim().isNotEmpty &&
      DateTime.tryParse(data['synced_at']?.toString() ?? '') != null;

  static bool supportedLogo(List<int> bytes) {
    if (bytes.length < 8 || bytes.length > maxLogoBytes) return false;
    final png = bytes[0] == 137 && bytes[1] == 80 && bytes[2] == 78 &&
        bytes[3] == 71 && bytes[4] == 13 && bytes[5] == 10 &&
        bytes[6] == 26 && bytes[7] == 10;
    final jpeg = bytes[0] == 255 && bytes[1] == 216 && bytes[2] == 255;
    return png || jpeg;
  }

  static bool safeLogoPath(String path) {
    final uri = Uri.tryParse(path);
    if (uri == null || uri.hasScheme || uri.hasAuthority ||
        uri.hasQuery || uri.hasFragment || path.contains('\\')) {
      return false;
    }
    if (!(path.startsWith('/files/') || path.startsWith('/private/files/'))) return false;
    try {
      return !path.split('/').map(Uri.decodeComponent).any((part) =>
        part == '..' || part == '.' || part.contains('/') || part.contains('\\'));
    } on FormatException {
      return false;
    }
  }

  static Future<OfflineReceiptConfig> fetch(AuthSession session, PosBootstrap setup) async {
    final response = await session.client.get<Map<String, dynamic>>(
      'api/method/bcn_pos_receipt_config',
      queryParameters: {'pos_profile': setup.profile},
      options: Options(receiveTimeout: const Duration(seconds: 15)),
    );
    final raw = response.data?['message'];
    if (raw is! Map) throw const FormatException('Invalid receipt configuration.');
    // Allowlist fields, so an arbitrary server response is never copied into a sale.
    final data = <String, dynamic>{
      for (final key in ['version', 'renderer', 'user', 'pos_profile', 'company',
        'company_name', 'phone', 'email', 'tax_id', 'website', 'print_format',
        'format_revision', 'company_revision'])
        if (raw.containsKey(key)) key: raw[key],
      'synced_at': DateTime.now().toUtc().toIso8601String(),
    };
    if (!validFor(data, setup)) throw const FormatException('Receipt configuration scope differs.');
    for (final key in ['company_name', 'phone', 'email', 'tax_id', 'website',
        'print_format', 'format_revision', 'company_revision']) {
      final value = data[key];
      if (value != null && (value is! String || value.length > 500)) {
        throw const FormatException('Invalid receipt configuration text.');
      }
    }
    final path = raw['logo_path']?.toString() ?? '';
    if (path.isNotEmpty) {
      try {
        if (!safeLogoPath(path)) throw const FormatException('Unsupported logo path.');
        final logo = await session.client.get<List<int>>(path,
          options: Options(responseType: ResponseType.bytes, followRedirects: false,
            receiveTimeout: const Duration(seconds: 10)));
        final bytes = logo.data;
        if (bytes == null || !supportedLogo(bytes)) {
          throw const FormatException('Logo must be PNG/JPEG, at most 512 KB.');
        }
        data['logo_base64'] = base64Encode(bytes);
      } catch (_) {
        // A missing or inaccessible logo must not prevent offline cash checkout.
        data['logo_warning'] = 'Logo unavailable; receipt uses text header.';
      }
    }
    return OfflineReceiptConfig(Map.unmodifiable(data));
  }
}
