import 'package:flutter/material.dart';

const blue = Color(0xff1d4ed8);
const green = Color(0xff059669);
const red = Color(0xffdc2626);
const blueTint = Color(0xffe0eaff);
const blueSelected = Color(0xffeff6ff);
const greenTint = Color(0xffe0f5ec);
const line = Color(0xffd7dce2);
const muted = Color(0xff67717e);
final posTheme = ThemeData(
  fontFamily: 'Segoe UI',
  useMaterial3: true,
  colorScheme: ColorScheme.fromSeed(seedColor: blue, primary: blue, secondary: green, error: red),
  scaffoldBackgroundColor: const Color(0xfff7f9fc),
  inputDecorationTheme: const InputDecorationTheme(
    border: OutlineInputBorder(),
    isDense: true,
  ),
  outlinedButtonTheme: OutlinedButtonThemeData(
    style: OutlinedButton.styleFrom(
      foregroundColor: blue,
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
