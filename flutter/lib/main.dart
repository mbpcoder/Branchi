import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:window_manager/window_manager.dart';

import 'app.dart';
import 'l10n/app_calendar.dart';
import 'l10n/app_locale.dart';
import 'logs/file_logger.dart';
import 'repo/changes/diff_view_options.dart';
import 'repo/ssh_prompt.dart';
import 'settings/shell_preferences.dart';
import 'settings/watcher_preferences.dart';
import 'shortcuts/app_shortcuts.dart';
import 'theme/app_theme.dart';
import 'theme/code_font.dart';
import 'update/update_service.dart';
import 'zoom/interface_zoom.dart';
import 'zoom/zoom_binding.dart';

export 'app.dart';

Future<void> main() async {
  runZonedGuarded(() async {
    BranchiBinding.ensureInitialized();
    await FileLogger.init();

    FlutterError.onError = (details) {
      FlutterError.presentError(details);
      FileLogger.log(
        'FlutterError: ${details.exceptionAsString()}',
        stackTrace: details.stack,
      );
    };
    PlatformDispatcher.instance.onError = (error, stack) {
      FileLogger.log('Uncaught error: $error', stackTrace: stack);
      return true;
    };

    if (!kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.windows ||
            defaultTargetPlatform == TargetPlatform.linux ||
            defaultTargetPlatform == TargetPlatform.macOS)) {
      await windowManager.ensureInitialized();
    }
    await AppLocale.load();
    await AppCalendarSettings.load();
    await AppTheme.load();
    await CodeFont.load();
    await InterfaceZoom.load();
    await AppShortcuts.load();
    await DiffViewOptions.load();
    await ShellPreferences.load();
    await UpdateService.load();
    // Applies "remove deleted remote branches" to the core before any fetch.
    await WatcherPreferences.ensureLoaded();
    showSshPrompts(navigatorKey);
    runApp(const BranchiApp());
    unawaited(UpdateService.checkOnStartup());
  }, (error, stack) {
    FileLogger.log('Uncaught zone error: $error', stackTrace: stack);
  });
}
