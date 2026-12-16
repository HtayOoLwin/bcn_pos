import 'dart:convert';
import 'package:flutter/material.dart';
import '../../core/theme.dart';
import '../auth/auth_session.dart';
import 'models.dart';

class LiveCustomerService {
  LiveCustomerService(this.session, this.currency);
  final AuthSession session;
  final String currency;
  static const pageSize = 30;

  Customer _parse(Map<dynamic, dynamic> row) => Customer(
    row['name']?.toString() ?? '',
    row['customer_name']?.toString() ?? '',
    row['mobile_no']?.toString() ?? '',
    (row['default_currency']?.toString() ?? '').isEmpty
        ? currency : row['default_currency'].toString(),
    row['customer_group']?.toString() ?? '',
    '',
  );

  Future<List<Customer>> search(String term, {int offset = 0}) async {
    final query = term.trim();
    final response = await session.client.get<Map<String, dynamic>>(
      'api/resource/Customer',
      queryParameters: {
        'fields': jsonEncode(['name', 'customer_name', 'mobile_no', 'customer_group', 'default_currency']),
        'filters': jsonEncode([['disabled', '=', 0]]),
        if (query.isNotEmpty) 'or_filters': jsonEncode([
          ['name', 'like', '%$query%'],
          ['customer_name', 'like', '%$query%'],
          ['mobile_no', 'like', '%$query%'],
        ]),
        'limit_start': offset,
        'limit_page_length': pageSize,
        'order_by': 'name asc',
      },
    );
    final rows = response.data?['data'];
    if (rows is! List) {
      throw const FormatException('Invalid customer response.');
    }
    return rows.whereType<Map>().map(_parse).where((row) => row.code.isNotEmpty).toList();
  }

  // Query exact matches separately from the paginated partial-name search.
  // Two results are sufficient to detect ambiguity; never auto-select it.
  Future<Customer?> findUniqueExact(String term) async {
    final query = term.trim();
    if (query.isEmpty) return null;
    final response = await session.client.get<Map<String, dynamic>>(
      'api/resource/Customer',
      queryParameters: {
        'fields': jsonEncode(['name', 'customer_name', 'mobile_no', 'customer_group', 'default_currency']),
        'filters': jsonEncode([['disabled', '=', 0]]),
        'or_filters': jsonEncode([
          ['name', '=', query],
          ['mobile_no', '=', query],
        ]),
        'limit_page_length': 2,
      },
    );
    final rows = response.data?['data'];
    if (rows is! List) {
      throw const FormatException('Invalid customer response.');
    }
    if (rows.length != 1 || rows.first is! Map) return null;
    final customer = _parse(rows.first as Map);
    if (customer.code.isEmpty) return null;
    if (customer.code.toLowerCase() != query.toLowerCase() &&
        customer.phone.trim() != query) {
      return null;
    }
    return customer;
  }

  Future<Customer?> getDefault(String code) async {
    if (code.isEmpty) return null;
    final response = await session.client.get<Map<String, dynamic>>(
      'api/resource/Customer/${Uri.encodeComponent(code)}',
    );
    final row = response.data?['data'];
    if (row is! Map || row['disabled'] == 1 || row['disabled'] == true) return null;
    final customer = _parse(row);
    if (customer.code.trim().isEmpty || customer.code != code) {
      return null;
    }
    return customer;
  }
}

class LiveCustomerDialog extends StatefulWidget {
  const LiveCustomerDialog({super.key, required this.service, required this.initial});
  final LiveCustomerService service;
  final String initial;

  @override
  State<LiveCustomerDialog> createState() => _LiveCustomerDialogState();
}

class _LiveCustomerDialogState extends State<LiveCustomerDialog> {
  late final _query = TextEditingController(text: widget.initial);
  List<Customer> _rows = [];
  int _offset = 0;
  String _term = '';
  String? _error;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _load(0, widget.initial);
  }

  @override
  void dispose() {
    _query.dispose();
    super.dispose();
  }

  Future<void> _load(int offset, String term) async {
    if (_busy) return;
    setState(() { _busy = true; _error = null; });
    try {
      final rows = await widget.service.search(term, offset: offset);
      if (!mounted) return;
      setState(() { _rows = rows; _offset = offset; _term = term; });
    } catch (_) {
      if (mounted) setState(() => _error = 'Unable to load customers. Check connection and Customer read permission.');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Select Customer'),
    content: SizedBox(width: 650, height: 400, child: Column(children: [
      Row(children: [
        Expanded(child: TextField(controller: _query, autofocus: true,
          enabled: !_busy, onSubmitted: (value) => _load(0, value),
          decoration: const InputDecoration(hintText: 'Customer name / code / phone', prefixIcon: Icon(Icons.person_search)))),
        const SizedBox(width: 8),
        FilledButton(onPressed: _busy ? null : () => _load(0, _query.text), child: const Text('Search')),
      ]),
      if (_busy) const LinearProgressIndicator(),
      if (_error != null) Text(_error!, style: const TextStyle(color: red)),
      Expanded(child: _rows.isEmpty && !_busy
        ? const Center(child: Text('No customers found'))
        : ListView.builder(itemCount: _rows.length, itemBuilder: (context, i) {
          final row = _rows[i];
          return ListTile(
            enabled: !_busy,
            title: Text(row.name),
            subtitle: Text('${row.code} · ${row.phone} · ${row.group}'),
            trailing: Text(row.currency),
            onTap: _busy ? null : () => Navigator.pop(context, row),
          );
        })),
    ])),
    actions: [
      TextButton(onPressed: _busy || _offset == 0 ? null : () => _load(_offset - LiveCustomerService.pageSize, _term), child: const Text('Previous')),
      TextButton(onPressed: _busy || _rows.length < LiveCustomerService.pageSize ? null : () => _load(_offset + LiveCustomerService.pageSize, _term), child: const Text('Next')),
      TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
    ],
  );
}
