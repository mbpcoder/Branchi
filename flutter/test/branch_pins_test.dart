import 'package:branchi/repo/branch_pins.dart';
import 'package:branchi/repo/branch_sidebar.dart';
import 'package:branchi/repo/branch_sort.dart';
import 'package:branchi/repo/models.dart';
import 'package:branchi/theme/app_theme.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

BranchEntry _branch(String name, int day, {bool remote = false}) => BranchEntry(
      name: name,
      isHead: name == 'main',
      isRemote: remote,
      lastCommitTime: DateTime.utc(2026, 1, day),
    );

final _branches = [
  _branch('main', 5),
  _branch('old', 1),
  _branch('feature/a', 2),
  _branch('feature/b', 3),
  _branch('zeta/x', 9),
  _branch('origin/main', 5, remote: true),
  _branch('origin/feature/a', 2, remote: true),
  _branch('fork/main', 4, remote: true),
];

Future<void> _show(
  WidgetTester tester, {
  String repo = '/r',
  List<BranchEntry>? branches,
  TextDirection direction = TextDirection.ltr,
}) async {
  tester.view.physicalSize = const Size(900, 1200);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    theme: AppTheme.light(Colors.blue),
    home: Directionality(
      textDirection: direction,
      child: Scaffold(
        body: Row(children: [
          BranchSidebar(
            repoPath: repo,
            branches: branches ?? _branches,
            onChanged: () {},
            watchIntervalMinutes: null,
            onWatchIntervalChanged: (_) {},
            isUpdatingCurrentBranch: false,
            onUpdateCurrentBranch: () {},
            width: 260,
          ),
        ]),
      ),
    ),
  ));
  await tester.pumpAndSettle();
}

/// The names of all folders, remotes and branches, from top to bottom.
List<String> _rows(WidgetTester tester) => [
      for (final text in tester.widgetList<Text>(find.descendant(
        of: find.byType(BranchSidebar),
        matching: find.byType(Text),
      )))
        if (text.style?.fontSize == 13) text.data!,
    ];

Future<void> _menu(WidgetTester tester, Finder on, String item) async {
  await tester.tap(on, buttons: kSecondaryButton);
  await tester.pumpAndSettle();
  await tester.tap(find.text(item));
  await tester.pumpAndSettle();
}

Future<void> _sortBy(WidgetTester tester, String item) async {
  await tester.tap(find.byIcon(Icons.more_horiz));
  await tester.pumpAndSettle();
  // The checked item's ListTile ignores the pointer; the item takes it.
  await tester.tap(find.text(item), warnIfMissed: false);
  await tester.pumpAndSettle();
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    BranchSortPrefs.sort.value = BranchSort.name;
  });

  const unpinned = [
    ...['feature', 'a', 'b', 'zeta', 'x', 'main', 'old'],
    ...['fork', 'main', 'origin', 'feature', 'a', 'main'],
  ];

  testWidgets('pins local and remote branches on top of their list',
      (tester) async {
    await _show(tester);
    expect(_rows(tester), unpinned);

    await _menu(tester, find.text('b'), 'Pin to top');
    await _menu(tester, find.text('main').first, 'Pin to top');
    // The remote's; the local one is another branch.
    await _menu(tester, find.text('a').last, 'Pin to top');
    const pinned = [
      ...['feature/b', 'main', 'feature', 'a', 'zeta', 'x', 'old'],
      ...['fork', 'main', 'origin', 'feature/a', 'main'],
    ];
    expect(_rows(tester), pinned);
    expect(find.byIcon(Icons.push_pin), findsNWidgets(3));

    // Remembered, for this repository only.
    await tester.pumpWidget(const SizedBox());
    await _show(tester);
    expect(_rows(tester), pinned);
    await _show(tester, repo: '/other');
    expect(_rows(tester), unpinned);
    await _show(tester);

    // Pins can be searched as well.
    await tester.tap(find.byIcon(Icons.search));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'feature');
    await tester.pumpAndSettle();
    expect(_rows(tester).where((t) => t != 'Search branches'),
        containsAllInOrder(['feature/b', 'feature', 'a', 'origin', 'feature/a']));
    expect(find.text('main'), findsNothing);
    await tester.tap(find.byIcon(Icons.close));
    await tester.pumpAndSettle();

    await _menu(tester, find.text('feature/b'), 'Unpin');
    await _menu(tester, find.text('main').first, 'Unpin');
    await _menu(tester, find.text('feature/a'), 'Unpin');
    expect(_rows(tester), unpinned);
    expect(await BranchPins.load('/r'), isEmpty);
  });

  testWidgets('a pin of a missing branch does nothing', (tester) async {
    SharedPreferences.setMockInitialValues({
      'branchi_pinned_branches_/r': ['refs/heads/gone', 'refs/heads/origin/main'],
    });
    await _show(tester);
    expect(_rows(tester), unpinned);
    expect(find.byIcon(Icons.push_pin), findsNothing);
  });

  testWidgets('sorts by last commit in every repository', (tester) async {
    await _show(tester);
    await _menu(tester, find.text('old'), 'Pin to top');
    await _menu(tester, find.text('b'), 'Pin to top');
    await _sortBy(tester, 'Sort by last commit');
    // Folders follow their newest branch, pins stay on top.
    expect(_rows(tester).take(7),
        ['feature/b', 'old', 'zeta', 'x', 'feature', 'a', 'main']);

    // After a restart.
    await tester.pumpWidget(const SizedBox());
    BranchSortPrefs.sort.value = BranchSort.name;
    await _show(tester, repo: '/other');
    expect(_rows(tester).take(7),
        ['zeta', 'x', 'feature', 'b', 'a', 'main', 'old']);
    await _sortBy(tester, 'Sort by name');
    expect(_rows(tester), unpinned);
  });

  testWidgets('right to left', (tester) async {
    await _show(tester, direction: TextDirection.rtl);
    await _menu(tester, find.text('b'), 'Pin to top');
    final name = tester.widget<Text>(find.text('feature/b'));
    expect(name.textDirection, TextDirection.ltr);
    expect(name.textAlign, TextAlign.right);
    expect(
      tester.getCenter(find.byIcon(Icons.push_pin)).dx,
      lessThan(tester.getCenter(find.text('feature/b')).dx),
    );
  });

  test('the order saved for a repository by earlier versions is kept',
      () async {
    SharedPreferences.setMockInitialValues({
      'branchi_branch_sort_/a': 'name',
      'branchi_branch_sort_/b': 'lastCommit',
    });
    await BranchSortPrefs.load();
    expect(BranchSortPrefs.sort.value, BranchSort.lastCommit);
    await BranchSortPrefs.save(BranchSort.name);
    await BranchSortPrefs.load();
    expect(BranchSortPrefs.sort.value, BranchSort.name);
  });

  test('pins follow a renamed remote', () async {
    await BranchPins.save('/r', {
      'refs/remotes/origin/a',
      'refs/remotes/origin2/a',
      'refs/heads/origin/a',
    });
    await BranchPins.renameRemote('/r', 'origin', 'up');
    expect(await BranchPins.load('/r'), {
      'refs/remotes/up/a',
      'refs/remotes/origin2/a',
      'refs/heads/origin/a',
    });
  });
}
