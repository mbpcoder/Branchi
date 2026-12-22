import 'package:branchi/repo/commit_graph.dart';
import 'package:branchi/repo/commit_list.dart';
import 'package:branchi/repo/models.dart';
import 'package:branchi/theme/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

CommitEntry _commit(String id, [List<String> parents = const []]) =>
    CommitEntry(
      id: id,
      summary: 'Commit $id',
      author: 'Test User',
      email: 'test@example.com',
      time: DateTime.utc(2026, 11, 20),
      parentIds: parents,
    );

List<(int, int)> _lanes(List<GraphLine> lines) =>
    [for (final line in lines) (line.from, line.to)];

void main() {
  test('linear history stays in one lane', () {
    final graph = CommitGraph.of([
      _commit('c', ['b']),
      _commit('b', ['a']),
      _commit('a'),
    ]);
    expect(graph.laneCount, 1);
    expect([for (final row in graph.rows) row.lane], [0, 0, 0]);
    expect(graph.rows.first.above, isEmpty);
    expect(_lanes(graph.rows[1].above), [(0, 0)]);
    expect(graph.rows.last.below, isEmpty);
  });

  test('a merged branch gets its own lane until it joins again', () {
    final graph = CommitGraph.of([
      _commit('merge', ['main', 'feature']),
      _commit('feature', ['base']),
      _commit('main', ['base']),
      _commit('base'),
    ]);
    final [merge, feature, main, base] = graph.rows;
    expect(graph.laneCount, 2);
    expect([merge.lane, feature.lane, main.lane, base.lane], [0, 1, 0, 0]);
    expect(_lanes(merge.below), [(0, 0), (0, 1)]);
    expect(_lanes(main.below), [(1, 1), (0, 0)]);
    expect(_lanes(base.above), [(0, 0), (1, 0)]);
    expect(feature.color, isNot(main.color));
    expect(merge.color, main.color);
  });

  test('a finished lane is used again', () {
    final graph = CommitGraph.of([
      _commit('m2', ['m1', 'f2']),
      _commit('f2', ['m1']),
      _commit('m1', ['a', 'f1']),
      _commit('f1', ['a']),
      _commit('a'),
    ]);
    expect(graph.laneCount, 2);
    expect([for (final row in graph.rows) row.lane], [0, 1, 0, 1, 0]);
  });

  test('a parent listed before its child leaves no endless lane', () {
    final graph = CommitGraph.of([
      _commit('m', ['a', 'b']),
      _commit('a', ['root']),
      _commit('root'),
      _commit('b', ['root']),
    ]);
    expect(graph.rows.last.below, isEmpty);
  });

  // Eleven branches merged at once.
  final wide = [
    _commit('m', ['base', for (var i = 0; i < 11; i++) 'f$i']),
    for (var i = 0; i < 11; i++) _commit('f$i', ['base']),
    _commit('base'),
  ];

  for (final direction in TextDirection.values) {
    testWidgets('fits many lanes in a narrow list, ${direction.name}',
        (tester) async {
      Widget list({String search = '', double width = 160}) => MaterialApp(
            theme: AppTheme.light(Colors.blue),
            home: Directionality(
              textDirection: direction,
              child: Center(
                child: SizedBox(
                  width: width,
                  child: Material(
                    child: CommitList(
                      commits: wide,
                      search: search,
                      selectedIds: const {'m'},
                      onSelect: (_) {},
                    ),
                  ),
                ),
              ),
            ),
          );
      final graph = find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter is CommitGraphPainter,
      );

      await tester.pumpWidget(list());
      expect(tester.takeException(), isNull);
      expect(graph, findsWidgets);
      final painter = tester.widget<CustomPaint>(graph.first).painter!
          as CommitGraphPainter;
      expect(painter.laneCount, 3);

      await tester.pumpWidget(list(width: 640));
      expect(tester.takeException(), isNull);

      // Search results aren't connected.
      await tester.pumpWidget(list(search: 'commit'));
      expect(graph, findsNothing);
    });
  }
}
