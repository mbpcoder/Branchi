import 'package:branchi/repo/changes/commit_selection.dart';
import 'package:branchi/repo/changes/discard_dialog.dart';
import 'package:branchi/repo/merge.dart';
import 'package:branchi/repo/models.dart';
import 'package:branchi/repo/working_changes_panel.dart';
import 'package:flutter/gestures.dart';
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
              onDiscard: (_) async {},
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

  group('discard', () {
    const status = [
      StatusEntry(path: 'app/a.php', staged: null, unstaged: _modified),
      StatusEntry(
          path: 'app/new.php', staged: null, unstaged: FileChangeStatus.new_),
      StatusEntry(path: 'b.php', staged: null, unstaged: _modified),
      StatusEntry(path: 'staged.php', staged: _modified, unstaged: null),
    ];

    Future<List<List<String>?>> pump(
      WidgetTester tester, {
      MergeState? mergeState,
    }) async {
      tester.view.physicalSize = const Size(1200, 900);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final results = <List<String>?>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => WorkingChangesDetail(
                status: status,
                isLoading: false,
                error: null,
                canPush: true,
                onStage: (_) {},
                onUnstage: (_) {},
                onRevert: (_) {},
                onDiscard: (entries) async =>
                    results.add(await showDiscardDialog(context, entries)),
                onCommit: (_, _) async => true,
                onCommitAndPush: (_, _) async => true,
                onOpenFile: (_) {},
                onRefresh: () {},
                selection: CommitSelection(),
                asTree: true,
                onAsTreeChanged: (_) {},
                showIgnored: false,
                onShowIgnoredChanged: (_) {},
                ignored: const [],
                loadIgnoredFolder: (_) async => const [],
                mergeState: mergeState,
              ),
            ),
          ),
        ),
      );
      return results;
    }

    testWidgets('all keeps new files unless ticked', (tester) async {
      final results = await pump(tester);
      await tester.tap(find.text('Discard all'));
      await tester.pumpAndSettle();
      expect(find.text('Changed files to restore: 2'), findsOneWidget);
      await tester.tap(find.text('Discard'));
      await tester.pumpAndSettle();
      expect(results.last, unorderedEquals(['app/a.php', 'b.php']));

      await tester.tap(find.text('Discard all'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Also delete new files (1)'));
      await tester.pump();
      await tester.tap(find.text('Discard'));
      await tester.pumpAndSettle();
      expect(results.last,
          unorderedEquals(['app/a.php', 'app/new.php', 'b.php']));

      await tester.tap(find.text('Discard all'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(results.last, isNull);
    });

    testWidgets('a folder, from its menu', (tester) async {
      final results = await pump(tester);
      await tester.tap(find.text('app'), buttons: kSecondaryButton);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Discard changes in folder'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Discard'));
      await tester.pumpAndSettle();
      expect(results.single, ['app/a.php']);
    });

    testWidgets('the ticked files, from the menu of one', (tester) async {
      final results = await pump(tester);
      for (final path in ['app/a.php', 'b.php']) {
        await tester.tap(find.byWidgetPredicate(
            (w) => w is Checkbox && w.semanticLabel == path));
      }
      await tester.pump();
      await tester.tap(find.text('b.php').first, buttons: kSecondaryButton);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Discard 2 selected files'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Discard'));
      await tester.pumpAndSettle();
      expect(results.single, unorderedEquals(['app/a.php', 'b.php']));
    });

    testWidgets('is off while a merge waits', (tester) async {
      final results = await pump(
        tester,
        mergeState: MergeState.fromJson(
            const {'kind': 'merge', 'message': 'Merge', 'conflicts': []}),
      );
      await tester.tap(find.text('Discard all'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      expect(results, isEmpty);
    });
  });
}
