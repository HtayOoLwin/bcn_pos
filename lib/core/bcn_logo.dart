import 'package:flutter/material.dart';

/// Shared BCN company mark on the surrounding screen's background.
class BcnLogo extends StatelessWidget {
  const BcnLogo({super.key, required this.size});
  final double size;

  @override
  Widget build(BuildContext context) => Image.asset(
    'assets/images/bcn_logo.png',
    width: size,
    height: size,
    fit: BoxFit.contain,
    semanticLabel: 'Business Centric Network — Let’s go to Success!',
  );
}
