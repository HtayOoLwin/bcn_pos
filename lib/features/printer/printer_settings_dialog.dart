import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:printing/printing.dart';
import 'printer_service.dart';

Future<void> showPrinterSettings(BuildContext context) async {
  await showDialog<void>(context: context, builder: (_) => const PrinterSettingsDialog());
}

class PrinterSettingsDialog extends StatefulWidget {
  const PrinterSettingsDialog({super.key});
  @override
  State<PrinterSettingsDialog> createState() => _PrinterSettingsDialogState();
}

class _PrinterSettingsDialogState extends State<PrinterSettingsDialog> {
  String type = 'USB', printer = '';
  int paper = 80, copies = 1;
  bool autoPrint = true, cut = true, busy = true;
  String? error;
  List<Printer> printers = [];
  final host = TextEditingController();
  final port = TextEditingController(text: '9100');

  @override
  void initState() {
    super.initState();
    _load();
  }
  Future<void> _load() async {
    try {
      final s = await ReceiptPrinterSettings.load();
      if (!mounted) return;
      type = s.type; printer = s.printer; paper = s.paper;
      copies = s.copies; autoPrint = s.autoPrint; cut = s.cut;
      host.text = s.host; port.text = s.port.toString();
      printers = await Printing.listPrinters();
    } catch (e) {
      error = e.toString();
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }
  @override
  void dispose() {
    host.dispose(); port.dispose();
    super.dispose();
  }

  ReceiptPrinterSettings _settings() {
    final p = int.tryParse(port.text);
    if (type == 'Wi-Fi' && (host.text.trim().isEmpty || p == null || p < 1 || p > 65535)) {
      throw const FormatException('Enter a valid printer address and port.');
    }
    if (type != 'Wi-Fi' && !printers.any((p) => p.url == printer)) {
      throw const FormatException('Select an installed printer.');
    }
    return ReceiptPrinterSettings(type: type, printer: printer,
      host: host.text.trim(), port: p ?? 9100, paper: paper,
      autoPrint: autoPrint, cut: cut, copies: copies);
  }
  Future<void> _save() async {
    setState(() { busy = true; error = null; });
    try {
      await _settings().save();
      if (mounted) Navigator.pop(context);
    } catch (e) {
      if (mounted) setState(() => error = e.toString());
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }
  Future<void> _refresh() async {
    setState(() { busy = true; error = null; });
    try {
      final result = await Printing.listPrinters();
      if (mounted) setState(() => printers = result);
    } catch (e) {
      if (mounted) setState(() => error = e.toString());
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }
  Future<void> _test() async {
    setState(() { busy = true; error = null; });
    try {
      final s = _settings();
      // Minimal PDF test page; all offsets generated from ASCII byte lengths.
      final width = s.paper * 72 / 25.4;
      const stream = 'BT /F1 11 Tf 10 95 Td (BCN POS Test Print) Tj 0 -18 Td (Printer connection OK) Tj ET';
      final objects = [
        '<< /Type /Catalog /Pages 2 0 R >>',
        '<< /Type /Pages /Kids [3 0 R] /Count 1 >>',
        '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 $width 120] /Resources << /Font << /F1 4 0 R >> >> /Contents 5 0 R >>',
        '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>',
        '<< /Length ${stream.length} >>\nstream\n$stream\nendstream',
      ];
      var pdf = '%PDF-1.4\n';
      final offsets = <int>[];
      for (var i = 0; i < objects.length; i++) {
        offsets.add(pdf.length);
        pdf += '${i + 1} 0 obj\n${objects[i]}\nendobj\n';
      }
      final xref = pdf.length;
      pdf += 'xref\n0 6\n0000000000 65535 f \n';
      for (final offset in offsets) {
        pdf += '${offset.toString().padLeft(10, '0')} 00000 n \n';
      }
      pdf += 'trailer\n<< /Size 6 /Root 1 0 R >>\nstartxref\n$xref\n%%EOF\n';
      final ok = await ReceiptPrinterService.printPdf(Uint8List.fromList(pdf.codeUnits), 'BCN Test Print', s);
      if (!ok) throw StateError('Print not accepted.');
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Test job sent. Check printed paper.')));
    } catch (e) {
      if (mounted) setState(() => error = e.toString());
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }
  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Printer Settings'),
    content: SizedBox(width: 440, child: SingleChildScrollView(child: Column(
      mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (busy) const LinearProgressIndicator(),
        const Text('Connection Type'),
        SegmentedButton<String>(
          segments: const [
            ButtonSegment(value: 'USB', label: Text('USB'), icon: Icon(Icons.usb)),
            ButtonSegment(value: 'Wi-Fi', label: Text('Wi-Fi'), icon: Icon(Icons.wifi)),
            ButtonSegment(value: 'Bluetooth', label: Text('Bluetooth'), icon: Icon(Icons.bluetooth)),
          ], selected: {type}, onSelectionChanged: busy ? null : (v) => setState(() => type = v.first)),
        const SizedBox(height: 12),
        if (type == 'Wi-Fi') ...[
          TextField(controller: host, enabled: !busy, decoration: const InputDecoration(labelText: 'Printer IP / Host')),
          TextField(controller: port, enabled: !busy, decoration: const InputDecoration(labelText: 'Port')),
          const Text('ESC/POS network printer; PDF width must match paper.'),
        ] else ...[
          DropdownButton<String>(isExpanded: true,
            value: printers.any((p) => p.url == printer) ? printer : null,
            hint: const Text('Select installed printer'),
            items: printers.map((p) => DropdownMenuItem(value: p.url, child: Text(p.name, overflow: TextOverflow.ellipsis))).toList(),
            onChanged: busy ? null : (v) => setState(() => printer = v ?? '')),
          TextButton.icon(onPressed: busy ? null : _refresh, icon: const Icon(Icons.refresh), label: const Text('Refresh printers')),
          Text(type == 'Bluetooth' ? 'Pair and install a compatible system printer first.' : 'Install the printer driver in your operating system.'),
          const Text('Paper size and cutter are controlled by the system printer driver.'),
        ],
        const SizedBox(height: 12),
        const Text('Paper width'),
        SegmentedButton<int>(segments: const [
          ButtonSegment(value: 58, label: Text('58 mm')),
          ButtonSegment(value: 80, label: Text('80 mm')),
        ], selected: {paper}, onSelectionChanged: busy ? null : (v) => setState(() => paper = v.first)),
        const SizedBox(height: 12),
        const Text('Copies'),
        SegmentedButton<int>(segments: const [
          ButtonSegment(value: 1, label: Text('1')), ButtonSegment(value: 2, label: Text('2')), ButtonSegment(value: 3, label: Text('3')),
        ], selected: {copies}, onSelectionChanged: busy ? null : (v) => setState(() => copies = v.first)),
        SwitchListTile(contentPadding: EdgeInsets.zero, title: const Text('Auto print after payment'), value: autoPrint, onChanged: busy ? null : (v) => setState(() => autoPrint = v)),
        if (type == 'Wi-Fi') SwitchListTile(contentPadding: EdgeInsets.zero, title: const Text('Auto paper cut'), value: cut, onChanged: busy ? null : (v) => setState(() => cut = v)),
        if (error != null) Text(error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
      ],
    ))),
    actions: [
      TextButton(onPressed: busy ? null : () => Navigator.pop(context), child: const Text('Cancel')),
      OutlinedButton.icon(onPressed: busy ? null : _test, icon: const Icon(Icons.print), label: const Text('Test Print')),
      FilledButton(onPressed: busy ? null : _save, child: const Text('Save Settings')),
    ],
  );
}
