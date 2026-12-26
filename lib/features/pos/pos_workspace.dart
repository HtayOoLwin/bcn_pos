import '../printer/printer_settings_dialog.dart';
import 'package:flutter/material.dart';
import '../../core/theme.dart';
import '../../core/bcn_logo.dart';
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
  bool _closedAwaitingRefresh = false;
  String? _error;

  Future<void> _refreshAfterRequiredClose() async {
    setState(() { _busy = true; _closedAwaitingRefresh = true; _error = null; });
    try {
      final result = await PosBootstrap.load(widget.session, profileName: _setup.profile);
      if (!mounted) return;
      final refreshed = result.setup;
      if (refreshed == null || refreshed.openingEntry != null) {
        throw const FormatException("Closing not yet verified. Refresh shift status.");
      }
      setState(() { _setup = refreshed; _closedAwaitingRefresh = false; });
    } catch (error) {
      if (mounted) setState(() => _error = error is FormatException ? error.message : error.toString());
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _openShift() async {
    if (_busy) return;
    setState(() { _busy = true; _error = null; });
    try {
      final result = await PosBootstrap.load(widget.session, profileName: _setup.profile);
      if (!mounted) return;
      final refreshed = result.setup;
      if (refreshed == null) throw const FormatException('POS setup unavailable.');
      setState(() { _setup = refreshed; _closedAwaitingRefresh = false; });
      if (refreshed.openingEntry != null) return;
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
    if (_setup.openingEntry != null && !_closedAwaitingRefresh) {
      return LiveCartPage(key: ValueKey(_setup.openingEntry), session: widget.session, setup: _setup,
        onRequiredShiftClosed: _refreshAfterRequiredClose);
    }
    return PopScope(
      canPop: !_busy,
      child: Scaffold(
        appBar: AppBar(
          automaticallyImplyLeading: false,
          backgroundColor: blue,
          foregroundColor: Colors.white,
          toolbarHeight: 58,
          title: Row(children: [
            const BcnLogo(size: 48),
            const SizedBox(width: 10),
            Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('BCN POS', style: TextStyle(fontSize: 19, fontWeight: FontWeight.bold)),
              Text(_setup.profile, style: const TextStyle(fontSize: 12)),
            ])),
          ]),
          actions: [
            IconButton(tooltip: 'Printer Settings', onPressed: _busy ? null : () => showPrinterSettings(context), icon: const Icon(Icons.print)),
            Text(widget.session.fullName, style: const TextStyle(color: Colors.white, fontSize: 13)),
            const SizedBox(width: 12),
            OutlinedButton.icon(
              onPressed: _busy ? null : () => Navigator.pop(context),
              style: OutlinedButton.styleFrom(
                backgroundColor: Colors.transparent, foregroundColor: Colors.white,
                side: const BorderSide(color: Colors.white70),
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              ),
              icon: const Icon(Icons.logout, size: 18),
              label: const Text('Sign Out'),
            ),
            const SizedBox(width: 14),
          ],
        ),
        body: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: Container(
              width: 300,
              padding: const EdgeInsets.all(18),
              decoration: BoxDecoration(
                color: Colors.white,
                border: Border.all(color: line),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                const BcnLogo(size: 132),
                const SizedBox(height: 10),
                Text(_closedAwaitingRefresh ? 'Verify Closing' : 'No Open Shift',
                  style: const TextStyle(fontSize: 21, fontWeight: FontWeight.bold)),
                const SizedBox(height: 3),
                Text(_setup.profile, style: const TextStyle(color: muted, fontSize: 13)),
                const SizedBox(height: 14),
                if (_error != null) ...[
                  Text(_error!, textAlign: TextAlign.center, style: const TextStyle(color: red, fontSize: 12)),
                  const SizedBox(height: 8),
                ],
                SizedBox(
                  width: double.infinity,
                  height: 42,
                  child: FilledButton.icon(
                    onPressed: _busy ? null : (_closedAwaitingRefresh ? _refreshAfterRequiredClose : _openShift),
                    icon: _busy ? const SizedBox(width: 17, height: 17,
                      child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white))
                      : const Icon(Icons.login, size: 19),
                    label: Text(_closedAwaitingRefresh ? 'Refresh Shift' : 'Open Shift'),
                    style: FilledButton.styleFrom(backgroundColor: green, foregroundColor: Colors.white),
                  ),
                ),
              ]),
            ),
          ),
        ),
        bottomNavigationBar: const ColoredBox(
          color: Colors.white,
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            child: Row(children: [
              Text('BCN POS v1.0.0', style: TextStyle(color: muted, fontSize: 11)),
              Spacer(),
              Text('Powered by BCN', style: TextStyle(color: muted, fontSize: 11)),
            ]),
          ),
        ),
      ),
    );
  }
}
