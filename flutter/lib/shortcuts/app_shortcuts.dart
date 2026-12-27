import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'key_combo.dart';

export 'key_combo.dart';

const String _prefsKey = 'branchi_shortcuts';

/// The app-wide keyboard shortcuts. They're matched in a
/// [HardwareKeyboard] handler (see [AppShortcuts.match]), ahead of the
/// focus system, so they also work while the terminal or the code editor
/// has focus.
///
/// Changed shortcuts are saved under these names: don't rename them.
enum AppShortcut {
  terminal,
  activity,
  history,
  changes,
  files,
  todo,
  report,
  nextTab,
  previousTab,
  goToTab,
  zoomIn,
  zoomOut,
  zoomReset,
}

/// A matched shortcut; [tabIndex] is set for [AppShortcut.goToTab].
typedef ShortcutMatch = ({AppShortcut shortcut, int? tabIndex});

/// The keys of each [AppShortcut]: the default ones, or those the user chose
/// in Settings. Only the chosen ones are saved, so a new default reaches
/// everyone who didn't change it.
class AppShortcuts {
  AppShortcuts._();

  /// What the user changed: other keys, or null for none. For
  /// [AppShortcut.goToTab] the digit stands for all of 1 to 9.
  ///
  /// Chosen keys win over default ones. A default that uses them has no keys
  /// meanwhile, and gets them back when they are free again.
  static final ValueNotifier<Map<AppShortcut, KeyCombo?>> custom =
      ValueNotifier(const {});

  /// While the user presses new keys in Settings, they do nothing else.
  static bool recording = false;

  static bool get _isMac => defaultTargetPlatform == TargetPlatform.macOS;

  // --- Saving ---------------------------------------------------------------

  static Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    custom.value = _decode(prefs.get(_prefsKey));
  }

  /// Leaves out everything that can't be used, whatever is stored.
  static Map<AppShortcut, KeyCombo?> _decode(Object? stored) {
    if (stored is! String) return const {};
    final Object? json;
    try {
      json = jsonDecode(stored);
    } on FormatException {
      return const {};
    }
    if (json is! Map) return const {};
    final result = <AppShortcut, KeyCombo?>{};
    for (final shortcut in AppShortcut.values) {
      if (!json.containsKey(shortcut.name)) continue;
      final value = json[shortcut.name];
      if (value == null) {
        result[shortcut] = null;
        continue;
      }
      final combo = KeyCombo.fromJson(value);
      if (combo == null || !_isAllowed(shortcut, combo)) continue;
      final isTaken = result.entries.any(
        (e) => e.value != null && _overlap(e.key, e.value!, shortcut, combo),
      );
      if (!isTaken) result[shortcut] = combo;
    }
    return result;
  }

  static Future<void> _set(Map<AppShortcut, KeyCombo?> value) async {
    custom.value = Map.unmodifiable(value);
    final prefs = await SharedPreferences.getInstance();
    if (value.isEmpty) {
      await prefs.remove(_prefsKey);
      return;
    }
    await prefs.setString(
      _prefsKey,
      jsonEncode({
        for (final MapEntry(:key, :value) in value.entries)
          key.name: value?.toJson(),
      }),
    );
  }

  // --- Changing -------------------------------------------------------------

  /// Why [combo] can't be the keys of [shortcut]; null when it can.
  static KeyRefusal? refusal(AppShortcut shortcut, KeyCombo combo) {
    for (final each in _expand(shortcut, combo)) {
      if (KeyRefusal.of(each) case final refusal?) return refusal;
    }
    return null;
  }

  /// Whether [combo] has a key that [shortcut] can use at all: only the
  /// digits 1 to 9 go to a tab.
  static bool fits(AppShortcut shortcut, KeyCombo combo) =>
      shortcut != AppShortcut.goToTab || (combo.digit ?? 0) > 0;

  static bool _isAllowed(AppShortcut shortcut, KeyCombo combo) =>
      fits(shortcut, combo) && refusal(shortcut, combo) == null;

  /// The other shortcuts that have the keys [combo] now, if it were used for
  /// [shortcut].
  static List<AppShortcut> usedBy(AppShortcut shortcut, KeyCombo combo) => [
        for (final other in AppShortcut.values)
          if (other != shortcut &&
              _expand(shortcut, combo).any((c) => _answers(other, c)))
            other,
      ];

  /// The other shortcuts that have the default keys of [shortcut] now.
  static List<AppShortcut> defaultUsedBy(AppShortcut shortcut) => [
        for (final MapEntry(key: other, value: combo) in custom.value.entries)
          if (other != shortcut &&
              combo != null &&
              _expand(other, combo).any((c) => _isDefault(shortcut, c)))
            other,
      ];

  /// Gives [shortcut] the keys [combo], and takes them from the others.
  static Future<void> assign(AppShortcut shortcut, KeyCombo combo) {
    final changed = {...custom.value}..remove(shortcut);
    for (final MapEntry(key: other, value: keys) in custom.value.entries) {
      // Of "go to tab", only the one tab loses its keys.
      if (other == shortcut || other == AppShortcut.goToTab || keys == null) {
        continue;
      }
      if (_overlap(shortcut, combo, other, keys)) changed[other] = null;
    }
    final isDefault = _isDefault(shortcut, combo) &&
        !changed.entries.any(
          (e) =>
              e.value != null &&
              _expand(e.key, e.value!).any((c) => _isDefault(shortcut, c)),
        );
    if (!isDefault) changed[shortcut] = combo;
    return _set(changed);
  }

  /// Leaves [shortcut] without keys.
  static Future<void> clear(AppShortcut shortcut) =>
      _set({...custom.value, shortcut: null});

  /// Gives [shortcut] its default keys back, also when others have them.
  static Future<void> reset(AppShortcut shortcut) => _set({
        ...custom.value,
        for (final other in defaultUsedBy(shortcut)) other: null,
      }..remove(shortcut));

  static Future<void> resetAll() => _set(const {});

  // --- Showing --------------------------------------------------------------

  /// Whether [shortcut] has other keys than its default ones, or none.
  static bool isChanged(AppShortcut shortcut) =>
      custom.value.containsKey(shortcut) || _isDefaultTaken(shortcut);

  /// The keys to press, as shown to the user: `['Alt', 'F12']`. Empty when
  /// there are none.
  static List<String> keys(AppShortcut shortcut) {
    if (custom.value.containsKey(shortcut)) {
      final combo = custom.value[shortcut];
      if (combo == null) return const [];
      return namesOf(shortcut, combo);
    }
    return _isDefaultTaken(shortcut) ? const [] : defaultKeys(shortcut);
  }

  /// The keys [combo] as shown for [shortcut].
  static List<String> namesOf(AppShortcut shortcut, KeyCombo combo) =>
      shortcut == AppShortcut.goToTab
          ? [...combo.modifierNames, '1–9']
          : combo.names;

  /// The keys of [shortcut] when nothing is changed.
  static List<String> defaultKeys(AppShortcut shortcut) {
    final primary = KeyCombo.primaryName;
    final ctrl = KeyCombo.ctrlName;
    final alt = KeyCombo.altName;
    return switch (shortcut) {
      AppShortcut.terminal => [alt, 'F12'],
      AppShortcut.activity => [alt, 'F9'],
      AppShortcut.history => [primary, '1'],
      AppShortcut.changes => [primary, '2'],
      AppShortcut.files => [primary, '3'],
      AppShortcut.todo => [primary, '4'],
      AppShortcut.report => [primary, '5'],
      AppShortcut.nextTab => [ctrl, 'Tab'],
      AppShortcut.previousTab => [ctrl, KeyCombo.shiftName, 'Tab'],
      AppShortcut.goToTab => [alt, '1–9'],
      AppShortcut.zoomIn => [primary, '+'],
      AppShortcut.zoomOut => [primary, '-'],
      AppShortcut.zoomReset => [primary, '0'],
    };
  }

  /// "Alt+F12" (or "⌥F12" on macOS), for tooltips. Empty without keys. In a
  /// build method use [labelOf].
  static String label(AppShortcut shortcut) => KeyCombo.join(keys(shortcut));

  /// "Alt+3" for the third repo tab; null past the ninth or without keys.
  static String? tabLabel(int index) {
    if (index >= 9) return null;
    final combo = _tabCombo(index + 1);
    return combo == null ? null : KeyCombo.join(combo.names);
  }

  static KeyCombo? _tabCombo(int digit) {
    final isCustom = custom.value.containsKey(AppShortcut.goToTab);
    final (physical, logical) = KeyCombo.digits[digit];
    final combo = isCustom
        ? custom.value[AppShortcut.goToTab]?.withKey(physical, logical)
        : KeyCombo(physical, logical, alt: true);
    if (combo == null || _match(combo)?.shortcut != AppShortcut.goToTab) {
      return null;
    }
    return combo;
  }

  /// "Zoom in (Ctrl++)", or only [text] without keys.
  static String hint(String text, String label) =>
      label.isEmpty ? text : '$text ($label)';

  /// Rebuilds the widget of [context] when shortcuts change.
  static void watch(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<ShortcutScope>();

  /// [label], kept up to date in the widget of [context].
  static String labelOf(BuildContext context, AppShortcut shortcut) {
    watch(context);
    return label(shortcut);
  }

  // --- Matching -------------------------------------------------------------

  /// The combinations that [combo] stands for as the keys of [shortcut].
  static Iterable<KeyCombo> _expand(AppShortcut shortcut, KeyCombo combo) =>
      shortcut == AppShortcut.goToTab
          ? KeyCombo.digits.skip(1).map((d) => combo.withKey(d.$1, d.$2))
          : [combo];

  static bool _overlap(
    AppShortcut a,
    KeyCombo comboA,
    AppShortcut b,
    KeyCombo comboB,
  ) =>
      _expand(a, comboA)
          .any((x) => _expand(b, comboB).any((y) => x.samePress(y)));

  /// Whether [shortcut] has lost its default keys to a chosen one. Each tab
  /// has keys of its own, so "go to tab" keeps the others.
  static bool _isDefaultTaken(AppShortcut shortcut) =>
      shortcut != AppShortcut.goToTab &&
      !custom.value.containsKey(shortcut) &&
      defaultUsedBy(shortcut).isNotEmpty;

  /// Whether pressing [combo] is for [shortcut].
  static bool _answers(AppShortcut shortcut, KeyCombo combo) {
    if (custom.value.containsKey(shortcut)) {
      final keys = custom.value[shortcut];
      return keys != null &&
          _expand(shortcut, keys).any((k) => k.samePress(combo));
    }
    return _isDefault(shortcut, combo) && !_isDefaultTaken(shortcut);
  }

  /// Whether [combo] is a default key of [shortcut]. Digits go by physical
  /// key, so they work on any keyboard layout (Persian, Arabic, ...).
  static bool _isDefault(AppShortcut shortcut, KeyCombo combo) {
    final KeyCombo(:ctrl, :alt, :shift, :meta, logical: key) = combo;
    final primary = (_isMac ? meta && !ctrl : ctrl && !meta) && !alt;
    final altOnly = alt && !ctrl && !shift && !meta;
    final tab = ctrl && !alt && !meta && key == LogicalKeyboardKey.tab;
    bool section(int digit) => primary && !shift && combo.digit == digit;
    return switch (shortcut) {
      AppShortcut.terminal => altOnly && key == LogicalKeyboardKey.f12,
      AppShortcut.activity => altOnly && key == LogicalKeyboardKey.f9,
      AppShortcut.history => section(1),
      AppShortcut.changes => section(2),
      AppShortcut.files => section(3),
      AppShortcut.todo => section(4),
      AppShortcut.report => section(5),
      AppShortcut.nextTab => tab && !shift,
      AppShortcut.previousTab => tab && shift,
      AppShortcut.goToTab => altOnly && (combo.digit ?? 0) > 0,
      // The zoom keys go by what they type, since `+` and `-` sit on
      // different keys in each layout. `=` is the `+` key without Shift.
      AppShortcut.zoomIn => primary &&
          (key == LogicalKeyboardKey.add ||
              key == LogicalKeyboardKey.equal ||
              key == LogicalKeyboardKey.numpadAdd),
      AppShortcut.zoomOut => primary &&
          !shift &&
          (key == LogicalKeyboardKey.minus ||
              key == LogicalKeyboardKey.numpadSubtract),
      AppShortcut.zoomReset => primary &&
          !shift &&
          (combo.digit == 0 || key == LogicalKeyboardKey.numpad0),
    };
  }

  static ShortcutMatch? _match(KeyCombo combo) {
    // Any other shortcut wins over a digit of "go to tab".
    for (final shortcut in {
      ..._zoom,
      ...AppShortcut.values.where((s) => s != AppShortcut.goToTab),
    }) {
      if (_answers(shortcut, combo)) {
        return (shortcut: shortcut, tabIndex: null);
      }
    }
    if (!_answers(AppShortcut.goToTab, combo)) return null;
    return (shortcut: AppShortcut.goToTab, tabIndex: combo.digit! - 1);
  }

  static const _zoom = {
    AppShortcut.zoomIn,
    AppShortcut.zoomOut,
    AppShortcut.zoomReset,
  };

  /// The key that was last pressed for a shortcut.
  static PhysicalKeyboardKey? _held;

  /// The shortcut [event] presses, if any.
  static ShortcutMatch? match(KeyEvent event) {
    if (event is KeyUpEvent || recording) return null;
    final combo = KeyCombo.fromEvent(event);
    // In another keyboard layout, chosen keys may be the ones to copy with.
    final match = custom.value.isNotEmpty && KeyRefusal.of(combo) != null
        ? null
        : _match(combo);
    if (event is KeyDownEvent) {
      _held = match == null ? null : event.physicalKey;
      return match;
    }
    // Zooming repeats while the key is held, like in a browser. Not when it
    // is still held from choosing it in Settings.
    return _zoom.contains(match?.shortcut) && _held == event.physicalKey
        ? match
        : null;
  }
}

/// Makes [AppShortcuts.watch] work in the widgets below it.
class ShortcutScope extends InheritedNotifier<ValueNotifier<Object>> {
  ShortcutScope({super.key, required super.child})
      : super(notifier: AppShortcuts.custom);
}
