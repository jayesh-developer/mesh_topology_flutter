import 'package:flutter/material.dart';

ThemeData meshChatTheme(Brightness brightness) {
  final dark = brightness == Brightness.dark;
  final colors =
      ColorScheme.fromSeed(
        seedColor: const Color(0xff007e71),
        brightness: brightness,
      ).copyWith(
        primary: dark ? const Color(0xff75ddc2) : const Color(0xff00695d),
        onPrimary: dark ? const Color(0xff00382f) : Colors.white,
        primaryContainer: dark
            ? const Color(0xff154c42)
            : const Color(0xffd4f5eb),
        onPrimaryContainer: dark
            ? const Color(0xffd2faed)
            : const Color(0xff123e35),
        surface: dark ? const Color(0xff111b19) : const Color(0xfff5f8f6),
        surfaceContainerLow: dark
            ? const Color(0xff172321)
            : const Color(0xfffafcfb),
        surfaceContainer: dark
            ? const Color(0xff1d2c28)
            : const Color(0xffeaf2ee),
      );

  return ThemeData(
    colorScheme: colors,
    useMaterial3: true,
    scaffoldBackgroundColor: colors.surface,
    appBarTheme: AppBarTheme(
      backgroundColor: colors.surface,
      surfaceTintColor: Colors.transparent,
      scrolledUnderElevation: 0,
    ),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: colors.surfaceContainerLow,
      surfaceTintColor: Colors.transparent,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: colors.surfaceContainer,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(20),
        borderSide: BorderSide.none,
      ),
    ),
  );
}
