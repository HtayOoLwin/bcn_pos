import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../../core/theme.dart';

class LiveHoldDialog extends StatefulWidget {
  const LiveHoldDialog({super.key, required this.customer,
    required this.lineCount, required this.qty, required this.amount,
    this.secondaryAmount, this.initialRemark = '', this.offline = false});

  final String customer, amount, initialRemark;
  final String? secondaryAmount;
  final bool offline;
  final int lineCount, qty;

  @override
  State<LiveHoldDialog> createState() => _LiveHoldDialogState();
}

class _LiveHoldDialogState extends State<LiveHoldDialog> {
  late final _remark = TextEditingController(text: widget.initialRemark);
  bool _closing = false;

  void _close({required bool save}) {
    if (_closing || !mounted || ModalRoute.of(context)?.isCurrent != true) return;
    _closing = true;
    Navigator.of(context).pop(save ? _remark.text.trim() : null);
  }

  @override
  void dispose() {
    _remark.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => CallbackShortcuts(
    bindings: {
      const SingleActivator(LogicalKeyboardKey.escape): () => _close(save: false),
      const SingleActivator(LogicalKeyboardKey.enter, control: true): () => _close(save: true),
    },
    child: Dialog(
      insetPadding: const EdgeInsets.all(16),
      backgroundColor: Colors.white,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      child: SizedBox(width: 380, child: SingleChildScrollView(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Container(color: blue, height: 42,
            padding: const EdgeInsets.only(left: 12, right: 4),
            child: Row(children: [
              const Icon(Icons.pause_circle_outline, color: Colors.white, size: 20),
              const SizedBox(width: 8),
              Expanded(child: Text(widget.offline ? 'Offline Hold (F4)' : 'Hold Sale (F4)',
                style: const TextStyle(color: Colors.white, fontSize: 17, fontWeight: FontWeight.bold))),
              IconButton(onPressed: () => _close(save: false),
                icon: const Icon(Icons.close, color: Colors.white, size: 20)),
            ]),
          ),
          Padding(padding: const EdgeInsets.all(12), child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(children: [
                Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(widget.customer, maxLines: 1, overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.bold)),
                  Text('${widget.lineCount} items · ${widget.qty} qty',
                    style: const TextStyle(color: muted, fontSize: 12)),
                ])),
                const SizedBox(width: 8),
                Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
                  FittedBox(fit: BoxFit.scaleDown, child: Text(widget.amount,
                    style: const TextStyle(color: green, fontSize: 23, fontWeight: FontWeight.bold))),
                  if (widget.secondaryAmount != null)
                    Text(widget.secondaryAmount!, style: const TextStyle(color: muted, fontSize: 12)),
                ])),
              ]),
              const Divider(height: 16),
              TextField(
                controller: _remark,
                autofocus: true,
                minLines: 2,
                maxLines: 3,
                maxLength: 500,
                decoration: const InputDecoration(
                  labelText: 'Remark (optional)',
                  alignLabelWithHint: true,
                  counterText: '',
                  contentPadding: EdgeInsets.all(10),
                  border: OutlineInputBorder(),
                ),
              ),
              const SizedBox(height: 10),
              Row(children: [
                Expanded(child: OutlinedButton(onPressed: () => _close(save: false),
                  child: const Text('Cancel'))),
                const SizedBox(width: 8),
                Expanded(child: FilledButton.icon(
                  onPressed: () => _close(save: true),
                  icon: const Icon(Icons.pause_circle_outline, size: 17),
                  label: const Text('Hold'),
                  style: FilledButton.styleFrom(backgroundColor: green, foregroundColor: Colors.white),
                )),
              ]),
            ],
          )),
        ]),
      )),
    ),
  );
}
