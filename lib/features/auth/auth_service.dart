import 'package:dio/dio.dart';
import '../../core/server_config.dart';

class AuthService {
  Future<String> signIn(String server, String username, String password) async {
    final uri = ServerConfig.parse(server);
    final dio = Dio(BaseOptions(
      baseUrl: uri.toString(),
      connectTimeout: const Duration(seconds: 15),
      receiveTimeout: const Duration(seconds: 20),
      followRedirects: false,
      headers: {'Accept': 'application/json'},
    ));
    var stage = 'login';
    try {
      final response = await dio.post<Map<String, dynamic>>(
        'api/method/login',
        data: {'usr': username.trim(), 'pwd': password},
        options: Options(contentType: Headers.formUrlEncodedContentType),
      );
      final body = response.data;
      if (body?['message'] != 'Logged In') {
        throw const FormatException(
          'Login requires an additional step or was not completed. Two-factor authentication is not supported in this build.',
        );
      }
      final cookies = response.headers['set-cookie'] ?? [];
      final pairs = cookies.map((value) => value.split(';').first).toList();
      if (!pairs.any((value) => value.startsWith('sid=') && value.length > 4 && value != 'sid=Guest')) {
        throw const FormatException('The server did not return an authenticated session.');
      }
      dio.options.headers['Cookie'] = pairs.join('; ');
      try {
        stage = 'session verification';
        final identity = await dio.get<Map<String, dynamic>>(
          'api/method/frappe.auth.get_logged_user',
        );
        final user = identity.data?['message'];
        if (user is! String || user.isEmpty || user == 'Guest') {
          throw const FormatException('Could not verify the authenticated user.');
        }
        final name = body?['full_name'];
        return name is String && name.isNotEmpty ? name : user;
      } finally {
        try {
          await dio.post<void>('api/method/logout');
        } on DioException {
          // This phase verifies login only; no session is persisted locally.
        }
      }
    } on DioException catch (error) {
      final status = error.response?.statusCode;
      if (status == 401 || status == 403) {
        final data = error.response?.data;
        final type = data is Map ? data['exc_type'] : null;
        final detail = type is String && RegExp(r'^[A-Za-z_][A-Za-z0-9_]{0,79}
      if (status == 429) {
        throw const FormatException('Too many attempts. Try again later.');
      }
      throw FormatException('Unable to complete $stage${status == null ? '' : ' (HTTP $status)'}. Check server address and network.');
    } finally {
      dio.close(force: true);
    }
  }
}
).hasMatch(type)
            ? ' ($type)'
            : '';
        if (stage == 'session verification') {
          throw FormatException('Login accepted but session verification failed: HTTP $status$detail.');
        }
        throw FormatException(
          status == 401
              ? 'Login rejected: HTTP 401$detail. Check username and password.'
              : 'Login denied: HTTP 403$detail. Check account access, login restrictions or server security policy.',
        );
      }
      if (status == 429) {
        throw const FormatException('Too many attempts. Try again later.');
      }
      throw const FormatException('Unable to connect or sign in. Check the server address and network.');
    } finally {
      dio.close(force: true);
    }
  }
}
