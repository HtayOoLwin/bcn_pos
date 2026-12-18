import 'package:flutter/material.dart';
import 'package:decimal/decimal.dart';
import 'package:intl/intl.dart';
import '../../core/theme.dart';
import 'live_hold_service.dart';
import 'live_exchange.dart';
import 'live_payment_status_dialog.dart';

class LiveRecallDialog extends StatefulWidget {
  const LiveRecallDialog({super.key, required this.sales, required this.currency,
    required this.exchange, required this.onDelete, this.offline = false});
  final List<HeldSale> sales;
  final String currency;
  final LiveExchange? exchange;
  final bool offline;
  final Future<void> Function(String id) onDelete;

  @override
  State<LiveRecallDialog> createState() => _LiveRecallDialogState();
}

class _LiveRecallDialogState extends State<LiveRecallDialog> {
  final _search = TextEditingController();
  late final List<HeldSale> _sales = List.of(widget.sales)
    ..sort((a, b) => b.created.compareTo(a.created));
  String? _selectedId;
  bool _deleting = false;
  String? _error;

  String _holdNo(HeldSale sale) => sale.displayNumber;

  List<HeldSale> get _filtered {
    final term = _search.text.trim().toLowerCase();
    return _sales.where((s) => [
      _holdNo(s), s.id, s.customer.name, s.customer.code, s.remark,
    ].any((v) => v.toLowerCase().contains(term))).toList();
  }

  HeldSale? get _selected {
    final rows = _filtered;
    for (final sale in rows) {
      if (sale.id == _selectedId) return sale;
    }
    return rows.isEmpty ? null : rows.first;
  }

  String _date(HeldSale sale) {
    final date = DateTime.tryParse(sale.created);
    return date == null ? sale.created : DateFormat('dd/MM/yyyy HH:mm').format(date.toLocal());
  }

  String _primary(HeldSale sale) =>
      LiveExchange.supports(sale.customer.currency) &&
      LiveExchange.supports(widget.currency)
      ? sale.customer.currency : widget.currency;

  String _money(Decimal? amount, String currency) {
    if (amount == null) return '—';
    return NumberFormat.currency(locale: 'en_US',
      symbol: currency == 'USD' ? r'$' : currency == 'KHR' ? '៛' : '$currency ',
      decimalDigits: currency == 'KHR' ? 0 : 2,
    ).format(double.parse(amount.toString()));
  }

  Decimal? _convert(Decimal? amount, String currency, String source) {
    if (amount == null) return null;
    if (source == currency) return amount;
    return widget.exchange?.convert(amount, source, currency);
  }

  Decimal? _total(HeldSale sale) => Decimal.tryParse(sale.total);

  int _qty(HeldSale sale) => sale.lines.fold<int>(0, (n, row) => n + row.qty);

  bool _canRecall(HeldSale sale) => !widget.offline || sale.offlineRecallSafe;

  void _recall(HeldSale sale) {
    if (!_deleting && _canRecall(sale)) Navigator.pop(context, sale);
  }

  Future<void> _delete(HeldSale sale) async {
    if (_deleting) return;
    final confirmed = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => Dialog(
        backgroundColor: Colors.white,
        insetPadding: const EdgeInsets.all(16),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        child: SizedBox(width: 320, child: SingleChildScrollView(
          padding: const EdgeInsets.all(16),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Container(width: 48, height: 48,
              decoration: const BoxDecoration(color: Color(0xffffeeee), shape: BoxShape.circle),
              child: const Icon(Icons.delete_outline, color: red, size: 27)),
            const SizedBox(height: 8),
            const Text('Cancel Hold Sale?', style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold)),
            const SizedBox(height: 6),
            Text(_holdNo(sale), style: const TextStyle(fontWeight: FontWeight.w600)),
            Text(sale.customer.name, textAlign: TextAlign.center, style: const TextStyle(color: muted, fontSize: 12)),
            const Divider(height: 16),
            Row(children: [
              Expanded(child: OutlinedButton(onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Back'))),
              const SizedBox(width: 8),
              Expanded(child: FilledButton(onPressed: () => Navigator.pop(ctx, true),
                style: FilledButton.styleFrom(backgroundColor: red, foregroundColor: Colors.white),
                child: const Text('Confirm'))),
            ]),
          ]),
        )),
      ),
    );
    if (!mounted || confirmed != true) return;
    setState(() { _deleting = true; _error = null; });
    try {
      await widget.onDelete(sale.id);
      if (!mounted) return;
      setState(() {
        _sales.removeWhere((s) => s.id == sale.id);
        _selectedId = null;
      });
      await showPaymentNotice(context, notice: PaymentNotice.holdCancelled,
        invoice: sale.displayNumber);
    } catch (_) {
      if (mounted) setState(() => _error = 'Could not cancel hold sale. Saved cart retained.');
    } finally {
      if (mounted) setState(() => _deleting = false);
    }
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  Widget _saleCard(HeldSale sale, bool selected) {
    final currency = _primary(sale);
    return Material(
      color: selected ? blueSelected : Colors.white,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(9),
        side: BorderSide(color: selected ? blue : const Color(0xffdddddd),
          width: selected ? 2 : 1)),
      child: InkWell(
        borderRadius: BorderRadius.circular(9),
        onTap: _deleting ? null : () => setState(() { _selectedId = sale.id; _error = null; }),
        onDoubleTap: _deleting || !_canRecall(sale) ? null : () => _recall(sale),
        child: Padding(padding: const EdgeInsets.all(8), child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(children: [
              Expanded(child: Text(_holdNo(sale), style: const TextStyle(fontWeight: FontWeight.w600))),
              if (selected) const Icon(Icons.check_circle, color: blue, size: 19),
            ]),
            const SizedBox(height: 2),
            Text(sale.customer.name, maxLines: 1, overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontWeight: FontWeight.bold)),
            Text(_date(sale), style: const TextStyle(fontSize: 12, color: muted)),
            if (widget.offline && !sale.offlineRecallSafe)
              const Text('Online verification required',
                style: TextStyle(fontSize: 11, color: red)),
            if (sale.remark.isNotEmpty) ...[
              const SizedBox(height: 3),
              Row(children: [
                const Icon(Icons.notes, size: 14, color: muted),
                const SizedBox(width: 4),
                Expanded(child: Text(sale.remark, maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 12, color: muted))),
              ]),
            ],
            const SizedBox(height: 2),
            Row(children: [
              Expanded(child: Text('${sale.lines.length} lines · ${_qty(sale)} qty',
                style: const TextStyle(fontSize: 12, color: muted))),
              Text(_money(_convert(_total(sale), currency, sale.totalCurrency.isEmpty ? widget.currency : sale.totalCurrency), currency),
                style: const TextStyle(color: green, fontWeight: FontWeight.bold, fontSize: 15)),
            ]),
          ],
        )),
      ),
    );
  }

  Widget _preview(HeldSale sale) {
    final currency = _primary(sale);
    final secondary = currency == 'USD' ? 'KHR' : currency == 'KHR' ? 'USD' : null;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Row(children: [
        Expanded(child: Text(_holdNo(sale), maxLines: 1, overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 16, fontWeight: FontWeight.bold))),
        Text(_date(sale), style: const TextStyle(color: muted, fontSize: 11)),
      ]),
      const SizedBox(height: 2),
      Text(sale.customer.name, maxLines: 1, overflow: TextOverflow.ellipsis,
        style: const TextStyle(fontWeight: FontWeight.w600)),
      if (sale.remark.isNotEmpty) ...[
        const SizedBox(height: 4),
        Tooltip(message: sale.remark, child: Container(
          padding: const EdgeInsets.all(6),
          decoration: BoxDecoration(color: const Color(0xfff4f5f7), borderRadius: BorderRadius.circular(5)),
          child: Text(sale.remark, maxLines: 2, overflow: TextOverflow.ellipsis,
            style: const TextStyle(fontSize: 12)),
        )),
      ],
      const SizedBox(height: 8),
      Container(color: const Color(0xfff1f3f5), padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
        child: const Row(children: [
          Expanded(flex: 5, child: Text('Item', style: TextStyle(fontWeight: FontWeight.bold))),
          Expanded(flex: 2, child: Text('UOM', style: TextStyle(fontWeight: FontWeight.bold))),
          Expanded(child: Text('Qty', textAlign: TextAlign.right, style: TextStyle(fontWeight: FontWeight.bold))),
          Expanded(flex: 3, child: Text('Amount', textAlign: TextAlign.right, style: TextStyle(fontWeight: FontWeight.bold))),
        ])),
      Expanded(child: ListView.separated(
        itemCount: sale.lines.length,
        separatorBuilder: (_, _) => const Divider(height: 1),
        itemBuilder: (_, i) {
          final line = sale.lines[i];
          final rate = Decimal.tryParse(line.item.priceFor(currency).toString());
          final amount = rate == null ? null : rate * Decimal.fromInt(line.qty);
          return Padding(padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
            child: Row(children: [
              Expanded(flex: 5, child: Text(line.item.name)),
              Expanded(flex: 2, child: Text(line.item.uom)),
              Expanded(child: Text('${line.qty}', textAlign: TextAlign.right)),
              Expanded(flex: 3, child: Text(_money(amount, currency), textAlign: TextAlign.right)),
            ]));
        },
      )),
      const Divider(height: 12),
      Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('${sale.lines.length} lines · ${_qty(sale)} qty',
            style: const TextStyle(fontSize: 12, color: muted)),
          Text(sale.total.isEmpty ? 'Total not verified' : 'Estimated Total',
            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
        ])),
        Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
          FittedBox(fit: BoxFit.scaleDown, child: Text(_money(_convert(_total(sale), currency, sale.totalCurrency.isEmpty ? widget.currency : sale.totalCurrency), currency),
            style: const TextStyle(fontSize: 23, color: green, fontWeight: FontWeight.bold))),
          if (secondary != null)
            Text(_money(_convert(_total(sale), secondary, sale.totalCurrency.isEmpty ? widget.currency : sale.totalCurrency), secondary), textAlign: TextAlign.right,
              style: const TextStyle(color: muted, fontSize: 12)),
        ])),
      ]),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final selected = _selected;
    final filtered = _filtered;
    final size = MediaQuery.sizeOf(context);
    final width = (size.width - 32).clamp(280.0, 860.0).toDouble();
    final height = (size.height - 32).clamp(320.0, 460.0).toDouble();
    return PopScope(canPop: !_deleting, child: Dialog(
      backgroundColor: Colors.white, clipBehavior: Clip.antiAlias,
      insetPadding: const EdgeInsets.all(16),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      child: SizedBox(width: width, height: height, child: Column(children: [
        Container(color: blue, height: 42, padding: const EdgeInsets.only(left: 12, right: 4),
          child: Row(children: [
            const Icon(Icons.history, color: Colors.white, size: 21),
            const SizedBox(width: 8),
            Expanded(child: Text(widget.offline ? 'Offline Recall (F5)' : 'Recall (F5)',
              style: const TextStyle(color: Colors.white, fontSize: 17, fontWeight: FontWeight.bold))),
            IconButton(onPressed: _deleting ? null : () => Navigator.pop(context),
              icon: const Icon(Icons.close, color: Colors.white)),
          ])),
        Padding(padding: const EdgeInsets.fromLTRB(10, 8, 10, 8),
          child: Row(children: [
            Expanded(child: TextField(controller: _search, enabled: !_deleting,
              onChanged: (_) => setState(() { _selectedId = null; _error = null; }),
              decoration: const InputDecoration(prefixIcon: Icon(Icons.search),
                hintText: 'Search customer, hold no. or remark', isDense: true,
                contentPadding: EdgeInsets.symmetric(horizontal: 8, vertical: 8),
                border: OutlineInputBorder()))),
            const SizedBox(width: 8),
            Text('${_sales.length} Held Sales', style: const TextStyle(fontWeight: FontWeight.bold)),
          ])),
        Expanded(child: Padding(padding: const EdgeInsets.symmetric(horizontal: 10),
          child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Expanded(flex: 4, child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('HELD SALES', style: TextStyle(color: muted, fontWeight: FontWeight.bold, fontSize: 12)),
              const SizedBox(height: 4),
              Expanded(child: filtered.isEmpty ? const Center(child: Text('No held sales found'))
                : ListView.separated(itemCount: filtered.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 5),
                    itemBuilder: (_, i) => _saleCard(filtered[i], filtered[i].id == selected?.id))),
            ])),
            const SizedBox(width: 8),
            Expanded(flex: 6, child: Container(
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(border: Border.all(color: const Color(0xffdddddd)),
                borderRadius: BorderRadius.circular(9)),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Expanded(child: selected == null ? const Center(child: Text('Select a sale')) : _preview(selected)),
              ]),
            )),
          ]))),
        if (_error != null) Padding(padding: const EdgeInsets.all(8),
          child: Text(_error!, style: const TextStyle(color: red))),
        const Divider(height: 12),
        Padding(padding: const EdgeInsets.fromLTRB(10, 0, 10, 8), child: Row(children: [
          OutlinedButton.icon(onPressed: selected == null || _deleting ? null : () => _delete(selected),
            icon: const Icon(Icons.delete_outline), label: Text(_deleting ? 'Cancelling...' : 'Cancel Hold Sale'),
            style: OutlinedButton.styleFrom(foregroundColor: red, minimumSize: const Size(0, 36), padding: const EdgeInsets.symmetric(horizontal: 10))),
          const Spacer(),
          OutlinedButton(onPressed: _deleting ? null : () => Navigator.pop(context), child: const Text('Cancel')),
          const SizedBox(width: 8),
          FilledButton.icon(onPressed: selected == null || _deleting || !_canRecall(selected)
              ? null : () => _recall(selected),
            icon: const Icon(Icons.shopping_cart_checkout), label: const Text('Recall'),
            style: FilledButton.styleFrom(backgroundColor: green, foregroundColor: Colors.white,
              minimumSize: const Size(100, 36), padding: const EdgeInsets.symmetric(horizontal: 12))),
        ])),
      ])),
    ));
  }
}
