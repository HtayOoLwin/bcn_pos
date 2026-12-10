import 'package:flutter/material.dart';
import '../auth/auth_session.dart';
import 'live_cart_page.dart';
import 'pos_bootstrap.dart';

class PosWorkspace extends StatelessWidget {
  const PosWorkspace({super.key, required this.session, required this.setup});
  final AuthSession session;
  final PosBootstrap setup;

  @override
  Widget build(BuildContext context) => LiveCartPage(
    session: session,
    setup: setup,
  );
}
