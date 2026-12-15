import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import '../../core/theme.dart';
import '../auth/auth_session.dart';
import 'pos_profile_service.dart';

class PosProfilePage extends StatefulWidget {
  const PosProfilePage({super.key, required this.session});
  final AuthSession session;

  @override
  State<PosProfilePage> createState() => _PosProfilePageState();
}

class _PosProfilePageState extends State<PosProfilePage> {
  late final _service = PosProfileService(widget.session);
  List<String> _companies = [];
  List<PosProfile> _profiles = [];
  String? _company, _error, _opening;
  PosProfile? _selected;
  bool _busy = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  String _describe(Object error) {
    if (error is FormatException) return error.message.toString();
    if (error is DioException) {
      final status = error.response?.statusCode;
      if (status == 401) return 'Session expired. Sign out and sign in again.';
      if (status == 403) return 'Permission denied. Check Company and POS Profile access.';
      return 'ERPNext request failed (HTTP ${status ?? "network"}).';
    }
    return 'Unable to load POS settings.';
  }

  Future<void> _load() async {
    setState(() {
      _busy = true;
      _error = null;
      _opening = null;
      _companies = [];
      _company = null;
      _profiles = [];
      _selected = null;
    });
    try {
      final companies = await _service.companies();
      if (!mounted) return;
      setState(() => _companies = companies);
      if (companies.length == 1) {
        await _chooseCompany(companies.single);
      }
    } catch (error) {
      if (mounted) setState(() => _error = _describe(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _chooseCompany(String company) async {
    setState(() {
      _company = company;
      _profiles = [];
      _selected = null;
      _opening = null;
      _error = null;
      _busy = true;
    });
    try {
      final profiles = await _service.profiles(company);
      if (!mounted) return;
      setState(() {
        _profiles = profiles;
        if (profiles.length == 1) _selected = profiles.single;
      });
      if (profiles.length == 1) await _checkOpening();
    } catch (error) {
      if (mounted) setState(() => _error = _describe(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _checkOpening() async {
    final profile = _selected;
    if (profile == null) return;
    setState(() {
      _busy = true;
      _error = null;
      _opening = null;
    });
    try {
      final entries = await _service.openingEntries();
      if (!mounted) return;
      final matching = entries.where((entry) =>
          entry['pos_profile'] == profile.name && entry['company'] == profile.company).toList();
      setState(() {
        if (matching.isNotEmpty) {
          _opening = 'Open shift: ${matching.first['name']}. Live sales integration is pending.';
        } else if (entries.isNotEmpty) {
          _opening = 'An open shift exists for another POS Profile. Resolve it before opening a new shift.';
        } else {
          _opening = 'No open shift. POS Opening Entry creation will be added next.';
        }
      });
    } catch (error) {
      if (mounted) setState(() => _error = _describe(error));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final profile = _selected;
    return Scaffold(
      appBar: AppBar(
        backgroundColor: blue,
        foregroundColor: Colors.white,
        automaticallyImplyLeading: false,
        title: const Text('BCN POS'),
        actions: [
          Center(child: Text(widget.session.fullName)),
          const SizedBox(width: 16),
          TextButton(
            onPressed: _busy ? null : () => Navigator.of(context).pop(),
            style: TextButton.styleFrom(foregroundColor: Colors.white),
            child: const Text('Sign Out'),
          ),
        ],
      ),
      body: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(24),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520),
            child: Card(
              color: Colors.white,
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Text('Select POS Profile', style: TextStyle(fontSize: 26, fontWeight: FontWeight.bold)),
                    const SizedBox(height: 8),
                    const Text('Choose your company and cashier profile.', style: TextStyle(color: muted)),
                    const SizedBox(height: 20),
                    DropdownButtonFormField<String>(
                      key: ValueKey(_company),
                      initialValue: _company,
                      isExpanded: true,
                      decoration: const InputDecoration(labelText: 'Company'),
                      items: _companies.map((name) => DropdownMenuItem(value: name, child: Text(name, overflow: TextOverflow.ellipsis))).toList(),
                      onChanged: _busy ? null : (value) {
                        if (value != null) _chooseCompany(value);
                      },
                    ),
                    const SizedBox(height: 16),
                    DropdownButtonFormField<PosProfile>(
                      key: ValueKey(profile?.name),
                      initialValue: profile,
                      isExpanded: true,
                      decoration: const InputDecoration(labelText: 'POS Profile'),
                      items: _profiles.map((item) => DropdownMenuItem(value: item, child: Text(item.name, overflow: TextOverflow.ellipsis))).toList(),
                      onChanged: _busy ? null : (value) => setState(() {
                        _selected = value;
                        _opening = null;
                        _error = null;
                      }),
                    ),
                    if (!_busy && _companies.isEmpty && _error == null)
                      const Padding(padding: EdgeInsets.only(top: 12), child: Text('No accessible companies found.')),
                    if (!_busy && _company != null && _profiles.isEmpty && _error == null)
                      const Padding(padding: EdgeInsets.only(top: 12), child: Text('No available POS Profiles. Check Applicable for Users and permissions.')),
                    if (profile != null) ...[
                      const SizedBox(height: 16),
                      Text('Warehouse: ${profile.warehouse}'),
                      Text('Currency: ${profile.currency}'),
                      Text('Price List: ${profile.priceList}'),
                    ],
                    if (_error != null)
                      Padding(padding: const EdgeInsets.only(top: 12), child: Text(_error!, style: const TextStyle(color: red))),
                    if (_opening != null)
                      Padding(padding: const EdgeInsets.only(top: 12), child: Text(_opening!)),
                    const SizedBox(height: 20),
                    if (_busy) const LinearProgressIndicator(),
                    FilledButton(
                      style: FilledButton.styleFrom(backgroundColor: blue),
                      onPressed: _busy || profile == null ? null : _checkOpening,
                      child: const Text('Check POS Opening Entry'),
                    ),
                    TextButton(onPressed: _busy ? null : _load, child: const Text('Refresh')),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
