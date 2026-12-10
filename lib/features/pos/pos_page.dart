import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../core/theme.dart';
import 'catalog.dart';
import 'controller.dart';
import 'models.dart';
import 'pos_widgets.dart';
import 'pos_dialogs.dart';

class PosPage extends StatefulWidget {
  const PosPage({super.key});
  @override
  State<PosPage> createState() => _PosPageState();
}

class _PosPageState extends State<PosPage> {
  final pos = PosController(DemoCatalog());
  final scan = TextEditingController(), customerScan = TextEditingController();
  final scanFocus = FocusNode();
  String status = 'Ready to scan';
  @override
  void dispose() {
    pos.dispose();
    scan.dispose();
    customerScan.dispose();
    scanFocus.dispose();
    super.dispose();
  }

  void message(String value) {
    if (mounted) setState(() => status = value);
  }

  Future<void> addItem(Item item) async {
    String ref = '';
    if (item.tracking.isNotEmpty) {
      final options = item.tracking == 'batch'
          ? ['BT-26001', 'BT-26002']
          : ['SN-2600125', 'SN-2600126'];
      final result = await chooseText(
        context,
        'Select ${item.tracking}',
        options,
      );
      if (result == null || !mounted) return;
      ref = result;
    }
    message(
      pos.add(item, ref)
          ? 'Added: ${item.name}'
          : 'Tracking number unavailable',
    );
    scan.clear();
    scanFocus.requestFocus();
  }

  Future<void> search([String query = '']) async {
    final q = query.trim().toLowerCase();
    final exact = pos.catalog.items
        .where(
          (i) => [i.code, i.name, i.barcode].any((s) => s.toLowerCase() == q),
        )
        .toList();
    if (q.isNotEmpty && exact.length == 1) {
      await addItem(exact.first);
      return;
    }
    final item = await itemDialog(
      context,
      pos.catalog.items,
      query,
      pos.customer.currency,
    );
    if (item != null && mounted) await addItem(item);
  }

  Future<void> customer([String query = '']) async {
    final result = await customerDialog(context, pos.catalog.customers, query);
    if (result != null && mounted) {
      pos.setCustomer(result);
      customerScan.clear();
      scanFocus.requestFocus();
    }
  }

  Future<void> quantity() async {
    if (pos.selected < 0) return;
    final i = pos.selected;
    final value = await numberDialog(
      context,
      'Quantity',
      pos.lines[i].qty.toString(),
    );
    if (value != null && mounted) pos.setQty(i, value);
  }

  Future<void> discount() async {
    final value = await numberDialog(
      context,
      'Discount (USD cents)',
      pos.discount.toString(),
    );
    if (value != null && mounted) pos.setDiscount(value);
  }

  Future<void> hold() async {
    if (pos.lines.isEmpty) return;
    final note = await textDialog(context, 'Hold Sale', 'Hold note');
    if (note != null && mounted) {
      pos.hold(note);
      message('Sale held');
    }
  }

  Future<void> recall() async {
    if (pos.lines.isNotEmpty) {
      message('Hold current sale before recalling');
      return;
    }
    final index = await basketDialog(context, 'Recall Sale', pos.held);
    if (index != null && mounted) pos.recall(index);
  }

  Future<void> payment() async {
    if (pos.lines.isEmpty) return;
    final ok = await paymentDialog(context, pos.total, pos.customer.currency);
    if (ok == true && mounted) {
      final sale = pos.complete();
      message('Demo sale completed — not synced');
      await receiptDialog(context, sale);
    }
  }

  Future<void> history() async {
    final index = await basketDialog(
      context,
      'Demo Sales History',
      pos.history,
    );
    if (index != null && mounted) {
      await receiptDialog(context, pos.history[index]);
    }
  }

  Future<void> reprint() async {
    if (pos.history.isNotEmpty) await receiptDialog(context, pos.history.last);
  }

  Future<void> exitDemo() async {
    if (pos.lines.isNotEmpty || pos.held.isNotEmpty) {
      final confirm = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Exit demo?'),
          content: const Text('Unsaved demo carts will be discarded.'),
          actions: [
            TextButton(onPressed: () => Navigator.pop(ctx, false), child: const Text('Cancel')),
            FilledButton(onPressed: () => Navigator.pop(ctx, true), child: const Text('Exit')),
          ],
        ),
      );
      if (confirm != true) return;
    }
    if (mounted) Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final actions = <(String, LogicalKeyboardKey, VoidCallback)>[
      ('F2 Search', LogicalKeyboardKey.f2, () => search()),
      ('F3 Qty', LogicalKeyboardKey.f3, quantity),
      ('F4 Hold', LogicalKeyboardKey.f4, hold),
      ('F5 Recall', LogicalKeyboardKey.f5, recall),
      ('F6 Customer', LogicalKeyboardKey.f6, () => customer()),
      ('F7 Discount', LogicalKeyboardKey.f7, discount),
      ('F9 History', LogicalKeyboardKey.f9, history),
      ('F10 Reprint', LogicalKeyboardKey.f10, reprint),
    ];
    return CallbackShortcuts(
      bindings: {
        for (final a in actions) SingleActivator(a.$2): a.$3,
        const SingleActivator(LogicalKeyboardKey.f8): payment,
      },
      child: Focus(
        autofocus: true,
        child: ListenableBuilder(
          listenable: pos,
          builder: (context, _) => Scaffold(
            body: Column(
              children: [
                PosHeader(customer: pos.customer, onCustomer: () => customer(), onExit: exitDemo),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(22, 16, 22, 10),
                    child: Column(
                      children: [
                        Row(
                          children: [
                            Expanded(
                              flex: 7,
                              child: SearchBarBox(
                                controller: scan,
                                focus: scanFocus,
                                hint:
                                    'Scan Barcode / Item Code / Name / Batch / Serial...',
                                icon: Icons.qr_code_scanner,
                                button: 'Search',
                                onSearch: () => search(scan.text),
                                primary: true,
                              ),
                            ),
                            const SizedBox(width: 15),
                            Expanded(
                              flex: 3,
                              child: SearchBarBox(
                                controller: customerScan,
                                hint: 'Customer QR / Phone / Code',
                                icon: Icons.person_search,
                                button: 'Find (F6)',
                                onSearch: () => customer(customerScan.text),
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 14),
                        Expanded(
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Expanded(flex: 7, child: CartTable(pos: pos)),
                              const SizedBox(width: 15),
                              Expanded(
                                flex: 3,
                                child: PaymentSummary(
                                  pos: pos,
                                  onPay: payment,
                                  onHold: hold,
                                  onRecall: recall,
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 12),
                        Row(
                          children: [
                            for (final a in actions)
                              Expanded(
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 3,
                                  ),
                                  child: OutlinedButton(
                                    onPressed: a.$3,
                                    child: Text(
                                      a.$1,
                                      textAlign: TextAlign.center,
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                        const SizedBox(height: 10),
                        Row(
                          children: [
                            const Expanded(
                              child: Text(
                                '● Local demo / 30 sample items / 20 groups',
                                style: TextStyle(fontSize: 12, color: muted),
                              ),
                            ),
                            Expanded(
                              child: Text(
                                status,
                                textAlign: TextAlign.center,
                                style: const TextStyle(
                                  color: green,
                                  fontSize: 12,
                                ),
                              ),
                            ),
                            const Text(
                              'BCN POS · Phase 1',
                              style: TextStyle(fontSize: 12, color: muted),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
