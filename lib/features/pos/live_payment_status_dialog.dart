import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../core/theme.dart';

enum PaymentNotice { success, failed, pending, printFailed, holdSuccess, holdFailed, holdCancelled }

Future<bool> showPaymentNotice(
  BuildContext context, {
  required PaymentNotice notice,
  String? message,
  String? invoice,
  String? amount,
  String? secondaryAmount,
  String? change,
  String? action,
}) async {
  return await showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (_) => _PaymentNoticeDialog(
      notice: notice, message: message, invoice: invoice, amount: amount,
      secondaryAmount: secondaryAmount, change: change, action: action,
    ),
  ) ?? false;
}

class _PaymentNoticeDialog extends StatefulWidget {
  const _PaymentNoticeDialog({
    required this.notice, this.message, this.invoice, this.amount,
    this.secondaryAmount, this.change, this.action,
  });
  final PaymentNotice notice;
  final String? message, invoice, amount, secondaryAmount, change, action;

  @override
  State<_PaymentNoticeDialog> createState() => _PaymentNoticeDialogState();
}

class _PaymentNoticeDialogState extends State<_PaymentNoticeDialog> {
  Timer? _timer;
  bool _closing = false;
  bool get _success => widget.notice == PaymentNotice.success ||
      widget.notice == PaymentNotice.holdSuccess || widget.notice == PaymentNotice.holdCancelled;
  bool get _printFailed => widget.notice == PaymentNotice.printFailed;
  Color get _accent => switch (widget.notice) {
    PaymentNotice.success || PaymentNotice.holdSuccess || PaymentNotice.holdCancelled => green,
    PaymentNotice.failed || PaymentNotice.holdFailed => red,
    _ => const Color(0xffd97706),
  };

  @override
  void initState() {
    super.initState();
    if (_success) {
      _timer = Timer(const Duration(seconds: 2), () => _close(true));
    }
  }

  void _close(bool result) {
    if (_closing || !mounted || ModalRoute.of(context)?.isCurrent != true) return;
    _closing = true;
    _timer?.cancel();
    Navigator.of(context).pop(result);
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final (heading, icon) = switch (widget.notice) {
      PaymentNotice.success => ('Payment Successful', Icons.check_circle),
      PaymentNotice.failed => ('Payment Failed', Icons.cancel),
      PaymentNotice.pending => ('Payment Pending', Icons.schedule),
      PaymentNotice.printFailed => ('Printing Failed', Icons.print_outlined),
      PaymentNotice.holdSuccess => ('Hold Successful', Icons.check_circle),
      PaymentNotice.holdFailed => ('Hold Failed', Icons.cancel),
      PaymentNotice.holdCancelled => ('Hold Sale Cancelled', Icons.check_circle),
    };
    final action = _success ? 'Done' : widget.action;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.escape): () => _close(_success),
        if (_success) const SingleActivator(LogicalKeyboardKey.enter): () => _close(true),
        if (_success) const SingleActivator(LogicalKeyboardKey.numpadEnter): () => _close(true),
      },
      child: Dialog(
        insetPadding: const EdgeInsets.all(16),
        backgroundColor: Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        child: SizedBox(
          width: 320,
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Icon(icon, color: _accent, size: 44),
              const SizedBox(height: 6),
              Text(heading, textAlign: TextAlign.center,
                style: TextStyle(color: _accent, fontSize: 18, fontWeight: FontWeight.bold)),
              if (_printFailed) ...[
                const SizedBox(height: 4),
                const Text('Payment Successful', style: TextStyle(color: green, fontSize: 12)),
              ],
              if (widget.invoice != null) ...[
                const SizedBox(height: 4),
                Text(widget.invoice!, textAlign: TextAlign.center, style: const TextStyle(color: muted, fontSize: 12)),
              ],
              if (widget.amount != null) ...[
                const SizedBox(height: 8),
                Text(widget.amount!, textAlign: TextAlign.center,
                  style: const TextStyle(fontSize: 26, fontWeight: FontWeight.bold)),
              ],
              if (widget.secondaryAmount != null)
                Text(widget.secondaryAmount!, style: const TextStyle(color: muted, fontSize: 13)),
              if (widget.change != null) ...[
                const Divider(height: 16),
                Row(children: [
                  const Expanded(child: Text('Change', style: TextStyle(color: muted))),
                  Text(widget.change!, style: const TextStyle(fontWeight: FontWeight.w600)),
                ]),
              ],
              if (widget.message != null && widget.message!.isNotEmpty) ...[
                const SizedBox(height: 8),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(color: const Color(0xfff4f5f7), borderRadius: BorderRadius.circular(6)),
                  child: Column(crossAxisAlignment: widget.notice == PaymentNotice.holdSuccess
                    ? CrossAxisAlignment.start : CrossAxisAlignment.center, children: [
                    if (widget.notice == PaymentNotice.holdSuccess)
                      const Text('Remark', style: TextStyle(color: muted, fontSize: 11)),
                    Text(widget.message!, textAlign: widget.notice == PaymentNotice.holdSuccess
                      ? TextAlign.start : TextAlign.center, maxLines: 3, overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 12)),
                  ]),
                ),
              ],
              const SizedBox(height: 12),
              Row(children: [
                if (!_success) Expanded(child: OutlinedButton(
                  onPressed: () => _close(false),
                  child: Text(_printFailed ? 'Skip' : 'Close'),
                )),
                if (!_success && action != null) const SizedBox(width: 8),
                if (action != null) Expanded(child: FilledButton(
                  autofocus: _success,
                  style: FilledButton.styleFrom(
                    backgroundColor: widget.notice == PaymentNotice.pending ? _accent : green,
                    minimumSize: const Size(0, 40)),
                  onPressed: () => _close(true),
                  child: Text(action, textAlign: TextAlign.center),
                )),
              ]),
            ]),
          ),
        ),
      ),
    );
  }
}
