import 'dart:async';

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../l10n/app_locale.dart';
import '../../theme/app_theme.dart';

const String _sideBySideKey = 'branchi_diff_side_by_side';
const String _wrapLinesKey = 'branchi_diff_wrap_lines';

/// How all text diffs are shown, kept across restarts like [AppTheme].
class DiffViewOptions {
  DiffViewOptions._();

  /// Old lines left and new ones right, instead of below each other.
  static final ValueNotifier<bool> sideBySide = ValueNotifier(false);

  /// Long lines continue on the next one, instead of scrolling sideways.
  static final ValueNotifier<bool> wrapLines = ValueNotifier(false);

  static final Listenable changes = Listenable.merge([sideBySide, wrapLines]);

  static Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    sideBySide.value = prefs.getBool(_sideBySideKey) ?? false;
    wrapLines.value = prefs.getBool(_wrapLinesKey) ?? false;
  }

  static Future<void> setSideBySide(bool value) async {
    sideBySide.value = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_sideBySideKey, value);
  }

  static Future<void> setWrapLines(bool value) async {
    wrapLines.value = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_wrapLinesKey, value);
  }
}

/// The switches for [DiffViewOptions], in the header of a diff.
class DiffViewToggles extends StatelessWidget {
  const DiffViewToggles({super.key});

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: DiffViewOptions.changes,
        builder: (context, _) => Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            _toggle(
              context,
              Icons.vertical_split_outlined,
              translate('diff_side_by_side'),
              DiffViewOptions.sideBySide.value,
              DiffViewOptions.setSideBySide,
            ),
            _toggle(
              context,
              Icons.wrap_text,
              translate('diff_wrap_lines'),
              DiffViewOptions.wrapLines.value,
              DiffViewOptions.setWrapLines,
            ),
          ],
        ),
      );

  Widget _toggle(
    BuildContext context,
    IconData icon,
    String tooltip,
    bool value,
    Future<void> Function(bool) onChanged,
  ) {
    final b = context.branchi;
    return IconButton(
      tooltip: tooltip,
      isSelected: value,
      icon: Icon(icon, size: 16, color: value ? b.accent : b.muted),
      style: IconButton.styleFrom(
        minimumSize: const Size(28, 28),
        padding: EdgeInsets.zero,
        visualDensity: VisualDensity.standard,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      onPressed: () => unawaited(onChanged(!value)),
    );
  }
}
