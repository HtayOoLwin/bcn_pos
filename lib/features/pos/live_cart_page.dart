import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:decimal/decimal.dart';
import '../../core/theme.dart';
import '../auth/auth_session.dart';
import 'live_catalog.dart';
import 'pos_bootstrap.dart';

class LiveCartPage extends StatefulWidget {
  const LiveCartPage({super.key, required this.session, required this.setup});
  final AuthSession session;
  final PosBootstrap setup;

  @override
  State<LiveCartPage> createState() => _LiveCartPageState();
}

class _LiveCartPageState extends State<LiveCartPage> {
  late final _catalog = LiveCatalog(widget.session, widget.setup);
  final _query = TextEditingController();
  final _focus = FocusNode();
  final _cart = <({LiveItem item, int qty})>[];
  bool _busy = false;
  String _status = 'Scan barcode or enter item code/name';

  @override
  void dispose() {
    _query.dispose();
    _focus.dispose();
    super.dispose();
  }

  bool _canAdd(LiveItem item) => item.rate != null &&
      item.rate!.isFinite && item.rate! >= 0 &&
      item.currency == widget.setup.currency && item.uom.isNotEmpty;

  Decimal _amount(LiveItem item, int qty) =>
      Decimal.parse(item.rate.toString()) * Decimal.fromInt(qty);

  Decimal get _total => _cart.fold(
    Decimal.zero, (sum, row) => sum + _amount(row.item, row.qty),
  );

  Future<void> _search() async {
    if (_busy) return;
    final term = _query.text.trim();
    setState(() => _busy = true);
    try {
      final rows = await _catalog.search(term);
      if (!mounted) return;
      final exact = rows.where((item) => term.isNotEmpty &&
          [item.code, item.name, item.barcode].any(
            (value) => value.toLowerCase() == term.toLowerCase(),
          )).toList();
      LiveItem? item;
      if (exact.length == 1 && _canAdd(exact.single)) {
        item = exact.single;
      } else {
        item = await showDialog<LiveItem>(
          context: context,
          builder: (_) => _ItemResults(catalog: _catalog, term: term,
              initial: rows, canAdd: _canAdd),
        );
      }
      if (!mounted) return;
      if (item != null) {
        final picked = item;
        setState(() {
          final index = _cart.indexWhere((row) =>
              row.item.code == picked.code && row.item.uom == picked.uom &&
              row.item.rate == picked.rate);
          final qty = index < 0 ? 1 : _cart.removeAt(index).qty + 1;
          _cart.insert(0, (item: picked, qty: qty));
          _status = 'Added: ${picked.name}';
          _query.clear();
        });
      } else {
        setState(() => _status = rows.isEmpty ? 'No items found' : 'Ready to scan');
      }
    } catch (error) {
      if (mounted) setState(() => _status = LiveCatalog.describe(error));
    } finally {
      if (mounted) {
        setState(() => _busy = false);
        _focus.requestFocus();
      }
    }
  }

  void _quantity(int index, int qty) {
    setState(() {
      final row = _cart[index];
      if (qty <= 0) {
        _cart.removeAt(index);
      } else {
        _cart[index] = (item: row.item, qty: qty);
      }
    });
  }

  Future<void> _exit() async {
    if (_busy) return;
    if (_cart.isNotEmpty) {
      final discard = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Discard cart?'),
          content: const Text('This cart has not been saved or posted to ERPNext.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Discard')),
          ],
        ),
      );
      if (discard != true) return;
    }
    if (mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final currency = widget.setup.currency;
    return CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.f2): () => _focus.requestFocus()},
      child: Scaffold(
        appBar: AppBar(
          automaticallyImplyLeading: false,
          backgroundColor: red,
          foregroundColor: Colors.white,
          title: Text('BCN POS | ${widget.setup.profile}'),
          actions: [
            Center(child: Text(widget.session.fullName)),
            const SizedBox(width: 16),
            TextButton(onPressed: _busy ? null : _exit,
              style: TextButton.styleFrom(foregroundColor: Colors.white),
              child: const Text('Back')),
          ],
        ),
        body: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text('${widget.setup.company} | ${widget.setup.warehouse} | ${widget.setup.priceList} | $currency'),
              const SizedBox(height: 8),
              const Text('Live item preview — checkout disabled. Prices are preliminary; tax, stock and pricing rules are not validated.', style: TextStyle(color: muted)),
              const SizedBox(height: 12),
              Row(children: [
                Expanded(child: TextField(
                  controller: _query, focusNode: _focus, autofocus: true,
                  enabled: !_busy, onSubmitted: (_) => _search(),
                  decoration: const InputDecoration(prefixIcon: Icon(Icons.qr_code_scanner),
                    hintText: 'Scan Barcode / Item Code / Name'),
                )),
                const SizedBox(width: 10),
                FilledButton(onPressed: _busy ? null : _search,
                  child: const Text('Search (F2)')),
              ]),
              if (_busy) const LinearProgressIndicator(),
              const SizedBox(height: 12),
              Expanded(child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                Expanded(flex: 7, child: Card(
                  color: Colors.white,
                  child: Column(children: [
                    const Padding(padding: EdgeInsets.all(12), child: Row(children: [
                      Expanded(flex: 4, child: Text('ITEM DESCRIPTION')),
                      Expanded(child: Text('UOM')),
                      Expanded(flex: 2, child: Text('QTY', textAlign: TextAlign.center)),
                      Expanded(flex: 2, child: Text('PRICE', textAlign: TextAlign.right)),
                      Expanded(flex: 2, child: Text('AMOUNT', textAlign: TextAlign.right)),
                      SizedBox(width: 44),
                    ])),
                    const Divider(height: 1),
                    Expanded(child: _cart.isEmpty
                        ? const Center(child: Text('Scan an item to begin.'))
                        : ListView.builder(itemCount: _cart.length, itemBuilder: (context, i) {
                            final row = _cart[i];
                            return Padding(padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                              child: Row(children: [
                                Expanded(flex: 4, child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                                  Text(row.item.name), Text(row.item.code, style: const TextStyle(color: muted, fontSize: 11)),
                                ])),
                                Expanded(child: Text(row.item.uom)),
                                Expanded(flex: 2, child: FittedBox(fit: BoxFit.scaleDown, child: Row(children: [
                                  IconButton(onPressed: () => _quantity(i, row.qty - 1), icon: const Icon(Icons.remove)),
                                  Text('${row.qty}'),
                                  IconButton(onPressed: () => _quantity(i, row.qty + 1), icon: const Icon(Icons.add)),
                                ]))),
                                Expanded(flex: 2, child: Text('${row.item.rate}', textAlign: TextAlign.right)),
                                Expanded(flex: 2, child: Text('${_amount(row.item, row.qty)}', textAlign: TextAlign.right)),
                                SizedBox(width: 44, child: IconButton(onPressed: () => _quantity(i, 0), icon: const Icon(Icons.close, color: red))),
                              ]),
                            );
                          })),
                  ]),
                )),
                const SizedBox(width: 12),
                Expanded(flex: 3, child: Card(color: Colors.white, child: Padding(
                  padding: const EdgeInsets.all(20),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                    const Text('PAYMENT SUMMARY', style: TextStyle(fontWeight: FontWeight.bold, fontSize: 18)),
                    const SizedBox(height: 16),
                    Text('Customer: ${widget.setup.customer.isEmpty ? "Not configured" : widget.setup.customer}'),
                    const Divider(),
                    Text('Subtotal · $currency'),
                    FittedBox(fit: BoxFit.scaleDown, alignment: Alignment.centerRight,
                      child: Text('$_total', style: const TextStyle(fontSize: 48, fontWeight: FontWeight.bold, color: green))),
                    const Spacer(),
                    const FilledButton(onPressed: null, child: Text('PAYMENT — Pending integration')),
                  ]),
                ))),
              ])),
              const SizedBox(height: 8),
              Text(_status),
            ],
          ),
        ),
      ),
    );
  }
}

class _ItemResults extends StatefulWidget {
  const _ItemResults({required this.catalog, required this.term,
    required this.initial, required this.canAdd});
  final LiveCatalog catalog;
  final String term;
  final List<LiveItem> initial;
  final bool Function(LiveItem) canAdd;

  @override
  State<_ItemResults> createState() => _ItemResultsState();
}

class _ItemResultsState extends State<_ItemResults> {
  late List<LiveItem> _rows = widget.initial;
  int _offset = 0;
  bool _busy = false;
  String? _error;

  Future<void> _page(int offset) async {
    setState(() { _busy = true; _error = null; });
    try {
      final rows = await widget.catalog.search(widget.term, offset: offset);
      if (!mounted) return;
      setState(() { _rows = rows; _offset = offset; });
    } catch (error) {
      if (mounted) setState(() => _error = LiveCatalog.describe(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: Text(widget.term.isEmpty ? 'Items' : 'Search: ${widget.term}'),
    content: SizedBox(width: 700, height: 360, child: Column(children: [
      if (_busy) const LinearProgressIndicator(),
      if (_error != null) Text(_error!, style: const TextStyle(color: red)),
      Expanded(child: _rows.isEmpty ? const Center(child: Text('No items found'))
        : ListView.builder(itemCount: _rows.length, itemBuilder: (context, i) {
          final item = _rows[i];
          final enabled = widget.canAdd(item);
          return ListTile(
            enabled: enabled && !_busy,
            title: Text(item.name),
            subtitle: Text('${item.code} | ${item.uom} | Stock: ${item.stock ?? "Unknown"}${enabled ? "" : " | Missing or incompatible price"}'),
            trailing: Text('${item.currency} ${item.rate ?? "—"}'),
            onTap: enabled && !_busy ? () => Navigator.pop(context, item) : null,
          );
        })),
    ])),
    actions: [
      TextButton(onPressed: _busy || _offset == 0 ? null : () => _page(_offset - 30), child: const Text('Previous')),
      TextButton(onPressed: _busy || _rows.length < 30 ? null : () => _page(_offset + 30), child: const Text('Next')),
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
    ],
  );
}
