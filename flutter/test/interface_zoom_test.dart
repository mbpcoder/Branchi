import 'dart:ui' as ui;

import 'package:branchi/main.dart';
import 'package:branchi/models/repo_tab.dart';
import 'package:branchi/repo/repo_controller.dart';
import 'package:branchi/settings/settings_page.dart';
import 'package:branchi/shortcuts/app_shortcuts.dart';
import 'package:branchi/widgets/app_top_bar.dart';
import 'package:branchi/widgets/bottom_toolbar.dart';
import 'package:branchi/widgets/context_menu.dart';
import 'package:branchi/zoom/interface_zoom.dart';
import 'package:branchi/zoom/zoom_binding.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:re_editor/re_editor.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xterm/xterm.dart';

/// The app's [ZoomBinding] on the test binding.
class _TestBinding extends AutomatedTestWidgetsFlutterBinding
    with ZoomBinding {}

const _prefsKey = 'branchi_interface_zoom';

Future<void> _press(
  WidgetTester tester,
  LogicalKeyboardKey key, {
  LogicalKeyboardKey modifier = LogicalKeyboardKey.controlLeft,
  bool shift = false,
  PhysicalKeyboardKey? physicalKey,
}) async {
  await tester.sendKeyDownEvent(modifier);
  if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
  await tester.sendKeyEvent(key, physicalKey: physicalKey);
  if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
  await tester.sendKeyUpEvent(modifier);
  await tester.pump();
}

/// A mouse event as the engine sends it, at a physical position.
void _sendMouse(
  ui.PointerChange change,
  Offset physical, {
  int buttons = 0,
}) {
  WidgetsBinding.instance.platformDispatcher.onPointerDataPacket!(
    ui.PointerDataPacket(
      data: [
        ui.PointerData(
          change: change,
          kind: ui.PointerDeviceKind.mouse,
          physicalX: physical.dx,
          physicalY: physical.dy,
          buttons: buttons,
        ),
      ],
    ),
  );
}

void main() {
  _TestBinding();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    InterfaceZoom.percent.value = 100;
  });
  tearDown(() => InterfaceZoom.percent.value = 100);

  group('levels', () {
    test('step up and down, and stop at the ends', () async {
      await InterfaceZoom.zoomIn();
      expect(InterfaceZoom.percent.value, 110);
      for (var i = 0; i < 20; i++) {
        await InterfaceZoom.zoomIn();
      }
      expect(InterfaceZoom.percent.value, 200);
      expect(InterfaceZoom.canZoomIn, isFalse);
      for (var i = 0; i < 20; i++) {
        await InterfaceZoom.zoomOut();
      }
      expect(InterfaceZoom.percent.value, 75);
      expect(InterfaceZoom.canZoomOut, isFalse);
      await InterfaceZoom.reset();
      expect(InterfaceZoom.percent.value, 100);
    });

    test('are saved and loaded', () async {
      await InterfaceZoom.zoomIn();
      await InterfaceZoom.zoomIn();
      InterfaceZoom.percent.value = 100;
      await InterfaceZoom.load();
      expect(InterfaceZoom.percent.value, 125);
    });

    for (final broken in <Object>['big', 0, -50, 130, 1.5]) {
      test('fall back to 100 % when $broken is stored', () async {
        SharedPreferences.setMockInitialValues({_prefsKey: broken});
        InterfaceZoom.percent.value = 150;
        await InterfaceZoom.load();
        expect(InterfaceZoom.percent.value, 100);
      });
    }
  });

  group('shortcuts', () {
    testWidgets('zoom from the main window and over dialogs',
        (tester) async {
      await tester.pumpWidget(const BranchiApp());
      await _press(tester, LogicalKeyboardKey.equal);
      expect(InterfaceZoom.percent.value, 110);
      await _press(
        tester,
        LogicalKeyboardKey.add,
        shift: true,
        physicalKey: PhysicalKeyboardKey.equal,
      );
      expect(InterfaceZoom.percent.value, 125);
      await _press(tester, LogicalKeyboardKey.numpadAdd);
      expect(InterfaceZoom.percent.value, 150);
      await _press(tester, LogicalKeyboardKey.minus);
      expect(InterfaceZoom.percent.value, 125);
      await _press(tester, LogicalKeyboardKey.numpadSubtract);
      expect(InterfaceZoom.percent.value, 110);
      await _press(tester, LogicalKeyboardKey.digit0);
      expect(InterfaceZoom.percent.value, 100);

      showDialog<void>(
        context: navigatorKey.currentContext!,
        builder: (_) => const AlertDialog(content: TextField(autofocus: true)),
      );
      await tester.pumpAndSettle();
      await _press(tester, LogicalKeyboardKey.equal);
      expect(InterfaceZoom.percent.value, 110);
      await _press(tester, LogicalKeyboardKey.numpad0);
      expect(InterfaceZoom.percent.value, 100);

      // Without the modifier they type.
      await tester.sendKeyEvent(LogicalKeyboardKey.minus);
      expect(InterfaceZoom.percent.value, 100);
    });

    testWidgets('do not reach a focused terminal or editor', (tester) async {
      await tester.pumpWidget(const BranchiApp());
      final typed = <String>[];
      final terminal = Terminal(onOutput: typed.add);
      final code = CodeLineEditingController.fromText('a');
      addTearDown(code.dispose);
      for (final focused in [
        TerminalView(terminal, autofocus: true),
        CodeEditor(controller: code, autofocus: true),
      ]) {
        showDialog<void>(
          context: navigatorKey.currentContext!,
          builder: (_) => Dialog(child: focused),
        );
        await tester.pump(const Duration(seconds: 1));
        await _press(tester, LogicalKeyboardKey.minus);
        expect(InterfaceZoom.percent.value, 90);
        await _press(tester, LogicalKeyboardKey.equal);
        await _press(tester, LogicalKeyboardKey.equal);
        expect(InterfaceZoom.percent.value, 110);
        await _press(tester, LogicalKeyboardKey.digit0);
        expect(InterfaceZoom.percent.value, 100);
        navigatorKey.currentState!.pop();
        await tester.pump(const Duration(seconds: 1));
      }
      expect(typed, isEmpty);
      expect(code.text, 'a');
    });

    testWidgets('use Cmd on macOS', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      await tester.pumpWidget(const BranchiApp());
      await _press(tester, LogicalKeyboardKey.equal);
      expect(InterfaceZoom.percent.value, 100);
      await _press(
        tester,
        LogicalKeyboardKey.equal,
        modifier: LogicalKeyboardKey.metaLeft,
      );
      expect(InterfaceZoom.percent.value, 110);
      expect(AppShortcuts.label(AppShortcut.zoomIn), '⌘+');
      debugDefaultTargetPlatformOverride = null;
    });
  });

  testWidgets('the layout is scaled, not only the text', (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1.5;
    addTearDown(tester.view.reset);
    late MediaQueryData media;
    final box = GlobalKey();
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.ltr,
        child: Builder(
          builder: (context) {
            media = MediaQuery.of(context);
            return Align(
              alignment: Alignment.bottomRight,
              child: SizedBox(key: box, width: 40, height: 20),
            );
          },
        ),
      ),
    );
    Rect physical() => MatrixUtils.transformRect(
          tester.binding.renderViews.single.configuration.toMatrix(),
          tester.getRect(find.byKey(box)),
        );
    expect(media.size, const Size(800, 600));
    expect(physical(), const Rect.fromLTRB(1140, 870, 1200, 900));

    InterfaceZoom.percent.value = 200;
    await tester.pump();
    expect(media.size, const Size(400, 300));
    expect(media.devicePixelRatio, 3);
    expect(tester.binding.renderViews.single.size, const Size(400, 300));
    expect(physical(), const Rect.fromLTRB(1080, 840, 1200, 900));

    InterfaceZoom.percent.value = 100;
    await tester.pump();
    expect(media.size, const Size(800, 600));
  });

  for (final percent in [80, 150, 200]) {
    testWidgets('at $percent % the mouse and right-click menus line up',
        (tester) async {
      InterfaceZoom.percent.value = percent;
      final ratio = tester.view.devicePixelRatio * percent / 100;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => GestureDetector(
              behavior: HitTestBehavior.opaque,
              onSecondaryTapUp: (details) => showContextMenu<void>(
                context,
                details.globalPosition,
                items: const [PopupMenuItem(child: Text('First'))],
              ),
              child: const SizedBox.expand(),
            ),
          ),
        ),
      );
      const clicked = Offset(300, 240);
      _sendMouse(ui.PointerChange.add, clicked);
      _sendMouse(ui.PointerChange.down, clicked, buttons: kSecondaryButton);
      _sendMouse(ui.PointerChange.up, clicked);
      await tester.pump();
      final menu = find
          .ancestor(of: find.text('First'), matching: find.byType(Material))
          .first;
      final corner = tester.getTopLeft(menu) * ratio;
      expect(corner.dx, moreOrLessEquals(clicked.dx, epsilon: 0.01));
      expect(corner.dy, moreOrLessEquals(clicked.dy, epsilon: 0.01));
      _sendMouse(ui.PointerChange.remove, clicked);
    });
  }

  test('input methods get the unzoomed place of the text field', () {
    final sent = <List<Object?>>[];
    final messenger = ZoomedTextInputMessenger(
      _RecordingMessenger((channel, message) {
        final call = const JSONMethodCodec().decodeMethodCall(message);
        sent.add((call.arguments as Map)['transform'] as List<Object?>);
      }),
    );
    InterfaceZoom.percent.value = 150;
    messenger.send(
      SystemChannels.textInput.name,
      const JSONMethodCodec().encodeMethodCall(
        MethodCall('TextInput.setEditableSizeAndTransform', {
          'width': 100.0,
          'height': 20.0,
          'transform': Matrix4.translationValues(40, 60, 0).storage,
        }),
      ),
    );
    final expected = Matrix4.diagonal3Values(1.5, 1.5, 1)
      ..translateByDouble(40, 60, 0, 1);
    expect(sent.single, expected.storage);

    InterfaceZoom.percent.value = 100;
    messenger.resend();
    expect(sent.last, Matrix4.translationValues(40, 60, 0).storage);
  });

  testWidgets('settings show and change the zoom', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: SettingsPage()));
    final zoomIn = find.byIcon(Icons.add);
    await tester.ensureVisible(zoomIn);
    expect(find.text('Reset'), findsNothing);
    await tester.tap(zoomIn);
    await tester.pumpAndSettle();
    expect(find.text('110%'), findsOneWidget);
    expect(InterfaceZoom.percent.value, 110);
    await tester.ensureVisible(find.text('Reset'));
    await tester.tap(find.text('Reset'));
    await tester.pumpAndSettle();
    expect(find.text('100%'), findsOneWidget);
  });

  group('the footer', () {
    Widget footer({TextDirection direction = TextDirection.ltr}) => MaterialApp(
          home: Directionality(
            textDirection: direction,
            child: Scaffold(
              bottomNavigationBar: BottomToolbar(
                isTerminalOpen: false,
                onToggleTerminal: () {},
                isLogsOpen: false,
                onToggleLogs: () {},
                fileTypeLabel: 'PHP',
              ),
            ),
          ),
        );

    testWidgets('steps the zoom, and resets it by its percentage',
        (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1280, 800);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(footer());
      await tester.tap(find.byTooltip('Zoom in (Ctrl++)'));
      await tester.pump();
      expect(find.text('110%'), findsOneWidget);
      await tester.tap(find.byTooltip('Zoom out (Ctrl+-)'));
      await tester.tap(find.byTooltip('Zoom out (Ctrl+-)'));
      await tester.pump();
      expect(InterfaceZoom.percent.value, 90);
      await tester.tap(find.text('90%'));
      await tester.pump();
      expect(InterfaceZoom.percent.value, 100);

      // Follows a change made elsewhere, and stops at the ends.
      bool enabled(IconData icon) =>
          tester
              .widget<IconButton>(find.widgetWithIcon(IconButton, icon))
              .onPressed !=
          null;
      InterfaceZoom.percent.value = 200;
      await tester.pump();
      expect(find.text('200%'), findsOneWidget);
      expect((enabled(Icons.remove), enabled(Icons.add)), (true, false));
      InterfaceZoom.percent.value = 75;
      await tester.pump();
      expect((enabled(Icons.remove), enabled(Icons.add)), (false, true));
      await tester.pump(const Duration(seconds: 1));
    });

    for (final direction in TextDirection.values) {
      testWidgets('fits a small window at 200 % (${direction.name})',
          (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(1000, 700);
        addTearDown(tester.view.reset);
        InterfaceZoom.percent.value = 200;
        await tester.pumpWidget(footer(direction: direction));
        expect(tester.takeException(), isNull);
        expect(find.text('200%').hitTestable(), findsOneWidget);
      });
    }
  });

  testWidgets('a zoomed toolbar keeps its tools in a menu', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1280, 800);
    addTearDown(tester.view.reset);
    final controller = RepoController('/nowhere');
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AppTopBar(
            tabs: [RepoTab(id: 0, title: 'shop', path: '/nowhere')],
            activeIndex: 0,
            onSelectTab: (_) {},
            onCloseTab: (_) {},
            onAddTab: () {},
            controller: controller,
            onOpenSettings: () {},
            isDark: false,
            onToggleTheme: () {},
            isPinned: false,
            onTogglePin: () {},
            onOpenWorktree: (_, {bool terminal = false}) {},
            onRemovingWorktree: (_) {},
            repoPath: '/nowhere',
            onOpenTerminal: () {},
          ),
        ),
      ),
    );
    expect(find.byTooltip('Git hooks'), findsOneWidget);
    expect(find.byTooltip('More'), findsNothing);

    InterfaceZoom.percent.value = 200;
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text('Fetch'), findsNothing);
    await tester.tap(find.byTooltip('More'));
    await tester.pumpAndSettle();
    for (final label in ['Fetch', 'Pull', 'Submodules', 'Git hooks']) {
      expect(find.text(label).hitTestable(), findsOneWidget, reason: label);
    }
    // The menu scrolls to the ones that don't fit.
    await tester.ensureVisible(find.text('Git LFS'));
    await tester.pumpAndSettle();
    expect(find.text('Git LFS').hitTestable(), findsOneWidget);
  });
}

class _RecordingMessenger implements BinaryMessenger {
  _RecordingMessenger(this.onSend);

  final void Function(String channel, ByteData? message) onSend;

  @override
  Future<ByteData?>? send(String channel, ByteData? message) {
    onSend(channel, message);
    return null;
  }

  @override
  void setMessageHandler(String channel, MessageHandler? handler) {}

  @override
  Future<void> handlePlatformMessage(
    String channel,
    ByteData? data,
    ui.PlatformMessageResponseCallback? callback,
  ) async {}
}
