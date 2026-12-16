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
  int paper = 80;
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
      autoPrint = s.autoPrint; cut = s.cut;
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
      autoPrint: autoPrint, cut: cut, copies: 1);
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
  static const _blue = Color(0xFF1D4ED8);
  static const _green = Color(0xFF059669);
  static const _ink = Color(0xFF334155);
  static const _muted = Color(0xFF64748B);
  static const _border = Color(0xFFE2E8F0);
  static const _pale = Color(0xFFF8FAFC);

  Widget _label(String text) => Text(text, style: const TextStyle(
    fontSize: 12, fontWeight: FontWeight.w600, color: _ink,
    letterSpacing: 0.5,
  ));

  Widget _choice({required String title, required String subtitle,
    required IconData icon, required bool selected,
    required VoidCallback onTap, bool horizontal = false}) {
    final color = selected ? _blue : _muted;
    final text = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: horizontal ? CrossAxisAlignment.start : CrossAxisAlignment.center,
      children: [
        Text(title, style: TextStyle(fontWeight: FontWeight.w600,
          color: selected ? _blue : _ink)),
        const SizedBox(height: 2),
        Text(subtitle, style: const TextStyle(fontSize: 11, color: _muted)),
      ],
    );
    return Material(
      color: selected ? const Color(0xFFEFF6FF) : Colors.white,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: selected ? _blue : _border, width: selected ? 2 : 1),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: busy ? null : onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 7),
          child: horizontal
            ? Row(children: [
                Icon(icon, color: color, size: 18),
                const SizedBox(width: 8),
                Expanded(child: text),
                if (selected) const Icon(Icons.check_circle, color: _blue, size: 17),
              ])
            : Column(mainAxisSize: MainAxisSize.min, children: [
                Icon(icon, color: color, size: 20),
                const SizedBox(height: 4),
                text,
              ]),
        ),
      ),
    );
  }

  InputDecoration _field(String label, {double verticalPadding = 9}) => InputDecoration(
    labelText: label,
    filled: true,
    fillColor: Colors.white,
    isDense: true,
    contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: verticalPadding),
    border: OutlineInputBorder(borderRadius: BorderRadius.circular(8),
      borderSide: const BorderSide(color: _border)),
    enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(8),
      borderSide: const BorderSide(color: _border)),
    focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(8),
      borderSide: const BorderSide(color: _blue, width: 1.5)),
  );

  Widget _info(String message) => Row(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      const Icon(Icons.info_outline, size: 16, color: _muted),
      const SizedBox(width: 8),
      Expanded(child: Text(message, style: const TextStyle(fontSize: 11, color: _muted))),
    ],
  );

  Widget _preference(IconData icon, String title, String subtitle,
      bool value, ValueChanged<bool> onChanged) => Row(children: [
    Icon(icon, color: _muted, size: 18),
    const SizedBox(width: 8),
    Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(title, style: const TextStyle(fontWeight: FontWeight.w600, color: _ink)),
      const SizedBox(height: 2),
      Text(subtitle, style: const TextStyle(fontSize: 11, color: _muted)),
    ])),
    Switch(value: value, onChanged: busy ? null : onChanged,
      activeThumbColor: Colors.white, activeTrackColor: _green),
  ]);

  @override
  Widget build(BuildContext context) {
    final network = type == 'Wi-Fi';
    final bluetooth = type == 'Bluetooth';
    return Dialog(
      backgroundColor: Colors.white,
      surfaceTintColor: Colors.transparent,
      insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 20),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 460),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Container(
            color: _blue,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Row(children: [
              Container(
                padding: const EdgeInsets.all(7),
                decoration: BoxDecoration(color: Colors.white.withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(10)),
                child: const Icon(Icons.print_outlined, color: Colors.white, size: 20),
              ),
              const SizedBox(width: 9),
              const Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text('Printer Settings', style: TextStyle(color: Colors.white,
                  fontSize: 17, fontWeight: FontWeight.w600)),
                SizedBox(height: 3),
                Text('Receipt printer', style: TextStyle(color: Color(0xFFDBEAFE), fontSize: 11)),
              ])),
              IconButton(tooltip: 'Close', onPressed: busy ? null : () => Navigator.pop(context),
                icon: const Icon(Icons.close, color: Colors.white)),
            ]),
          ),
          if (busy) const LinearProgressIndicator(minHeight: 3),
          Flexible(child: SingleChildScrollView(
            padding: const EdgeInsets.all(12),
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              _label('CONNECTION TYPE'),
              const SizedBox(height: 6),
              Row(children: [
                Expanded(child: _choice(title: 'USB', subtitle: 'Cable', icon: Icons.usb,
                  selected: type == 'USB', onTap: () => setState(() => type = 'USB'))),
                const SizedBox(width: 6),
                Expanded(child: _choice(title: 'Wi-Fi', subtitle: 'Network', icon: Icons.wifi,
                  selected: network, onTap: () => setState(() => type = 'Wi-Fi'))),
                const SizedBox(width: 6),
                Expanded(child: _choice(title: 'Bluetooth', subtitle: 'Wireless', icon: Icons.bluetooth,
                  selected: bluetooth, onTap: () => setState(() => type = 'Bluetooth'))),
              ]),
              const SizedBox(height: 7),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 12),
                decoration: BoxDecoration(color: _pale, borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: _border)),
                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  Row(children: [
                    Icon(network ? Icons.wifi : bluetooth ? Icons.bluetooth : Icons.usb,
                      color: _blue, size: 20),
                    const SizedBox(width: 8),
                    Expanded(child: Text(network ? 'Network Configuration' :
                      bluetooth ? 'Bluetooth Configuration' : 'USB Printer Configuration',
                      style: const TextStyle(fontWeight: FontWeight.w600, color: _ink))),
                  ]),
                  const SizedBox(height: 10),
                  if (network) ...[
                    Row(children: [
                      Expanded(flex: 3, child: TextField(controller: host, enabled: !busy,
                        decoration: _field('IP Address / Host'))),
                      const SizedBox(width: 8),
                      Expanded(child: TextField(controller: port, enabled: !busy,
                        keyboardType: TextInputType.number, decoration: _field('Port'))),
                    ]),
                    const SizedBox(height: 7),
                    _info('Connect using your printer\'s local IP address.'),
                  ] else ...[
                    Row(children: [
                      Expanded(child: InputDecorator(
                        decoration: _field(bluetooth ? 'Paired System Printer' : 'Printer Name', verticalPadding: 15),
                        child: DropdownButtonHideUnderline(child: DropdownButton<String>(
                          isExpanded: true, isDense: true,
                          value: printers.any((p) => p.url == printer) ? printer : null,
                          hint: const Text('Select installed printer'),
                          items: printers.map((p) => DropdownMenuItem(value: p.url,
                            child: Text(p.name, overflow: TextOverflow.ellipsis))).toList(),
                          onChanged: busy ? null : (v) => setState(() => printer = v ?? ''),
                        )),
                      )),
                      const SizedBox(width: 8),
                      IconButton(tooltip: 'Refresh printers', onPressed: busy ? null : _refresh,
                        icon: const Icon(Icons.refresh, color: _blue)),
                    ]),
                    const SizedBox(height: 10),
                    _info(bluetooth ? 'Pair and install your Bluetooth printer in your operating system first.'
                      : 'Select a printer installed on your computer.'),
                  ],
                ]),
              ),
              const SizedBox(height: 7),
              _label('PAPER SIZE'),
              const SizedBox(height: 6),
              Row(children: [
                Expanded(child: _choice(title: '58 mm', subtitle: 'Small',
                  icon: Icons.receipt_long, selected: paper == 58, horizontal: true,
                  onTap: () => setState(() => paper = 58))),
                const SizedBox(width: 6),
                Expanded(child: _choice(title: '80 mm', subtitle: 'Standard',
                  icon: Icons.receipt_long, selected: paper == 80, horizontal: true,
                  onTap: () => setState(() => paper = 80))),
              ]),
              const SizedBox(height: 7),
              _label('PRINT PREFERENCES'),
              const SizedBox(height: 6),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3),
                decoration: BoxDecoration(border: Border.all(color: _border),
                  borderRadius: BorderRadius.circular(10)),
                child: Column(children: [
                  _preference(Icons.print_outlined, 'Automatic Printing',
                    'Print after successful payment', autoPrint, (v) => setState(() => autoPrint = v)),
                  if (network) ...[
                    const Divider(color: _border, height: 8),
                    _preference(Icons.content_cut, 'Auto Paper Cut',
                      'Cut paper after printing', cut, (v) => setState(() => cut = v)),
                  ],
                ]),
              ),
              if (!network) ...[
                const SizedBox(height: 6),
                _info('Paper size and auto cutter are controlled by the printer driver.'),
              ],
              if (error != null) ...[
                const SizedBox(height: 12),
                Text(error!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
              ],
            ]),
          )),
          const Divider(height: 1, color: _border),
          Container(
            color: _pale,
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
            child: Row(children: [
              TextButton(onPressed: busy ? null : () => Navigator.pop(context),
                child: const Text('Cancel', style: TextStyle(color: _muted))),
              const Spacer(),
              OutlinedButton.icon(
                onPressed: busy ? null : _test,
                style: OutlinedButton.styleFrom(foregroundColor: _blue,
                  side: const BorderSide(color: _blue),
                  padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8))),
                icon: const Icon(Icons.print_outlined, size: 18), label: const Text('Test Print')),
              const SizedBox(width: 6),
              FilledButton.icon(
                onPressed: busy ? null : _save,
                style: FilledButton.styleFrom(backgroundColor: _green, foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 8),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8))),
                icon: const Icon(Icons.check, size: 18), label: const Text('Save')),
            ]),
          ),
        ]),
      ),
    );
  }
}
