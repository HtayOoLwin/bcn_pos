import 'package:flutter/material.dart';

/// Shared BCN company mark with a rounded white card and soft shadow.
class BcnLogo extends StatelessWidget {
  const BcnLogo({super.key, required this.size});
  final double size;

  @override
  Widget build(BuildContext context) => Container(
    width: size,
    height: size,
    clipBehavior: Clip.antiAlias,
    decoration: BoxDecoration(
      color: Colors.white,
      borderRadius: BorderRadius.circular(size * 0.11),
      boxShadow: [
        BoxShadow(
          color: const Color(0x22000000),
          blurRadius: size * (24 / 256),
          offset: Offset(0, size * (10 / 256)),
        ),
      ],
    ),
    child: Image.asset(
      'assets/images/bcn_logo.png',
      width: size,
      height: size,
      fit: BoxFit.contain,
      semanticLabel: 'Business Centric Network — Let’s go to Success!',
    ),
  );
}
