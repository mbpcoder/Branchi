import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../l10n/app_locale.dart';
import '../repo/confirm_dialog.dart';
import '../shortcuts/app_shortcuts.dart';
import '../theme/app_theme.dart';
import 'settings_widgets.dart';

/// Shortcuts by group, with the translation keys of their names.
const _groups = {
  'shortcuts_panels': {
    AppShortcut.terminal: 'shortcut_terminal',
    AppShortcut.activity: 'shortcut_activity',
  },
  'shortcuts_sections': {
    AppShortcut.history: 'history',
    AppShortcut.changes: 'changes',
    AppShortcut.files: 'files',
    AppShortcut.todo: 'todo',
    AppShortcut.report: 'report',
  },
  'shortcuts_tabs': {
    AppShortcut.nextTab: 'shortcut_next_tab',
    AppShortcut.previousTab: 'shortcut_previous_tab',
    AppShortcut.goToTab: 'shortcut_go_to_tab',
  },
  'interface_zoom': {
    AppShortcut.zoomIn: 'zoom_in',
    AppShortcut.zoomOut: 'zoom_out',
    AppShortcut.zoomReset: 'zoom_reset',
  },
};

String _nameOf(AppShortcut shortcut) {
  for (final names in _groups.values) {
    if (names[shortcut] case final key?) return translate(key);
  }
  return shortcut.name;
}

/// "Ctrl+1 is already used by “History”.", with the names of [others].
String _inUse(List<String> keys, List<AppShortcut> others) =>
    translate('shortcut_in_use')
        .replaceAll('{keys}', _isolate(KeyCombo.join(keys)))
        .replaceAll('{action}', others.map(_nameOf).join(', '));

/// Keeps the order of [keys] within right-to-left text.
String _isolate(String keys) => '\u2066$keys\u2069';

/// The app's keyboard shortcuts ([AppShortcuts]); clicking one changes it.
class ShortcutsSection extends StatelessWidget {
  const ShortcutsSection({super.key});

  Future<void> _reset(BuildContext context, AppShortcut shortcut) async {
    final others = AppShortcuts.defaultUsedBy(shortcut);
    if (others.isNotEmpty) {
      final goOn = await confirmAction(
        context,
        title: _nameOf(shortcut),
        body: _inUse(AppShortcuts.defaultKeys(shortcut), others),
        action: translate('shortcut_take_over'),
      );
      if (!goOn) return;
    }
    await AppShortcuts.reset(shortcut);
  }

  Future<void> _resetAll(BuildContext context) async {
    final goOn = await confirmAction(
      context,
      title: translate('shortcuts_reset_all'),
      body: translate('shortcuts_reset_all_body'),
      action: translate('zoom_reset_button'),
    );
    if (goOn) await AppShortcuts.resetAll();
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
        valueListenable: AppShortcuts.custom,
        builder: (context, custom, _) => Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: SettingsSectionTitle(
                    title: translate('settings_shortcuts'),
                    subtitle: '${translate('settings_shortcuts_description')} '
                        '${translate('shortcuts_change_hint')}',
                  ),
                ),
                const SizedBox(width: 16),
                OutlinedButton(
                  onPressed: custom.isEmpty ? null : () => _resetAll(context),
                  child: Text(translate('shortcuts_reset_all')),
                ),
              ],
            ),
            const SizedBox(height: 40),
            for (final (i, MapEntry(key: label, value: names))
                in _groups.entries.indexed) ...[
              if (i > 0) const SizedBox(height: 32),
              SettingsGroup(
                label: translate(label),
                child: BorderedList(
                  children: [
                    for (final shortcut in names.keys) _row(context, shortcut),
                  ],
                ),
              ),
            ],
          ],
        ),
      );

  Widget _row(BuildContext context, AppShortcut shortcut) {
    final b = context.branchi;
    final keys = AppShortcuts.keys(shortcut);
    // Hidden buttons keep their room, so the keys line up.
    Widget button(
      String tooltip,
      IconData icon,
      VoidCallback onPressed, {
      required bool visible,
    }) =>
        SizedBox.square(
          dimension: 28,
          child: !visible
              ? null
              : IconButton(
                  tooltip: tooltip,
                  onPressed: onPressed,
                  padding: EdgeInsets.zero,
                  icon: Icon(icon, size: 14),
                ),
        );
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(14, 5, 8, 5),
      child: Row(
        children: [
          Expanded(child: Text(_nameOf(shortcut))),
          Tooltip(
            message: translate('shortcut_change'),
            child: InkWell(
              onTap: () => unawaited(_record(context, shortcut)),
              borderRadius: BorderRadius.circular(6),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 4),
                child: keys.isEmpty
                    ? Text(
                        translate('shortcut_none'),
                        style: TextStyle(color: b.muted),
                      )
                    : KeyCaps(keys: keys),
              ),
            ),
          ),
          const SizedBox(width: 4),
          button(
            translate('shortcut_reset'),
            Icons.undo,
            () => unawaited(_reset(context, shortcut)),
            visible: AppShortcuts.isChanged(shortcut),
          ),
          button(
            translate('shortcut_clear'),
            Icons.close,
            () => unawaited(AppShortcuts.clear(shortcut)),
            visible: keys.isNotEmpty,
          ),
        ],
      ),
    );
  }

  Future<void> _record(BuildContext context, AppShortcut shortcut) async {
    final combo = await showDialog<KeyCombo>(
      context: context,
      builder: (_) => _RecordDialog(shortcut: shortcut),
    );
    if (combo != null) await AppShortcuts.assign(shortcut, combo);
  }
}

/// Waits for the new keys of [shortcut], and returns them.
class _RecordDialog extends StatefulWidget {
  const _RecordDialog({required this.shortcut});

  final AppShortcut shortcut;

  @override
  State<_RecordDialog> createState() => _RecordDialogState();
}

class _RecordDialogState extends State<_RecordDialog> {
  /// The keys pressed last, or the modifiers held so far.
  List<String> _keys = const [];

  /// Set when others have the pressed keys; saved once the user agrees.
  KeyCombo? _pending;
  List<AppShortcut> _usedBy = const [];

  /// Why the pressed keys can't be used.
  String? _problem;

  bool _isDone = false;

  @override
  void initState() {
    super.initState();
    AppShortcuts.recording = true;
    FocusManager.instance.addEarlyKeyEventHandler(_onKey);
  }

  @override
  void dispose() {
    FocusManager.instance.removeEarlyKeyEventHandler(_onKey);
    AppShortcuts.recording = false;
    super.dispose();
  }

  static final _modifiers = {
    LogicalKeyboardKey.controlLeft,
    LogicalKeyboardKey.controlRight,
    LogicalKeyboardKey.altLeft,
    LogicalKeyboardKey.altRight,
    LogicalKeyboardKey.altGraph,
    LogicalKeyboardKey.shiftLeft,
    LogicalKeyboardKey.shiftRight,
    LogicalKeyboardKey.metaLeft,
    LogicalKeyboardKey.metaRight,
    LogicalKeyboardKey.capsLock,
    LogicalKeyboardKey.numLock,
    LogicalKeyboardKey.fn,
  };

  /// These work the dialog when pressed alone.
  static final _dialogKeys = {
    LogicalKeyboardKey.escape,
    LogicalKeyboardKey.tab,
    LogicalKeyboardKey.enter,
    LogicalKeyboardKey.numpadEnter,
    LogicalKeyboardKey.space,
  };

  /// Gets every key before the focused widget.
  KeyEventResult _onKey(KeyEvent event) {
    final combo = KeyCombo.fromEvent(event);
    final isAlone = !combo.ctrl && !combo.alt && !combo.meta;
    if (isAlone && _dialogKeys.contains(event.logicalKey)) {
      return KeyEventResult.ignored;
    }
    if (_isDone) return KeyEventResult.handled;
    if (_modifiers.contains(event.logicalKey)) {
      // Letting go of the keys leaves what was pressed.
      if (event is KeyDownEvent && _pending == null) {
        setState(() {
          _keys = combo.modifierNames;
          _problem = null;
        });
      }
    } else if (event is KeyDownEvent) {
      _press(combo);
    }
    return KeyEventResult.handled;
  }

  void _press(KeyCombo combo) {
    final shortcut = widget.shortcut;
    final fits = AppShortcuts.fits(shortcut, combo);
    final keys = fits ? AppShortcuts.namesOf(shortcut, combo) : combo.names;
    final refusal = fits ? AppShortcuts.refusal(shortcut, combo) : null;
    final problem = !fits
        ? translate('shortcut_press_digit')
        : switch (refusal) {
            null => null,
            KeyRefusal.typing => translate('shortcut_refused_typing')
                .replaceAll('{modifier}', KeyCombo.primaryName),
            KeyRefusal.reserved => translate('shortcut_refused_reserved'),
          };
    final usedBy = problem == null
        ? AppShortcuts.usedBy(shortcut, combo)
        : const <AppShortcut>[];
    if (problem == null && usedBy.isEmpty) {
      _isDone = true;
      Navigator.pop(context, combo);
      return;
    }
    setState(() {
      _keys = keys;
      _problem = problem?.replaceAll('{keys}', _isolate(KeyCombo.join(keys)));
      _pending = problem == null ? combo : null;
      _usedBy = usedBy;
    });
  }

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    final pending = _pending;
    final String text;
    if (_problem case final problem?) {
      text = problem;
    } else if (pending != null) {
      text = _inUse(_keys, _usedBy);
    } else {
      text = translate(
        widget.shortcut == AppShortcut.goToTab
            ? 'shortcut_press_digit'
            : 'shortcut_press',
      );
    }
    return AlertDialog(
      title: Text(_nameOf(widget.shortcut)),
      content: SizedBox(
        width: 360,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              height: 64,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                border: Border.all(color: b.line),
                borderRadius: BorderRadius.circular(8),
              ),
              child: _keys.isEmpty
                  ? Icon(Icons.keyboard_outlined, size: 20, color: b.muted)
                  : FittedBox(
                      fit: BoxFit.scaleDown,
                      child: KeyCaps(keys: _keys),
                    ),
            ),
            const SizedBox(height: 12),
            // Room for two lines, so the dialog keeps its size.
            ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 40),
              child: Semantics(
                liveRegion: true,
                child: Text(
                  text,
                  textAlign: TextAlign.center,
                  style: TextStyle(
                    color: _problem != null
                        ? b.del
                        : pending != null
                            ? b.fg
                            : b.muted,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          autofocus: true,
          onPressed: () => Navigator.pop(context),
          child: Text(translate('cancel')),
        ),
        if (pending != null)
          FilledButton(
            onPressed: () => Navigator.pop(context, pending),
            child: Text(translate('shortcut_take_over')),
          ),
      ],
    );
  }
}

/// Key caps: [Ctrl] [Shift] [Tab]. Always left to right, also in RTL.
class KeyCaps extends StatelessWidget {
  const KeyCaps({super.key, required this.keys});

  final List<String> keys;

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    return Directionality(
      textDirection: TextDirection.ltr,
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          for (final (i, key) in keys.indexed)
            Container(
              margin: EdgeInsets.only(left: i == 0 ? 0 : 4),
              padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
              decoration: BoxDecoration(
                color: b.hover,
                border: Border.all(color: b.off),
                borderRadius: BorderRadius.circular(4),
              ),
              child: Text(key, style: b.mono(fontSize: 11, color: b.fg)),
            ),
        ],
      ),
    );
  }
}
