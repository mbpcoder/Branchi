import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';

import 'l10n/app_locale.dart';
import 'l10n/translations.dart';
import 'shortcuts/app_shortcuts.dart';
import 'theme/app_theme.dart';
import 'theme/code_font.dart';
import 'welcome/welcome_screen.dart';

/// For dialogs that no widget asks for.
final navigatorKey = GlobalKey<NavigatorState>();

class BranchiApp extends StatelessWidget {
  const BranchiApp({super.key});

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<String>(
      valueListenable: AppLocale.languageCode,
      builder: (context, languageCode, _) {
        return ValueListenableBuilder<ThemeMode>(
          valueListenable: AppTheme.themeMode,
          builder: (context, themeMode, _) {
            return ListenableBuilder(
              listenable: Listenable.merge([AppTheme.accent, CodeFont.changes]),
              builder: (context, _) {
                final accent = AppTheme.accent.value;
                return MaterialApp(
                  navigatorKey: navigatorKey,
                  title: 'Branchi',
                  debugShowCheckedModeBanner: false,
                  locale: Locale(languageCode),
                  supportedLocales:
                      supportedLanguages.map((lang) => Locale(lang.code)),
                  localizationsDelegates: const [
                    GlobalMaterialLocalizations.delegate,
                    GlobalWidgetsLocalizations.delegate,
                    GlobalCupertinoLocalizations.delegate,
                  ],
                  themeMode: themeMode,
                  theme: AppTheme.light(accent),
                  darkTheme: AppTheme.dark(accent),
                  builder: (_, child) => ShortcutScope(child: child!),
                  home: const WelcomeScreen(),
                );
              },
            );
          },
        );
      },
    );
  }
}
