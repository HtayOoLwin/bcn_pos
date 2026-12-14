import 'package:flutter/material.dart';

/// The original full BCN company mark, including its name and tagline.
class BcnLogo extends StatelessWidget {
  const BcnLogo({super.key, required this.size});
  final double size;

  @override
  Widget build(BuildContext context) => ClipRRect(
    borderRadius: BorderRadius.circular(6),
    child: Image.asset(
      'assets/images/bcn_logo.png',
      width: size,
      height: size,
      fit: BoxFit.contain,
      semanticLabel: 'Business Centric Network — Let’s go to Success!',
    ),
  );
}
