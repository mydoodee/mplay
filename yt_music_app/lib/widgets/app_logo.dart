import 'package:flutter/material.dart';

class AppLogo extends StatelessWidget {
  final double size;
  final bool showText;
  final Color? color;

  const AppLogo({
    super.key,
    this.size = 24,
    this.showText = true,
    this.color,
  });

  @override
  Widget build(BuildContext context) {
    return Image.asset(
      showText ? 'assets/images/logo_full.png' : 'assets/images/logo.png',
      height: showText ? size * 1.55 : size,
      fit: BoxFit.contain,
      color: color, // Optional: if you want to tint the logo
    );
  }
}
