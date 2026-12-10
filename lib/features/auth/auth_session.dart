import 'package:dio/dio.dart';

class AuthSession {
  AuthSession({required this.client, required this.user, required this.fullName});

  final Dio client;
  final String user;
  final String fullName;
  bool _closed = false;

  Future<void> logout() async {
    if (_closed) return;
    _closed = true;
    try {
      await client.get<dynamic>('api/method/logout');
    } on DioException {
      // Always release the local session even if the network is unavailable.
    } finally {
      client.close(force: true);
    }
  }
}
