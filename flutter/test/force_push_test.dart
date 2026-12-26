import 'dart:io';

import 'package:branchi/logs/action_log.dart';
import 'package:branchi/repo/branch_sidebar.dart';
import 'package:branchi/repo/choose_remote.dart';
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
        body: Column(children: [
          // The push button of the top bar.
          Builder(
            builder: (context) => TextButton(
              onPressed: () => pushBranch(
                context,
                repo,
                controller.currentBranchEntry,
                (remote, skipHooks) =>
                    controller.push(remote: remote, skipHooks: skipHooks),
                onChanged: controller.refresh,
              ),
              child: const Text('PUSH'),
            ),
          ),
          Expanded(child: RepositoryView(path: repo, controller: controller)),
        ]),
      ),
    ));
    await until(() => find.byType(BranchSidebar).evaluate().isNotEmpty);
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

  /// Changes the last commit, which the server has already.
  void rewrite() => git(['commit', '-q', '--amend', '-m', 'Rewritten']);

  /// Adds a commit on the server's [branch] from another clone.
  void someonePushes(String branch) {
    final other = p.join(root.path, 'other');
    git(['clone', '-q', '-b', branch, server, other]);
    git([
      ...['-C', other, '-c', 'user.name=You', '-c', 'user.email=you@x.com'],
      ...['commit', '-q', '--allow-empty', '-m', 'Theirs'],
    ]);
    git(['-C', other, 'push', '-q', 'origin', branch]);
  }

  /// The last commit of the server's [branch].
  String onServer(String branch) =>
      git(['-C', server, 'log', '-1', '--format=%s', branch]);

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

  Future<void> menu(String branch) async {
    await tester.tap(
      find
          .descendant(
            of: find.byType(BranchSidebar),
            matching: find.text(branch),
          )
          .first,
      buttons: kSecondaryButton,
    );
    await settle();
  }
}

Finder _button(String label) => find.descendant(
      of: find.byType(AlertDialog),
      matching: find.text(label),
    );

void main() {
  testWidgets('a rewritten branch is force pushed after confirming',
      (tester) async {
    final f = _Fixture(tester)..commit('a.txt', 'a\n', 'First');
    f.git(['push', '-q', '-u', 'origin', 'main']);
    f.git(['checkout', '-q', '-b', 'topic']);
    f.commit('b.txt', 'b\n', 'Second');
    f.git(['push', '-q', '-u', 'origin', 'topic']);
    f.git(['branch', 'local']);
    f.rewrite();
    await f.open();

    // Nothing to replace on a server yet.
    await f.menu('local');
    expect(find.text('Force push…'), findsNothing);
    await tester.tapAt(Offset.zero);
    await f.settle();

    await f.menu('topic');
    await f.tap(find.text('Force push…'));
    expect(find.text('Force push topic?'), findsOneWidget);
    expect(find.textContaining('topic on origin'), findsOneWidget);
    expect(find.textContaining('dropped: 1.'), findsOneWidget);
    await f.tap(_button('Cancel'));
    expect(f.onServer('topic'), 'Second');

    await f.menu('topic');
    await f.tap(find.text('Force push…'));
    await f.tap(_button('Force push'));
    expect(f.onServer('topic'), 'Rewritten');
    expect(find.text('topic was force pushed to origin'), findsOneWidget);
    expect(
      ActionLog.instance.entries.first.action,
      'force push topic to origin',
    );
  });

  testWidgets('the default branch gets a stronger warning', (tester) async {
    final f = _Fixture(tester)
      ..commit('a.txt', 'a\n', 'First')
      ..commit('b.txt', 'b\n', 'Second');
    f.git(['push', '-q', '-u', 'origin', 'main']);
    f.rewrite();
    f.someonePushes('main');
    await f.open();

    await f.menu('main');
    await f.tap(find.text('Force push…'));
    expect(find.textContaining('the default branch, main?'), findsOneWidget);
    expect(find.textContaining("other people's work"), findsOneWidget);
    // Someone pushed since the last fetch.
    await f.tap(_button('Force push anyway'));
    expect(find.textContaining('has changed since'), findsOneWidget);
    expect(f.onServer('main'), 'Theirs');
  });

  testWidgets('a refused push offers fetch, then merge or force push',
      (tester) async {
    final f = _Fixture(tester)
      ..commit('a.txt', 'a\n', 'First')
      ..commit('b.txt', 'b\n', 'Second');
    f.git(['push', '-q', '-u', 'origin', 'main']);
    f.rewrite();
    f.someonePushes('main');
    await f.open();

    await f.tap(find.text('PUSH'));
    expect(find.text('Push refused'), findsOneWidget);
    // Not over commits that nobody here has seen.
    expect(_button('Force push…'), findsNothing);
    await f.tap(_button('Fetch'));
    expect(find.textContaining("yours doesn't: 2."), findsOneWidget);
    expect(
      find.widgetWithText(FilledButton, 'Merge or rebase…'),
      findsOneWidget,
    );

    await f.tap(_button('Merge or rebase…'));
    expect(find.text('Push refused'), findsNothing);
    expect(
      find.widgetWithText(TextField, "Merge branch 'origin/main' into main"),
      findsOneWidget,
    );
    await f.tap(_button('Cancel'));

    await f.tap(find.text('PUSH'));
    await f.tap(_button('Force push…'));
    expect(f.onServer('main'), 'Theirs');
    await f.tap(_button('Force push anyway'));
    expect(f.onServer('main'), 'Rewritten');
  });

  testWidgets('a refused push of a branch that is behind offers to pull',
      (tester) async {
    final f = _Fixture(tester)
      ..commit('a.txt', 'a\n', 'First')
      ..commit('b.txt', 'b\n', 'Second');
    f.git(['push', '-q', '-u', 'origin', 'main']);
    f.git(['reset', '-q', '--hard', 'HEAD~1']);
    await f.open();

    await f.tap(find.text('PUSH'));
    await f.tap(_button('Pull'));
    expect(f.git(['log', '-1', '--format=%s']), 'Second');
    expect(find.byType(AlertDialog), findsNothing);
  });
}
