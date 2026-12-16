import 'package:flutter/material.dart';
import '../../core/theme.dart';
import '../../core/bcn_logo.dart';
import '../../core/money.dart';
import 'controller.dart';
import 'models.dart';

class PosHeader extends StatelessWidget {
  const PosHeader({
    super.key,
    required this.customer,
    required this.onCustomer,
    this.branch = 'Branch 01 / Counter 01',
    this.operatorLabel = '● Local demo   |   Cashier 01',
    this.username,
    this.priceListLabel,
    this.showCloseShift = false,
    this.showExit = false,
    this.onExit,
    this.onCloseShift,
    this.showPrinterSettings = false,
    this.onPrinterSettings,
    this.exitLabel = 'Exit',
  });
  final Customer customer;
  final VoidCallback? onCustomer, onExit, onCloseShift, onPrinterSettings;
  final bool showPrinterSettings;
  final String branch, operatorLabel, exitLabel;
  final String? username, priceListLabel;
  final bool showCloseShift, showExit;
  @override
  Widget build(BuildContext context) => Container(
    height: 88,
    color: blue,
    padding: const EdgeInsets.fromLTRB(22, 0, 6, 0),
    child: Row(
      children: [
        const BcnLogo(size: 72),
        const SizedBox(width: 10),
        Expanded(flex: 2, child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              'BCN POS',
              style: TextStyle(
                color: Colors.white,
                fontSize: 24,
                fontWeight: FontWeight.bold,
              ),
            ),
            Text(
              branch,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Colors.white),
            ),
          ],
        )),
        const SizedBox(width: 16),
        Expanded(
          flex: 5,
          child: Container(
            height: 68,
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
            decoration: BoxDecoration(
              border: Border.all(color: Colors.white54),
              borderRadius: BorderRadius.circular(7),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        'CUSTOMER · ${customer.code}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white70,
                          fontSize: 11,
                        ),
                      ),
                      Text(
                        customer.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      Text(
                        priceListLabel ?? '${customer.currency} · ${customer.group} · ${customer.phone.isEmpty ? 'No phone' : customer.phone}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: Colors.white70,
                          fontSize: 11,
                        ),
                      ),
                    ],
                  ),
                ),
                OutlinedButton(
                  onPressed: onCustomer,
                  child: const Text('Change ▾'),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(width: 16),
        Expanded(flex: 2, child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(operatorLabel, maxLines: 1, overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
            if (username != null)
              Tooltip(message: username!, child: Text(username!, maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white70, fontSize: 12))),
          ],
        )),
        if (showPrinterSettings) ...[
          const SizedBox(width: 8),
          SizedBox(
            width: 44,
            height: 44,
            child: IconButton.outlined(
              tooltip: 'Printer Settings',
              onPressed: onPrinterSettings,
              icon: const Icon(Icons.print_outlined, size: 22),
              style: IconButton.styleFrom(
                foregroundColor: Colors.white,
                disabledForegroundColor: Colors.white54,
                backgroundColor: Colors.white.withValues(alpha: 0.12),
                side: const BorderSide(color: Colors.white70),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
              ),
            ),
          ),
        ],
        if (showCloseShift || onCloseShift != null || showExit || onExit != null)
          const SizedBox(width: 8),
        if (showCloseShift || onCloseShift != null) ...[
          FilledButton.icon(
            onPressed: onCloseShift,
            icon: const Icon(Icons.lock_clock, size: 18),
            label: const Text('Close Shift'),
            style: FilledButton.styleFrom(
              backgroundColor: green,
              foregroundColor: Colors.white,
              disabledBackgroundColor: Colors.white24,
              disabledForegroundColor: Colors.white54,
              minimumSize: const Size(118, 44),
              padding: const EdgeInsets.symmetric(horizontal: 12),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
              textStyle: const TextStyle(fontWeight: FontWeight.w700),
            ),
          ),
        ],
        if (showExit || onExit != null) ...[
          if (showCloseShift || onCloseShift != null) const SizedBox(width: 8),
          FilledButton.icon(
            onPressed: onExit,
            icon: const Icon(Icons.logout, size: 18),
            label: Text(exitLabel),
            style: FilledButton.styleFrom(
              backgroundColor: Colors.white,
              foregroundColor: blue,
              disabledBackgroundColor: Colors.white54,
              disabledForegroundColor: muted,
              minimumSize: const Size(108, 44),
              padding: const EdgeInsets.symmetric(horizontal: 12),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
              textStyle: const TextStyle(fontWeight: FontWeight.w700),
            ),
          ),
        ],
      ],
    ),
  );
}

class SearchBarBox extends StatelessWidget {
  const SearchBarBox({
    super.key,
    required this.controller,
    this.focus,
    required this.hint,
    required this.icon,
    required this.button,
    required this.onSearch,
    this.primary = false,
    this.barcode = false,
  });
  final TextEditingController controller;
  final FocusNode? focus;
  final String hint, button;
  final IconData icon;
  final VoidCallback? onSearch;
  final bool primary;
  final bool barcode;
  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.all(6),
    decoration: BoxDecoration(
      color: Colors.white,
      border: Border.all(color: primary ? green : line, width: primary ? 2 : 1),
      borderRadius: BorderRadius.circular(7),
    ),
    child: Row(
      children: [
        if (barcode) const PremiumBarcodeIcon() else Icon(icon, color: green),
        const SizedBox(width: 8),
        Expanded(
          child: TextField(
            controller: controller,
            focusNode: focus,
            autofocus: primary,
            enabled: onSearch != null,
            decoration: InputDecoration(
              hintText: hint,
              border: InputBorder.none,
            ),
            onSubmitted: (_) => onSearch?.call(),
          ),
        ),
        OutlinedButton(onPressed: onSearch, child: Text(button)),
      ],
    ),
  );
}

class Panel extends StatelessWidget {
  const Panel({super.key, required this.child});
  final Widget child;
  @override
  Widget build(BuildContext context) => Container(
    clipBehavior: Clip.antiAlias,
    decoration: BoxDecoration(
      color: Colors.white,
      border: Border.all(color: line),
      borderRadius: BorderRadius.circular(7),
    ),
    child: child,
  );
}

class DualMoney extends StatelessWidget {
  const DualMoney({
    super.key,
    required this.cents,
    required this.currency,
    this.bold = false,
  });
  final int cents;
  final String currency;
  final bool bold;
  @override
  Widget build(BuildContext context) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.end,
    children: [
      Text(
        money(cents, currency),
        style: TextStyle(
          fontWeight: bold ? FontWeight.bold : FontWeight.normal,
        ),
      ),
      Text(
        otherMoney(cents, currency),
        style: const TextStyle(fontSize: 11, color: muted),
      ),
    ],
  );
}

class CartTable extends StatelessWidget {
  const CartTable({super.key, required this.pos});
  final PosController pos;
  Widget cell(
    Widget child,
    int flex, {
    Alignment align = Alignment.centerLeft,
  }) => Expanded(
    flex: flex,
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 6),
      child: Align(alignment: align, child: child),
    ),
  );
  Widget heading(
    String title,
    int flex, {
    Alignment align = Alignment.centerLeft,
  }) => cell(
    Text(
      title,
      style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
    ),
    flex,
    align: align,
  );
  @override
  Widget build(BuildContext context) {
    final rows = pos.lines;
    final start = pos.page * pos.pageSize;
    final visible = rows.skip(start).take(pos.pageSize).toList();
    return Panel(
      child: Column(
        children: [
          Container(
            color: blueTint,
            height: 45,
            child: Row(
              children: [
                heading('#', 4),
                heading('ITEM DESCRIPTION', 30),
                heading('UOM', 10),
                heading('QTY', 20, align: Alignment.center),
                heading('PRICE\nUSD / KHR', 15, align: Alignment.centerRight),
                heading('AMOUNT\nUSD / KHR', 16, align: Alignment.centerRight),
                heading('', 5),
              ],
            ),
          ),
          Expanded(
            child: visible.isEmpty
                ? const Center(
                    child: Text(
                      'Scan an item to begin a new sale.',
                      style: TextStyle(color: muted),
                    ),
                  )
                : ListView.builder(
                    itemCount: visible.length,
                    itemBuilder: (context, index) {
                      final row = visible[index];
                      final i = start + index;
                      return InkWell(
                        onTap: () => pos.select(i),
                        child: Container(
                          color: pos.selected == i
                              ? blueSelected
                              : index.isOdd
                              ? const Color(0xfff7f8f9)
                              : Colors.white,
                          padding: const EdgeInsets.symmetric(vertical: 10),
                          child: Row(
                            children: [
                              cell(Text('${i + 1}'), 4),
                              cell(
                                Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text(row.item.name),
                                    if (row.reference.isNotEmpty)
                                      Text(
                                        row.reference,
                                        style: const TextStyle(
                                          fontSize: 11,
                                          color: muted,
                                        ),
                                      ),
                                  ],
                                ),
                                30,
                              ),
                              cell(Text(row.item.uom), 10),
                              cell(
                                FittedBox(
                                  fit: BoxFit.scaleDown,
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      IconButton(
                                        onPressed: () =>
                                            pos.setQty(i, row.qty - 1),
                                        icon: const Icon(
                                          Icons.remove,
                                          size: 18,
                                        ),
                                      ),
                                      Text(
                                        '${row.qty}',
                                        style: const TextStyle(
                                          fontWeight: FontWeight.bold,
                                        ),
                                      ),
                                      IconButton(
                                        onPressed: row.item.tracking == 'serial'
                                            ? null
                                            : () => pos.setQty(i, row.qty + 1),
                                        icon: const Icon(Icons.add, size: 18),
                                      ),
                                    ],
                                  ),
                                ),
                                20,
                                align: Alignment.center,
                              ),
                              cell(
                                FittedBox(
                                  fit: BoxFit.scaleDown,
                                  child: DualMoney(
                                    cents: row.item.cents,
                                    currency: pos.customer.currency,
                                  ),
                                ),
                                15,
                                align: Alignment.centerRight,
                              ),
                              cell(
                                FittedBox(
                                  fit: BoxFit.scaleDown,
                                  child: DualMoney(
                                    cents: row.amount,
                                    currency: pos.customer.currency,
                                    bold: true,
                                  ),
                                ),
                                16,
                                align: Alignment.centerRight,
                              ),
                              cell(
                                FittedBox(
                                  child: IconButton(
                                    onPressed: () => pos.setQty(i, 0),
                                    icon: const Icon(Icons.close, color: red),
                                  ),
                                ),
                                5,
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
          ),
          const Divider(height: 1),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10),
            child: Row(
              children: [
                Text('Total Lines: ${rows.length}'),
                const SizedBox(width: 12),
                Text('Total Qty: ${pos.qty}'),
                const Spacer(),
                DropdownButton<int>(
                  value: pos.pageSize,
                  items: [5, 10, 20]
                      .map((n) => DropdownMenuItem(value: n, child: Text('$n')))
                      .toList(),
                  onChanged: (v) {
                    if (v != null) pos.setPageSize(v);
                  },
                ),
                IconButton(
                  onPressed: pos.page == 0
                      ? null
                      : () => pos.setPage(pos.page - 1),
                  icon: const Icon(Icons.chevron_left),
                ),
                Text('${pos.page + 1} / ${pos.pages}'),
                IconButton(
                  onPressed: pos.page + 1 == pos.pages
                      ? null
                      : () => pos.setPage(pos.page + 1),
                  icon: const Icon(Icons.chevron_right),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class PaymentSummary extends StatelessWidget {
  const PaymentSummary({
    super.key,
    required this.pos,
    required this.onPay,
    required this.onHold,
    required this.onRecall,
  });
  final PosController pos;
  final VoidCallback onPay, onHold, onRecall;
  Widget amountRow(String title, int amount) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 7),
    child: Row(
      children: [
        Text(title, style: const TextStyle(color: muted)),
        const Spacer(),
        Text(
          money(amount, pos.customer.currency),
          style: const TextStyle(fontWeight: FontWeight.bold),
        ),
      ],
    ),
  );
  @override
  Widget build(BuildContext context) => Panel(
    child: Padding(
      padding: const EdgeInsets.all(20),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text(
                    'PAYMENT SUMMARY',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: blue),
                  ),
                  const SizedBox(height: 8),
                  amountRow('Subtotal', pos.subtotal),
                  amountRow('Discount', pos.discount),
                  amountRow('Additional Tax', 0),
                  const Divider(height: 24),
                  Text(
                    'GRAND TOTAL · ${pos.customer.currency}',
                    style: const TextStyle(color: muted),
                  ),
                  FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.centerRight,
                    child: Text(
                      money(pos.total, pos.customer.currency),
                      style: const TextStyle(
                        fontSize: 54,
                        color: green,
                        fontWeight: FontWeight.bold,
                      ),
                    ),
                  ),
                  Text(
                    otherMoney(pos.total, pos.customer.currency),
                    textAlign: TextAlign.right,
                    style: const TextStyle(fontSize: 22, color: muted),
                  ),
                  const SizedBox(height: 12),
                  const Text(
                    'Demo exchange rate: 1 USD = 4,100 KHR',
                    style: TextStyle(color: muted, fontSize: 12),
                  ),
                ],
              ),
            ),
          ),
          SizedBox(
            height: 60,
            child: FilledButton(
              onPressed: pos.lines.isEmpty ? null : onPay,
              child: const Text(
                'PAYMENT (F8)',
                style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
              ),
            ),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  onPressed: onHold,
                  child: const Text('Hold Sale'),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: OutlinedButton(
                  onPressed: onRecall,
                  child: Text('Recall Sale (${pos.held.length})'),
                ),
              ),
            ],
          ),
        ],
      ),
    ),
  );
}

class PremiumBarcodeIcon extends StatelessWidget {
  const PremiumBarcodeIcon({super.key, this.size = 36});
  final double size;

  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: size,
    child: const CustomPaint(painter: _PremiumBarcodePainter()),
  );
}

class _PremiumBarcodePainter extends CustomPainter {
  const _PremiumBarcodePainter();

  @override
  void paint(Canvas canvas, Size size) {
    canvas.save();
    canvas.scale(size.width / 64, size.height / 64);
    canvas.drawRRect(
      RRect.fromRectAndRadius(const Rect.fromLTWH(0, 0, 64, 64), const Radius.circular(13)),
      Paint()..color = green,
    );
    final frame = Path()
      ..moveTo(10, 22)..lineTo(10, 12)..quadraticBezierTo(10, 10, 12, 10)..lineTo(22, 10)
      ..moveTo(42, 10)..lineTo(52, 10)..quadraticBezierTo(54, 10, 54, 12)..lineTo(54, 22)
      ..moveTo(54, 42)..lineTo(54, 52)..quadraticBezierTo(54, 54, 52, 54)..lineTo(42, 54)
      ..moveTo(22, 54)..lineTo(12, 54)..quadraticBezierTo(10, 54, 10, 52)..lineTo(10, 42);
    canvas.drawPath(frame, Paint()..color = Colors.white..style = PaintingStyle.stroke
      ..strokeWidth = 3..strokeCap = StrokeCap.round);
    final bars = Paint()..color = Colors.white;
    for (final bar in const [(17.0, 3.0), (23.0, 2.0), (28.0, 4.0), (35.0, 2.0), (40.0, 3.0), (46.0, 2.0)]) {
      canvas.drawRect(Rect.fromLTWH(bar.$1, 19, bar.$2, 26), bars);
    }
    canvas.drawLine(const Offset(8, 32), const Offset(56, 32),
      Paint()..color = const Color(0xff8fffc1)..strokeWidth = 2..strokeCap = StrokeCap.round);
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _PremiumBarcodePainter oldDelegate) => false;
}
