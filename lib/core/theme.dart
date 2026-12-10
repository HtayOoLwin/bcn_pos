import 'package:flutter/material.dart';

const red = Color(0xffbf192b);
const green = Color(0xff08784b);
const line = Color(0xffd7dce2);
const muted = Color(0xff67717e);
final posTheme = ThemeData(
  fontFamily: 'Segoe UI',
  useMaterial3: true,
  colorScheme: ColorScheme.fromSeed(seedColor: green),
  scaffoldBackgroundColor: const Color(0xfff4f5f7),
  inputDecorationTheme: const InputDecorationTheme(
    border: OutlineInputBorder(),
    isDense: true,
  ),
  outlinedButtonTheme: OutlinedButtonThemeData(
    style: OutlinedButton.styleFrom(
      foregroundColor: const Color(0xff232b36),
      backgroundColor: Colors.white,
      side: const BorderSide(color: line),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 14),
    ),
  ),
  filledButtonTheme: FilledButtonThemeData(
    style: FilledButton.styleFrom(
      backgroundColor: green,
      foregroundColor: Colors.white,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(6)),
    ),
  ),
);
