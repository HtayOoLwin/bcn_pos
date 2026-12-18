import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../core/theme.dart';

enum OfflineDataStatus { ready, warning, missing, syncing, waiting }

class OfflineDataCheck {
  const OfflineDataCheck(this.title, this.detail, this.status,
    {this.showProgress = false, this.progress});
  final String title, detail;
  final OfflineDataStatus status;
  final bool showProgress;
  final double? progress;
}

class OfflineDataDialog extends StatefulWidget {
  const OfflineDataDialog({super.key, required this.readChecks,
    required this.canSync, required this.onSync, required this.onRefreshPrices,
    this.onRefreshPromotions,
    required this.isTestOffline, required this.canToggleTestOffline,
    required this.onToggleTestOffline});
  final List<OfflineDataCheck> Function() readChecks;
  final bool Function() canSync;
  final VoidCallback onSync, onRefreshPrices;
  final VoidCallback? onRefreshPromotions;
  final bool Function() isTestOffline, canToggleTestOffline;
  final VoidCallback onToggleTestOffline;

  @override
  State<OfflineDataDialog> createState() => _OfflineDataDialogState();
}

class _OfflineDataDialogState extends State<OfflineDataDialog> {
  Timer? _timer;
  bool _copied = false;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  (Color, IconData, String) _visual(OfflineDataStatus status) => switch (status) {
    OfflineDataStatus.ready => (green, Icons.check_circle_outline, 'Ready'),
    OfflineDataStatus.warning => (const Color(0xffa16207), Icons.warning_amber_rounded, 'Check'),
    OfflineDataStatus.missing => (red, Icons.error_outline, 'Missing'),
    OfflineDataStatus.syncing => (blue, Icons.sync, 'Syncing'),
    OfflineDataStatus.waiting => (muted, Icons.hourglass_empty, 'Waiting'),
  };

  Future<void> _copy(List<OfflineDataCheck> checks) async {
    final report = checks.map((check) =>
      '${check.title} [${_visual(check.status).$3}]\n${check.detail}').join('\n\n');
    await Clipboard.setData(ClipboardData(text: report));
    if (mounted) setState(() => _copied = true);
  }

  @override
  Widget build(BuildContext context) {
    final checks = widget.readChecks();
    final testOffline = widget.isTestOffline();
    final size = MediaQuery.sizeOf(context);
    return AlertDialog(
      title: const Row(children: [
        Icon(Icons.storage, color: blue),
        SizedBox(width: 8),
        Expanded(child: Text('Offline Data Diagnostics')),
      ]),
      content: SizedBox(
        width: (size.width - 80).clamp(250.0, 760.0).toDouble(),
        height: (size.height - 180).clamp(200.0, 600.0).toDouble(),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          const Text('Inspect prepared data and the exact reason an offline cart cannot be paid.',
            style: TextStyle(color: muted, fontSize: 13)),
          const SizedBox(height: 8),
          OutlinedButton.icon(
            onPressed: widget.canToggleTestOffline() ? () {
              widget.onToggleTestOffline();
              setState(() => _copied = false);
            } : null,
            icon: Icon(testOffline ? Icons.wifi : Icons.wifi_off),
            label: Text(testOffline ? 'Go Online' : 'Test Offline'),
          ),
          Text(testOffline
            ? 'Test mode active: ERPNext requests are blocked in this POS.'
            : 'Test offline without switching off your internet.',
            style: const TextStyle(fontSize: 12, color: muted)),
          const Text('Use a test site: paid offline sales will sync to ERPNext when online.',
            style: TextStyle(fontSize: 12, color: muted)),
          const SizedBox(height: 8),
          Expanded(child: ListView.separated(
            itemCount: checks.length,
            separatorBuilder: (_, _) => const Divider(height: 1),
            itemBuilder: (context, index) {
              final check = checks[index];
              final (color, icon, label) = _visual(check.status);
              return Padding(padding: const EdgeInsets.symmetric(vertical: 8),
                child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Icon(icon, color: color, size: 21),
                  const SizedBox(width: 9),
                  Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(check.title, style: const TextStyle(fontWeight: FontWeight.w600)),
                    const SizedBox(height: 3),
                    SelectableText(check.detail, style: const TextStyle(fontSize: 12, color: muted)),
                    if (check.showProgress) ...[
                      const SizedBox(height: 7),
                      LinearProgressIndicator(
                        value: check.progress,
                        minHeight: 6,
                        borderRadius: BorderRadius.circular(4),
                        color: color,
                        backgroundColor: color.withValues(alpha: 0.12),
                      ),
                    ],
                  ])),
                  const SizedBox(width: 8),
                  Container(padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    decoration: BoxDecoration(color: color.withValues(alpha: 0.08),
                      borderRadius: BorderRadius.circular(6)),
                    child: Text(label, style: TextStyle(color: color, fontSize: 12,
                      fontWeight: FontWeight.w600))),
                ]));
            },
          )),
        ]),
      ),
      actions: [
        OutlinedButton.icon(onPressed: () => _copy(checks),
          icon: const Icon(Icons.copy, size: 17), label: Text(_copied ? 'Copied' : 'Copy details')),
        OutlinedButton.icon(
          onPressed: widget.canSync() ? () async {
            final confirmed = await showDialog<bool>(context: context, builder: (context) => AlertDialog(
              title: const Text('Refresh all prices?'),
              content: const Text('This re-downloads the selected customer and preset price books. Each book is unavailable while it is being refreshed; use a verified quote if needed.'),
              actions: [
                TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
                FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Refresh')),
              ],
            ));
            if (confirmed == true && mounted && widget.canSync()) {
              widget.onRefreshPrices();
              setState(() => _copied = false);
            }
          } : null,
          icon: const Icon(Icons.refresh), label: const Text('Full price refresh')),
        if (widget.onRefreshPromotions != null)
          OutlinedButton.icon(
            onPressed: widget.canSync() ? () {
              widget.onRefreshPromotions!();
              setState(() => _copied = false);
            } : null,
            icon: const Icon(Icons.card_giftcard), label: const Text('Refresh promotions')),
        TextButton(onPressed: () => Navigator.pop(context), child: const Text('Close')),
        FilledButton.icon(onPressed: widget.canSync() ? () {
          widget.onSync();
          setState(() => _copied = false);
        } : null, icon: const Icon(Icons.sync), label: const Text('Sync offline data')),
      ],
    );
  }
}
