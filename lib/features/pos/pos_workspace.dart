import 'package:flutter/material.dart';
import '../../core/theme.dart';
import '../auth/auth_session.dart';
import 'pos_bootstrap.dart';

class PosWorkspace extends StatelessWidget {
  const PosWorkspace({super.key, required this.session, required this.setup});
  final AuthSession session;
  final PosBootstrap setup;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      backgroundColor: red,
      foregroundColor: Colors.white,
      automaticallyImplyLeading: false,
      title: Text('BCN POS  |  ${setup.profile}'),
      actions: [
        Center(child: Text(session.fullName)),
        const SizedBox(width: 16),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          style: TextButton.styleFrom(foregroundColor: Colors.white),
          child: const Text('Sign Out'),
        ),
      ],
    ),
    body: Column(
      children: [
        Material(
          color: Colors.white,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Row(
              children: [
                Expanded(child: Text(setup.company)),
                Expanded(child: Text('Warehouse: ${setup.warehouse}')),
                Expanded(child: Text('Currency: ${setup.currency}')),
                Expanded(child: Text('Price List: ${setup.priceList}')),
              ],
            ),
          ),
        ),
        Expanded(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 540),
                child: Card(
                  color: Colors.white,
                  child: Padding(
                    padding: const EdgeInsets.all(28),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        const Icon(Icons.point_of_sale, size: 48, color: red),
                        const SizedBox(height: 16),
                        Text('Welcome, ${session.fullName}', textAlign: TextAlign.center,
                          style: const TextStyle(fontSize: 24, fontWeight: FontWeight.bold)),
                        const SizedBox(height: 12),
                        Text('POS Profile: ${setup.profile}'),
                        Text('Payment methods: ${setup.payments.join(", ")}'),
                        Text('Customer: ${setup.customer.isEmpty ? "Not configured" : setup.customer}'),
                        const SizedBox(height: 16),
                        Text(
                          setup.openingEntry == null
                            ? 'No open POS shift. Opening Entry creation is not available yet.'
                            : 'Open shift: ${setup.openingEntry}',
                        ),
                        const SizedBox(height: 12),
                        const Text('Live item, payment and sales integration is pending. No sales can be posted from this screen.', style: TextStyle(color: muted)),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    ),
  );
}
