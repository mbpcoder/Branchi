import 'package:branchi/repo/changes/unified_diff_view.dart';
import 'package:branchi/theme/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// A diff with a hunk of added lines for each of [hunks].
ParsedDiff _diffOf(List<List<String>> hunks) {
  final patch = StringBuffer();
  var start = 1;
  for (final lines in hunks) {
    patch.writeln('@@ -$start,0 +$start,${lines.length} @@');
    for (final line in lines) {
      patch.writeln('+$line');
    }
    start += lines.length + 100;
  }
  return ParsedDiff.parse('$patch');
}

Future<void> _show(
  WidgetTester tester,
  ParsedDiff diff, {
  ValueChanged<DiffLine>? onPick,
  ValueChanged<DiffHunk>? onHunk,
  TextDirection direction = TextDirection.ltr,
  double textScale = 1,
}) =>
    tester.pumpWidget(MaterialApp(
      theme: AppTheme.light(Colors.blue),
      home: MediaQuery.withClampedTextScaling(
        minScaleFactor: textScale,
        maxScaleFactor: textScale,
        child: Directionality(
          textDirection: direction,
          child: Scaffold(
            body: UnifiedDiffView(
              diff: diff,
              onPick: onPick,
              hunkAction: 'Stage hunk',
              onHunk: onHunk,
            ),
          ),
        ),
      ),
    ));

ScrollPosition _scroll(WidgetTester tester, Axis axis) => tester
    .stateList<ScrollableState>(find.byType(Scrollable))
    .map((state) => state.position)
    .firstWhere((position) => position.axis == axis);

void main() {
  testWidgets('builds only the lines on screen of a long new file',
      (tester) async {
    final picked = <DiffLine>[];
    final diff = _diffOf([
      [for (var i = 1; i <= 10000; i++) 'line $i'],
    ]);
    await _show(tester, diff, onPick: picked.add);
    expect(find.text('line 1'), findsOneWidget);
    expect(find.byType(Text).evaluate().length, lessThan(300));

    final scroll = _scroll(tester, Axis.vertical);
    scroll.jumpTo(scroll.maxScrollExtent);
    await tester.pump();
    expect(find.text('line 10000').hitTestable(), findsOneWidget);
    await tester.tap(find.text('10000'));
    expect(picked, [diff.hunks.single.lines.last]);
  });

  testWidgets('stages the hunk whose button is clicked', (tester) async {
    final staged = <DiffHunk>[];
    final diff = _diffOf([
      ['a', 'b'],
      ['c'],
    ]);
    await _show(tester, diff, onHunk: staged.add);
    await tester.tap(find.text('Stage hunk').last);
    expect(staged, [diff.hunks.last]);
  });

  testWidgets('long lines fit when scrolled sideways', (tester) async {
    for (final text in ['x' * 400, 'سلام ' * 80, '漢字' * 100, '\tend' * 60]) {
      for (final direction in TextDirection.values) {
        for (final scale in [1.0, 1.5]) {
          await tester.pumpWidget(const SizedBox());
          await _show(
            tester,
            _diffOf([
              [text],
            ]),
            direction: direction,
            textScale: scale,
          );
          final scroll = _scroll(tester, Axis.horizontal);
          expect(scroll.maxScrollExtent, greaterThan(0));
          final line = tester.renderObject<RenderBox>(find.text(text));
          expect(
            line.size.width,
            greaterThanOrEqualTo(line.getMaxIntrinsicWidth(double.infinity)),
          );
        }
      }
    }
    await tester.pumpWidget(const SizedBox());
    await _show(
      tester,
      _diffOf([
        ['short'],
      ]),
    );
    expect(_scroll(tester, Axis.horizontal).maxScrollExtent, 0);
  });

  testWidgets('copies all of an ordinary diff without the line numbers',
      (tester) async {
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
    await _show(
      tester,
      _diffOf([
        [for (var i = 1; i <= 150; i++) 'line-$i;'],
      ]),
    );
    await tester.tap(find.text('line-3;'));
    await tester.pump(const Duration(seconds: 1));
    for (final key in [LogicalKeyboardKey.keyA, LogicalKeyboardKey.keyC]) {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(key);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
    }
    expect(copied, contains('line-1;'));
    expect(copied, contains('line-150;'));
    expect(copied, startsWith('@@ -1,0 +1,150 @@+line-1;+line-2;'));
  });
}
