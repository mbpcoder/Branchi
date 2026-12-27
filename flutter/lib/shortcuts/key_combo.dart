import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// A key pressed together with modifiers, e.g. Ctrl+Shift+K.
@immutable
class KeyCombo {
  const KeyCombo(
    this.physical,
    this.logical, {
    this.ctrl = false,
    this.alt = false,
    this.shift = false,
    this.meta = false,
  });

  /// [event] with the modifiers held now.
  factory KeyCombo.fromEvent(KeyEvent event) {
    final keyboard = HardwareKeyboard.instance;
    return KeyCombo(
      event.physicalKey,
      event.logicalKey,
      ctrl: keyboard.isControlPressed,
      alt: keyboard.isAltPressed,
      shift: keyboard.isShiftPressed,
      meta: keyboard.isMetaPressed,
    );
  }

  /// The place of the key, the same in every keyboard layout.
  final PhysicalKeyboardKey physical;

  /// What the key means in the layout it was pressed in.
  final LogicalKeyboardKey logical;

  final bool ctrl;
  final bool alt;
  final bool shift;
  final bool meta;

  static bool get _isMac => defaultTargetPlatform == TargetPlatform.macOS;

  /// Names of the modifiers, as shown to the user.
  static String get ctrlName => _isMac ? '⌃' : 'Ctrl';
  static String get altName => _isMac ? '⌥' : 'Alt';
  static String get shiftName => _isMac ? '⇧' : 'Shift';
  static String get metaName => switch (defaultTargetPlatform) {
        TargetPlatform.macOS => '⌘',
        TargetPlatform.windows => 'Win',
        _ => 'Super',
      };

  /// The modifier of most shortcuts: Cmd on macOS, Ctrl elsewhere.
  static String get primaryName => _isMac ? metaName : ctrlName;

  static String join(List<String> keys) => keys.join(_isMac ? '' : '+');

  /// Whether the key types a character, unlike F5 or Tab.
  bool get isTyping => logical.keyId <= LogicalKeyboardKey.valueMask;

  bool get isNumpad =>
      logical.keyId & LogicalKeyboardKey.planeMask == _numpadPlane;
  static const int _numpadPlane = 0x00200000000;

  bool sameModifiers(KeyCombo other) =>
      ctrl == other.ctrl &&
      alt == other.alt &&
      shift == other.shift &&
      meta == other.meta;

  /// Whether [other] presses the same. Keys that type go by their place, so
  /// they work in any keyboard layout (Persian, Russian, ...). The others go
  /// by their meaning, for remapped keyboards.
  bool samePress(KeyCombo other) =>
      sameModifiers(other) &&
      isTyping == other.isTyping &&
      (isTyping ? physical == other.physical : logical == other.logical);

  /// These modifiers with another key.
  KeyCombo withKey(PhysicalKeyboardKey physical, LogicalKeyboardKey logical) =>
      KeyCombo(
        physical,
        logical,
        ctrl: ctrl,
        alt: alt,
        shift: shift,
        meta: meta,
      );

  /// The character of the key, or the one at its place on a US keyboard when
  /// the layout isn't Latin; null when it doesn't type.
  String? get character {
    if (!isTyping) return null;
    final digit = digits.indexWhere((d) => d.$1 == physical);
    if (digit != -1) return '$digit';
    final id = logical.keyId;
    if (id > 0x20 && id < 0x7f) return String.fromCharCode(id).toUpperCase();
    final usage = physical.usbHidUsage;
    if (usage >= _usbA && usage < _usbA + 26) {
      return String.fromCharCode(0x41 + usage - _usbA);
    }
    return _punctuation[physical] ?? (id > 0x20 ? logical.keyLabel : null);
  }

  static final int _usbA = PhysicalKeyboardKey.keyA.usbHidUsage;

  static final _punctuation = {
    PhysicalKeyboardKey.minus: '-',
    PhysicalKeyboardKey.equal: '=',
    PhysicalKeyboardKey.bracketLeft: '[',
    PhysicalKeyboardKey.bracketRight: ']',
    PhysicalKeyboardKey.backslash: r'\',
    PhysicalKeyboardKey.semicolon: ';',
    PhysicalKeyboardKey.quote: "'",
    PhysicalKeyboardKey.backquote: '`',
    PhysicalKeyboardKey.comma: ',',
    PhysicalKeyboardKey.period: '.',
    PhysicalKeyboardKey.slash: '/',
  };

  /// The digits 0 to 9 above the letters.
  static const digits = [
    (PhysicalKeyboardKey.digit0, LogicalKeyboardKey.digit0),
    (PhysicalKeyboardKey.digit1, LogicalKeyboardKey.digit1),
    (PhysicalKeyboardKey.digit2, LogicalKeyboardKey.digit2),
    (PhysicalKeyboardKey.digit3, LogicalKeyboardKey.digit3),
    (PhysicalKeyboardKey.digit4, LogicalKeyboardKey.digit4),
    (PhysicalKeyboardKey.digit5, LogicalKeyboardKey.digit5),
    (PhysicalKeyboardKey.digit6, LogicalKeyboardKey.digit6),
    (PhysicalKeyboardKey.digit7, LogicalKeyboardKey.digit7),
    (PhysicalKeyboardKey.digit8, LogicalKeyboardKey.digit8),
    (PhysicalKeyboardKey.digit9, LogicalKeyboardKey.digit9),
  ];

  /// 3 for the key 3 above the letters; null for other keys.
  int? get digit {
    final index = digits.indexWhere((d) => d.$1 == physical);
    return index == -1 ? null : index;
  }

  List<String> get modifierNames => [
        if (ctrl) ctrlName,
        if (alt) altName,
        if (shift) shiftName,
        if (meta) metaName,
      ];

  /// The keys as shown to the user: `['Ctrl', 'Shift', 'K']`.
  List<String> get names =>
      [...modifierNames, character ?? logical.keyLabel];

  Map<String, Object> toJson() => {
        'physical': physical.usbHidUsage,
        'logical': logical.keyId,
        if (ctrl) 'ctrl': true,
        if (alt) 'alt': true,
        if (shift) 'shift': true,
        if (meta) 'meta': true,
      };

  /// Null when [json] isn't a combination of known keys.
  static KeyCombo? fromJson(Object? json) {
    if (json is! Map) return null;
    final usage = json['physical'];
    final id = json['logical'];
    if (usage is! int || id is! int || id <= 0) return null;
    final physical = PhysicalKeyboardKey.findKeyByCode(usage);
    // Characters of other alphabets aren't among the known keys.
    final logical = LogicalKeyboardKey.findKeyByKeyId(id) ??
        (id <= 0x10ffff ? LogicalKeyboardKey(id) : null);
    if (physical == null || logical == null) return null;
    return KeyCombo(
      physical,
      logical,
      ctrl: json['ctrl'] == true,
      alt: json['alt'] == true,
      shift: json['shift'] == true,
      meta: json['meta'] == true,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is KeyCombo &&
      other.physical == physical &&
      other.logical == logical &&
      sameModifiers(other);

  @override
  int get hashCode => Object.hash(physical, logical, ctrl, alt, shift, meta);
}

/// Why a [KeyCombo] can't be a shortcut.
enum KeyRefusal {
  /// It types something, or would without a modifier such as Ctrl.
  typing,

  /// The system, text fields or the code editor need it.
  reserved;

  /// Null when [combo] can be a shortcut.
  static KeyRefusal? of(KeyCombo combo) {
    final platform = defaultTargetPlatform;
    final isMac = platform == TargetPlatform.macOS;
    final isWindows = platform == TargetPlatform.windows;
    final KeyCombo(:ctrl, :alt, :shift, :meta, logical: key) = combo;
    final char = combo.character;

    if (key == LogicalKeyboardKey.space) return reserved;
    if (char == null && !combo.isNumpad) {
      final isFunctionKey = _functionKeys.contains(key);
      if (!isFunctionKey && !_otherKeys.contains(key)) return reserved;
      if (!isFunctionKey && !ctrl && !alt && !meta) return reserved;
      if (alt && (key == LogicalKeyboardKey.tab || key == _f4)) return reserved;
      // Switch to a text console on Linux.
      if (ctrl && alt && !isMac && isFunctionKey) return reserved;
      // Rename a file, and open a menu.
      if (!ctrl && !alt && !meta && (key == _f2 || key == _f10)) {
        return reserved;
      }
      if (isMac && meta && key == LogicalKeyboardKey.tab) return reserved;
      return meta && !isMac ? reserved : null;
    }

    if (!ctrl && !alt && !meta) return typing;
    if (meta && !isMac) return reserved;
    if (combo.isNumpad) {
      if (key == LogicalKeyboardKey.numpadEnter) return reserved;
      // Alt+0169 types a character.
      return isWindows && alt && !ctrl ? typing : null;
    }
    // Option types characters, and so does AltGr, which is Ctrl+Alt. The
    // digits have always been for the tabs.
    if (isMac && alt && !ctrl && !meta && combo.digit == null) return typing;
    if (isWindows && ctrl && alt) return typing;

    if (isMac) {
      if (meta && 'QWHM`,'.contains(char!)) return reserved;
      // Screenshots.
      if (meta && shift && '3456'.contains(char!)) return reserved;
      // Move the cursor in every text field, and control the terminal.
      if (ctrl && !meta && !alt && _isLetter(char!)) return reserved;
    }
    final primary = isMac ? meta && !ctrl : ctrl;
    if (primary && !alt && (shift ? 'CVZF' : 'ACVXZYSFP').contains(char!)) {
      return reserved;
    }
    // Shows who wrote each line.
    if (primary && alt && char == 'B') return reserved;
    return null;
  }

  static bool _isLetter(String char) {
    final code = char.codeUnitAt(0);
    return code >= 0x41 && code <= 0x5a;
  }

  static const _f2 = LogicalKeyboardKey.f2;
  static const _f4 = LogicalKeyboardKey.f4;
  static const _f10 = LogicalKeyboardKey.f10;

  static const _otherKeys = [
    LogicalKeyboardKey.tab,
    LogicalKeyboardKey.pageUp,
    LogicalKeyboardKey.pageDown,
  ];

  static final _functionKeys = {
    for (var id = LogicalKeyboardKey.f1.keyId;
        id <= LogicalKeyboardKey.f24.keyId;
        id++)
      LogicalKeyboardKey(id),
  };
}
