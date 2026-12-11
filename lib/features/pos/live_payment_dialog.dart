import 'package:decimal/decimal.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import '../../core/theme.dart';
import 'live_exchange.dart';

/// Tender calculation only. No invoice or payment is posted by this dialog.
class LivePaymentDialog extends StatefulWidget {
  const LivePaymentDialog({
    super.key, required this.customer, required this.currency,
    required this.total, required this.modes, required this.exchange,
  });

  final String customer, currency;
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
    final other = widget.currency == 'USD' ? 'KHR' : widget.currency == 'KHR' ? 'USD' : null;
    Widget totalsRow(String label, Decimal? amount, {bool large = false}) =>
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 5),
          child: Row(children: [
            Expanded(child: Text(label)),
            Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
              Text(_money(amount, widget.currency),
                style: TextStyle(fontSize: large ? 26 : 18,
                  fontWeight: FontWeight.bold, color: large ? green : null)),
              if (other != null)
                Text(_money(amount == null ? null : _convert(amount, widget.currency, other), other),
                  style: const TextStyle(color: muted)),
            ]),
          ]),
        );
    return AlertDialog(
      title: const Text('Payment (F8)'),
      content: SizedBox(width: 540, child: SingleChildScrollView(
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(widget.customer, style: const TextStyle(color: muted)),
          totalsRow('Amount due', widget.total, large: true),
          if (widget.exchange != null)
            Text('1 USD = ${_money(widget.exchange!.usdToKhr, "KHR")}',
              textAlign: TextAlign.right, style: const TextStyle(color: muted)),
          const Divider(),
          for (final mode in _inputs.keys)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 5),
              child: TextField(
                controller: _inputs[mode],
                autofocus: mode == _inputs.keys.first,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                decoration: InputDecoration(
                  labelText: '$mode (${_currency(mode)})',
                  hintText: '0',
                  errorText: _amount(mode) == null ? 'Enter a valid amount' : null,
                ),
                onChanged: (_) => setState(() {}),
              ),
            ),
          const Divider(),
          totalsRow('Total received', received),
          totalsRow('Balance due', remaining),
          totalsRow('Change (equivalent)', change, large: true),
          if (received == null)
            const Text('Check amounts and exchange rate.', style: TextStyle(color: red)),
          const SizedBox(height: 8),
          const Text('Payment preview only. No transaction will be posted. Confirming payment and printing are not yet enabled.',
            style: TextStyle(color: muted, fontSize: 12)),
        ]),
      )),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Close')),
        const FilledButton(onPressed: null, child: Text('Complete payment and print')),
      ],
    );
  }
}
