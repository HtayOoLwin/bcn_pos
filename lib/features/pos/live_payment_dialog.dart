import 'package:decimal/decimal.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import '../../core/theme.dart';
import 'live_exchange.dart';

/// Collect tender amounts. The cart posts a validated payment after confirmation.
class LivePaymentDialog extends StatefulWidget {
  const LivePaymentDialog({
    super.key, required this.customer, required this.currency,
    this.customerCurrency,
    required this.total, required this.modes, required this.exchange,
    required this.modeDetails, this.previousTender,
  });

  final String customer, currency;
  final String? customerCurrency;
  String get displayCurrency => customerCurrency ?? currency;
  final Decimal total;
  final List<String> modes;
  final Map<String, dynamic> modeDetails;
  final LiveExchange? exchange;
  final Map<String, dynamic>? previousTender;

  @override
  State<LivePaymentDialog> createState() => _LivePaymentDialogState();
}

class _LivePaymentDialogState extends State<LivePaymentDialog> {
  late final _inputs = {
    for (final mode in widget.modes.toSet()) mode: TextEditingController(),
  };

  bool _enabled(String mode) => widget.modeDetails[mode] is Map &&
      widget.modeDetails[mode]['enabled'] == true;
  String _reason(String mode) =>
      widget.modeDetails[mode]?['reason']?.toString() ?? 'Unavailable';
  bool _cash(String mode) => widget.modeDetails[mode]?['type'] == 'Cash';

  late String _selectedMode = _inputs.keys.firstWhere(
    (mode) => _enabled(mode) && _cash(mode),
    orElse: () => _inputs.keys.firstWhere(_enabled, orElse: () => _inputs.keys.first),
  );
  final _amountFocus = FocusNode();
  final _remark = TextEditingController();

  void _selectMode(String mode) {
    if (!_enabled(mode)) return;
    setState(() {
      _selectedMode = mode;
      for (final entry in _inputs.entries) {
        if (entry.key != mode) entry.value.clear();
      }
      if (!_cash(mode)) _inputs[mode]!.text = _groupAmount(widget.total.toString());
    });
    _amountFocus.requestFocus();
    final controller = _inputs[mode]!;
    controller.selection = TextSelection(baseOffset: 0, extentOffset: controller.text.length);
  }

  String _currency(String mode) =>
      widget.modeDetails[mode]?['currency']?.toString() ?? widget.currency;

  String _groupAmount(String value) {
    final parts = value.split('.');
    final whole = parts.first;
    final out = StringBuffer();
    for (var i = 0; i < whole.length; i++) {
      if (i > 0 && (whole.length - i) % 3 == 0) out.write(',');
      out.write(whole[i]);
    }
    if (parts.length > 1) {
      out.write('.');
      out.write(parts[1]);
    }
    return out.toString();
  }

  Decimal? _amount(String mode) {
    final value = _inputs[mode]!.text.trim().replaceAll(',', '');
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
    if (!_enabled(_selectedMode)) return null;
    final amount = _amount(_selectedMode);
    return amount == null ? null : _convert(amount, _currency(_selectedMode), widget.currency);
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
  void initState() {
    super.initState();
    final previous = widget.previousTender;
    final tenders = previous?['tenders'];
    if (previous?['change_currency'] == widget.currency && tenders is Map && tenders.length == 1) {
      final mode = tenders.keys.first.toString();
      if (_inputs.containsKey(mode) && _enabled(mode)) {
        _selectedMode = mode;
        if (_cash(mode)) {
          final amount = Decimal.tryParse(tenders.values.first.toString());
          if (amount != null && amount >= Decimal.zero) {
            _inputs[mode]!.text = _groupAmount(amount.toString());
          }
        }
        _remark.text = previous?['remark']?.toString() ?? '';
      }
    }
    if (_enabled(_selectedMode) && !_cash(_selectedMode)) {
      _inputs[_selectedMode]!.text = _groupAmount(widget.total.toString());
    }
  }

  @override
  void dispose() {
    for (final controller in _inputs.values) {
      controller.dispose();
    }
    _amountFocus.dispose();
    _remark.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final received = _received;
    final payable = Decimal.parse(double.parse(widget.total.toString())
        .toStringAsFixed(widget.currency == 'KHR' ? 0 : 2));
    final difference = received == null ? null : received - payable;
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
    final totalSecondary = other == null ? null : _convert(payable, widget.currency, other);

    final selectedInput = _inputs[_selectedMode]!;
    final statusAmount = short ? remaining : change;
    // Change is displayed in both currencies. The invoice currency is the
    // reference amount; actual change denomination can be noted in Remark.
    final statusCurrency = widget.currency;
    final statusOther = statusCurrency == 'USD' ? 'KHR' : 'USD';
    final nativeChange = change;
    final canComplete = _enabled(_selectedMode) && !invalid && !short &&
        payable > Decimal.zero && nativeChange != null &&
        (_cash(_selectedMode) || received == payable);

    void complete() {
      if (!canComplete) return;
      final amount = _amount(_selectedMode);
      if (amount == null || amount <= Decimal.zero) return;
      Navigator.pop(context, <String, dynamic>{
        'tenders': <String, double>{_selectedMode: double.parse(amount.toString())},
        'change_currency': widget.currency,
        'change_amount': double.parse(nativeChange.toString()),
        'remark': _remark.text.trim(),
      });
    }

    return Dialog(
      backgroundColor: Colors.white,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      insetPadding: const EdgeInsets.all(16),
      child: SizedBox(
        width: 440,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Container(
            color: blue,
            height: 40,
            padding: const EdgeInsets.only(left: 12, right: 2),
            child: Row(children: [
              const Expanded(child: Text('Payment (F8)',
                style: TextStyle(color: Colors.white, fontSize: 17, fontWeight: FontWeight.bold))),
              IconButton(tooltip: 'Close', onPressed: () => Navigator.pop(context),
                icon: const Icon(Icons.close, color: Colors.white, size: 20)),
            ]),
          ),
          Flexible(child: SingleChildScrollView(
            padding: const EdgeInsets.all(12),
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
              Row(children: [
                Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(widget.customer, maxLines: 1, overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
                  const Text('Amount Due', style: TextStyle(color: muted, fontSize: 12)),
                ])),
                const SizedBox(width: 8),
                Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                  FittedBox(fit: BoxFit.scaleDown, child: Text(_money(displayAmount(payable, primary), primary),
                    style: const TextStyle(fontSize: 30, color: green, fontWeight: FontWeight.bold))),
                  if (other != null) Text(_money(totalSecondary, other),
                    style: const TextStyle(color: muted, fontSize: 13)),
                ])),
              ]),
              const Divider(height: 14),
              if (_inputs.length > 4)
                DropdownButtonFormField<String>(
                  initialValue: _selectedMode,
                  isExpanded: true,
                  decoration: const InputDecoration(contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 6)),
                  items: [for (final mode in _inputs.keys)
                    DropdownMenuItem(value: mode, enabled: _enabled(mode),
                      child: Tooltip(message: _enabled(mode) ? mode : _reason(mode),
                        child: Text(mode, overflow: TextOverflow.ellipsis)))],
                  onChanged: (mode) {
                    if (mode != null) {
                      _selectMode(mode);
                    }
                  },
                )
              else
                Wrap(spacing: 6, runSpacing: 4, children: [
                  for (final mode in _inputs.keys)
                    Tooltip(message: _enabled(mode) ? mode : _reason(mode),
                      child: ChoiceChip(
                        label: Text(mode, style: const TextStyle(fontSize: 12)),
                        selected: _selectedMode == mode,
                        selectedColor: greenTint,
                        checkmarkColor: green,
                        visualDensity: VisualDensity.compact,
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        onSelected: _enabled(mode) ? (_) => _selectMode(mode) : null,
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
                      )),
                ]),
              if (!_inputs.keys.any(_enabled))
                const Padding(padding: EdgeInsets.only(top: 4),
                  child: Text('No available payment method.', style: TextStyle(color: red, fontSize: 12))),
              const SizedBox(height: 10),
              TextField(
                key: ValueKey(_selectedMode),
                controller: selectedInput,
                enabled: _enabled(_selectedMode),
                readOnly: !_cash(_selectedMode),
                textAlign: TextAlign.right,
                focusNode: _amountFocus,
                autofocus: true,
                keyboardType: TextInputType.numberWithOptions(decimal: activeCurrency != 'KHR'),
                inputFormatters: [
                  TextInputFormatter.withFunction((oldValue, newValue) {
                    final text = String.fromCharCodes(newValue.text.runes.map((r) =>
                      r >= 0x1040 && r <= 0x1049 ? r - 0x1040 + 48 :
                      r >= 0x17e0 && r <= 0x17e9 ? r - 0x17e0 + 48 : r));
                    var raw = text.replaceAll(',', '');
                    var cursor = newValue.selection.extentOffset;
                    if (cursor < 0) cursor = text.length;
                    var logical = text.substring(0, cursor.clamp(0, text.length).toInt())
                        .replaceAll(',', '').length;
                    // Backspace over a grouping comma should delete the digit
                    // before it instead of immediately reinserting the comma.
                    if (oldValue.selection.isCollapsed &&
                        newValue.selection.isCollapsed &&
                        oldValue.text.length == text.length + 1 &&
                        oldValue.text.replaceAll(',', '') == raw &&
                        oldValue.selection.extentOffset == cursor + 1 &&
                        logical > 0) {
                      raw = raw.substring(0, logical - 1) + raw.substring(logical);
                      logical--;
                    }
                    final valid = activeCurrency == 'KHR'
                      ? RegExp(r'^\d{0,12}$').hasMatch(raw)
                      : RegExp(r'^\d{0,12}(\.\d{0,2})?$').hasMatch(raw);
                    if (!valid) return oldValue;
                    final formatted = _groupAmount(raw);
                    var offset = 0;
                    var count = 0;
                    while (offset < formatted.length && count < logical) {
                      if (formatted[offset] != ',') count++;
                      offset++;
                    }
                    return TextEditingValue(
                      text: formatted,
                      selection: TextSelection.collapsed(offset: offset),
                    );
                  }),
                ],
                decoration: InputDecoration(
                  labelText: 'Received ($activeCurrency)',
                  hintText: '0',
                  prefixText: activeCurrency == 'USD' ? r'$ ' : activeCurrency == 'KHR' ? '៛ ' : '',
                  contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                  errorText: _amount(_selectedMode) == null ? 'Invalid amount' : null,
                ),
                style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w600),
                onChanged: (_) => setState(() {}),
                onSubmitted: (_) => complete(),
              ),
              const SizedBox(height: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                decoration: BoxDecoration(
                  color: invalid || short ? const Color(0xfffff2f2) : const Color(0xffeaf6ef),
                  borderRadius: BorderRadius.circular(6)),
                child: Row(children: [
                  Expanded(child: Text(invalid ? 'Invalid amount' : short ? 'Balance' : 'Change',
                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold, color: statusColor))),
                  Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                    FittedBox(fit: BoxFit.scaleDown, child: Text(_money(statusAmount, statusCurrency),
                      style: TextStyle(fontSize: 21, fontWeight: FontWeight.bold, color: statusColor))),
                    if (other != null)
                      Text(_money(statusAmount == null ? null : _convert(statusAmount, statusCurrency, statusOther), statusOther),
                        style: TextStyle(fontSize: 12, color: statusColor)),
                  ])),
                ]),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _remark, maxLength: 500, maxLines: 1,
                decoration: const InputDecoration(hintText: 'Remark (optional)', counterText: '',
                  contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 8)),
                style: const TextStyle(fontSize: 13),
              ),
              const SizedBox(height: 8),
              SizedBox(height: 38, child: FilledButton(
                onPressed: canComplete ? complete : null,
                child: const Text('Complete & Print', style: TextStyle(fontWeight: FontWeight.w600)),
              )),
            ]),
          )),
        ]),
      ),
    );
  }
}
).hasMatch(ungrouped)
                      : RegExp(r'^\d{0,12}(\.\d{0,2})?$').hasMatch(text);
                    return valid ? newValue.copyWith(text: text, composing: TextRange.empty) : oldValue;
                  }),
                ],
                decoration: InputDecoration(
                  labelText: 'Received ($activeCurrency)',
                  hintText: '0',
                  prefixText: activeCurrency == 'USD' ? r'$ ' : activeCurrency == 'KHR' ? '៛ ' : '',
                  contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                  errorText: _amount(_selectedMode) == null ? 'Invalid amount' : null,
                ),
                style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w600),
                onChanged: (_) => setState(() {}),
                onSubmitted: (_) => complete(),
              ),
              const SizedBox(height: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                decoration: BoxDecoration(
                  color: invalid || short ? const Color(0xfffff2f2) : const Color(0xffeaf6ef),
                  borderRadius: BorderRadius.circular(6)),
                child: Row(children: [
                  Expanded(child: Text(invalid ? 'Invalid amount' : short ? 'Balance' : 'Change',
                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold, color: statusColor))),
                  Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                    FittedBox(fit: BoxFit.scaleDown, child: Text(_money(statusAmount, statusCurrency),
                      style: TextStyle(fontSize: 21, fontWeight: FontWeight.bold, color: statusColor))),
                    if (other != null)
                      Text(_money(statusAmount == null ? null : _convert(statusAmount, statusCurrency, statusOther), statusOther),
                        style: TextStyle(fontSize: 12, color: statusColor)),
                  ])),
                ]),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _remark, maxLength: 500, maxLines: 1,
                decoration: const InputDecoration(hintText: 'Remark (optional)', counterText: '',
                  contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 8)),
                style: const TextStyle(fontSize: 13),
              ),
              const SizedBox(height: 8),
              SizedBox(height: 38, child: FilledButton(
                onPressed: canComplete ? complete : null,
                child: const Text('Complete & Print', style: TextStyle(fontWeight: FontWeight.w600)),
              )),
            ]),
          )),
        ]),
      ),
    );
  }
}
).hasMatch(ungrouped);
                    return valid ? newValue.copyWith(text: text, composing: TextRange.empty) : oldValue;
                  }),
                ],
                decoration: InputDecoration(
                  labelText: 'Received ($activeCurrency)',
                  hintText: '0',
                  prefixText: activeCurrency == 'USD' ? r'$ ' : activeCurrency == 'KHR' ? '៛ ' : '',
                  contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                  errorText: _amount(_selectedMode) == null ? 'Invalid amount' : null,
                ),
                style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w600),
                onChanged: (_) => setState(() {}),
                onSubmitted: (_) => complete(),
              ),
              const SizedBox(height: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                decoration: BoxDecoration(
                  color: invalid || short ? const Color(0xfffff2f2) : const Color(0xffeaf6ef),
                  borderRadius: BorderRadius.circular(6)),
                child: Row(children: [
                  Expanded(child: Text(invalid ? 'Invalid amount' : short ? 'Balance' : 'Change',
                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold, color: statusColor))),
                  Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                    FittedBox(fit: BoxFit.scaleDown, child: Text(_money(statusAmount, statusCurrency),
                      style: TextStyle(fontSize: 21, fontWeight: FontWeight.bold, color: statusColor))),
                    if (other != null)
                      Text(_money(statusAmount == null ? null : _convert(statusAmount, statusCurrency, statusOther), statusOther),
                        style: TextStyle(fontSize: 12, color: statusColor)),
                  ])),
                ]),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _remark, maxLength: 500, maxLines: 1,
                decoration: const InputDecoration(hintText: 'Remark (optional)', counterText: '',
                  contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 8)),
                style: const TextStyle(fontSize: 13),
              ),
              const SizedBox(height: 8),
              SizedBox(height: 38, child: FilledButton(
                onPressed: canComplete ? complete : null,
                child: const Text('Complete & Print', style: TextStyle(fontWeight: FontWeight.w600)),
              )),
            ]),
          )),
        ]),
      ),
    );
  }
}
).hasMatch(ungrouped)
                      : RegExp(r'^\d{0,12}(\.\d{0,2})?$').hasMatch(text);
                    return valid ? newValue.copyWith(text: text, composing: TextRange.empty) : oldValue;
                  }),
                ],
                decoration: InputDecoration(
                  labelText: 'Received ($activeCurrency)',
                  hintText: '0',
                  prefixText: activeCurrency == 'USD' ? r'$ ' : activeCurrency == 'KHR' ? '៛ ' : '',
                  contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
                  errorText: _amount(_selectedMode) == null ? 'Invalid amount' : null,
                ),
                style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w600),
                onChanged: (_) => setState(() {}),
                onSubmitted: (_) => complete(),
              ),
              const SizedBox(height: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                decoration: BoxDecoration(
                  color: invalid || short ? const Color(0xfffff2f2) : const Color(0xffeaf6ef),
                  borderRadius: BorderRadius.circular(6)),
                child: Row(children: [
                  Expanded(child: Text(invalid ? 'Invalid amount' : short ? 'Balance' : 'Change',
                    style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold, color: statusColor))),
                  Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                    FittedBox(fit: BoxFit.scaleDown, child: Text(_money(statusAmount, statusCurrency),
                      style: TextStyle(fontSize: 21, fontWeight: FontWeight.bold, color: statusColor))),
                    if (other != null)
                      Text(_money(statusAmount == null ? null : _convert(statusAmount, statusCurrency, statusOther), statusOther),
                        style: TextStyle(fontSize: 12, color: statusColor)),
                  ])),
                ]),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _remark, maxLength: 500, maxLines: 1,
                decoration: const InputDecoration(hintText: 'Remark (optional)', counterText: '',
                  contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 8)),
                style: const TextStyle(fontSize: 13),
              ),
              const SizedBox(height: 8),
              SizedBox(height: 38, child: FilledButton(
                onPressed: canComplete ? complete : null,
                child: const Text('Complete & Print', style: TextStyle(fontWeight: FontWeight.w600)),
              )),
            ]),
          )),
        ]),
      ),
    );
  }
}
