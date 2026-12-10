import 'package:flutter/material.dart';
import 'core/theme.dart';
import 'features/pos/pos_page.dart';

void main() => runApp(const BcnPosApp());

class BcnPosApp extends StatelessWidget {
  const BcnPosApp({super.key});
  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'BCN POS',
    debugShowCheckedModeBanner: false,
    theme: posTheme,
    home: const PosPage(),
  );
}
