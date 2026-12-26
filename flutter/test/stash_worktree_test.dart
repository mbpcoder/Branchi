import 'dart:io';

import 'package:branchi/repo/models.dart';
import 'package:branchi/repo/repo_controller.dart';
import 'package:branchi/repo/stash/stash.dart';
import 'package:branchi/repo/stash/stash_dialog.dart';
import 'package:branchi/repo/stash/stash_view.dart';
import 'package:branchi/repo/worktree/new_worktree_dialog.dart';
import 'package:branchi/repo/worktree/worktree.dart';
import 'package:branchi/settings/settings_page.dart';
import 'package:branchi/theme/app_theme.dart';
import 'package:branchi/widgets/branch_pill.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

BranchEntry _branch(String name, {bool isHead = false}) => BranchEntry.fromJson({
      'name': name,
      'is_head': isHead,
      'is_remote': false,
      'merged_into': null,
      'last_commit_time': null,
      'remote_counterpart': null,
      'ahead': 0,
      'behind': 0,
      'base': null,
      'base_ahead': 0,
      'base_behind': 0,
    });

Worktree _worktree(String path, String branch, {bool main = false}) => Worktree(
      path: path,
      branch: branch,
      isMain: main,
      isCurrent: main,
      locked: false,
      missing: false,
    );

void main() {
  Future<void> pump(WidgetTester tester, Widget child) async {
    tester.view.physicalSize = const Size(1200, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.dark(kDefaultAccent),
      home: Scaffold(body: child),
    ));
  }

  test('worktree folders are suggested next to the main one', () {
    final main = p.join('code', 'shop');
    expect(suggestWorktreeFolder(main, 'feature/new api'),
        p.join('code', 'shop-new-api'));
    expect(suggestWorktreeFolder(main, ''), main);
  });

  testWidgets('stash dialog counts what will be stashed', (tester) async {
    StashRequest? result;
    await pump(
      tester,
      Builder(
        builder: (context) => TextButton(
          onPressed: () async => result = await showStashDialog(
            context,
            status: const [
              StatusEntry(
                  path: 'a', staged: FileChangeStatus.modified, unstaged: null),
              StatusEntry(
                  path: 'b', staged: null, unstaged: FileChangeStatus.modified),
              StatusEntry(
                  path: 'c', staged: null, unstaged: FileChangeStatus.new_),
            ],
            ticked: {'a', 'c'},
          ),
          child: const Text('open'),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.text('Stash 3 files'), findsOneWidget);
    await tester.tap(find.text('Only the ticked files (2)'));
    await tester.pump();
    expect(find.text('Stash 2 files'), findsOneWidget);
    await tester.tap(find.text('Include new files (1)'));
    await tester.pump();
    await tester.enterText(find.byType(TextField), ' wip ');
    await tester.tap(find.text('Stash 1 files'));
    await tester.pumpAndSettle();
    expect(result!.toJson(), {
      'message': 'wip',
      'paths': ['a', 'c'],
      'include_untracked': false,
      'keep_index': false,
    });
  });

  testWidgets('stash view shows a stash and acts on it', (tester) async {
    final stashes = [
      for (final (i, name) in ['first', 'second'].indexed)
        StashEntry(
          index: i,
          id: name,
          message: name,
          branch: 'main',
          time: DateTime.now(),
          files: 1,
        ),
    ];
    final actions = <String>[];
    await pump(
      tester,
      StashView(
        header: const SizedBox(),
        stashes: stashes,
        busy: false,
        loadFiles: (stash) async => [
          DiffFileEntry.fromJson({
            'path': '${stash.id}.php',
            'status': 'modified',
            'additions': 1,
            'deletions': 0,
            'patch': '@@ -1 +1 @@\n+x\n',
          }),
        ],
        onApply: (s, {required pop}) =>
            actions.add('${pop ? 'pop' : 'apply'} ${s.id}'),
        onDrop: (s) => actions.add('drop ${s.id}'),
        onBranch: (s) => actions.add('branch ${s.id}'),
        onOpenFile: (_) {},
        filesAsTree: false,
        onFilesAsTreeChanged: (_) {},
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('first.php'), findsOneWidget);
    await tester.tap(find.text('Apply'));
    await tester.tap(find.text('second'));
    await tester.pumpAndSettle();
    expect(find.text('second.php'), findsOneWidget);
    await tester.tap(find.text('Pop'));
    await tester.tap(find.text('Drop'));
    expect(actions, ['apply first', 'pop second', 'drop second']);
  });

  testWidgets('branch pill lists worktrees and branches', (tester) async {
    final controller = RepoController('/code/shop')
      ..updateBranchInfo('main', [
        _branch('main', isHead: true),
        _branch('feature/x'),
        _branch('other'),
      ]);
    addTearDown(controller.dispose);
    final opened = <String>[];
    await pump(
      tester,
      Align(
        alignment: Alignment.topLeft,
        child: BranchPill(
          controller: controller,
          onOpenWorktree: (path, {terminal = false}) =>
              opened.add('$path $terminal'),
          onRemovingWorktree: (_) {},
          loadWorktrees: (_) async => [
            _worktree('/code/shop', 'main', main: true),
            _worktree('/code/shop-x', 'feature/x'),
          ],
        ),
      ),
    );
    await tester.tap(find.text('main'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('open here'), findsOneWidget);
    await tester.tap(find.text('shop-x'));
    await tester.pumpAndSettle();
    expect(opened, ['/code/shop-x false']);

    // A branch checked out in a worktree opens that one.
    await tester.tap(find.text('main'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('feature/x').last);
    await tester.pumpAndSettle();
    expect(opened.last, '/code/shop-x false');

    await tester.tap(find.text('main'));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.more_horiz).last);
    await tester.pumpAndSettle();
    expect(find.text('Remove worktree…'), findsOneWidget);
    await tester.tap(find.text('Open in terminal'));
    await tester.pumpAndSettle();
    expect(opened.last, '/code/shop-x true');
  });

  testWidgets('new worktree dialog creates one', (tester) async {
    final dir = Directory.systemTemp.createTempSync('branchi_worktree');
    addTearDown(() => dir.deleteSync(recursive: true));
    final repo = p.join(dir.path, 'shop');
    void git(List<String> args) {
      final result = Process.runSync('git', [
        '-c', 'user.name=T', '-c', 'user.email=t@example.com',
        ...args,
      ], workingDirectory: repo);
      expect(result.exitCode, 0, reason: '${result.stderr}');
    }

    Directory(repo).createSync();
    git(['init', '-q', '-b', 'main']);
    git(['commit', '-q', '--allow-empty', '-m', 'init']);

    await pump(
      tester,
      Builder(
        builder: (context) => NewWorktreeDialog(
          repo: repo,
          worktrees: [_worktree(repo, 'main', main: true)],
          branches: [_branch('main', isHead: true)],
        ),
      ),
    );
    await tester.enterText(find.byType(TextField).first, 'feature/export');
    await tester.pump();
    final folder = p.join(dir.path, 'shop-export');
    expect(find.text(folder), findsOneWidget);
    await tester.runAsync(() async {
      await tester.tap(find.text('Create worktree'));
      for (var i = 0; i < 100 && !File(p.join(folder, '.git')).existsSync(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      final list = await WorktreeActions.list(repo);
      expect(list.map((w) => w.branch), ['main', 'feature/export']);
    });
  });

  testWidgets('settings keep everything about git together', (tester) async {
    await pump(tester, const SettingsPage(initialSection: 'git'));
    await tester.pump(const Duration(seconds: 1));
    expect(find.text('Git identity'), findsOneWidget);
    expect(find.text('Sign-in'), findsOneWidget);
    expect(find.text('Git proxy'), findsOneWidget);
    expect(find.text('Branch watcher'), findsOneWidget);
  });
}
