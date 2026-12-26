import 'dart:io';

import 'package:branchi/repo/branch_base_prefs.dart';
import 'package:branchi/repo/branch_pins.dart';
import 'package:branchi/repo/branch_sidebar.dart';
import 'package:branchi/repo/commit_list.dart';
import 'package:branchi/repo/detached_head.dart';
import 'package:branchi/repo/repo_controller.dart';
import 'package:branchi/repo/repository_view.dart';
import 'package:branchi/settings/watcher_preferences.dart';
import 'package:branchi/theme/app_theme.dart';
import 'package:branchi/widgets/app_top_bar.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

/// A real repository with two commits and a server, under the real top bar.
class _Fixture {
  _Fixture(this.tester)
      : root = Directory.systemTemp.createTempSync('branchi_head') {
    Directory(repo).createSync();
    git(['init', '-q', '-b', 'main']);
    git(['config', 'user.name', 'Me']);
    git(['config', 'user.email', 'me@example.com']);
    git(['config', 'commit.gpgsign', 'false']);
    git(['config', 'core.autocrlf', 'false']);
    git(['init', '-q', '--bare', '-b', 'main', p.join(root.path, 'server')]);
    git(['remote', 'add', 'origin', p.join(root.path, 'server')]);
    commit('one\n', 'First');
    git(['tag', '-a', '-m', 'Release', 'v1']);
    commit('two\n', 'Second');
    git(['push', '-q', '-u', 'origin', 'main']);
  }

  final WidgetTester tester;
  final Directory root;
  late final RepoController controller = RepoController(repo);

  String get repo => p.join(root.path, 'work');

  String git(List<String> args) {
    final result = Process.runSync('git', args, workingDirectory: repo);
    if (result.exitCode != 0) fail('git $args: ${result.stderr}');
    return (result.stdout as String).trimRight();
  }

  void write(String text) =>
      File(p.join(repo, 'a.txt')).writeAsStringSync(text);

  String read() => File(p.join(repo, 'a.txt')).readAsStringSync();

  void commit(String text, String message) {
    write(text);
    git(['add', 'a.txt']);
    git(['commit', '-q', '-m', message]);
  }

  /// The checked-out branch, or HEAD.
  String get branch => git(['rev-parse', '--abbrev-ref', 'HEAD']);

  Future<void> open({Map<String, Object> prefs = const {}}) async {
    SharedPreferences.setMockInitialValues(prefs);
    tester.view.physicalSize = const Size(1700, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      controller.dispose();
      root.deleteSync(recursive: true);
    });
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.light(Colors.blue),
      home: Scaffold(
        body: Column(
          children: [
            AppTopBar(
              tabs: const [],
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
              onOpenWorktree: (_, {terminal = false}) {},
              onRemovingWorktree: (_) {},
            ),
            Expanded(child: RepositoryView(path: repo, controller: controller)),
          ],
        ),
      ),
    ));
    await settle();
  }

  Future<void> settle() async {
    for (var i = 0; i < 25; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> tap(Finder finder) async {
    await tester.tap(finder);
    await settle();
  }

  Future<void> menu(Finder on, String item) async {
    await tester.tap(on, buttons: kSecondaryButton);
    await settle();
    await tap(find.text(item));
  }

  Finder inHistory(String text) => find.descendant(
        of: find.byType(CommitList),
        matching: find.text(text),
      );

  Finder inSidebar(String text) => find.descendant(
        of: find.byType(BranchSidebar),
        matching: find.text(text),
      );

  Finder inDialog(String text) => find.descendant(
        of: find.byType(AlertDialog),
        matching: find.text(text),
      );

  Finder inTopBar(String text) => find.descendant(
        of: find.byType(AppTopBar),
        matching: find.text(text),
      );

  Future<void> nameBranch(String name, String action) async {
    await tester.enterText(
      find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      ),
      name,
    );
    await tap(inDialog(action));
  }

  Future<void> switchTo(String branch) async {
    // The local one is above the remote's.
    await tester.tap(inSidebar(branch).first);
    await tester.pump(const Duration(milliseconds: 80));
    await tester.tap(inSidebar(branch).first);
    await settle();
  }

  Future<void> checkOutFirst() async {
    await menu(inHistory('First'), 'Check out this commit…');
    expect(find.textContaining('detached HEAD'), findsOneWidget);
    await tap(inDialog('Check out'));
  }
}

void main() {
  testWidgets('renames the current branch and its settings', (tester) async {
    final f = _Fixture(tester)..git(['branch', 'other']);
    await f.open(prefs: {
      'branchi_branch_base_${f.repo}': 'main',
      'branchi_watcher_branches_${f.repo}': '["main","other"]',
    });

    await f.menu(f.inSidebar('main').first, 'Rename…');
    expect(find.textContaining('origin/main'), findsOneWidget);
    expect(
      tester.widget<TextField>(find.descendant(
        of: find.byType(AlertDialog),
        matching: find.byType(TextField),
      )).controller!.text,
      'main',
    );

    // Taken: said, and nothing changes.
    await f.nameBranch('other', 'Rename');
    expect(find.textContaining('already exists'), findsOneWidget);
    expect(f.branch, 'main');

    await f.menu(f.inSidebar('main').first, 'Rename…');
    await f.nameBranch('trunk', 'Rename');
    expect(f.branch, 'trunk');
    expect(f.inTopBar('trunk'), findsOneWidget);
    expect(f.git(['rev-parse', '--abbrev-ref', 'trunk@{u}']), 'origin/main');
    expect(f.git(['ls-remote', '--heads', 'origin']), endsWith('refs/heads/main'));
    expect(await BranchBasePrefs.load(f.repo), 'trunk');
    expect(await WatcherPreferences.loadBranches(f.repo), {'trunk', 'other'});

    // Pushing goes to a branch of its own name, which is said first.
    await f.tap(f.inTopBar('Push'));
    expect(f.inDialog('Push as "trunk"?'), findsOneWidget);
    await f.tap(f.inDialog('Cancel'));
    expect(f.git(['rev-parse', '--abbrev-ref', 'trunk@{u}']), 'origin/main');
    await f.tap(f.inTopBar('Push'));
    await f.tap(f.inDialog('Push'));
    expect(f.git(['rev-parse', '--abbrev-ref', 'trunk@{u}']), 'origin/trunk');
    // And then no more.
    await f.tap(f.inTopBar('Push'));
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('a pin follows a rename and goes with its branch',
      (tester) async {
    final f = _Fixture(tester)
      ..git(['branch', 'feature/a'])
      ..git(['branch', 'gone']);
    await f.open(prefs: {
      'branchi_pinned_branches_${f.repo}': [
        'refs/heads/feature/a',
        'refs/heads/gone',
        'refs/heads/feature/b', // of an earlier branch
      ],
    });
    expect(find.byIcon(Icons.push_pin), findsNWidgets(2));

    await f.menu(f.inSidebar('feature/a'), 'Rename…');
    await f.nameBranch('feature/c', 'Rename');
    expect(f.inSidebar('feature/c'), findsOneWidget);
    expect(find.byIcon(Icons.push_pin), findsNWidgets(2));

    // An unpinned branch doesn't take over an old pin.
    f.git(['branch', 'plain']);
    f.controller.refresh();
    await f.settle();
    await f.menu(f.inSidebar('plain'), 'Rename…');
    await f.nameBranch('feature/b', 'Rename');
    expect(find.byIcon(Icons.push_pin), findsNWidgets(2));

    await f.menu(f.inSidebar('gone'), 'Delete');
    await f.tap(f.inDialog('Delete'));
    expect(f.inSidebar('gone'), findsNothing);
    expect(await BranchPins.load(f.repo), {'refs/heads/feature/c'});
  });

  testWidgets('checks out a commit and warns before losing commits',
      (tester) async {
    final f = _Fixture(tester);
    await f.open();

    // Refused when it would overwrite something.
    f.write('mine\n');
    await f.checkOutFirst();
    expect(find.textContaining('overwrite your version of a.txt'),
        findsOneWidget);
    expect((f.branch, f.read()), ('main', 'mine\n'));
    f.git(['checkout', '-q', 'a.txt']);
    ScaffoldMessenger.of(tester.element(find.byType(RepositoryView)))
        .clearSnackBars();

    await f.checkOutFirst();
    expect((f.branch, f.read()), ('HEAD', 'one\n'));
    // The commit has a tag.
    expect(f.inTopBar('Detached at v1'), findsOneWidget);
    expect(find.byType(DetachedHeadBar), findsOneWidget);
    expect(f.inHistory('Second'), findsNothing);
    final push = tester.widget<FilledButton>(
      find.ancestor(of: f.inTopBar('Push'), matching: find.byType(FilledButton)),
    );
    expect(push.onPressed, isNull);
    final pulled = await tester.runAsync(f.controller.pull);
    expect(pulled!.error, startsWith("You're on no branch"));

    f.commit('three\n', 'Lost');
    f.controller.refresh();
    await f.settle();
    final lost = f.git(['rev-parse', 'HEAD']);
    expect(
      f.inTopBar('Detached at ${lost.substring(0, 7)}'),
      findsOneWidget,
    );

    await f.switchTo('main');
    expect(find.textContaining('1 commit(s) here'), findsOneWidget);
    await f.tap(f.inDialog('Cancel'));
    expect(f.git(['rev-parse', 'HEAD']), lost);

    await f.switchTo('main');
    await f.tap(f.inDialog('Create branch…'));
    await f.nameBranch('kept', 'Create');
    expect(f.branch, 'main');
    expect(f.git(['rev-parse', 'kept']), lost);
    expect(f.inSidebar('kept'), findsOneWidget);
    expect(find.byType(DetachedHeadBar), findsNothing);
  });

  testWidgets('checks out a tag and continues on a new branch',
      (tester) async {
    final f = _Fixture(tester);
    await f.open();
    await f.tap(f.inSidebar('Tags'));
    await f.menu(f.inSidebar('v1'), 'Check out tag…');
    await f.tap(f.inDialog('Check out'));
    expect(f.git(['rev-parse', 'HEAD']), f.git(['rev-parse', 'v1^{commit}']));

    // From the branch button too.
    await f.tap(f.inTopBar('Detached at v1'));
    expect(find.text('New branch from here…'), findsNWidgets(2));
    await f.tap(find.text('New branch from here…').last);
    await f.nameBranch('fix', 'Create');
    expect(f.branch, 'fix');
    expect(f.inTopBar('fix'), findsOneWidget);
    expect(find.byType(DetachedHeadBar), findsNothing);

    // Nothing is lost, so nothing is asked.
    await f.switchTo('main');
    expect(find.byType(AlertDialog), findsNothing);
    expect(f.branch, 'main');
  });

  testWidgets('leaving commits behind takes an explicit choice',
      (tester) async {
    final f = _Fixture(tester)
      ..git(['checkout', '-q', '--detach'])
      ..commit('three\n', 'Lost');
    await f.open();
    // Committing works without a branch; the branch menu warns as well.
    await f.tap(f.inTopBar(f.controller.detached!.label));
    await f.tap(find.widgetWithText(MenuItemButton, 'main'));
    await f.tap(f.inDialog('Leave them'));
    expect((f.branch, f.read()), ('main', 'two\n'));
  });
}
