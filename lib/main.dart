import 'package:flutter/material.dart';
import 'core/server_config.dart';
import 'core/theme.dart';
import 'features/auth/login_page.dart';
import 'features/pos/pos_page.dart';

void main() => runApp(const BcnPosApp());

class BcnPosApp extends StatelessWidget {
  const BcnPosApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'BCN POS',
    debugShowCheckedModeBanner: false,
    theme: posTheme,
    home: Builder(
      builder: (context) => LoginPage(
        onDemo: ServerConfig.isLocked
            ? null
            : () => Navigator.of(context).push(
                MaterialPageRoute<void>(builder: (_) => const PosPage()),
              ),
      ),
    ),
  );
}
