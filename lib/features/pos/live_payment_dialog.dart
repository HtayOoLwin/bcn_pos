import 'package:decimal/decimal.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import '../../core/theme.dart';
import 'live_exchange.dart';

/// Tender calculation only. No invoice or payment is posted by this dialog.
class LivePaymentDialog extends StatefulWidget {
  const LivePaymentDialog({
    super.key, required this.customer, required this.currency,
    this.customerCurrency,
    required this.total, required this.modes, required this.exchange,
  });

  final String customer, currency;
  final String? customerCurrency;
  String get displayCurrency => customerCurrency ?? currency;
  final Decimal total;
  final List<String> modes;
  final LiveExchange? exchange;

  @override
  State<LivePaymentDialog> createState() => _LivePaymentDialogState();
}

class _LivePaymentDialogState extends State<LivePaymentDialog> {
  late final _inputs = {
    for (final mode in widget.modes.toSet()) mode: TextEditingController(),
  };

  late String _selectedMode = _inputs.keys.firstWhere(
    (mode) => _currency(mode) == widget.displayCurrency && mode.toLowerCase().contains('cash'),
    orElse: () => _inputs.keys.firstWhere(
      (mode) => _currency(mode) == widget.displayCurrency,
      orElse: () => _inputs.keys.first,
    ),
  );
  final _amountFocus = FocusNode();

  void _selectMode(String mode) {
    setState(() => _selectedMode = mode);
    _amountFocus.requestFocus();
    final controller = _inputs[mode]!;
    controller.selection = TextSelection(baseOffset: 0, extentOffset: controller.text.length);
  }

  String _currency(String mode) => switch (mode) {
    'Cash KHR' => 'KHR',
    'Cash USD' => 'USD',
    _ => widget.currency,
  };

  Decimal? _amount(String mode) {
    final value = _inputs[mode]!.text.trim();
    if (value.isEmpty) return Decimal.zero;
    final digits = _currency(mode) == 'KHR' ? 0 : 2;
    final parts = value.split('.');
    if (!RegExp(r'^\d{1,12}(\.\d{1,2})?$').hasMatch(value) ||
        (parts.length == 2 && parts[1].length > digits)) {
      return null;
    }
    return Decimal.tryParse(value);
  }

  Decimal? _convert(Decimal amount, String from, String to) =>
      from == to ? amount : widget.exchange?.convert(amount, from, to);

  Decimal? get _received {
    var result = Decimal.zero;
    for (final mode in _inputs.keys) {
      final amount = _amount(mode);
      if (amount == null) return null;
      if (amount == Decimal.zero) continue;
      final converted = _convert(amount, _currency(mode), widget.currency);
      if (converted == null) return null;
      result += converted;
    }
    return result;
  }

  String _money(Decimal? amount, String currency) {
    if (amount == null) return '—';
    return NumberFormat.currency(
      locale: 'en_US', name: currency,
      symbol: currency == 'KHR' ? '៛' : currency == 'USD' ? r'$' : currency,
      decimalDigits: currency == 'KHR' ? 0 : 2,
    ).format(double.parse(amount.toString()));
  }

  @override
  void dispose() {
    for (final controller in _inputs.values) {
      controller.dispose();
    }
    _amountFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final received = _received;
    final difference = received == null ? null : received - widget.total;
    final remaining = difference == null ? null :
        (difference < Decimal.zero ? -difference : Decimal.zero);
    final change = difference == null ? null :
        (difference > Decimal.zero ? difference : Decimal.zero);
    final primary = widget.displayCurrency;
    final other = primary == 'USD' ? 'KHR' : primary == 'KHR' ? 'USD' : null;
    Decimal? displayAmount(Decimal? amount, String currency) =>
        amount == null ? null : _convert(amount, widget.currency, currency);
    final invalid = received == null;
    final short = remaining != null && remaining > Decimal.zero;
    final statusColor = invalid || short ? red : green;
    final activeCurrency = _currency(_selectedMode);
    final totalSecondary = other == null ? null : _convert(widget.total, widget.currency, other);

    Widget summaryLine(String label, Decimal? amount) => Row(
      children: [
        Expanded(child: Text(label, style: const TextStyle(color: muted))),
        Text(_money(displayAmount(amount, primary), primary), style: const TextStyle(fontWeight: FontWeight.w600)),
      ],
    );

    return Dialog(
      backgroundColor: Colors.white,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 20),
      child: SizedBox(
        width: 680,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Container(
            color: red,
            padding: const EdgeInsets.fromLTRB(24, 10, 12, 10),
            child: Row(children: [
              const Expanded(child: Text('Payment (F8)',
                style: TextStyle(color: Colors.white, fontSize: 22, fontWeight: FontWeight.w700))),
              IconButton(
                tooltip: 'Close payment',
                onPressed: () => Navigator.pop(context),
                icon: const Icon(Icons.close, color: Colors.white),
              ),
            ]),
          ),
          Flexible(child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(24, 20, 24, 20),
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Text(widget.customer, textAlign: TextAlign.center,
                style: const TextStyle(color: muted, fontSize: 13)),
              const SizedBox(height: 6),
              Text('AMOUNT DUE · $primary', textAlign: TextAlign.center,
                style: const TextStyle(color: muted, fontSize: 12, letterSpacing: 1.2, fontWeight: FontWeight.w600)),
              FittedBox(fit: BoxFit.scaleDown, child: Text(_money(displayAmount(widget.total, primary), primary),
                style: const TextStyle(fontSize: 56, color: green, fontWeight: FontWeight.w700))),
              if (other != null)
                Text(_money(totalSecondary, other), textAlign: TextAlign.center,
                  style: const TextStyle(fontSize: 22, color: muted)),
              if (widget.exchange != null)
                Text('1 USD = ${_money(widget.exchange!.usdToKhr, "KHR")}',
                  textAlign: TextAlign.center, style: const TextStyle(color: muted, fontSize: 12)),
              const SizedBox(height: 20),
              const Text('Payment method', style: TextStyle(fontWeight: FontWeight.w600)),
              const SizedBox(height: 8),
              Wrap(spacing: 8, runSpacing: 8, children: [
                for (final mode in _inputs.keys)
                  ChoiceChip(
                    label: Text(mode),
                    selected: _selectedMode == mode,
                    selectedColor: const Color(0xffe0f2e8),
                    backgroundColor: Colors.white,
                    checkmarkColor: green,
                    avatar: _selectedMode == mode ? null : Icon(
                      mode.toLowerCase().contains('cash') ? Icons.payments_outlined :
                      mode.toLowerCase().contains('qr') ? Icons.qr_code : Icons.account_balance_wallet_outlined,
                      size: 18, color: muted),
                    onSelected: (_) => _selectMode(mode),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                  ),
              ]),
              const SizedBox(height: 16),
              TextField(
                key: ValueKey(_selectedMode),
                controller: _inputs[_selectedMode],
                focusNode: _amountFocus,
                autofocus: true,
                keyboardType: TextInputType.numberWithOptions(decimal: activeCurrency != 'KHR'),
                decoration: InputDecoration(
                  labelText: 'Amount Received ($activeCurrency)',
                  hintText: '0',
                  prefixText: activeCurrency == 'USD' ? r'$ ' : activeCurrency == 'KHR' ? '៛ ' : '',
                  border: OutlineInputBorder(borderRadius: BorderRadius.circular(9)),
                  errorText: _amount(_selectedMode) == null ? 'Enter a valid amount' : null,
                ),
                style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w600),
                onChanged: (_) => setState(() {}),
              ),
              const SizedBox(height: 8),
              Wrap(spacing: 8, runSpacing: 6, children: [
                for (final mode in _inputs.keys)
                  if (mode != _selectedMode && _inputs[mode]!.text.isNotEmpty)
                    InputChip(
                      label: Text('$mode: ${_money(_amount(mode), _currency(mode))}'),
                      onPressed: () => _selectMode(mode),
                      onDeleted: () => setState(() => _inputs[mode]!.clear()),
                    ),
              ]),
              const SizedBox(height: 12),
              summaryLine('Total received', received),
              const SizedBox(height: 6),
              summaryLine('Balance due', remaining),
              const SizedBox(height: 14),
              Container(
                padding: const EdgeInsets.all(16),
                decoration: BoxDecoration(
                  color: invalid || short ? const Color(0xfffff2f2) : const Color(0xffeaf6ef),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(children: [
                  Expanded(child: Text(invalid ? 'Check payment amounts' : short ? 'Balance due' : 'Change',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: statusColor))),
                  Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                    Text(_money(displayAmount(short ? remaining : change, primary), primary),
                      style: TextStyle(fontSize: 26, fontWeight: FontWeight.bold, color: statusColor)),
                    if (other != null)
                      Text(_money(invalid ? null : _convert((short ? remaining : change)!, widget.currency, other), other),
                        style: TextStyle(color: statusColor)),
                  ]),
                ]),
              ),
              const SizedBox(height: 16),
              SizedBox(height: 48, child: FilledButton(
                style: FilledButton.styleFrom(backgroundColor: green,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(9))),
                onPressed: null,
                child: const Text('Complete payment and print', style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600)),
              )),
              const SizedBox(height: 8),
              const Text('Payment preview only · Invoice posting and printing not connected',
                textAlign: TextAlign.center, style: TextStyle(color: muted, fontSize: 12)),
            ]),
          )),
        ]),
      ),
    );
  }
}
