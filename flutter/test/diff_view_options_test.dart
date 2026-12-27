import 'package:branchi/repo/changes/diff_view_options.dart';
import 'package:branchi/repo/changes/unified_diff_view.dart';
import 'package:branchi/repo/commit_detail.dart';
import 'package:branchi/repo/models.dart';
import 'package:branchi/theme/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _patch = '@@ -1,3 +11,4 @@ main\n'
    ' same\n-let a = 1;\n+let a = 2;\n+more\n last\n';

Future<void> _show(
  WidgetTester tester,
  String patch, {
  double width = 1200,
  double textScale = 1,
  TextDirection direction = TextDirection.ltr,
  Set<DiffLine> selected = const {},
  ValueChanged<DiffLine>? onPick,
  ValueChanged<DiffHunk>? onHunk,
}) async {
  tester.view
    ..devicePixelRatio = 1
    ..physicalSize = Size(width, 600);
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    theme: AppTheme.light(Colors.blue),
    home: MediaQuery.withClampedTextScaling(
      minScaleFactor: textScale,
      maxScaleFactor: textScale,
      child: Directionality(
        textDirection: direction,
        child: Scaffold(
          body: UnifiedDiffView(
            diff: ParsedDiff.parse(patch),
            selected: selected,
            onPick: onPick,
            hunkAction: 'Stage hunk',
            onHunk: onHunk,
          ),
        ),
      ),
    ),
  ));
}

ScrollPosition _scroll(WidgetTester tester, Axis axis) => tester
    .stateList<ScrollableState>(find.byType(Scrollable))
    .map((state) => state.position)
    .firstWhere((position) => position.axis == axis);

/// What Ctrl+A and Ctrl+C copy.
Future<String?> _copyAll(WidgetTester tester) async {
  String? copied;
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    SystemChannels.platform,
    (call) async {
      if (call.method == 'Clipboard.setData') {
        copied = (call.arguments as Map)['text'] as String;
      }
      return null;
    },
  );
  for (final key in [LogicalKeyboardKey.keyA, LogicalKeyboardKey.keyC]) {
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(key);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
  }
  return copied;
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    DiffViewOptions.sideBySide.value = false;
    DiffViewOptions.wrapLines.value = false;
  });
  tearDown(() {
    DiffViewOptions.sideBySide.value = false;
    DiffViewOptions.wrapLines.value = false;
  });

  test('are off by default and remembered', () async {
    await DiffViewOptions.load();
    expect(DiffViewOptions.sideBySide.value, isFalse);
    expect(DiffViewOptions.wrapLines.value, isFalse);
    await DiffViewOptions.setSideBySide(true);
    await DiffViewOptions.setWrapLines(true);
    DiffViewOptions.sideBySide.value = false;
    DiffViewOptions.wrapLines.value = false;
    await DiffViewOptions.load();
    expect(DiffViewOptions.sideBySide.value, isTrue);
    expect(DiffViewOptions.wrapLines.value, isTrue);
  });

  testWidgets('puts old and new lines next to each other', (tester) async {
    await _show(tester, _patch);
    expect(find.text('same'), findsOneWidget);
    expect(
      tester.getTopLeft(find.text('let a = 1;')).dy,
      lessThan(tester.getTopLeft(find.text('let a = 2;')).dy),
    );

    DiffViewOptions.sideBySide.value = true;
    await tester.pump();
    expect(find.text('same'), findsNWidgets(2));
    final old = tester.getTopLeft(find.text('let a = 1;'));
    final now = tester.getTopLeft(find.text('let a = 2;'));
    expect(old.dy, now.dy);
    expect(old.dx, lessThan(600));
    expect(now.dx, greaterThan(600));
    // Numbers of both sides.
    for (final (old, now) in [('1', '11'), ('2', '12'), ('3', '14')]) {
      expect(
        tester.getTopLeft(find.text(old)).dy,
        tester.getTopLeft(find.text(now)).dy,
      );
    }
  });

  testWidgets('is one column where two do not fit', (tester) async {
    DiffViewOptions.sideBySide.value = true;
    await _show(tester, _patch, width: 500);
    expect(find.text('same'), findsOneWidget);
    await _show(tester, _patch, width: 1200);
    expect(find.text('same'), findsNWidgets(2));
    expect(tester.takeException(), isNull);
  });

  testWidgets('marks the changed words in both views', (tester) async {
    for (final sideBySide in [false, true]) {
      DiffViewOptions.sideBySide.value = sideBySide;
      await _show(tester, _patch);
      for (final (text, changed) in [('let a = 1;', '1'), ('let a = 2;', '2')]) {
        final marked = <String>[];
        tester.widget<Text>(find.text(text)).textSpan!.visitChildren((span) {
          if (span.style?.backgroundColor != null) {
            marked.add((span as TextSpan).text!);
          }
          return true;
        });
        expect(marked, [changed]);
      }
    }
  });

  testWidgets('stages lines and hunks side by side', (tester) async {
    DiffViewOptions.sideBySide.value = true;
    final picked = <String>[];
    final staged = <DiffHunk>[];
    await _show(
      tester,
      _patch,
      onPick: (line) => picked.add('${line.kind.name} ${line.text}'),
      onHunk: staged.add,
    );
    // With frames in between, as pressing a side changes what is selectable.
    for (final number in ['2', '12', '13', '1']) {
      final gesture =
          await tester.startGesture(tester.getCenter(find.text(number)));
      await tester.pump(const Duration(milliseconds: 50));
      await gesture.up();
      await tester.pump();
    }
    expect(picked, ['del let a = 1;', 'add let a = 2;', 'add more']);
    await tester.tap(find.text('Stage hunk'));
    expect(staged, hasLength(1));
  });

  testWidgets('both sides scroll sideways together', (tester) async {
    DiffViewOptions.sideBySide.value = true;
    final long = 'x' * 300;
    for (final direction in TextDirection.values) {
      await tester.pumpWidget(const SizedBox());
      await _show(
        tester,
        '@@ -1 +1 @@\n-${long}old\n+${long}new\n',
        direction: direction,
      );
      Rect rect(String text) => tester.getRect(find.text(text));
      final old = rect('${long}old');
      final now = rect('${long}new');
      final number = tester.getRect(find.text('1').first);
      final scroll = _scroll(tester, Axis.horizontal);
      expect(scroll.maxScrollExtent, greaterThan(0));
      scroll.jumpTo(100);
      await tester.pump();
      expect(rect('${long}old').left, old.left - 100);
      expect(rect('${long}new').left, now.left - 100);
      expect(tester.getRect(find.text('1').first), number);

      // At the end, the last character of a line is on screen.
      scroll.jumpTo(scroll.maxScrollExtent);
      await tester.pump();
      final line = tester.renderObject<RenderBox>(find.text('${long}old'));
      expect(
        rect('${long}old').left + line.getMaxIntrinsicWidth(double.infinity),
        lessThanOrEqualTo(600),
      );
      // A wider panel leaves less to scroll.
      await _show(
        tester,
        '@@ -1 +1 @@\n-${long}old\n+${long}new\n',
        width: 9000,
        direction: direction,
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(tester.getRect(find.text('1').first).left, greaterThan(30));
    }
  });

  testWidgets('wrapped lines are shown whole in both views', (tester) async {
    DiffViewOptions.wrapLines.value = true;
    for (final sideBySide in [false, true]) {
      DiffViewOptions.sideBySide.value = sideBySide;
      for (final text in [
        'some words ' * 60,
        'x' * 900,
        'سلام ' * 120,
        '漢字' * 150,
        '\tend' * 90,
      ]) {
        for (final scale in [1.0, 1.5]) {
          await tester.pumpWidget(const SizedBox());
          await _show(
            tester,
            '@@ -1 +1,2 @@\n-short\n+$text\n+after\n',
            textScale: scale,
          );
          expect(_scroll(tester, Axis.horizontal).maxScrollExtent, 0);
          final line = tester.renderObject<RenderBox>(find.text(text));
          expect(line.size.height, greaterThan(40));
          expect(
            line.size.height,
            greaterThanOrEqualTo(line.getMaxIntrinsicHeight(line.size.width)),
          );
          expect(
            tester.getTopLeft(find.text('after', skipOffstage: false)).dy,
            greaterThanOrEqualTo(tester.getBottomLeft(find.text(text)).dy),
          );
        }
      }
    }
  });

  testWidgets('a long wrapped diff builds little and scrolls to its end',
      (tester) async {
    DiffViewOptions.wrapLines.value = true;
    final patch = StringBuffer('@@ -0,0 +1,5000 @@\n');
    for (var i = 1; i <= 5000; i++) {
      patch.writeln('+$i ${'some words ' * (i % 40)}');
    }
    for (final sideBySide in [false, true]) {
      DiffViewOptions.sideBySide.value = sideBySide;
      await tester.pumpWidget(const SizedBox());
      await _show(tester, '$patch');
      expect(find.byType(Text).evaluate().length, lessThan(300));
      final scroll = _scroll(tester, Axis.vertical);
      for (var i = 0; i < 3; i++) {
        scroll.jumpTo(scroll.maxScrollExtent);
        await tester.pump();
      }
      expect(find.text('5000').hitTestable(), findsOneWidget);
    }
  });

  testWidgets('copies only the side that was clicked', (tester) async {
    DiffViewOptions.sideBySide.value = true;
    await _show(tester, _patch);
    for (final (clicked, copied) in [
      ('let a = 1;', 'samelet a = 1;last'),
      ('let a = 2;', 'samelet a = 2;morelast'),
    ]) {
      await tester.tap(find.text(clicked));
      await tester.pump(const Duration(seconds: 1));
      expect(await _copyAll(tester), endsWith(copied));
    }
  });

  testWidgets('are switched in the header of a commit', (tester) async {
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(1200, 700);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.light(Colors.blue),
      home: Scaffold(
        body: CommitDetail(
          commits: const [],
          header: const SizedBox(),
          diffFiles: const [
            DiffFileEntry(
              path: 'a.txt',
              status: FileChangeStatus.modified,
              additions: 2,
              deletions: 1,
              patch: _patch,
            ),
          ],
          isLoading: false,
          error: null,
          selectedFilePath: null,
          filesAsTree: false,
          onSelectFile: (_) {},
          onOpenFile: (_) {},
        ),
      ),
    ));
    expect(find.text('same'), findsOneWidget);
    await tester.tap(find.byTooltip('Side by side, where there is room for it'));
    await tester.tap(find.byTooltip('Wrap long lines'));
    await tester.pumpAndSettle();
    expect(find.text('same'), findsNWidgets(2));
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool('branchi_diff_side_by_side'), isTrue);
    expect(prefs.getBool('branchi_diff_wrap_lines'), isTrue);
  });
}
