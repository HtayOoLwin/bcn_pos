import 'package:decimal/decimal.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import '../../core/theme.dart';
import 'live_exchange.dart';
import 'mixed_cash_tender.dart';

/// Collect tender amounts. The cart posts a validated payment after confirmation.
class LivePaymentDialog extends StatefulWidget {
  const LivePaymentDialog({
    super.key, required this.customer, required this.currency,
    this.customerCurrency,
    required this.total, required this.modes, required this.exchange,
    required this.modeDetails, this.previousTender, this.offline = false,
  });

  final bool offline;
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
    (mode) => _enabled(mode) && _cash(mode) && _currency(mode) == widget.currency,
    orElse: () => _inputs.keys.firstWhere(_enabled, orElse: () => _inputs.keys.first),
  );
  bool _split = false;
  final List<String> _splitModes = [];
  String? _changeMode;
  List<String> get _profileModes => _inputs.keys.where(
      (mode) => ProfileSplitTender.valid(widget.modeDetails[mode])).toList();
  bool get _profileAvailable => _profileModes.length > 1;
  String? _changeCurrency;
  bool get _mixedAvailable => _profileAvailable || MixedCashTender.accounts(widget.modeDetails) != null &&
      _inputs.containsKey(MixedCashTender.usdMode) && _inputs.containsKey(MixedCashTender.khrMode);
  final _amountFocus = FocusNode();
  final _remark = TextEditingController();

  void _selectMode(String mode) {
    if (!_enabled(mode)) return;
    setState(() {
      _split = false;
      _splitModes.clear();
      _changeMode = null;
      _changeCurrency = _currency(mode);
      _selectedMode = mode;
      for (final entry in _inputs.entries) {
        if (entry.key != mode) entry.value.clear();
      }
      if (!_cash(mode)) {
        final value = _convert(widget.total, widget.currency, _currency(mode));
        if (value != null) {
          try {
            _inputs[mode]!.text = _groupAmount(MixedCashTender.round(value, _currency(mode)).toString());
          } on FormatException { _inputs[mode]!.clear(); }
        }
      }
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

  TextInputFormatter _amountFormatter(String currency) =>
      TextInputFormatter.withFunction((oldValue, newValue) {
        final text = String.fromCharCodes(newValue.text.runes.map((r) =>
          r >= 0x1040 && r <= 0x1049 ? r - 0x1040 + 48 :
          r >= 0x17e0 && r <= 0x17e9 ? r - 0x17e0 + 48 : r));
        var raw = text.replaceAll(',', '');
        final cursor = newValue.selection.extentOffset < 0
            ? text.length
            : newValue.selection.extentOffset.clamp(0, text.length).toInt();
        var logical = text.substring(0, cursor).replaceAll(',', '').length;
        if (oldValue.selection.isCollapsed &&
            newValue.selection.isCollapsed &&
            oldValue.text.length == text.length + 1 &&
            oldValue.text.replaceAll(',', '') == raw &&
            oldValue.selection.extentOffset == cursor + 1 &&
            logical > 0) {
          raw = raw.substring(0, logical - 1) + raw.substring(logical);
          logical--;
        }
        final valid = currency == 'KHR'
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
      });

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

  List<String> get _splitEligibleModes => _profileAvailable
      ? _profileModes
      : [MixedCashTender.usdMode, MixedCashTender.khrMode].where(_enabled).toList();

  List<String> get _activeModes => _split ? _splitModes : [_selectedMode];

  List<String> get _availableSplitModes => _splitEligibleModes
      .where((mode) => !_splitModes.contains(mode)).toList();

  Map<String, double>? get _tenders {
    final result = <String, double>{};
    for (final mode in _activeModes) {
      if (!_enabled(mode)) return null;
      final value = _amount(mode);
      if (value == null) return null;
      if (value > Decimal.zero) result[mode] = double.parse(value.toString());
    }
    return result;
  }

  Decimal? get _received {
    final values = _tenders;
    if (values == null) return null;
    var total = Decimal.zero;
    for (final entry in values.entries) {
      final converted = _convert(MixedCashTender.n(entry.value), _currency(entry.key), widget.currency);
      if (converted == null) return null;
      total += converted;
    }
    return total;
  }

  void _selectSplit() {
    if (!_mixedAvailable || _split) return;
    final eligible = _splitEligibleModes;
    if (eligible.isEmpty) return;
    final initial = eligible.contains(_selectedMode) ? _selectedMode :
        eligible.firstWhere((mode) => _cash(mode) && _currency(mode) == widget.currency,
            orElse: () => eligible.first);
    setState(() {
      _split = true;
      _splitModes
        ..clear()
        ..add(initial);
      _changeMode = null;
      for (final entry in _inputs.entries) {
        if (entry.key != initial) entry.value.clear();
      }
      _changeCurrency = widget.currency;
    });
  }

  void _addSplitPayment() {
    final available = _availableSplitModes;
    if (available.isEmpty) return;
    setState(() {
      final mode = available.first;
      _inputs[mode]!.clear();
      _splitModes.add(mode);
    });
  }

  void _replaceSplitPayment(String previous, String next) {
    if (previous == next || !_availableSplitModes.contains(next)) return;
    final index = _splitModes.indexOf(previous);
    if (index < 0) return;
    setState(() {
      _inputs[previous]!.clear();
      _inputs[next]!.clear();
      _splitModes[index] = next;
      if (_changeMode == previous) _changeMode = null;
    });
  }

  void _removeSplitPayment(String mode) {
    if (_splitModes.length <= 1 || !_splitModes.contains(mode)) return;
    setState(() {
      _splitModes.remove(mode);
      _inputs[mode]!.clear();
      if (_changeMode == mode) _changeMode = null;
    });
  }

  IconData _paymentIcon(String mode) {
    if (_cash(mode)) {
      return _currency(mode) == 'USD' ? Icons.payments_outlined : Icons.account_balance_wallet_outlined;
    }
    if (mode.toLowerCase().contains('qr')) return Icons.qr_code;
    return Icons.account_balance_outlined;
  }

  Widget _changeChoice({
    required String mode, required bool selected,
    required Decimal? amount, Decimal? roundingKhr, required VoidCallback onSelected,
  }) {
    return Tooltip(
      message: amount == null ? 'This method cannot return the required change.' : mode,
      child: OutlinedButton(
        key: ValueKey('split-change-$mode'),
        onPressed: amount == null ? null : onSelected,
        style: OutlinedButton.styleFrom(
          backgroundColor: selected ? const Color(0xffd1fae5) : Colors.white,
          foregroundColor: selected ? green : const Color(0xff334155),
          side: BorderSide(color: selected ? green : const Color(0xffcbd5e1)),
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        ),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Row(mainAxisSize: MainAxisSize.min, children: [
            if (selected) ...[
              const Icon(Icons.check, size: 15),
              const SizedBox(width: 3),
            ],
            Flexible(child: Text(mode, maxLines: 1, overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 12))),
          ]),
          const SizedBox(height: 3),
          Text(amount == null ? 'Unavailable' : _money(amount, _currency(mode)),
            textAlign: TextAlign.center, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
          if (roundingKhr != null && roundingKhr > Decimal.zero)
            Text('Extra change +${_money(roundingKhr, 'KHR')}',
              textAlign: TextAlign.center, style: const TextStyle(fontSize: 11)),
        ]),
      ),
    );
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
    if (tenders is Map && tenders.length == 1) {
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
    if (_mixedAvailable && tenders is Map && tenders.isNotEmpty &&
        (tenders.length > 1 || tenders.keys.any((mode) => _currency(mode.toString()) != widget.currency)) &&
        tenders.keys.every((mode) => _inputs.containsKey(mode) && _enabled(mode.toString()) && (_cash(mode.toString()) || _profileModes.contains(mode.toString()))) &&
        (tenders.length == 1 || tenders.keys.every((mode) => _splitEligibleModes.contains(mode.toString())))) {
      _split = tenders.length > 1;
      if (_split) {
        _splitModes.addAll(tenders.keys.map((mode) => mode.toString()));
      }
      _selectedMode = tenders.keys.first.toString();
      _changeCurrency = previous?['change_currency']?.toString();
      _changeMode = previous?['change_mode']?.toString();
      for (final entry in tenders.entries) {
        final value = Decimal.tryParse(entry.value.toString());
        if (value != null && value > Decimal.zero) _inputs[entry.key]!.text = _groupAmount(value.toString());
      }
      _remark.text = previous?['remark']?.toString() ?? '';
    }
    if (previous?['change_mode'] is String) {
      _changeMode = previous?['change_mode']?.toString();
    }
    if (!_split && _enabled(_selectedMode) && !_cash(_selectedMode)) {
      final value = _convert(widget.total, widget.currency, _currency(_selectedMode));
      if (value != null) {
        try {
          _inputs[_selectedMode]!.text = _groupAmount(MixedCashTender.round(value, _currency(_selectedMode)).toString());
        } on FormatException { _inputs[_selectedMode]!.clear(); }
      }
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
    final rawShort = remaining != null && remaining > Decimal.zero;
    final activeCurrency = _currency(_selectedMode);
    final totalSecondary = other == null ? null : _convert(payable, widget.currency, other);

    final selectedInput = _inputs[_selectedMode]!;
    final tenders = _tenders;
    final effectiveMode = _split && tenders != null && tenders.length == 1
        ? tenders.keys.first : _selectedMode;
    final mixed = tenders != null && tenders.isNotEmpty &&
        (tenders.length > 1 || _currency(tenders.keys.first) != widget.currency);
    final confirmedTenders = tenders ?? <String, double>{};
    final profileTenders = confirmedTenders.isNotEmpty &&
        confirmedTenders.keys.every((mode) => _profileModes.contains(mode));
    final drawerEnabled = !widget.offline && profileTenders &&
        change != null && change > Decimal.zero && confirmedTenders.keys.every((mode) =>
          _cash(mode) && widget.modeDetails[mode]['drawer_change'] == true);
    Decimal roundingLimit(String mode) {
      if (!drawerEnabled) return Decimal.zero;
      var limit = Decimal.fromInt(100);
      for (final method in {...confirmedTenders.keys, mode}) {
        final value = widget.modeDetails[method]?['change_rounding_max_khr'];
        if (widget.modeDetails[method]?['rounded_change'] != true ||
            value is! num || value <= 0 || value > 100 || value != value.round()) {
          return Decimal.zero;
        }
        final nativeLimit = MixedCashTender.n(value);
        if (nativeLimit < limit) limit = nativeLimit;
      }
      return limit;
    }
    final cashModes = drawerEnabled
        ? _profileModes.where((mode) => _cash(mode) &&
            widget.modeDetails[mode]['drawer_change'] == true).toList()
        : profileTenders ? confirmedTenders.keys.where(_cash).toList() : <String>[];
    final changeMode = cashModes.contains(_changeMode) ? _changeMode! :
        cashModes.firstWhere((mode) => _currency(mode) == widget.currency,
            orElse: () => cashModes.isEmpty ? '' : cashModes.first);
    final dynamicPayment = profileTenders &&
        (mixed || confirmedTenders.keys.any((mode) => !_cash(mode)) ||
            (drawerEnabled && changeMode != effectiveMode));
    final hasNonCashTender = dynamicPayment && confirmedTenders.keys.any((mode) => !_cash(mode));
    final changeUnit = dynamicPayment ? (changeMode.isEmpty ? widget.currency : _currency(changeMode)) :
        (mixed ? (_split ? (_changeCurrency ?? widget.currency) : activeCurrency) : widget.currency);
    Decimal? nativeChange = change;
    String? mixedError;
    if (dynamicPayment) {
      nativeChange = null;
      try {
        final selected = ProfileSplitTender.selected(confirmedTenders, widget.modeDetails,
          changeMode: drawerEnabled ? changeMode : null);
        if (widget.exchange == null) throw const FormatException('Exchange rate unavailable.');
        nativeChange = ProfileSplitTender.calculate(confirmedTenders, selected, widget.currency, payable,
            widget.exchange!.usdToKhr, changeMode, allowDrawerChange: drawerEnabled,
            allowRoundedChange: roundingLimit(changeMode) > Decimal.zero,
            maxRoundingKhr: roundingLimit(changeMode));
      } on FormatException catch (error) { mixedError = error.message.toString(); }
    } else if (mixed) {
      nativeChange = null;
      try {
        if (!_mixedAvailable || widget.exchange == null) throw const FormatException('Mixed cash not configured.');
        nativeChange = MixedCashTender.calculate(confirmedTenders, widget.currency, payable,
            widget.exchange!.usdToKhr, changeUnit);
      } on FormatException catch (error) { mixedError = error.message.toString(); }
    }
    final short = rawShort && nativeChange == null || rawShort && !mixed && !dynamicPayment;
    final statusColor = invalid || short || mixedError != null ? red : green;
    final statusCurrency = short ? widget.currency : changeUnit;
    final statusOther = statusCurrency == 'USD' ? 'KHR' : 'USD';
    final statusAmount = short ? remaining : nativeChange;
    final canComplete = tenders != null && tenders.isNotEmpty && !invalid &&
        payable > Decimal.zero && nativeChange != null && mixedError == null &&
        (dynamicPayment || mixed || !short && (_cash(effectiveMode) || received == payable));

    final changeTenders = confirmedTenders;
    final showSplitChange = (_split || drawerEnabled) && change != null && change > Decimal.zero;
    final splitChangeModes = showSplitChange
        ? (drawerEnabled ? cashModes : changeTenders.keys.where(_cash).toList()) : <String>[];
    Decimal? changeForMode(String mode) {
      if (!dynamicPayment && !mixed && !drawerEnabled) return nativeChange;
      final exchange = widget.exchange;
      if (exchange == null) return null;
      try {
        if (dynamicPayment || drawerEnabled) {
          return ProfileSplitTender.calculate(changeTenders,
            ProfileSplitTender.selected(changeTenders, widget.modeDetails,
              changeMode: drawerEnabled ? mode : null),
            widget.currency, payable, exchange.usdToKhr, mode,
            allowDrawerChange: drawerEnabled,
            allowRoundedChange: roundingLimit(mode) > Decimal.zero, maxRoundingKhr: roundingLimit(mode));
        }
        return MixedCashTender.calculate(changeTenders, widget.currency, payable,
          exchange.usdToKhr, _currency(mode));
      } on FormatException {
        return null;
      }
    }

    Decimal? roundingForMode(String mode, Decimal? amount) {
      final exchange = widget.exchange;
      if (amount == null || exchange == null || roundingLimit(mode) <= Decimal.zero) return null;
      final rate = exchange.usdToKhr;
      var receivedKhr = Decimal.zero;
      for (final entry in confirmedTenders.entries) {
        final value = MixedCashTender.n(entry.value);
        receivedKhr += _currency(entry.key) == 'USD' ? value * rate : value;
      }
      final dueKhr = widget.currency == 'USD' ? payable * rate : payable;
      final returnedKhr = _currency(mode) == 'USD' ? amount * rate : amount;
      final difference = returnedKhr - (receivedKhr - dueKhr);
      return difference > Decimal.zero ? difference : null;
    }

    void complete() {
      final confirmedChange = nativeChange;
      if (!canComplete || confirmedChange == null) return;
      Navigator.pop(context, <String, dynamic>{
        'tenders': tenders,
        'change_currency': changeUnit,
        if (dynamicPayment) 'change_mode': changeMode,
        if (dynamicPayment) 'profile_split_version': 2,
        // Completing the sale is the cashier's acknowledgement of the
        // recorded external payment; this does not verify a gateway payment.
        if (dynamicPayment) 'manual_confirmed': hasNonCashTender ? 1 : 0,
        'change_amount': double.parse(confirmedChange.toString()),
        'remark': _remark.text.trim(),
      });
    }

    return Dialog(
      backgroundColor: Colors.white,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      insetPadding: const EdgeInsets.all(16),
      child: SizedBox(
        key: const ValueKey('payment-dialog-frame'),
        width: 440,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Container(
            key: const ValueKey('payment-dialog-header'),
            color: blue,
            height: 40,
            padding: const EdgeInsets.only(left: 12, right: 2),
            child: Row(children: [
              Expanded(child: Text(widget.offline ? 'Offline Payment (F8)' : 'Payment (F8)',
                style: const TextStyle(color: Colors.white, fontSize: 17, fontWeight: FontWeight.bold))),
              IconButton(tooltip: 'Close', onPressed: () => Navigator.pop(context),
                icon: const Icon(Icons.close, color: Colors.white, size: 20)),
            ]),
          ),
          Flexible(child: SingleChildScrollView(
            padding: const EdgeInsets.all(12),
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, mainAxisSize: MainAxisSize.min, children: [
              if (widget.offline) const Padding(padding: EdgeInsets.only(bottom: 8),
                child: Text('Save payment locally · ERPNext invoice will be created after sync.',
                  style: TextStyle(color: muted, fontSize: 12))),
              Row(
                key: const ValueKey('payment-amount-due'),
                children: [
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
                  key: ValueKey('payment-mode-selector-$_split'),
                  initialValue: _split ? null : _selectedMode,
                  hint: const Text('Select payment method'),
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
                        key: ValueKey('payment-mode-$mode'),
                        label: Text(mode, style: const TextStyle(fontSize: 12)),
                        selected: !_split && _selectedMode == mode,
                        selectedColor: greenTint,
                        checkmarkColor: green,
                        visualDensity: VisualDensity.compact,
                        materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        onSelected: _enabled(mode) ? (_) => _selectMode(mode) : null,
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
                      )),
                ]),
              if (_mixedAvailable) ...[
                const SizedBox(height: 6),
                Align(alignment: Alignment.centerLeft, child: ChoiceChip(
                  key: const ValueKey('payment-split-toggle'),
                  label: Text(_profileAvailable ? 'Split Payment' : 'Split USD / KHR',
                    style: TextStyle(color: _split ? Colors.white : null)),
                  selected: _split,
                  selectedColor: blue,
                  checkmarkColor: Colors.white,
                  onSelected: (_) => _selectSplit())),
              ],
              for (final mode in _inputs.keys)
                  if (!_enabled(mode))
                    Padding(padding: const EdgeInsets.only(top: 4),
                      child: Text('$mode: ${_reason(mode)}',
                        style: const TextStyle(color: muted, fontSize: 12))),
              if (!_inputs.keys.any(_enabled))
                const Padding(padding: EdgeInsets.only(top: 4),
                  child: Text('No available payment method.', style: TextStyle(color: red, fontSize: 12))),
              const SizedBox(height: 10),
              if (_split) ...[
                const Row(children: [
                  Expanded(flex: 5, child: Text('PAYMENT METHOD',
                    style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: muted))),
                  SizedBox(width: 8),
                  Expanded(flex: 4, child: Text('RECEIVED', textAlign: TextAlign.right,
                    style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: muted))),
                  SizedBox(width: 40),
                ]),
                const SizedBox(height: 4),
                for (final mode in _splitModes)
                  Padding(
                    key: ValueKey('split-row-$mode'),
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      // A FormField/IndexedStack can ask for stale baselines
                      // when another payment row changes its available choices.
                      // Use a controlled popup instead; the selected label has
                      // no hidden layout children or InputDecorator baseline.
                      Expanded(flex: 5, child: PopupMenuButton<String>(
                        key: ValueKey('split-method-$mode'),
                        tooltip: 'Select payment method',
                        initialValue: mode,
                        position: PopupMenuPosition.under,
                        onSelected: (value) => _replaceSplitPayment(mode, value),
                        itemBuilder: (context) => [
                          for (final option in _splitEligibleModes)
                            if (option == mode || !_splitModes.contains(option))
                              PopupMenuItem<String>(
                                value: option,
                                child: Text('$option (${_currency(option)})',
                                  style: const TextStyle(fontSize: 13)),
                              ),
                        ],
                        child: Container(
                          height: 40,
                          padding: const EdgeInsets.symmetric(horizontal: 8),
                          decoration: BoxDecoration(
                            border: Border.all(color: Theme.of(context).colorScheme.outline),
                            borderRadius: BorderRadius.circular(4),
                          ),
                          child: Row(children: [
                            Icon(_paymentIcon(mode), size: 16, color: muted),
                            const SizedBox(width: 6),
                            Expanded(child: Text(mode, maxLines: 1, overflow: TextOverflow.ellipsis,
                              style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600))),
                            const Icon(Icons.arrow_drop_down, color: muted, size: 22),
                          ]),
                        ),
                      )),
                      const SizedBox(width: 8),
                      Expanded(flex: 4, child: TextField(
                        key: ValueKey('split-amount-$mode'),
                        controller: _inputs[mode],
                        keyboardType: TextInputType.numberWithOptions(decimal: _currency(mode) == 'USD'),
                        inputFormatters: [_amountFormatter(_currency(mode))],
                        textAlign: TextAlign.right,
                        decoration: InputDecoration(
                          hintText: '0',
                          prefixText: _currency(mode) == 'USD' ? r'$ ' : '៛ ',
                          contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
                          errorText: _amount(mode) == null ? 'Invalid amount' : null),
                        style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
                        onChanged: (_) => setState(() {}),
                        onSubmitted: (_) {
                          if (!hasNonCashTender) complete();
                        },
                      )),
                      SizedBox(width: 40, child: IconButton(
                        key: ValueKey('split-remove-$mode'),
                        tooltip: 'Remove payment',
                        onPressed: _splitModes.length > 1 ? () => _removeSplitPayment(mode) : null,
                        icon: const Icon(Icons.delete_outline, size: 20),
                        color: red,
                      )),
                    ]),
                  ),
                OutlinedButton.icon(
                  key: const ValueKey('split-add-payment'),
                  onPressed: _availableSplitModes.isEmpty ? null : _addSplitPayment,
                  icon: const Icon(Icons.add, size: 18),
                  label: const Text('Add Payment'),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: blue, side: const BorderSide(color: Color(0xffcbd5e1)),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                  ),
                ),
              ] else TextField(
                key: ValueKey(_selectedMode),
                controller: selectedInput,
                enabled: _enabled(_selectedMode),
                readOnly: !_cash(_selectedMode) && !_profileModes.contains(_selectedMode),
                textAlign: TextAlign.right,
                focusNode: _amountFocus,
                autofocus: true,
                keyboardType: TextInputType.numberWithOptions(decimal: activeCurrency != 'KHR'),
                inputFormatters: [
                  _amountFormatter(activeCurrency),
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
                onSubmitted: (_) {
                  if (!hasNonCashTender) complete();
                },
              ),
              if (!showSplitChange && !_split && dynamicPayment && change != null && change > Decimal.zero && cashModes.isNotEmpty)
                DropdownButtonFormField<String>(
                  key: ValueKey('change-mode-$changeMode'),
                  initialValue: changeMode,
                  decoration: const InputDecoration(labelText: 'Return change using'),
                  items: [for (final mode in cashModes)
                    DropdownMenuItem(value: mode, child: Text('$mode (${_currency(mode)})'))],
                  onChanged: (value) => setState(() => _changeMode = value)),
              if (_split) ...[
                const Divider(height: 16),
                Row(children: [
                  const Expanded(child: Text('Total Received', style: TextStyle(color: muted))),
                  Text(_money(received, widget.currency), textAlign: TextAlign.right,
                    style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 16)),
                ]),
              ],
              if (mixedError != null && !short) Padding(padding: const EdgeInsets.only(top: 4),
                child: Text(mixedError, style: const TextStyle(color: red, fontSize: 12))),
              const SizedBox(height: 8),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                decoration: BoxDecoration(
                  color: invalid || short || mixedError != null ? const Color(0xfffff2f2) : const Color(0xffeaf6ef),
                  borderRadius: BorderRadius.circular(6)),
                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  Row(children: [
                    Expanded(child: Text(
                      invalid || (mixedError != null && !short) ? 'Check payment' : short ? 'Balance' :
                        _split && nativeChange == Decimal.zero ? 'Fully Paid' : 'Change',
                      style: TextStyle(fontSize: 14, fontWeight: FontWeight.bold, color: statusColor))),
                    Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                      FittedBox(fit: BoxFit.scaleDown, child: Text(_money(statusAmount, statusCurrency),
                        style: TextStyle(fontSize: 21, fontWeight: FontWeight.bold, color: statusColor))),
                      if (other != null)
                        Text(_money(statusAmount == null ? null : _convert(statusAmount, statusCurrency, statusOther), statusOther),
                          style: TextStyle(fontSize: 12, color: statusColor)),
                    ])),
                  ]),
                  if (showSplitChange) ...[
                    const Divider(height: 16),
                    const Text('Return Change Using',
                      style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: muted)),
                    const SizedBox(height: 6),
                    if (splitChangeModes.isEmpty)
                      const Text('No cash payment available for change.', style: TextStyle(color: red, fontSize: 12))
                    else
                      LayoutBuilder(builder: (context, constraints) {
                        final width = splitChangeModes.length == 1 ? constraints.maxWidth :
                            (constraints.maxWidth - 8) / 2;
                        return Wrap(spacing: 8, runSpacing: 6, children: [
                          for (final mode in splitChangeModes)
                            SizedBox(width: width, child: _changeChoice(
                              mode: mode,
                              selected: dynamicPayment || drawerEnabled ? mode == changeMode : _currency(mode) == changeUnit,
                              amount: changeForMode(mode),
                              roundingKhr: roundingForMode(mode, changeForMode(mode)),
                              onSelected: () => setState(() {
                                if (dynamicPayment || drawerEnabled) {
                                  _changeMode = mode;
                                } else {
                                  _changeCurrency = _currency(mode);
                                }
                              }),
                            )),
                        ]);
                      }),
                  ],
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
              SizedBox(height: 38, child: Tooltip(
                message: hasNonCashTender
                    ? 'Completing records the external payment as received. Verify receipt before completing.'
                    : widget.offline ? 'Save offline payment' : 'Complete & Print',
                child: FilledButton(
                  key: const ValueKey('payment-complete'),
                  onPressed: canComplete ? complete : null,
                  child: Text(widget.offline ? 'Save Offline Cash' : 'Complete & Print',
                    style: const TextStyle(fontWeight: FontWeight.w600)),
                ),
              )),
            ]),
          )),
        ]),
      ),
    );
  }
}


