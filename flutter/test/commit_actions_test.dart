import 'dart:io';

import 'package:branchi/repo/changes/diff_view_options.dart';
import 'package:branchi/repo/changes/unified_diff_view.dart';
import 'package:branchi/repo/commit_list.dart';
import 'package:branchi/repo/repo_controller.dart';
import 'package:branchi/repo/repository_view.dart';
import 'package:branchi/theme/app_theme.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

/// A real repository with a server to push to, shown in the real screen.
class _Fixture {
  _Fixture(this.tester)
      : root = Directory.systemTemp.createTempSync('branchi_actions') {
    Directory(repo).createSync();
    git(['init', '-q', '-b', 'main']);
    git(['config', 'user.name', 'Me']);
    git(['config', 'user.email', 'me@example.com']);
    git(['config', 'commit.gpgsign', 'false']);
    git(['config', 'core.autocrlf', 'false']);
    git(['init', '-q', '--bare', server]);
    git(['remote', 'add', 'origin', server]);
  }

  final WidgetTester tester;
  final Directory root;
  late final RepoController controller = RepoController(repo);

  String get repo => p.join(root.path, 'work');
  String get server => p.join(root.path, 'server');

  String git(List<String> args) {
    final result = Process.runSync('git', args, workingDirectory: repo);
    if (result.exitCode != 0) fail('git $args: ${result.stderr}');
    return (result.stdout as String).trimRight();
  }

  void write(String name, String text) =>
      File(p.join(repo, name)).writeAsStringSync(text);

  void commit(String name, String text, String message) {
    write(name, text);
    git(['add', name]);
    git(['commit', '-q', '-m', message]);
  }

  Future<void> open() async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(1500, 900);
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
        body: RepositoryView(path: repo, controller: controller),
      ),
    ));
    await until(() => find.byType(CommitList).evaluate().isNotEmpty);
    await settle();
  }

  /// Pumps, letting the core work in its isolates, until [done].
  Future<void> until(bool Function() done) async {
    for (var i = 0; i < 200; i++) {
      if (done()) return;
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 20)),
      );
      await tester.pump(const Duration(milliseconds: 20));
    }
    fail('Timed out');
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

  Finder inHistory(String summary) => find.descendant(
        of: find.byType(CommitList),
        matching: find.text(summary),
      );
}

void main() {
  testWidgets('amends and undoes the last commit', (tester) async {
    final f = _Fixture(tester)
      ..commit('a.txt', 'a\n', 'First')
      ..commit('b.txt', 'b\n', 'Secnod');
    await f.open();

    await f.menu(f.inHistory('Secnod'), 'Amend commit…');
    final summary = find.widgetWithText(TextField, 'Secnod');
    expect(summary, findsOneWidget);
    await tester.enterText(summary, 'Second');
    await tester.pump();
    await f.tap(find.text('Amend last commit').last);
    expect(f.git(['log', '--format=%s']), 'Second\nFirst');

    f.controller.section = RepoSection.history;
    await f.settle();
    await f.menu(f.inHistory('Second'), 'Undo commit');
    expect(f.git(['log', '--format=%s']), 'First');
    expect(f.git(['status', '--porcelain']), 'A  b.txt');
    // Back in the form, to commit it again.
    expect(find.widgetWithText(TextField, 'Second'), findsOneWidget);
  });

  testWidgets('reverts a commit, and cherry-picks from another branch',
      (tester) async {
    final f = _Fixture(tester)..commit('a.txt', 'a\n', 'First');
    f.git(['checkout', '-q', '-b', 'topic']);
    f.commit('t.txt', 't\n', 'From topic');
    f.git(['checkout', '-q', 'main']);
    f.commit('a.txt', 'changed\n', 'Change a');
    await f.open();

    await f.menu(f.inHistory('Change a'), 'Revert commit');
    expect(File(p.join(f.repo, 'a.txt')).readAsStringSync(), 'a\n');
    expect(f.inHistory('Revert "Change a"'), findsOneWidget);

    await f.menu(find.text('topic').first, 'Show history');
    expect(find.text('History of topic'), findsOneWidget);
    expect(f.inHistory('Change a'), findsNothing);
    await f.menu(f.inHistory('From topic'), 'Cherry-pick onto main');
    expect(f.git(['log', '-1', '--format=%s']), 'From topic');

    await f.tap(find.byTooltip('Back to the current branch'));
    expect(f.inHistory('Change a'), findsOneWidget);
  });

  testWidgets('a conflicting cherry-pick is resolved in Changes',
      (tester) async {
    final f = _Fixture(tester)..commit('a.txt', 'a\n', 'First');
    f.git(['checkout', '-q', '-b', 'topic']);
    f.commit('a.txt', 'topic\n', 'From topic');
    f.git(['checkout', '-q', 'main']);
    f.commit('a.txt', 'main\n', 'Change a');
    await f.open();

    await f.menu(find.text('topic').first, 'Show history');
    await f.menu(f.inHistory('From topic'), 'Cherry-pick onto main');
    expect(find.text('Cherry-picking "From topic"'), findsOneWidget);
    expect(find.text('Commit cherry-pick'), findsOneWidget);
    expect(find.text('Amend last commit'), findsNothing);
    await f.tap(find.text('Abort cherry-pick'));
    if (find.byType(AlertDialog).evaluate().isNotEmpty) {
      await f.tap(find.text('Abort cherry-pick').last);
    }
    expect(f.git(['status', '--porcelain']), '');
  });

  testWidgets('stages picked lines and hunks', (tester) async {
    final lines = [for (var i = 1; i <= 30; i++) 'line $i'];
    final f = _Fixture(tester)
      ..commit('a.txt', '${lines.join('\n')}\n', 'First');
    lines
      ..insert(25, 'late')
      ..insert(2, 'two')
      ..insert(2, 'one');
    f.write('a.txt', '${lines.join('\n')}\n');
    await f.open();
    f.controller.section = RepoSection.changes;
    await f.settle();
    if (find.byType(UnifiedDiffView).evaluate().isEmpty) {
      await f.tap(find.text('a.txt').first);
    }

    Finder gutter(String number) => find.descendant(
          of: find.byType(UnifiedDiffView),
          matching: find.text(number),
        );
    await f.tap(gutter('4'));
    await f.tap(find.text('Stage selected lines (1)'));
    String added() => f
        .git(['diff', '--cached', '-U0'])
        .split('\n')
        .where((l) => l.startsWith('+') && !l.startsWith('+++'))
        .join(',');
    expect(added(), '+two');

    await f.tap(find.text('Stage hunk').last);
    expect(added(), '+two,+late');
    await f.tap(find.text('Stage hunk'));
    expect(added(), '+one,+two,+late');
  });

  testWidgets('stages picked lines side by side; numbers lines in History',
      (tester) async {
    DiffViewOptions.sideBySide.value = true;
    addTearDown(() => DiffViewOptions.sideBySide.value = false);
    final f = _Fixture(tester)..commit('a.txt', 'one\ntwo\nthree\n', 'First');
    f.commit('a.txt', 'one\ntwo.\nthree\n', 'Second');
    f.write('a.txt', 'one\nzero\ntwo!\nthree\n');
    await f.open();
    f.controller.section = RepoSection.changes;
    await f.settle();
    if (find.byType(UnifiedDiffView).evaluate().isEmpty) {
      await f.tap(find.text('a.txt').first);
    }
    Finder inDiff(String text) => find.descendant(
          of: find.byType(UnifiedDiffView),
          matching: find.text(text),
        );
    // "three" is on both sides, so there are two of them.
    expect(inDiff('three'), findsNWidgets(2));
    // The old line 2, and what is line 3 in the new file.
    await f.tap(inDiff('2').last);
    await f.tap(inDiff('3').first);
    await f.tap(find.text('Stage selected lines (2)'));
    expect(f.git(['show', ':a.txt']), 'one\ntwo!\nthree');

    f.controller.section = RepoSection.history;
    await f.settle();
    await f.tap(f.inHistory('Second'));
    expect(inDiff('@@ -1,3 +1,3 @@'), findsOneWidget);
    expect(inDiff('2'), findsNWidgets(2));
  });

  testWidgets('history loads on scrolling, and search covers all of it',
      (tester) async {
    final f = _Fixture(tester)..commit('a.txt', 'a\n', 'The very first');
    final script = StringBuffer();
    for (var i = 1; i <= 450; i++) {
      script.writeln('commit refs/heads/main\n'
          'committer Me <me@example.com> ${1700000000 + i} +0000\n'
          'data <<END\nCommit $i\nEND');
      if (i == 1) script.writeln('from refs/heads/main^0');
    }
    File(p.join(f.root.path, 'import')).writeAsStringSync('$script');
    final result = Process.runSync(
      'sh',
      ['-c', 'git fast-import --quiet --force < ../import'],
      workingDirectory: f.repo,
    );
    expect(result.exitCode, 0, reason: '${result.stderr}');
    f.git(['tag', 'v9']);
    await f.open();
    CommitList list() => tester.widget(find.byType(CommitList));
    expect(list().commits.length, 200);

    final scroll = tester
        .state<ScrollableState>(find.descendant(
          of: find.byType(CommitList),
          matching: find.byType(Scrollable),
        ).last)
        .position;
    scroll.jumpTo(scroll.maxScrollExtent);
    await f.settle();
    expect(list().commits.length, 400);
    scroll.jumpTo(scroll.maxScrollExtent);
    await f.settle();
    expect(list().commits.length, 451);
    expect(list().hasMore, isFalse);

    final search = find.widgetWithText(TextField, 'Search all commits');
    await tester.enterText(search, 'very FIRST');
    await f.settle();
    expect([for (final c in list().commits) c.summary], ['The very first']);
    await tester.enterText(search, 'nope');
    await f.settle();
    expect(find.text('No commits match your search'), findsOneWidget);
  });

  testWidgets('tags a commit; publishes a new branch', (tester) async {
    final f = _Fixture(tester)..commit('a.txt', 'a\n', 'First');
    f.git(['branch', 'topic']);
    await f.open();

    await f.menu(f.inHistory('First'), 'New tag…');
    await tester.enterText(find.widgetWithText(TextField, 'Tag name'), 'v1');
    await tester.pump();
    await f.tap(find.text('Create tag'));
    expect(f.git(['tag', '--points-at', 'HEAD']), 'v1');
    expect(f.inHistory('v1'), findsOneWidget);

    await f.tap(find.text('Tags'));
    await f.menu(find.text('v1').first, 'Push tag…');
    expect(f.git(['ls-remote', '--tags', 'origin']), endsWith('refs/tags/v1'));

    await f.menu(find.text('topic').first, 'Publish');
    expect(f.git(['rev-parse', '--abbrev-ref', 'topic@{u}']), 'origin/topic');
    expect(f.controller.currentBranchEntry!.hasUpstream, isFalse);
    await tester.runAsync(() => f.controller.push());
    await f.settle();
    expect(f.git(['rev-parse', '--abbrev-ref', 'main@{u}']), 'origin/main');
  });
}
