import 'package:decimal/decimal.dart';
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';
import '../../core/theme.dart';
import 'live_exchange.dart';

/// Collect tender amounts. The cart posts a validated payment after confirmation.
class LivePaymentDialog extends StatefulWidget {
  const LivePaymentDialog({
    super.key, required this.customer, required this.currency,
    this.customerCurrency,
    required this.total, required this.modes, required this.exchange,
    required this.modeDetails,
  });

  final String customer, currency;
  final String? customerCurrency;
  String get displayCurrency => customerCurrency ?? currency;
  final Decimal total;
  final List<String> modes;
  final Map<String, dynamic> modeDetails;
  final LiveExchange? exchange;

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
  late String _changeCurrency = widget.displayCurrency;

  void _selectMode(String mode) {
    if (!_enabled(mode)) return;
    setState(() {
      _selectedMode = mode;
      for (final entry in _inputs.entries) {
        if (entry.key != mode) entry.value.clear();
      }
      if (!_cash(mode)) _inputs[mode]!.text = widget.total.toString();
    });
    _amountFocus.requestFocus();
    final controller = _inputs[mode]!;
    controller.selection = TextSelection(baseOffset: 0, extentOffset: controller.text.length);
  }

  String _currency(String mode) =>
      widget.modeDetails[mode]?['currency']?.toString() ?? widget.currency;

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
    if (_enabled(_selectedMode) && !_cash(_selectedMode)) {
      _inputs[_selectedMode]!.text = widget.total.toString();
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
    final totalSecondary = other == null ? null : _convert(widget.total, widget.currency, other);

    final selectedInput = _inputs[_selectedMode]!;
    final statusAmount = short ? remaining : change;
    final statusCurrency = short ? primary : _changeCurrency;
    final statusOther = statusCurrency == 'USD' ? 'KHR' : 'USD';
    final rawChange = displayAmount(change, _changeCurrency);
    final nativeChange = rawChange == null ? null : Decimal.parse(double.parse(rawChange.toString()).toStringAsFixed(_changeCurrency == 'KHR' ? 0 : 2));
    final needsRemark = change != null && change > Decimal.zero && _changeCurrency != widget.currency;
    final canComplete = _enabled(_selectedMode) && !invalid && !short && payable > Decimal.zero && nativeChange != null && (_cash(_selectedMode) || received == payable) && (!needsRemark || _remark.text.trim().isNotEmpty);

    Widget summaryLine(String label, Decimal? amount) => Row(
      children: [
        Expanded(child: Text(label, style: const TextStyle(color: muted, fontSize: 13))),
        Text(_money(displayAmount(amount, primary), primary), textAlign: TextAlign.right,
          style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
      ],
    );

    return Dialog(
      backgroundColor: Colors.white,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      child: LayoutBuilder(
        builder: (context, constraints) {
          // Keep the dialog non-scrolling. Scale the entire compact form only
          // when the available window is smaller than its natural dimensions.
          final width = constraints.maxWidth.clamp(0.0, 620.0).toDouble();
          return FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.center,
            child: SizedBox(
              width: width < 460 ? 460 : width,
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                Container(
                  color: red,
                  height: 46,
                  padding: const EdgeInsets.fromLTRB(18, 0, 6, 0),
                  child: Row(children: [
                    const Expanded(child: Text('Payment (F8)',
                      style: TextStyle(color: Colors.white, fontSize: 19, fontWeight: FontWeight.w700))),
                    IconButton(
                      tooltip: 'Close payment',
                      onPressed: () => Navigator.pop(context),
                      icon: const Icon(Icons.close, color: Colors.white),
                    ),
                  ]),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(18, 12, 18, 12),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                    Text(widget.customer, textAlign: TextAlign.center, maxLines: 1,
                      overflow: TextOverflow.ellipsis, style: const TextStyle(color: muted, fontSize: 12)),
                    Text('AMOUNT DUE · $primary', textAlign: TextAlign.center,
                      style: const TextStyle(color: muted, fontSize: 11, letterSpacing: 1, fontWeight: FontWeight.w600)),
                    SizedBox(height: 54, child: FittedBox(fit: BoxFit.scaleDown, alignment: Alignment.center,
                      child: Text(_money(displayAmount(widget.total, primary), primary),
                        style: const TextStyle(fontSize: 46, color: green, fontWeight: FontWeight.w700)))),
                    if (other != null)
                      Text(_money(totalSecondary, other), textAlign: TextAlign.center,
                        style: const TextStyle(fontSize: 18, color: muted, fontWeight: FontWeight.w500)),
                    const SizedBox(height: 12),
                    const Text('Payment method', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
                    const SizedBox(height: 4),
                    // Keep all methods accessible without growing the form.
                    if (_inputs.length > 4)
                      DropdownButtonFormField<String>(
                        initialValue: _selectedMode,
                        isExpanded: true,
                        decoration: const InputDecoration(isDense: true, border: OutlineInputBorder()),
                        items: [for (final mode in _inputs.keys)
                          DropdownMenuItem(value: mode, enabled: _enabled(mode), child: Text(_enabled(mode) ? mode : '$mode (Unavailable)', overflow: TextOverflow.ellipsis))],
                        onChanged: (mode) { if (mode != null) { _selectMode(mode); } },
                      )
                    else
                      Row(children: [
                        for (final mode in _inputs.keys)
                          Expanded(child: Padding(
                            padding: const EdgeInsets.only(right: 4),
                            child: ChoiceChip(
                              label: Text(mode, maxLines: 1, overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 12)),
                              selected: _selectedMode == mode,
                              selectedColor: const Color(0xffe0f2e8),
                              backgroundColor: Colors.white,
                              checkmarkColor: green,
                              visualDensity: VisualDensity.compact,
                              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                              onSelected: _enabled(mode) ? (_) => _selectMode(mode) : null,
                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                            ),
                          )),
                      ]),
                    if (widget.modes.any((mode) => !_enabled(mode)))
                      Padding(
                        padding: const EdgeInsets.only(top: 4),
                        child: Text(widget.modes.where((mode) => !_enabled(mode)).map((mode) => '$mode: ${_reason(mode)}').join(' · '),
                          maxLines: 2, overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontSize: 11, color: muted)),
                      ),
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
                      decoration: InputDecoration(
                        labelText: 'Amount Received ($activeCurrency)',
                        hintText: '0',
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
                        prefixText: activeCurrency == 'USD' ? r'$ ' : activeCurrency == 'KHR' ? '៛ ' : '',
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
                        errorText: _amount(_selectedMode) == null ? 'Enter a valid amount' : null,
                      ),
                      style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w600),
                      onChanged: (_) => setState(() {}),
                    ),
                    const SizedBox(height: 6),
                    summaryLine('Total received', received),
                    const SizedBox(height: 3),
                    summaryLine('Balance', remaining),
                    if (_cash(_selectedMode) && change != null && change > Decimal.zero)
                      Row(children: [
                        const Expanded(child: Text('Change currency', style: TextStyle(fontSize: 12))),
                        for (final unit in ['USD', 'KHR'])
                          Padding(padding: const EdgeInsets.only(left: 4), child: ChoiceChip(
                            label: Text(unit), selected: _changeCurrency == unit,
                            visualDensity: VisualDensity.compact,
                            onSelected: (_) => setState(() => _changeCurrency = unit),
                          )),
                      ]),
                    const SizedBox(height: 8),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                      decoration: BoxDecoration(
                        color: invalid || short ? const Color(0xfffff2f2) : const Color(0xffeaf6ef),
                        borderRadius: BorderRadius.circular(8),
                      ),
                      child: Row(children: [
                        Expanded(child: Text(invalid ? 'Check payment amounts' : short ? 'Balance' : 'Change',
                          style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold, color: statusColor))),
                        Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                          Text(_money(short ? displayAmount(statusAmount, statusCurrency) : nativeChange, statusCurrency), textAlign: TextAlign.right,
                            style: TextStyle(fontSize: 23, fontWeight: FontWeight.bold, color: statusColor)),
                          if (other != null)
                            Text(_money(short ? displayAmount(statusAmount, statusOther) : (nativeChange == null ? null : _convert(nativeChange, statusCurrency, statusOther)), statusOther), textAlign: TextAlign.right,
                              style: TextStyle(fontSize: 12, color: statusColor)),
                        ]),
                      ]),
                    ),
                    const SizedBox(height: 8),
                    TextField(
                      controller: _remark,
                      maxLength: 500,
                      maxLines: 1,
                      decoration: InputDecoration(labelText: needsRemark ? 'Remark (required for other-currency change)' : 'Remark (optional)', counterText: '', isDense: true, border: const OutlineInputBorder()),
                      onChanged: (_) => setState(() {}),
                    ),
                    if (needsRemark) const Text('Change is recorded only; reconcile cash currencies separately.', style: TextStyle(fontSize: 11, color: muted)),
                    const SizedBox(height: 10),
                    SizedBox(height: 40, child: FilledButton(
                      style: FilledButton.styleFrom(backgroundColor: green,
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8))),
                      onPressed: canComplete ? () {
                        final amount = _amount(_selectedMode);
                        if (amount == null || amount <= Decimal.zero) return;
                        final amounts = <String, double>{_selectedMode: double.parse(amount.toString())};
                        Navigator.pop(context, <String, dynamic>{
                          'tenders': amounts,
                          'change_currency': _changeCurrency,
                          'change_amount': double.parse(nativeChange.toString()),
                          'remark': _remark.text.trim(),
                        });
                      } : null,
                      child: const Text('Complete payment and print', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600)),
                    )),
                  ]),
                ),
              ]),
            ),
          );
        },
      ),
    );
  }
}
