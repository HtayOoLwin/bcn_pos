import 'package:flutter/material.dart';
import '../../core/money.dart';
import '../../core/theme.dart';
import 'models.dart';

Future<T?> posDialog<T>(
  BuildContext context,
  String title,
  Widget Function(BuildContext) content, {
  double width = 600,
}) => showDialog<T>(
  context: context,
  builder: (ctx) => Dialog(
    clipBehavior: Clip.antiAlias,
    child: SizedBox(
      width: width,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            color: blue,
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 10),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    title,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 20,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                ),
                IconButton(
                  onPressed: () => Navigator.pop(ctx),
                  icon: const Icon(Icons.close, color: Colors.white),
                ),
              ],
            ),
          ),
          Flexible(
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: content(ctx),
            ),
          ),
        ],
      ),
    ),
  ),
);

Future<String?> chooseText(
  BuildContext context,
  String title,
  List<String> options,
) => posDialog(
  context,
  title,
  (ctx) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      for (final value in options)
        ListTile(title: Text(value), onTap: () => Navigator.pop(ctx, value)),
    ],
  ),
);

Future<String?> textDialog(
  BuildContext context,
  String title,
  String hint, [
  String initial = '',
]) async {
  final controller = TextEditingController(text: initial);
  try {
    return await posDialog<String>(
      context,
      title,
      (ctx) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextField(
            controller: controller,
            autofocus: true,
            decoration: InputDecoration(labelText: hint),
            onSubmitted: (v) => Navigator.pop(ctx, v),
          ),
          const SizedBox(height: 12),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, controller.text),
            child: const Text('Confirm'),
          ),
        ],
      ),
    );
  } finally {
    controller.dispose();
  }
}

Future<int?> numberDialog(
  BuildContext context,
  String title,
  String initial,
) async => int.tryParse(
  await textDialog(context, title, 'Enter whole number', initial) ?? '',
);

Future<Item?> itemDialog(
  BuildContext context,
  List<Item> items,
  String query,
  String currency,
) async {
  var search = query, group = '';
  var page = 0;
  final groups = items.map((i) => i.group).toSet().toList()..sort();
  return posDialog<Item>(
    context,
    'Item Search',
    (ctx) => StatefulBuilder(
      builder: (context, setState) {
        final q = search.trim().toLowerCase();
        final matches = items
            .where(
              (i) =>
                  (group.isEmpty || i.group == group) &&
                  [
                    i.code,
                    i.name,
                    i.barcode,
                    i.group,
                  ].any((s) => s.toLowerCase().contains(q)),
            )
            .toList();
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextFormField(
              initialValue: query,
              autofocus: true,
              decoration: const InputDecoration(
                hintText: 'Barcode / code / name / group',
              ),
              onChanged: (v) => setState(() {
                search = v;
                page = 0;
              }),
              onFieldSubmitted: (_) {
                if (matches.length == 1) Navigator.pop(ctx, matches.first);
              },
            ),
            const SizedBox(height: 10),
            DropdownButton<String>(
              value: group,
              isExpanded: true,
              items: [
                const DropdownMenuItem(value: '', child: Text('All groups')),
                for (final g in groups)
                  DropdownMenuItem(value: g, child: Text(g)),
              ],
              onChanged: (v) => setState(() {
                group = v ?? '';
                page = 0;
              }),
            ),
            SizedBox(
              height: 300,
              child: ListView(
                children: [
                  for (final item in matches.skip(page * 5).take(5))
                    ListTile(
                      title: Text(item.name),
                      subtitle: Text(
                        '${item.code} · ${item.uom} · ${item.group}',
                      ),
                      trailing: FilledButton(
                        onPressed: () => Navigator.pop(ctx, item),
                        child: Text('Add · ${money(item.cents, currency)}'),
                      ),
                    ),
                ],
              ),
            ),
            Row(
              children: [
                Text('${matches.length} results'),
                const Spacer(),
                IconButton(
                  onPressed: page == 0 ? null : () => setState(() => page--),
                  icon: const Icon(Icons.chevron_left),
                ),
                Text('${page + 1}'),
                IconButton(
                  onPressed: (page + 1) * 5 >= matches.length
                      ? null
                      : () => setState(() => page++),
                  icon: const Icon(Icons.chevron_right),
                ),
              ],
            ),
          ],
        );
      },
    ),
    width: 820,
  );
}

Future<Customer?> customerDialog(
  BuildContext context,
  List<Customer> customers,
  String query,
) {
  var search = query;
  return posDialog<Customer>(
    context,
    'Select Customer',
    (ctx) => StatefulBuilder(
      builder: (context, setState) {
        final q = search.trim().toLowerCase();
        final digits = q.replaceAll(RegExp(r'\D'), '');
        final matches = customers
            .where(
              (c) =>
                  [
                    c.code,
                    c.name,
                    c.qr,
                    c.phone,
                  ].any((s) => s.toLowerCase().contains(q)) ||
                  (digits.isNotEmpty &&
                      RegExp(r'^[\d\s+()-]+$').hasMatch(q) &&
                      c.phone.replaceAll(RegExp(r'\D'), '').contains(digits)),
            )
            .toList();
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextFormField(
              initialValue: query,
              autofocus: true,
              decoration: const InputDecoration(
                hintText: 'Customer QR / phone / code / name',
              ),
              onChanged: (v) => setState(() => search = v),
              onFieldSubmitted: (_) {
                if (matches.length == 1) Navigator.pop(ctx, matches.first);
              },
            ),
            SizedBox(
              height: 280,
              child: ListView(
                children: [
                  for (final c in matches)
                    ListTile(
                      title: Text(c.name),
                      subtitle: Text('${c.code} · ${c.phone} · ${c.currency}'),
                      onTap: () => Navigator.pop(ctx, c),
                    ),
                ],
              ),
            ),
          ],
        );
      },
    ),
  );
}

Future<int?> basketDialog(
  BuildContext context,
  String title,
  List<Basket> baskets,
) => posDialog<int>(
  context,
  title,
  (ctx) => SizedBox(
    height: 300,
    child: baskets.isEmpty
        ? const Center(child: Text('No sales available'))
        : ListView.builder(
            itemCount: baskets.length,
            itemBuilder: (_, i) => ListTile(
              title: Text(baskets[i].customer.name),
              subtitle: Text(baskets[i].note),
              trailing: Text(
                money(baskets[i].total, baskets[i].customer.currency),
              ),
              onTap: () => Navigator.pop(ctx, i),
            ),
          ),
  ),
);

Future<bool?> paymentDialog(
  BuildContext context,
  int total,
  String initialCurrency,
) async {
  var currency = initialCurrency, method = 'Cash';
  int due() => currency == 'USD' ? total : total * 41;
  String formatDue() =>
      currency == 'USD' ? (due() / 100).toStringAsFixed(2) : due().toString();
  final received = TextEditingController(text: formatDue());
  try {
    return await posDialog<bool>(
      context,
      'Payment — Demo',
      (ctx) => StatefulBuilder(
        builder: (context, setState) {
          final value = double.tryParse(received.text);
          final tender = value == null || !value.isFinite
              ? -1
              : (value * (currency == 'USD' ? 100 : 1)).round();
          final delta = tender - due();
          final change = currency == 'USD'
              ? money(delta.abs(), 'USD')
              : '៛ ${grouped(delta.abs())}';
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                money(total, currency),
                textAlign: TextAlign.center,
                style: const TextStyle(
                  fontSize: 48,
                  fontWeight: FontWeight.bold,
                  color: green,
                ),
              ),
              Text(otherMoney(total, currency), textAlign: TextAlign.center),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                children: [
                  for (final m in ['Cash', 'Card', 'Bank Transfer'])
                    ChoiceChip(
                      label: Text(m),
                      selected: method == m,
                      onSelected: (_) => setState(() {
                        method = m;
                        received.text = formatDue();
                      }),
                    ),
                ],
              ),
              Wrap(
                spacing: 8,
                children: [
                  for (final c in ['USD', 'KHR'])
                    ChoiceChip(
                      label: Text(c),
                      selected: currency == c,
                      onSelected: (_) => setState(() {
                        currency = c;
                        received.text = formatDue();
                      }),
                    ),
                ],
              ),
              const SizedBox(height: 12),
              TextField(
                controller: received,
                readOnly: method != 'Cash',
                keyboardType: const TextInputType.numberWithOptions(
                  decimal: true,
                ),
                decoration: InputDecoration(
                  labelText: 'Amount Received ($currency)',
                ),
                onChanged: (_) => setState(() {}),
              ),
              const SizedBox(height: 12),
              Container(
                color: delta < 0
                    ? const Color(0xfffff1e0)
                    : const Color(0xffe0f2e8),
                padding: const EdgeInsets.all(16),
                child: Text(
                  '${delta < 0 ? 'Remaining' : 'Change'}: $change',
                  style: const TextStyle(
                    fontSize: 22,
                    fontWeight: FontWeight.bold,
                  ),
                ),
              ),
              const SizedBox(height: 12),
              FilledButton(
                onPressed: tender < 0 || delta < 0
                    ? null
                    : () => Navigator.pop(ctx, true),
                child: const Text('Complete Demo Payment · Receipt Preview'),
              ),
            ],
          );
        },
      ),
    );
  } finally {
    received.dispose();
  }
}

Future<void> receiptDialog(BuildContext context, Basket basket) async {
  await posDialog<void>(
    context,
    'Receipt Preview',
    (ctx) => SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text(
            'BCN POS — DEMO ONLY',
            textAlign: TextAlign.center,
            style: TextStyle(fontWeight: FontWeight.bold),
          ),
          Text(basket.note),
          Text(basket.customer.name),
          const Divider(),
          for (final line in basket.lines)
            ListTile(
              title: Text('${line.qty} × ${line.item.name}'),
              trailing: Text(money(line.amount, basket.customer.currency)),
            ),
          const Divider(),
          Text('Discount: ${money(basket.discount, basket.customer.currency)}'),
          Text('Total: ${money(basket.total, basket.customer.currency)}'),
          const Text('Not a tax invoice. No printer connected.'),
          FilledButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Close'),
          ),
        ],
      ),
    ),
  );
}
