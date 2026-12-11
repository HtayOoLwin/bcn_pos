import 'dart:convert';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import '../auth/auth_session.dart';
import 'pos_bootstrap.dart';

Future<Map<String, dynamic>> shiftRequest(
  AuthSession session, PosBootstrap setup, String action, {
  Map<String, double>? amounts, String? snapshot,
}) async {
  try {
    final response = await session.client.post<Map<String, dynamic>>(
      'api/method/bcn_pos_shift',
      data: {
        'action': action,
        'pos_profile': setup.profile,
        if (setup.openingEntry != null) 'opening_entry': setup.openingEntry,
        if (amounts != null) 'amounts': jsonEncode(amounts),
        'snapshot': ?snapshot,
      },
      options: Options(contentType: Headers.jsonContentType),
    );
    final message = response.data?['message'];
    if (message is! Map) throw const FormatException('Invalid shift response.');
    return Map<String, dynamic>.from(message);
  } on DioException catch (error) {
    final data = error.response?.data;
    if (data is Map && data['_server_messages'] is String) {
      String? message;
      try {
        final rows = jsonDecode(data['_server_messages'] as String);
        if (rows is List && rows.isNotEmpty) {
          final row = jsonDecode(rows.first.toString());
          if (row is Map) message = row['message']?.toString();
        }
      } catch (_) {
        // Fall back to HTTP status.
      }
      if (message != null) throw FormatException(message);
    }
    throw FormatException('Shift request failed (HTTP ${error.response?.statusCode ?? "network"}). Check ERPNext before retrying.');
  }
}

class ShiftDialog extends StatefulWidget {
  const ShiftDialog({super.key, required this.session, required this.setup, required this.opening});
  final AuthSession session;
  final PosBootstrap setup;
  final bool opening;

  @override
  State<ShiftDialog> createState() => _ShiftDialogState();
}

class _ShiftDialogState extends State<ShiftDialog> {
  final _inputs = <String, TextEditingController>{};
  List<Map<String, dynamic>> _rows = [];
  Map<String, dynamic>? _summary;
  bool _busy = false;
  String? _error;
  String? _status;
  String? _closingName;
  bool _uncertain = false;

  @override
  void initState() {
    super.initState();
    if (widget.opening) {
      for (final mode in widget.setup.payments.toSet()) {
        _inputs[mode] = TextEditingController(text: '0');
      }
    } else {
      _load();
    }
  }

  @override
  void dispose() {
    for (final input in _inputs.values) {
      input.dispose();
    }
    super.dispose();
  }

  String _describe(Object error) => error is FormatException ? error.message : error.toString();

  bool _closed(Map<String, dynamic> result) =>
      result['status'] == 'Submitted' && result['opening_status'] == 'Closed';

  Future<void> _load() async {
    if (_busy) return;
    setState(() { _busy = true; _error = null; });
    try {
      final result = await shiftRequest(widget.session, widget.setup, 'summary');
      if (!mounted) return;
      if (_closed(result)) {
        Navigator.pop(context, true);
        return;
      }
      if (result['status'] != 'Ready') {
        setState(() {
          _status = result['status']?.toString() ?? 'Unknown';
          _closingName = result['name']?.toString();
          _summary = null;
        });
        return;
      }
      final payments = result['payments'];
      if (payments is! List || payments.isEmpty || result['snapshot'] is! String) {
        throw const FormatException('Invalid closing summary.');
      }
      if (result['currency'] != widget.setup.currency) {
        throw const FormatException('Closing currency does not match POS Profile.');
      }
      final rows = payments.map((row) => Map<String, dynamic>.from(row as Map)).toList();
      for (final input in _inputs.values) {
        input.dispose();
      }
      _inputs.clear();
      for (final row in rows) {
        _inputs[row['mode_of_payment'].toString()] = TextEditingController();
      }
      setState(() {
        _rows = rows;
        _summary = result;
        _status = null;
        _closingName = null;
        _uncertain = false;
      });
    } catch (error) {
      if (mounted) setState(() => _error = _describe(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _submit() async {
    if (_busy || _uncertain || (!widget.opening && _summary == null)) return;
    final amounts = <String, double>{};
    for (final entry in _inputs.entries) {
      final amount = double.tryParse(entry.value.text.trim());
      if (amount == null || !amount.isFinite || amount < 0 || amount > 1000000000000) {
        setState(() => _error = 'Enter a valid non-negative amount for ${entry.key}.');
        return;
      }
      amounts[entry.key] = amount;
    }
    if (!widget.opening) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Submit POS Closing Entry?'),
          content: const Text('Confirm all counted amounts and differences. This submits the standard ERPNext closing document.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Submit')),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
    }
    setState(() { _busy = true; _error = null; });
    try {
      final result = await shiftRequest(widget.session, widget.setup,
        widget.opening ? 'open' : 'close',
        amounts: amounts, snapshot: _summary?['snapshot']?.toString());
      if (!mounted) return;
      if ((widget.opening && result['status'] == 'Open') || (!widget.opening && _closed(result))) {
        Navigator.pop(context, true);
        return;
      }
      setState(() {
        _status = result['status']?.toString() ?? 'Unknown';
        _closingName = result['name']?.toString();
        _summary = null;
        _uncertain = true;
      });
    } catch (error) {
      if (mounted) {
        setState(() {
          _error = _describe(error);
          _uncertain = true;
          if (!widget.opening) _summary = null;
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy,
    child: AlertDialog(
      title: Text(widget.opening ? 'Open POS Shift' : 'Close POS Shift'),
      content: SizedBox(width: 570, child: SingleChildScrollView(child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('${widget.setup.profile} · ${widget.session.fullName}'),
          if (widget.setup.openingEntry != null) Text(widget.setup.openingEntry!),
          const SizedBox(height: 8),
          Text('Amounts in POS currency (${widget.setup.currency}), using ERPNext standard reconciliation units.'),
          if (_busy) const LinearProgressIndicator(),
          if (_status != null) ...[
            Text('Closing status: ${_status!}'),
            if (_closingName != null) Text(_closingName!),
            const Text('Check status again. For Draft, Failed or stuck Queued entries, resolve in ERPNext. Do not create a duplicate.'),
          ],
          if (_summary != null) ...[
            Text('Invoices: ${_summary!['invoice_count']} · Grand total: ${_summary!['grand_total']} ${widget.setup.currency}'),
            const Divider(),
          ],
          if (widget.opening || _summary != null)
            for (final entry in _inputs.entries)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 7),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(entry.key, style: const TextStyle(fontWeight: FontWeight.bold)),
                  if (!widget.opening) ...[
                    for (final row in _rows.where((row) => row['mode_of_payment'] == entry.key)) ...[
                      Text('Opening: ${row['opening_amount']} · Expected: ${row['expected_amount']}'),
                      Text('Difference: ${double.tryParse(entry.value.text) == null ? "—" : (double.parse(entry.value.text) - (double.tryParse(row['expected_amount'].toString()) ?? 0)).toStringAsFixed(2)}'),
                    ],
                  ],
                  TextField(
                    controller: entry.value,
                    enabled: !_busy && !_uncertain,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    decoration: InputDecoration(labelText: widget.opening ? 'Opening amount' : 'Actual closing amount'),
                    onChanged: (_) => setState(() {}),
                  ),
                ]),
              ),
          if (_error != null) Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
          if (_uncertain && widget.opening)
            const Text('Check the Opening Entry in ERPNext and sign in again before retrying.'),
        ],
      ))),
      actions: [
        TextButton(onPressed: _busy ? null : () => Navigator.pop(context, false), child: const Text('Back')),
        if (!widget.opening)
          TextButton(onPressed: _busy ? null : _load, child: const Text('Refresh status / summary')),
        FilledButton(
          onPressed: _busy || _uncertain || (!widget.opening && _summary == null) ? null : _submit,
          child: Text(widget.opening ? 'Open Shift' : 'Confirm Close Shift'),
        ),
      ],
    ),
  );
}
