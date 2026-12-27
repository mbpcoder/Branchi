import 'dart:convert';

import 'package:branchi/main.dart';
import 'package:branchi/settings/settings_page.dart';
import 'package:branchi/settings/settings_route.dart';
import 'package:branchi/settings/shortcuts_section.dart';
import 'package:branchi/shortcuts/app_shortcuts.dart';
import 'package:branchi/zoom/interface_zoom.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:re_editor/re_editor.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xterm/xterm.dart';

const _ctrl = LogicalKeyboardKey.controlLeft;
const _alt = LogicalKeyboardKey.altLeft;
const _shift = LogicalKeyboardKey.shiftLeft;
const _meta = LogicalKeyboardKey.metaLeft;

Future<void> _press(
  WidgetTester tester,
  List<LogicalKeyboardKey> modifiers,
  LogicalKeyboardKey key, {
  PhysicalKeyboardKey? physicalKey,
  int repeats = 0,
}) async {
  for (final modifier in modifiers) {
    await tester.sendKeyDownEvent(modifier);
  }
  await tester.sendKeyDownEvent(key, physicalKey: physicalKey);
  for (var i = 0; i < repeats; i++) {
    await tester.pump(const Duration(milliseconds: 300));
    await tester.sendKeyRepeatEvent(key, physicalKey: physicalKey);
  }
  await tester.sendKeyUpEvent(key, physicalKey: physicalKey);
  for (final modifier in modifiers.reversed) {
    await tester.sendKeyUpEvent(modifier);
  }
  await tester.pumpAndSettle();
}

/// The shortcut that the keys run, going by [AppShortcuts.match].
Future<ShortcutMatch?> _matchOf(
  WidgetTester tester,
  List<LogicalKeyboardKey> modifiers,
  LogicalKeyboardKey key, {
  PhysicalKeyboardKey? physicalKey,
}) async {
  ShortcutMatch? found;
  bool handler(KeyEvent event) {
    found = AppShortcuts.match(event) ?? found;
    return false;
  }

  HardwareKeyboard.instance.addHandler(handler);
  await _press(tester, modifiers, key, physicalKey: physicalKey);
  HardwareKeyboard.instance.removeHandler(handler);
  return found;
}

KeyCombo _combo(
  PhysicalKeyboardKey physical,
  LogicalKeyboardKey logical, {
  bool ctrl = false,
  bool alt = false,
  bool shift = false,
  bool meta = false,
}) =>
    KeyCombo(
      physical,
      logical,
      ctrl: ctrl,
      alt: alt,
      shift: shift,
      meta: meta,
    );

final _ctrlK = _combo(
  PhysicalKeyboardKey.keyK,
  LogicalKeyboardKey.keyK,
  ctrl: true,
);
final _ctrl1 = _combo(
  PhysicalKeyboardKey.digit1,
  LogicalKeyboardKey.digit1,
  ctrl: true,
);

/// The Persian م, at the place of L.
const _persian = LogicalKeyboardKey(0x645);

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    AppShortcuts.custom.value = const {};
    InterfaceZoom.percent.value = 100;
  });
  tearDown(() {
    AppShortcuts.custom.value = const {};
    InterfaceZoom.percent.value = 100;
  });

  test('are saved under these names', () {
    expect(AppShortcut.values.map((s) => s.name), [
      'terminal', 'activity', 'history', 'changes', 'files', 'todo', //
      'report', 'nextTab', 'previousTab', 'goToTab', 'zoomIn', 'zoomOut',
      'zoomReset',
    ]);
  });

  test('survive a restart; only changed ones are saved', () async {
    await AppShortcuts.assign(AppShortcut.history, _ctrlK);
    await AppShortcuts.clear(AppShortcut.todo);
    final prefs = await SharedPreferences.getInstance();
    final saved = jsonDecode(prefs.getString('branchi_shortcuts')!) as Map;
    expect(saved.keys, ['history', 'todo']);

    AppShortcuts.custom.value = const {};
    await AppShortcuts.load();
    expect(AppShortcuts.label(AppShortcut.history), 'Ctrl+K');
    expect(AppShortcuts.label(AppShortcut.todo), '');
    expect(AppShortcuts.label(AppShortcut.files), 'Ctrl+3');

    await AppShortcuts.resetAll();
    expect(prefs.containsKey('branchi_shortcuts'), isFalse);
    expect(AppShortcuts.label(AppShortcut.history), 'Ctrl+1');
  });

  test('what is stored wrongly is ignored', () async {
    final good = _ctrlK.toJson();
    for (final stored in <Object>[
      'no json', '[]', '7', 5, true, //
    ]) {
      SharedPreferences.setMockInitialValues({'branchi_shortcuts': stored});
      await AppShortcuts.load();
      expect(AppShortcuts.custom.value, isEmpty, reason: '$stored');
    }
    SharedPreferences.setMockInitialValues({
      'branchi_shortcuts': jsonEncode({
        'laterVersion': good,
        'terminal': 'Ctrl+K',
        'activity': {'physical': 1, 'logical': 2, 'ctrl': true},
        'history': {...good, 'physical': 'k'},
        // A plain letter, and copying.
        'changes': {...good, 'ctrl': false},
        'files': {
          'physical': PhysicalKeyboardKey.keyC.usbHidUsage,
          'logical': LogicalKeyboardKey.keyC.keyId,
          'ctrl': true,
        },
        'goToTab': good,
        'report': good,
        // Twice the same keys.
        'zoomIn': good,
      }),
    });
    await AppShortcuts.load();
    expect(AppShortcuts.custom.value, {AppShortcut.report: _ctrlK});
  });

  test('keys that typing, editing or the system need are refused', () {
    KeyRefusal? of(
      LogicalKeyboardKey logical,
      PhysicalKeyboardKey physical, [
      String modifiers = '',
    ]) =>
        KeyRefusal.of(_combo(
          physical,
          logical,
          ctrl: modifiers.contains('c'),
          alt: modifiers.contains('a'),
          shift: modifiers.contains('s'),
          meta: modifiers.contains('m'),
        ));
    KeyRefusal? k(String m) =>
        of(LogicalKeyboardKey.keyK, PhysicalKeyboardKey.keyK, m);
    KeyRefusal? c(String m) =>
        of(LogicalKeyboardKey.keyC, PhysicalKeyboardKey.keyC, m);
    KeyRefusal? f4(String m) =>
        of(LogicalKeyboardKey.f4, PhysicalKeyboardKey.f4, m);
    addTearDown(() => debugDefaultTargetPlatformOverride = null);

    for (final platform in [
      TargetPlatform.linux,
      TargetPlatform.windows,
      TargetPlatform.macOS,
    ]) {
      debugDefaultTargetPlatformOverride = platform;
      final primary = platform == TargetPlatform.macOS ? 'm' : 'c';
      expect(k(''), KeyRefusal.typing);
      expect(k('s'), KeyRefusal.typing);
      expect(k(primary), isNull);
      expect(k('${primary}s'), isNull);
      expect(c(primary), KeyRefusal.reserved);
      expect(f4(''), isNull);
      expect(f4('a'), KeyRefusal.reserved);
      expect(
        of(LogicalKeyboardKey.arrowLeft, PhysicalKeyboardKey.arrowLeft,
            primary),
        KeyRefusal.reserved,
      );
      // Select all on a French keyboard, and copy on a Persian one.
      expect(
        of(LogicalKeyboardKey.keyA, PhysicalKeyboardKey.keyQ, primary),
        KeyRefusal.reserved,
      );
      expect(
        of(const LogicalKeyboardKey(0x632), PhysicalKeyboardKey.keyC, primary),
        KeyRefusal.reserved,
      );
    }
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    expect(k('a'), isNull);
    expect(k('ca'), isNull);
    expect(k('m'), KeyRefusal.reserved);
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    expect(k('ca'), KeyRefusal.typing, reason: 'AltGr');
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    expect(k('a'), KeyRefusal.typing);
    expect(k('c'), KeyRefusal.reserved);
    expect(
      of(LogicalKeyboardKey.keyQ, PhysicalKeyboardKey.keyQ, 'm'),
      KeyRefusal.reserved,
    );
  });

  testWidgets('no default is refused', (tester) async {
    for (final platform in [
      TargetPlatform.linux,
      TargetPlatform.windows,
      TargetPlatform.macOS,
    ]) {
      debugDefaultTargetPlatformOverride = platform;
      final primary = platform == TargetPlatform.macOS ? _meta : _ctrl;
      // Anything changed turns the check on.
      AppShortcuts.custom.value = const {AppShortcut.todo: null};
      for (final (shortcut, modifiers, key) in [
        (AppShortcut.terminal, [_alt], LogicalKeyboardKey.f12),
        (AppShortcut.activity, [_alt], LogicalKeyboardKey.f9),
        (AppShortcut.history, [primary], LogicalKeyboardKey.digit1),
        (AppShortcut.report, [primary], LogicalKeyboardKey.digit5),
        (AppShortcut.nextTab, [_ctrl], LogicalKeyboardKey.tab),
        (AppShortcut.previousTab, [_ctrl, _shift], LogicalKeyboardKey.tab),
        (AppShortcut.goToTab, [_alt], LogicalKeyboardKey.digit9),
        (AppShortcut.zoomIn, [primary], LogicalKeyboardKey.equal),
        (AppShortcut.zoomIn, [primary], LogicalKeyboardKey.numpadAdd),
        (AppShortcut.zoomOut, [primary], LogicalKeyboardKey.minus),
        (AppShortcut.zoomReset, [primary], LogicalKeyboardKey.digit0),
      ]) {
        expect(
          (await _matchOf(tester, modifiers, key))?.shortcut,
          shortcut,
          reason: '$platform',
        );
      }
    }
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('new keys work in every keyboard layout', (tester) async {
    await AppShortcuts.assign(
      AppShortcut.history,
      _combo(PhysicalKeyboardKey.keyL, _persian, ctrl: true),
    );
    // Shown as on a US keyboard, as Ctrl+م can't be found on others.
    expect(AppShortcuts.label(AppShortcut.history), 'Ctrl+L');
    await tester.sendKeyDownEvent(_ctrl);
    for (final key in [_persian, LogicalKeyboardKey.keyL]) {
      final match = AppShortcuts.match(KeyDownEvent(
        physicalKey: PhysicalKeyboardKey.keyL,
        logicalKey: key,
        timeStamp: Duration.zero,
      ));
      expect(match?.shortcut, AppShortcut.history);
    }
    await tester.sendKeyUpEvent(_ctrl);
    expect(
      await _matchOf(tester, [_ctrl], LogicalKeyboardKey.digit1),
      isNull,
    );

    // Where that place selects all in another layout, it still does.
    await AppShortcuts.assign(
      AppShortcut.history,
      _combo(PhysicalKeyboardKey.keyQ, LogicalKeyboardKey.keyQ, ctrl: true),
    );
    expect(
      await _matchOf(
        tester,
        [_ctrl],
        LogicalKeyboardKey.keyA,
        physicalKey: PhysicalKeyboardKey.keyQ,
      ),
      isNull,
    );
  });

  group('taking keys from another action', () {
    test('a default comes back when its keys are free', () async {
      expect(
        AppShortcuts.usedBy(AppShortcut.terminal, _ctrl1),
        [AppShortcut.history],
      );
      await AppShortcuts.assign(AppShortcut.terminal, _ctrl1);
      expect(AppShortcuts.label(AppShortcut.terminal), 'Ctrl+1');
      expect(AppShortcuts.keys(AppShortcut.history), isEmpty);
      expect(AppShortcuts.isChanged(AppShortcut.history), isTrue);
      // Its unused default can be taken from "Terminal" only.
      expect(
        AppShortcuts.usedBy(AppShortcut.files, _ctrl1),
        [AppShortcut.terminal],
      );
      await AppShortcuts.reset(AppShortcut.terminal);
      expect(AppShortcuts.label(AppShortcut.history), 'Ctrl+1');
    });

    test('chosen keys are gone', () async {
      await AppShortcuts.assign(AppShortcut.history, _ctrlK);
      await AppShortcuts.assign(AppShortcut.files, _ctrlK);
      expect(AppShortcuts.keys(AppShortcut.history), isEmpty);
      await AppShortcuts.assign(AppShortcut.terminal, _ctrl1);
      expect(
        AppShortcuts.defaultUsedBy(AppShortcut.history),
        [AppShortcut.terminal],
      );
      await AppShortcuts.reset(AppShortcut.history);
      expect(AppShortcuts.label(AppShortcut.history), 'Ctrl+1');
      expect(AppShortcuts.keys(AppShortcut.terminal), isEmpty);
    });

    test('pressing the default keys is a reset', () async {
      await AppShortcuts.assign(AppShortcut.history, _ctrlK);
      await AppShortcuts.assign(AppShortcut.history, _ctrl1);
      expect(AppShortcuts.custom.value, isEmpty);
    });

    testWidgets('each tab has keys of its own', (tester) async {
      final alt3 = _combo(
        PhysicalKeyboardKey.digit3,
        LogicalKeyboardKey.digit3,
        alt: true,
      );
      expect(
        AppShortcuts.usedBy(AppShortcut.files, alt3),
        [AppShortcut.goToTab],
      );
      await AppShortcuts.assign(AppShortcut.files, alt3);
      expect(AppShortcuts.tabLabel(1), 'Alt+2');
      expect(AppShortcuts.tabLabel(2), isNull);
      expect(AppShortcuts.label(AppShortcut.goToTab), 'Alt+1–9');
      expect(
        (await _matchOf(tester, [_alt], LogicalKeyboardKey.digit3))?.shortcut,
        AppShortcut.files,
      );

      // Ctrl and a digit for the tabs takes the keys of all sections.
      final ctrl7 = _combo(
        PhysicalKeyboardKey.digit7,
        LogicalKeyboardKey.digit7,
        ctrl: true,
      );
      expect(AppShortcuts.usedBy(AppShortcut.goToTab, ctrl7), [
        AppShortcut.history,
        AppShortcut.changes,
        AppShortcut.todo,
        AppShortcut.report,
      ]);
      await AppShortcuts.assign(AppShortcut.goToTab, ctrl7);
      expect(AppShortcuts.label(AppShortcut.goToTab), 'Ctrl+1–9');
      expect(AppShortcuts.tabLabel(2), 'Ctrl+3');
      expect(AppShortcuts.keys(AppShortcut.history), isEmpty);
      expect(
        await _matchOf(tester, [_ctrl], LogicalKeyboardKey.digit1),
        (shortcut: AppShortcut.goToTab, tabIndex: 0),
      );
      await AppShortcuts.clear(AppShortcut.goToTab);
      expect(AppShortcuts.tabLabel(0), isNull);
      expect(AppShortcuts.label(AppShortcut.history), 'Ctrl+1');
    });
  });

  group('in the app', () {
    Future<void> open(WidgetTester tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 1000);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(const BranchiApp());
      await tester.pumpAndSettle();
      openSettings(navigatorKey.currentContext!, section: 'shortcuts');
      await tester.pumpAndSettle();
    }

    Finder rowOf(String name) => find
        .ancestor(of: find.text(name), matching: find.byType(Row))
        .first;

    Finder inRow(String name, Finder finder) =>
        find.descendant(of: rowOf(name), matching: finder);

    Future<void> record(WidgetTester tester, String name) async {
      await tester.tap(inRow(name, find.byTooltip('Click to change')));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
    }

    testWidgets('new keys apply at once, and show in tooltips',
        (tester) async {
      await open(tester);
      await record(tester, 'Show or hide the terminal');
      await _press(tester, [_ctrl], LogicalKeyboardKey.keyK);
      expect(find.byType(AlertDialog), findsNothing);
      expect(
        inRow('Show or hide the terminal', find.text('K')),
        findsOneWidget,
      );
      // Choosing the keys didn't run them.
      navigatorKey.currentState!.pop();
      await tester.pumpAndSettle();
      expect(find.byTooltip('Ctrl+K'), findsOneWidget);
      expect(find.byTooltip('Alt+F12'), findsNothing);
      expect(find.byType(TerminalView), findsNothing);

      await _press(tester, [_alt], LogicalKeyboardKey.f9);
      final hide = find.byWidgetPredicate(
        (w) => w is Tooltip && (w.message ?? '').endsWith('(Alt+F9)'),
      );
      expect(hide, findsOneWidget);
      await AppShortcuts.clear(AppShortcut.activity);
      await tester.pumpAndSettle();
      expect(hide, findsNothing);
      expect(find.textContaining('()'), findsNothing);
    });

    testWidgets('keys in use are only taken when the user agrees',
        (tester) async {
      await open(tester);
      await record(tester, 'Zoom in');
      await _press(tester, [_ctrl], LogicalKeyboardKey.digit1);
      expect(find.textContaining('already used by “History”'), findsOneWidget);
      expect(AppShortcuts.custom.value, isEmpty);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(AppShortcuts.custom.value, isEmpty);

      await record(tester, 'Zoom in');
      await _press(tester, [_ctrl], LogicalKeyboardKey.digit1);
      await tester.tap(find.text('Use here instead'));
      await tester.pumpAndSettle();
      expect(AppShortcuts.label(AppShortcut.zoomIn), 'Ctrl+1');
      expect(inRow('History', find.text('None')), findsOneWidget);
      expect(InterfaceZoom.percent.value, 100);

      // History gets its keys back, after asking.
      await tester.tap(inRow('History', find.byTooltip('Back to default')));
      await tester.pumpAndSettle();
      expect(find.textContaining('already used by “Zoom in”'), findsOneWidget);
      await tester.tap(find.text('Use here instead'));
      await tester.pumpAndSettle();
      expect(AppShortcuts.label(AppShortcut.history), 'Ctrl+1');
      expect(inRow('Zoom in', find.text('None')), findsOneWidget);

      await tester.tap(find.text('Reset all'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Reset'));
      await tester.pumpAndSettle();
      expect(AppShortcuts.custom.value, isEmpty);
    });

    testWidgets('refused keys say why, and Escape cancels', (tester) async {
      await open(tester);
      await record(tester, 'History');
      await _press(tester, [], LogicalKeyboardKey.keyK);
      expect(find.textContaining('needed for typing'), findsOneWidget);
      await _press(tester, [_ctrl], LogicalKeyboardKey.keyC);
      expect(find.textContaining('needed by the system'), findsOneWidget);
      await _press(tester, [], LogicalKeyboardKey.escape);
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.byType(SettingsPage), findsOneWidget);

      await tester.ensureVisible(find.text('Go to tab 1–9'));
      await tester.pumpAndSettle();
      await record(tester, 'Go to tab 1–9');
      await _press(tester, [_ctrl], LogicalKeyboardKey.keyK);
      expect(find.textContaining('digit from 1 to 9'), findsOneWidget);
      await _press(tester, [_ctrl, _shift], LogicalKeyboardKey.digit4);
      expect(AppShortcuts.label(AppShortcut.goToTab), 'Ctrl+Shift+1–9');
      expect(AppShortcuts.recording, isFalse);
    });

    testWidgets('keys held while choosing them do nothing', (tester) async {
      await open(tester);
      await record(tester, 'Zoom in');
      await _press(tester, [_ctrl], LogicalKeyboardKey.keyK, repeats: 4);
      expect(find.byType(AlertDialog), findsNothing);
      expect(AppShortcuts.label(AppShortcut.zoomIn), 'Ctrl+K');
      expect(InterfaceZoom.percent.value, 100);
      await _press(tester, [_ctrl], LogicalKeyboardKey.keyK, repeats: 1);
      expect(InterfaceZoom.percent.value, 125);
    });

    testWidgets('new keys stay away from a focused terminal or editor',
        (tester) async {
      await tester.pumpWidget(const BranchiApp());
      // Selects the line in the editor, and is a control code in the shell.
      await AppShortcuts.assign(
        AppShortcut.zoomOut,
        _combo(PhysicalKeyboardKey.keyL, LogicalKeyboardKey.keyL, ctrl: true),
      );
      final typed = <String>[];
      final code = CodeLineEditingController.fromText('one\ntwo');
      addTearDown(code.dispose);
      for (final focused in [
        TerminalView(Terminal(onOutput: typed.add), autofocus: true),
        CodeEditor(controller: code, autofocus: true),
      ]) {
        InterfaceZoom.percent.value = 100;
        showDialog<void>(
          context: navigatorKey.currentContext!,
          builder: (_) => Dialog(child: focused),
        );
        await tester.pump(const Duration(seconds: 1));
        await tester.sendKeyDownEvent(_ctrl);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.keyL);
        await tester.sendKeyRepeatEvent(LogicalKeyboardKey.keyL);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.keyL);
        await tester.sendKeyUpEvent(_ctrl);
        expect(InterfaceZoom.percent.value, 80);
        navigatorKey.currentState!.pop();
        await tester.pump(const Duration(seconds: 1));
      }
      expect(typed, isEmpty);
      expect(code.selection.isCollapsed, isTrue);
    });
  });

  testWidgets('the list fits a narrow window', (tester) async {
    await AppShortcuts.assign(
      AppShortcut.history,
      _combo(
        PhysicalKeyboardKey.pageDown,
        LogicalKeyboardKey.pageDown,
        ctrl: true,
        alt: true,
        shift: true,
      ),
    );
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: SizedBox(width: 420, child: ShortcutsSection()),
          ),
        ),
      ),
    );
    expect(tester.takeException(), isNull);
    expect(find.text('Page Down'), findsOneWidget);
  });
}
