import 'package:flutter/material.dart';
import '../auth/auth_session.dart';
import 'live_cart_page.dart';
import 'pos_bootstrap.dart';
import 'shift_dialog.dart';

class PosWorkspace extends StatefulWidget {
  const PosWorkspace({super.key, required this.session, required this.setup});
  final AuthSession session;
  final PosBootstrap setup;

  @override
  State<PosWorkspace> createState() => _PosWorkspaceState();
}

class _PosWorkspaceState extends State<PosWorkspace> {
  late PosBootstrap _setup = widget.setup;
  bool _busy = false;
  String? _error;

  Future<void> _openShift() async {
    if (_busy) return;
    setState(() { _busy = true; _error = null; });
    try {
      final result = await PosBootstrap.load(widget.session, profileName: _setup.profile);
      if (!mounted) return;
      final refreshed = result.setup;
      if (refreshed == null) throw const FormatException('POS setup unavailable.');
      if (refreshed.openingEntry != null) {
        setState(() => _setup = refreshed);
        return;
      }
      final opened = await showDialog<bool>(
        context: context,
        barrierDismissible: false,
        builder: (_) => ShiftDialog(session: widget.session, setup: refreshed, opening: true),
      );
      if (!mounted || opened != true) return;
      final verified = await PosBootstrap.load(widget.session, profileName: _setup.profile);
      if (!mounted) return;
      if (verified.setup?.openingEntry == null) {
        throw const FormatException('Opening Entry not verified. Check ERPNext.');
      }
      setState(() => _setup = verified.setup!);
    } catch (error) {
      if (mounted) setState(() => _error = error is FormatException ? error.message : error.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    if (_setup.openingEntry != null) {
      return LiveCartPage(session: widget.session, setup: _setup);
    }
    return Scaffold(
      appBar: AppBar(title: Text('${_setup.profile} · Shift required')),
      body: Center(child: SizedBox(width: 420, child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.point_of_sale, size: 56),
          const SizedBox(height: 16),
          const Text('Open a POS shift before selling.'),
          const SizedBox(height: 16),
          if (_error != null) Text(_error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
          if (_busy) const LinearProgressIndicator(),
          SizedBox(
            width: double.infinity,
            height: 52,
            child: FilledButton.icon(
              onPressed: _busy ? null : _openShift,
              icon: const Icon(Icons.lock_open, size: 22),
              label: const Text('Open Shift'),
              style: FilledButton.styleFrom(
                backgroundColor: const Color(0xff08784b),
                foregroundColor: Colors.white,
                textStyle: const TextStyle(fontSize: 17, fontWeight: FontWeight.bold),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
              ),
            ),
          ),
          const SizedBox(height: 12),
          OutlinedButton.icon(
            onPressed: _busy ? null : () => Navigator.pop(context),
            icon: const Icon(Icons.arrow_back),
            label: const Text('Back to Sign In'),
            style: OutlinedButton.styleFrom(minimumSize: const Size(180, 44)),
          ),
        ],
      ))),
    );
  }
}
