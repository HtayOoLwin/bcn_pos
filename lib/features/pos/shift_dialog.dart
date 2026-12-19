import 'dart:convert';
import 'package:decimal/decimal.dart';
import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import '../../core/theme.dart';
import '../auth/auth_session.dart';
import '../printer/printer_service.dart';
import 'pos_bootstrap.dart';
import 'live_exchange.dart';

Future<Map<String, dynamic>> shiftRequest(
  AuthSession session, PosBootstrap setup, String action, {
  Map<String, double>? amounts, String? snapshot,
}) async {
  try {
    final response = await session.client.post<Map<String, dynamic>>(
      'api/method/bcn_pos_shift',
      data: {
        'action': action,
        'native_cash_version': 2,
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
      if (message != null) {
        if (action == 'close' && error.response?.statusCode == 417 &&
            (message.startsWith('Closing amount must match expected amount for ') ||
             message.startsWith('Invalid counted currency precision: '))) {
          throw ShiftCountException(message);
        }
        throw FormatException(message);
      }
    }
    throw FormatException('Shift request failed (HTTP ${error.response?.statusCode ?? "network"}). Check ERPNext before retrying.');
  }
}

// Only explicit pre-submit validation failures are safe to edit and retry.
class ShiftCountException extends FormatException {
  const ShiftCountException(super.message);
}

class ShiftDialog extends StatefulWidget {
  const ShiftDialog({super.key, required this.session, required this.setup, required this.opening, this.exchange});
  final AuthSession session;
  final PosBootstrap setup;
  final bool opening;
  final LiveExchange? exchange;

  @override
  State<ShiftDialog> createState() => _ShiftDialogState();
}

class _ShiftDialogState extends State<ShiftDialog> {
  final _inputs = <String, TextEditingController>{};
  final _openShiftFocus = FocusNode(debugLabel: 'Open Shift button');
  List<Map<String, dynamic>> _rows = [];
  Map<String, dynamic>? _summary;
  bool _busy = false;
  bool _openingReady = false;
  bool _submitting = false;
  bool _closeAttempted = false;
  String? _error;
  String? _status;
  String? _closingName;
  bool _uncertain = false;
  LiveExchange? _exchange;

  Future<void> _loadExchange() async {
    if (!LiveExchange.supports(widget.setup.currency)) return;
    try {
      final rate = await LiveExchange.load(widget.session);
      if (mounted) setState(() => _exchange = rate);
    } catch (_) {
      // Keep the base total available even when conversion is unavailable.
    }
  }

  @override
  void initState() {
    super.initState();
    if (widget.opening) {
      _loadOpeningConfig();
    } else {
      _exchange = widget.exchange;
      _load();
      if (_exchange == null) _loadExchange();
    }
  }

  Future<void> _loadOpeningConfig() async {
    if (_busy) return;
    setState(() { _busy = true; _openingReady = false; _error = null; });
    try {
      final result = await shiftRequest(widget.session, widget.setup, 'opening_config');
      final payments = result['payments'];
      if (result['status'] != 'Ready' || result['native_cash_version'] != 2 ||
          payments is! List || payments.isEmpty) {
        throw const FormatException('Update the bcn_pos_shift Server Script before opening a shift.');
      }
      final rows = payments.map((row) => Map<String, dynamic>.from(row as Map)).toList();
      if (rows.any((r) => r['mode_of_payment'] is! String || r['currency'] is! String) ||
          rows.map((r) => r['mode_of_payment']).toSet().length != rows.length ||
          rows.map((r) => r['mode_of_payment']).toSet().difference(widget.setup.payments.toSet()).isNotEmpty ||
          widget.setup.payments.toSet().difference(rows.map((r) => r['mode_of_payment']).toSet()).isNotEmpty) {
        throw const FormatException('Invalid opening payment currencies.');
      }
      if (!mounted) return;
      setState(() {
        _rows = rows;
        for (final row in rows) {
          final mode = row['mode_of_payment'] as String;
          _inputs.putIfAbsent(mode, () => TextEditingController(text: row['currency'] == 'KHR' ? '0' : '0.00'));
        }
        _openingReady = true;
      });
    } catch (error) {
      if (mounted) setState(() => _error = _describe(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  void dispose() {
    _openShiftFocus.dispose();
    for (final input in _inputs.values) {
      input.dispose();
    }
    super.dispose();
  }

  String _describe(Object error) => error is FormatException ? error.message : error.toString();

  String? _closingFailure(Map<String, dynamic> result) {
    if (result['status'] != 'Failed') return null;
    final message = result['error_message']?.toString().trim();
    return message == null || message.isEmpty
        ? 'ERPNext reported a failed consolidation. Open the POS Closing Entry and check its Error field.'
        : message;
  }

  bool _closed(Map<String, dynamic> result) =>
      result['status'] == 'Submitted' && result['opening_status'] == 'Closed';

  Future<void> _load() async {
    if (_busy) return;
    setState(() { _busy = true; _error = null; });
    try {
      final result = await shiftRequest(widget.session, widget.setup, 'summary');
      if (!mounted) return;
      if (_closed(result)) {
        await _finishClosing(result);
        return;
      }
      if (result['status'] != 'Ready') {
        setState(() {
          _status = result['status']?.toString() ?? 'Unknown';
          _closingName = result['name']?.toString();
          _error = _closingFailure(result);
          _uncertain = true;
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
      final previousCounts = {for (final entry in _inputs.entries) entry.key: entry.value.text};
      final previousCurrencies = {for (final row in _rows) row['mode_of_payment']: row['currency']};
      final previousInputs = _inputs.values.toList();
      _inputs.clear();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        for (final input in previousInputs) {
          input.dispose();
        }
      });
      for (final row in rows) {
        final mode = row['mode_of_payment'].toString();
        _inputs[mode] = TextEditingController(text: previousCurrencies[mode] == row['currency'] ? previousCounts[mode] ?? '' : '');
      }
      setState(() {
        _rows = rows;
        _summary = result;
        _status = null;
        _closingName = null;
        _uncertain = false;
        _closeAttempted = false;
      });
    } catch (error) {
      if (mounted) {
        setState(() {
          _error = _describe(error);
          _uncertain = true;
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _submit() async {
    if (_busy || _uncertain || (widget.opening && !_openingReady) || (!widget.opening && _summary == null)) return;
    if (!widget.opening) {
      setState(() {
        _closeAttempted = true;
        _error = null;
      });
      if (!_closingMatches) return;
    }
    final amounts = <String, double>{};
    for (final entry in _inputs.entries) {
      final amount = _parseAmount(entry.value.text);
      if (amount == null || !amount.isFinite || amount < 0 || amount > 1000000000000) {
        setState(() => _error = 'Enter a valid amount for ${entry.key}.');
        return;
      }
      amounts[entry.key] = amount;
    }
    if (!widget.opening) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('Close Shift?'),
          content: const Text('Confirm that all counted amounts match the expected balances.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Close Shift')),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
    }
    setState(() { _busy = true; _submitting = true; _error = null; });
    try {
      final result = await shiftRequest(widget.session, widget.setup,
        widget.opening ? 'open' : 'close',
        amounts: amounts, snapshot: _summary?['snapshot']?.toString());
      if (!mounted) return;
      if (widget.opening && result['status'] == 'Open') {
        Navigator.pop(context, true);
        return;
      }
      if (!widget.opening && _closed(result)) {
        await _finishClosing(result);
        return;
      }
      setState(() {
        _status = result['status']?.toString() ?? 'Unknown';
        _closingName = result['name']?.toString();
        _error = _closingFailure(result);
        _uncertain = true;
      });
    } catch (error) {
      if (mounted) {
        setState(() {
          _error = _describe(error);
          _uncertain = error is! ShiftCountException;
        });
      }
    } finally {
      if (mounted) setState(() { _busy = false; _submitting = false; });
    }
  }

  Future<void> _finishClosing(Map<String, dynamic> result) async {
    final name = (result['name'] ?? _closingName ?? '').toString().trim();
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _ClosingReportDialog(
        session: widget.session,
        profile: widget.setup.profile,
        closingName: name,
      ),
    );
    if (!mounted) return;
    Navigator.pop(context, true);
  }

  final _number = NumberFormat('#,##0.00', 'en_US');
  final _khrNumber = NumberFormat('#,##0', 'en_US');

  String _modeCurrency(String mode) => _rows.where((r) => r['mode_of_payment'] == mode).firstOrNull?['currency']?.toString() ?? widget.setup.currency;
  NumberFormat _modeNumber(String mode) => _modeCurrency(mode) == 'KHR' ? _khrNumber : _number;

  double? _parseAmount(String value) =>
      double.tryParse(value.replaceAll(',', '').trim());

  String _formatAmount(Object? value, String mode) {
    final amount = _parseAmount(value?.toString() ?? '');
    return amount == null || !amount.isFinite ? '—' : _modeNumber(mode).format(amount);
  }

  Color get _accent => green;

  String get _currencyLabel {
    if (_rows.map((r) => r['currency']).toSet().length > 1 || (!widget.opening && _summary?['native_cash'] == true)) {
      return 'Payment currencies';
    }
    return 'Amounts in ${widget.setup.currency}';
  }

  void _reset() {
    if (_busy || _uncertain) return;
    setState(() {
      for (final entry in _inputs.entries) {
        entry.value.text = _modeCurrency(entry.key) == 'KHR' ? '0' : '0.00';
      }
      _error = null;
    });
  }

  bool _validActual(TextEditingController input) {
    final value = _parseAmount(input.text);
    return value != null && value.isFinite && value >= 0 && value <= 1000000000000;
  }

  Decimal? _difference(String mode) {
    final input = _inputs[mode];
    if (input == null || !_validActual(input)) return null;
    final actual = Decimal.tryParse(input.text.replaceAll(',', '').trim());
    final row = _rows.where((row) => row['mode_of_payment'] == mode).firstOrNull;
    final expected = Decimal.tryParse(row?['expected_amount']?.toString() ?? '');
    if (actual == null || expected == null) return null;
    return actual - expected;
  }

  bool get _closingMatches => _summary != null && _inputs.isNotEmpty &&
      _rows.length == _inputs.length &&
      _inputs.keys.every((mode) => _difference(mode) == Decimal.zero);

  bool _matched(String mode) => _difference(mode) == Decimal.zero;

  bool _hasDifference(String mode) {
    final difference = _difference(mode);
    return difference != null && difference != Decimal.zero;
  }

  Widget _amountField(TextEditingController input, String mode) => Focus(
    onFocusChange: (focused) {
      if (!focused && mounted && identical(_inputs[mode], input)) {
        final value = _parseAmount(input.text);
        if (value != null && value.isFinite && value >= 0 && value <= 1000000000000) {
          input.text = _modeNumber(mode).format(value);
          setState(() {});
        }
      }
    },
    child: TextField(
      controller: input,
      enabled: !_busy && !_uncertain,
      textAlign: TextAlign.right,
      keyboardType: TextInputType.numberWithOptions(decimal: _modeCurrency(mode) != 'KHR'),
      inputFormatters: [
        TextInputFormatter.withFunction((oldValue, newValue) {
          final raw = newValue.text.replaceAll(',', '');
          final pattern = _modeCurrency(mode) == 'KHR' ? RegExp(r'^\d{0,13}$') : RegExp(r'^\d{0,13}(\.\d{0,2})?$');
          return pattern.hasMatch(raw) ? newValue : oldValue;
        }),
      ],
      style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
      decoration: InputDecoration(
        hintText: widget.opening ? (_modeCurrency(mode) == 'KHR' ? '0' : '0.00') : 'Enter amount',
        hintStyle: widget.opening ? null : const TextStyle(color: muted, fontSize: 11),
        suffixIcon: widget.opening ? null : Icon(
          _matched(mode) ? Icons.check_circle : _hasDifference(mode) ? Icons.error_outline : Icons.circle_outlined,
          size: 15, color: _matched(mode) ? green : _hasDifference(mode) ? red : const Color(0xffd97706)),
        suffixIconConstraints: const BoxConstraints(minWidth: 24, minHeight: 24),
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 9),
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(5)),
        enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(5),
          borderSide: BorderSide(color: _hasDifference(mode) ? red : line)),
        focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(5),
          borderSide: BorderSide(color: _hasDifference(mode) ? red : green, width: 1.5)),
        filled: true,
        fillColor: widget.opening ? Colors.white : _matched(mode)
          ? const Color(0xffeaf6ef) : _hasDifference(mode)
          ? const Color(0xfffff1f2) : const Color(0xfffff4df),
      ),
      onChanged: (_) => setState(() { if (!_uncertain) _error = null; }),
    ),
  );

  Widget _heading(String label, {int flex = 1, bool end = false}) => Expanded(
    flex: flex,
    child: Text(label, textAlign: end ? TextAlign.right : TextAlign.left,
      style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
  );

  Widget _moneyCell(Object? value, String mode, {Color? color}) => Expanded(
    child: Text(_formatAmount(value, mode), textAlign: TextAlign.right,
      style: TextStyle(fontSize: 13, color: color, fontWeight: color == null ? FontWeight.normal : FontWeight.w600)),
  );

  Widget _paymentTable() => Container(
    decoration: BoxDecoration(border: Border.all(color: line), borderRadius: BorderRadius.circular(6)),
    clipBehavior: Clip.antiAlias,
    child: Column(mainAxisSize: MainAxisSize.min, children: [
      Container(
        color: blueTint,
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        child: Row(children: [
          _heading('Payment Method', flex: widget.opening ? 3 : 2),
          const SizedBox(width: 8),
          if (!widget.opening) ...[
            _heading('Opening', end: true),
            const SizedBox(width: 8),
            _heading('Expected', end: true),
            const SizedBox(width: 8),
          ],
          _heading(widget.opening ? 'Opening Balance' : 'Actual', flex: 2, end: true),
          if (!widget.opening) ...[
            const SizedBox(width: 8),
            _heading('Difference', end: true),
          ],
        ]),
      ),
      for (final entry in _inputs.entries) ...[
        const Divider(height: 1, color: line),
        _paymentRow(entry.key, entry.value),
      ],
    ]),
  );

  Widget _paymentRow(String mode, TextEditingController input) {
    final row = _rows.firstWhere((r) => r['mode_of_payment'] == mode,
      orElse: () => <String, dynamic>{});
    final currency = row['currency']?.toString() ?? widget.setup.currency;
    final difference = _difference(mode);
    final differenceColor = difference == null ? muted :
      difference == Decimal.zero ? green : red;
    final symbol = currency == 'USD' ? r'$' : currency == 'KHR' ? '៛' : currency;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      child: Row(children: [
        Expanded(flex: widget.opening ? 3 : 2, child: Row(children: [
          Container(
            width: 28, height: 28,
            alignment: Alignment.center,
            decoration: BoxDecoration(color: const Color(0xffe8f4ed), borderRadius: BorderRadius.circular(5)),
            child: FittedBox(fit: BoxFit.scaleDown, child: Text(symbol,
              style: const TextStyle(color: green, fontWeight: FontWeight.bold))),
          ),
          const SizedBox(width: 7),
          Expanded(child: Text(mode, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600))),
        ])),
        const SizedBox(width: 8),
        if (!widget.opening) ...[
          _moneyCell(row['opening_amount'], mode),
          const SizedBox(width: 8),
          _moneyCell(row['expected_amount'], mode),
          const SizedBox(width: 8),
        ],
        Expanded(flex: 2, child: _amountField(input, mode)),
        if (!widget.opening) ...[
          const SizedBox(width: 8),
          _moneyCell(difference, mode, color: differenceColor),
        ],
      ]),
    );
  }

  String _salesMoney(Decimal? amount, String currency) {
    if (amount == null) return '—';
    return NumberFormat.currency(locale: 'en_US',
      symbol: currency == 'USD' ? r'$' : currency == 'KHR' ? '៛' : '$currency ',
      decimalDigits: currency == 'KHR' ? 0 : 2).format(double.parse(amount.toString()));
  }

  Widget _salesTotal() {
    final currency = widget.setup.currency;
    final total = Decimal.tryParse(_summary!['grand_total'].toString());
    final other = currency == 'USD' ? 'KHR' : currency == 'KHR' ? 'USD' : null;
    final nativeCash = _summary?['native_cash'] == true;
    final converted = total == null || other == null ? null : _exchange?.convert(total, currency, other);
    return Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
      Text(nativeCash ? 'Total Sales ($currency base)' : 'Total Sales', style: const TextStyle(color: muted, fontSize: 11)),
      FittedBox(fit: BoxFit.scaleDown, child: Text(_salesMoney(total, currency),
        style: const TextStyle(color: green, fontWeight: FontWeight.bold, fontSize: 17))),
      if (other != null && !nativeCash)
        Text(converted == null ? '$other —' : '≈ ${_salesMoney(converted, other)}',
          textAlign: TextAlign.right, style: const TextStyle(color: muted, fontSize: 12)),
    ]);
  }

  Widget _summaryStrip() => Container(
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
    decoration: BoxDecoration(color: const Color(0xfff4f5f7), borderRadius: BorderRadius.circular(6)),
    child: Row(children: [
      Expanded(flex: 2, child: _summaryValue('Opening Entry', widget.setup.openingEntry ?? '—')),
      Expanded(child: _summaryValue('Invoices', '${_summary!['invoice_count']}')),
      Expanded(flex: 2, child: _salesTotal()),
    ]),
  );

  Widget _summaryValue(String label, String value) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(label, style: const TextStyle(color: muted, fontSize: 11)),
      Text(value, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600)),
    ],
  );

  Widget _notice(String title, List<String> messages, {bool success = false}) {
    final color = success ? green : red;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: success ? const Color(0xffeaf6ef) : const Color(0xfffff1f2),
        border: Border.all(color: color.withValues(alpha: 0.25)),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Icon(success ? Icons.check_circle_outline : Icons.error_outline, color: color, size: 22),
        const SizedBox(width: 10),
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(title, style: TextStyle(color: color, fontWeight: FontWeight.bold)),
          for (final message in messages)
            Padding(padding: const EdgeInsets.only(top: 4),
              child: SelectableText(message, style: const TextStyle(fontSize: 12))),
        ])),
      ]),
    );
  }

  Widget _closingNotice() {
    if (_uncertain) {
      return _notice('Verify shift status', [
        ?_error,
        'Refresh before retrying. Your counted amounts are retained.',
      ]);
    }
    if (_error != null) {
      return _notice('Unable to close shift', [_error!, 'Verify the counted amounts and try again.']);
    }
    if (_closingMatches) {
      return _notice('All payment amounts matched', ['Ready to close the shift.'], success: true);
    }
    final messages = <String>[];
    for (final mode in _inputs.keys) {
      final difference = _difference(mode);
      if (difference == null) {
        messages.add('Enter a valid actual amount for $mode.');
      } else if (difference != Decimal.zero) {
        final row = _rows.firstWhere((row) => row['mode_of_payment'] == mode);
        final currency = row['currency']?.toString() ?? widget.setup.currency;
        final shortage = difference < Decimal.zero;
        final absolute = shortage ? -difference : difference;
        messages.add('$mode: ${shortage ? "Shortage" : "Excess"} of ${_salesMoney(absolute, currency)}.');
      }
    }
    return _notice('Unable to close shift', [
      ...messages,
      'Actual must match Expected for every payment method.',
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final rounding = _summary?['consolidation_rounding'];
    final screen = MediaQuery.sizeOf(context);
    final width = (screen.width - 40).clamp(280.0, widget.opening ? 470.0 : 900.0).toDouble();
    return PopScope(
      canPop: !_busy,
      child: Dialog(
        insetPadding: const EdgeInsets.all(20),
        clipBehavior: Clip.antiAlias,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
        child: SizedBox(
          width: width,
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Container(
              color: _accent,
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
              child: Row(children: [
                Icon(widget.opening ? Icons.storefront : Icons.lock_outline, color: Colors.white, size: 22),
                const SizedBox(width: 8),
                Expanded(child: Text(widget.opening ? 'Open Shift' : 'Close Shift',
                  style: const TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.bold))),
                IconButton(onPressed: _busy ? null : () => Navigator.pop(context, false),
                  icon: const Icon(Icons.close, color: Colors.white), tooltip: 'Close'),
              ]),
            ),
            Flexible(child: SingleChildScrollView(
              padding: const EdgeInsets.all(12),
              child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                Row(children: [
                  Expanded(child: Text(widget.setup.profile, style: const TextStyle(fontWeight: FontWeight.bold))),
                  Flexible(child: Text(widget.session.fullName, textAlign: TextAlign.right,
                    style: const TextStyle(color: muted, fontSize: 13))),
                ]),
                const SizedBox(height: 8),
                if (_summary != null) ...[
                  _summaryStrip(),
                  const SizedBox(height: 8),
                  if ((_summary?['native_cash_note']?.toString() ?? '').isNotEmpty) ...[
                    Text(_summary!['native_cash_note'].toString(), style: const TextStyle(color: muted, fontSize: 12)),
                    const SizedBox(height: 8),
                  ],
                  if (rounding is List && rounding.isNotEmpty) ...[
                    _notice('Verified USD consolidation rounding', [
                      for (final row in rounding.whereType<Map>())
                        '${row['customer']}: cash USD ${row['recorded_base_total']} → ${row['consolidated_base_total']} (difference ${row['difference_base']}). Native KHR cash unchanged.'
                        '${row['base_rounding_adjustment'] != null && row['base_rounding_adjustment'] != 0 ? ' Item base rounding: USD ${row['base_rounding_adjustment']} (Round Off Account on submission).' : ''}',
                    ], success: true),
                    const SizedBox(height: 8),
                  ],
                ],
                if (widget.opening || _summary != null) ...[
                  Row(children: [
                    if (!widget.opening)
                      Expanded(child: Text('Actual: ${_inputs.values.where(_validActual).length}/${_inputs.length} entered',
                        style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600,
                          color: _inputs.values.every(_validActual) ? green : const Color(0xffd97706)))),
                    if (widget.opening) const Spacer(),
                    Text(_currencyLabel, style: const TextStyle(color: muted, fontSize: 11)),
                  ]),
                  const SizedBox(height: 4),
                  _paymentTable(),
                  if (!widget.opening && (_uncertain || _error != null || (_closeAttempted && !_closingMatches))) ...[
                    const SizedBox(height: 10),
                    _closingNotice(),
                  ],
                ],
                if (_status != null) ...[
                  const SizedBox(height: 8),
                  Text('Status: ${_status!}${_closingName == null ? "" : " · ${_closingName!}"}'),
                  const Text('Refresh status. Resolve Draft, Failed or stuck Queued entries in ERPNext.',
                    style: TextStyle(color: muted, fontSize: 12)),
                ],
                if (_error != null && (widget.opening || _summary == null)) ...[
                  const SizedBox(height: 8),
                  _notice('Unable to complete request', [_error!,
                    if (_uncertain) 'Check ERPNext or refresh before retrying.']),
                ],
                if (_uncertain && widget.opening)
                  const Text('Check Opening Entry in ERPNext and sign in again before retrying.',
                    style: TextStyle(color: red, fontSize: 12)),
              ]),
            )),
            const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(children: [
                if (!widget.opening || !_openingReady)
                  OutlinedButton.icon(onPressed: _busy ? null : (widget.opening ? _loadOpeningConfig : _load),
                    icon: _busy && !_submitting
                      ? const SizedBox(width: 14, height: 14, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.refresh, size: 18),
                    label: const Text('Refresh')),
                const Spacer(),
                if (widget.opening)
                  OutlinedButton(onPressed: _busy || _uncertain ? null : _reset, child: const Text('Reset'))
                else
                  TextButton(onPressed: _busy ? null : () => Navigator.pop(context, false), child: const Text('Cancel')),
                const SizedBox(width: 8),
                FilledButton.icon(
                  autofocus: widget.opening,
                  focusNode: widget.opening ? _openShiftFocus : null,
                  style: FilledButton.styleFrom(
                    backgroundColor: _accent,
                    foregroundColor: Colors.white,
                  ).copyWith(
                    side: WidgetStateProperty.resolveWith<BorderSide?>((states) {
                      if (widget.opening && states.contains(WidgetState.focused)) {
                        return const BorderSide(color: blue, width: 2);
                      }
                      return null;
                    }),
                  ),
                  onPressed: _busy || _uncertain || (widget.opening && !_openingReady) || (!widget.opening && _summary == null) ? null : _submit,
                  icon: _submitting
                    ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                    : Icon(widget.opening ? Icons.login : Icons.lock_outline, size: 18),
                  label: Text(widget.opening
                    ? (_submitting ? 'Opening...' : 'Open Shift')
                    : (_submitting ? 'Closing...' : 'Close Shift')),
                ),
              ]),
            ),
          ]),
        ),
      ),
    );
  }
}

class _ClosingReportDialog extends StatefulWidget {
  const _ClosingReportDialog({
    required this.session,
    required this.profile,
    required this.closingName,
  });

  final AuthSession session;
  final String profile;
  final String closingName;

  @override
  State<_ClosingReportDialog> createState() => _ClosingReportDialogState();
}

class _ClosingReportDialogState extends State<_ClosingReportDialog> {
  bool _printing = false;
  String? _message;
  bool _printed = false;

  Future<void> _printReport() async {
    if (_printing || widget.closingName.isEmpty) return;
    setState(() {
      _printing = true;
      _printed = false;
      _message = null;
    });
    try {
      final response = await widget.session.client.get<List<int>>(
        'api/method/frappe.utils.print_format.download_pdf',
        queryParameters: {
          'doctype': 'POS Closing Entry',
          'name': widget.closingName,
          'format': 'SD POS Closing - 80mm Thermal',
          'no_letterhead': 1,
        },
        options: Options(responseType: ResponseType.bytes),
      );
      final data = response.data;
      if (data == null || data.length < 5 ||
          ascii.decode(data.take(5).toList(), allowInvalid: true) != '%PDF-') {
        throw const FormatException('ERPNext did not return a closing report PDF.');
      }
      final accepted = await ReceiptPrinterService.printPdf(
        Uint8List.fromList(data),
        widget.closingName,
        await ReceiptPrinterSettings.load(),
      );
      if (!accepted) {
        throw StateError('Printer did not accept the print job.');
      }
      if (!mounted) return;
      setState(() {
        _printed = true;
        _message = 'Print job sent.';
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _message = error is DioException
            ? 'Unable to download closing report (HTTP ${error.response?.statusCode ?? "network"}). Check the print format and permissions, then retry.'
            : error.toString();
      });
    } finally {
      if (mounted) setState(() => _printing = false);
    }
  }

  Widget _detail(String label, String value) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 5),
    child: Row(children: [
      Expanded(child: Text(label, style: const TextStyle(color: muted, fontSize: 13))),
      const SizedBox(width: 12),
      Expanded(flex: 2, child: Text(value, textAlign: TextAlign.right,
        style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13))),
    ]),
  );

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_printing,
    child: Dialog(
      backgroundColor: Colors.white,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      child: SizedBox(
        width: 440,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Container(
            color: blue,
            padding: const EdgeInsets.only(left: 14, right: 4),
            child: Row(children: [
              const Expanded(child: Text('Shift Closed',
                style: TextStyle(color: Colors.white, fontSize: 17, fontWeight: FontWeight.bold))),
              IconButton(
                tooltip: 'Close',
                onPressed: _printing ? null : () => Navigator.pop(context),
                icon: const Icon(Icons.close, color: Colors.white),
              ),
            ]),
          ),
          Flexible(child: SingleChildScrollView(
            padding: const EdgeInsets.all(20),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              const Icon(Icons.check_circle, color: green, size: 60),
              const SizedBox(height: 10),
              const Text('Shift Closed Successfully', textAlign: TextAlign.center,
                style: TextStyle(color: green, fontSize: 21, fontWeight: FontWeight.bold)),
              const SizedBox(height: 6),
              const Text('Your shift has been closed successfully.',
                textAlign: TextAlign.center, style: TextStyle(color: muted)),
              const SizedBox(height: 16),
              Container(
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: const Color(0xfff8fafc),
                  border: Border.all(color: line),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Column(children: [
                  _detail('POS Profile', widget.profile),
                  _detail('Cashier', widget.session.fullName),
                  _detail('Closing Entry', widget.closingName.isEmpty ? 'Unavailable' : widget.closingName),
                ]),
              ),
              if (widget.closingName.isEmpty) ...[
                const SizedBox(height: 10),
                const Text('Closing entry number was not returned. Print the report from ERPNext.',
                  style: TextStyle(color: red, fontSize: 12)),
              ],
              if (_message != null) ...[
                const SizedBox(height: 10),
                Text(_message!, style: TextStyle(color: _printed ? green : red, fontSize: 12)),
              ],
              const SizedBox(height: 16),
              Row(children: [
                Expanded(child: OutlinedButton.icon(
                  onPressed: _printing || widget.closingName.isEmpty ? null : _printReport,
                  icon: _printing
                      ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.print_outlined, size: 19),
                  label: Text(_printing ? 'Printing...' : 'Print Report'),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: blue,
                    side: const BorderSide(color: blue),
                    minimumSize: const Size(0, 44),
                  ),
                )),
                const SizedBox(width: 12),
                Expanded(child: FilledButton(
                  onPressed: _printing ? null : () => Navigator.pop(context),
                  style: FilledButton.styleFrom(
                    backgroundColor: green, foregroundColor: Colors.white,
                    minimumSize: const Size(0, 44)),
                  child: const Text('Done'),
                )),
              ]),
            ]),
          )),
        ]),
      ),
    ),
  );
}
