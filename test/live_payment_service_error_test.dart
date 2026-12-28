import 'dart:convert';

import 'package:bcn_pos/features/pos/live_payment_service.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  DioException failure(Object body, {int status = 500}) {
    final request = RequestOptions(path: 'api/method/bcn_pos_complete_payment');
    return DioException(
      requestOptions: request,
      response: Response<Object>(
        requestOptions: request, statusCode: status, data: body,
      ),
      type: DioExceptionType.badResponse,
    );
  }

  test('shows Frappe exception when validation messages are absent', () {
    final message = LivePaymentService.describe(failure({
      'exception': 'NameError: name example is not defined',
      'exc_type': 'NameError',
    }));
    expect(message, contains('HTTP 500'));
    expect(message, contains('NameError: name example is not defined'));
  });

  test('prefers user-facing Frappe messages', () {
    final message = LivePaymentService.describe(failure({
      '_server_messages': jsonEncode([jsonEncode({'message': '<b>Invalid tender</b>'})]),
      'exception': 'ValidationError: Invalid tender',
    }));
    expect(message, 'Invalid tender');
  });

  test('parses JSON and falls back to exception type', () {
    expect(
      LivePaymentService.describe(failure(jsonEncode({'exc_type': 'PermissionError'}))),
      contains('PermissionError'),
    );
  });

  test('does not display arbitrary HTML responses', () {
    expect(LivePaymentService.describe(failure('<html>private response</html>')),
        'Payment request failed (HTTP 500).');
  });
}
