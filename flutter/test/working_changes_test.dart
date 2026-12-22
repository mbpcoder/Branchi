import 'package:branchi/repo/changes/commit_selection.dart';
import 'package:branchi/repo/models.dart';
import 'package:branchi/repo/working_changes_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const _modified = FileChangeStatus.modified;
const _status = [
  StatusEntry(path: 'app/a.php', staged: _modified, unstaged: null),
  StatusEntry(path: 'app/b.php', staged: null, unstaged: _modified),
  StatusEntry(path: 'half.php', staged: _modified, unstaged: _modified),
];

void main() {
  group('CommitSelection', () {
    test('staged files start ticked, unstaged ones do not', () {
      final paths = CommitSelection().paths(_status);
      expect(paths.staged, ['app/a.php', 'half.php']);
      expect(paths.worktree, isEmpty);
    });

    test('the unstaged part of a file brings its staged part along', () {
      final selection = CommitSelection()..setStaged('half.php', false);
      expect(selection.paths(_status).staged, ['app/a.php']);

      selection.setUnstaged('half.php', true);
      expect(selection.isStagedTicked('half.php'), isTrue);
      expect(selection.paths(_status).staged, ['app/a.php']);
      expect(selection.paths(_status).worktree, ['half.php']);

      selection.setStaged('half.php', false);
      expect(selection.isUnstagedTicked('half.php'), isFalse);
    });

    test('ignored folders cover what is inside', () {
      final selection = CommitSelection()..setIgnored('vendor/x.php', true);
      expect(selection.ignoredState('vendor/'), isNull);
      selection.setIgnored('vendor/', true);
      expect(selection.ignoredState('vendor/x.php'), isTrue);
      expect(selection.paths(const []).worktree, ['vendor/']);
    });

    test('ticks of files that are gone are dropped', () {
      final selection = CommitSelection()
        ..setUnstaged('app/b.php', true)
        ..setIgnored('.env', true)
        ..setIgnored('vendor/lib/x.php', true)
        ..syncStatus(const [])
        ..syncIgnored('', ['vendor/']);
      expect(selection.paths(const []).worktree, ['vendor/lib/x.php']);
      selection.syncIgnored('vendor/', ['vendor/y.php']);
      expect(selection.paths(const []).isEmpty, isTrue);
    });
  });

  testWidgets('commits the ticked files, also from the tree', (tester) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final committed = <CommitPaths>[];
    final pushed = <CommitPaths>[];
    var asTree = false;
    var showIgnored = false;
    final selection = CommitSelection();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => WorkingChangesDetail(
              status: _status,
              isLoading: false,
              error: null,
              canPush: true,
              branchName: 'main',
              onStage: (_) {},
              onUnstage: (_) {},
              onRevert: (_) {},
              onCommit: (_, paths) async {
                committed.add(paths!);
                return true;
              },
              onCommitAndPush: (_, paths) async {
                pushed.add(paths!);
                return true;
              },
              onOpenFile: (_) {},
              onRefresh: () {},
              selection: selection,
              asTree: asTree,
              onAsTreeChanged: (v) => setState(() => asTree = v),
              showIgnored: showIgnored,
              onShowIgnoredChanged: (v) => setState(() => showIgnored = v),
              ignored: showIgnored ? const ['.env', 'vendor/'] : const [],
              loadIgnoredFolder: (folder) async => ['${folder}x.php'],
            ),
          ),
        ),
      ),
    );
    Finder tick(String label) => find.byWidgetPredicate(
      (w) => w is Checkbox && w.semanticLabel == label,
    );

    await tester.enterText(find.byType(TextField).first, 'Message');
    await tester.tap(tick('app/b.php'));
    await tester.pump();
    await tester.tap(find.text('Commit 3 files to main'));
    await tester.pump();
    expect(committed.single.staged, ['app/a.php', 'half.php']);
    expect(committed.single.worktree, ['app/b.php']);

    await tester.tap(find.byTooltip('Group by directory'));
    await tester.pump();
    expect(find.text('app'), findsNWidgets(2));
    await tester.tap(find.byTooltip('Show ignored files'));
    await tester.pump();
    await tester.tap(find.text('vendor'));
    await tester.pumpAndSettle();
    await tester.tap(tick('vendor/x.php'));
    await tester.tap(tick('app/a.php'));
    await tester.pump();

    await tester.enterText(find.byType(TextField).first, 'Message');
    await tester.pump();
    await tester.tap(find.text('Commit & push'));
    await tester.pump();
    expect(pushed.single.staged, ['half.php']);
    expect(pushed.single.worktree, ['app/b.php', 'vendor/x.php']);
  });
}
