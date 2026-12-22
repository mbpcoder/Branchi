import 'dart:io';

import 'package:branchi/repo/commit_list.dart';
import 'package:branchi/repo/repo_controller.dart';
import 'package:branchi/repo/repository_view.dart';
import 'package:branchi/repo/submodules/submodules.dart';
import 'package:branchi/theme/app_theme.dart';
import 'package:branchi/widgets/app_top_bar.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

/// A real repository, shown in the real screen under the real top bar.
class _Fixture {
  _Fixture(this.tester)
      : root = Directory.systemTemp.createTempSync('branchi_hooks') {
    init(repo);
    write('a.txt', 'one\n');
    git(['add', '.']);
    git(['commit', '-q', '-m', 'First']);
  }

  final WidgetTester tester;
  final Directory root;
  final opened = <String>[];
  late final RepoController controller = RepoController(repo);

  String get repo => p.join(root.path, 'work');

  void init(String path) {
    Directory(path).createSync();
    git(['init', '-q', '-b', 'main'], path);
    git(['config', 'user.name', 'Me'], path);
    git(['config', 'user.email', 'me@example.com'], path);
    git(['config', 'commit.gpgsign', 'false'], path);
    git(['config', 'core.autocrlf', 'false'], path);
    git(['config', 'core.hooksPath', p.join(path, '.git', 'hooks')], path);
  }

  String git(List<String> args, [String? path]) {
    final result = Process.runSync('git', args, workingDirectory: path ?? repo);
    if (result.exitCode != 0) fail('git $args: ${result.stderr}');
    return (result.stdout as String).trimRight();
  }

  void write(String name, String text) =>
      File(p.join(repo, name)).writeAsStringSync(text);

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
              onOpenWorktree: (path, {terminal = false}) => opened.add(path),
              onRemovingWorktree: (_) {},
              repoPath: repo,
            ),
            Expanded(child: RepositoryView(path: repo, controller: controller)),
          ],
        ),
      ),
    ));
    await until(find.byType(CommitList));
    await settle();
  }

  /// Pumps, letting the core work in its isolates, until [finder] matches,
  /// or with [gone] no longer does.
  Future<void> until(Finder finder, {bool gone = false}) async {
    for (var i = 0; i < 250; i++) {
      if (finder.evaluate().isEmpty == gone) return;
      await _pump();
    }
    fail('Timed out: $finder');
  }

  Future<void> settle() async {
    for (var i = 0; i < 20; i++) {
      await _pump();
    }
  }

  Future<void> _pump() async {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump(const Duration(milliseconds: 40));
  }

  Future<void> tap(Finder finder) async {
    await until(finder);
    await tester.tap(finder);
    await settle();
  }
}

void main() {
  testWidgets('a hook made in the dialog stops a commit until it is skipped',
      (tester) async {
    final f = _Fixture(tester);
    await f.open();

    await f.tap(find.byTooltip('Git hooks'));
    await f.tap(find.text('Add hook'));
    await f.tap(find.text('pre-commit'));
    await tester.enterText(
      find.byType(TextField).last,
      '#!/bin/sh\necho "Tests are red"\nexit 1\n',
    );
    await f.tap(find.text('Save'));
    await f.until(find.byTooltip('Edit hook'));
    await f.tap(find.text('Close'));

    f.write('a.txt', 'two\n');
    f.git(['add', 'a.txt']);
    f.controller
      ..section = RepoSection.changes
      ..refresh();
    await f.settle();
    await f.until(find.text('a.txt'));
    final summary = find.byWidgetPredicate(
      (w) => w is TextField && w.onSubmitted != null,
    );
    await f.until(summary);
    await tester.enterText(summary.last, 'Second');
    await f.settle();
    final commit = find.textContaining(RegExp('^Commit .*to main'));
    await f.tap(commit);
    await f.until(find.text('Tests are red'));
    expect(find.text('The pre-commit hook stopped this'), findsOneWidget);
    await f.tap(find.text('Close'));
    expect(f.git(['log', '--format=%s']), 'First');
    // The message is still there to try again.
    expect(find.text('Second'), findsOneWidget);

    await f.tap(commit);
    await f.tap(find.text('Skip hooks and continue'));
    await f.until(find.text('Tests are red'), gone: true);
    await f.settle();
    expect(f.git(['log', '--format=%s']), 'Second\nFirst');
  });

  testWidgets('a hook is turned off and deleted', (tester) async {
    final f = _Fixture(tester);
    final hooks = p.join(f.repo, '.git', 'hooks');
    Directory(hooks).createSync(recursive: true);
    final hook = File(p.join(hooks, 'pre-push'))
      ..writeAsStringSync('#!/bin/sh\n');
    if (!Platform.isWindows) Process.runSync('chmod', ['+x', hook.path]);
    await f.open();

    await f.tap(find.byTooltip('Git hooks'));
    await f.until(find.text('pre-push'));
    await f.tap(find.byWidgetPredicate((w) => '${w.runtimeType}' == 'MiniSwitch'));
    expect(hook.existsSync(), isFalse);
    expect(File('${hook.path}.disabled').existsSync(), isTrue);

    await f.tap(find.byTooltip('Delete hook'));
    await f.tap(find.text('Remove'));
    await f.until(find.textContaining('No hooks yet'));
    expect(File('${hook.path}.disabled').existsSync(), isFalse);
  });

  testWidgets('a submodule is added, opened, edited and removed',
      (tester) async {
    final f = _Fixture(tester);
    final lib = p.join(f.root.path, 'lib.git');
    f.init(lib);
    File(p.join(lib, 'lib.txt')).writeAsStringSync('lib\n');
    f.git(['add', '.'], lib);
    f.git(['commit', '-q', '-m', 'Lib'], lib);
    await f.open();

    await f.tap(find.byTooltip('Submodules'));
    await f.until(find.textContaining('No submodules yet'));
    await f.tap(find.text('Add submodule'));
    final fields = find.byType(TextFormField);
    await tester.enterText(fields.at(0), lib);
    await tester.pump();
    expect(tester.widget<TextFormField>(fields.at(1)).controller!.text, 'lib');
    await f.tap(find.text('Add'));
    await f.until(find.textContaining('The change is staged'));
    expect(File(p.join(f.repo, 'lib', 'lib.txt')).existsSync(), isTrue);
    expect(
      f.git(['status', '--porcelain']),
      'A  .gitmodules\nA  lib',
    );
    expect(f.controller.changesCount, 2);

    await f.tap(find.byTooltip('Edit submodule'));
    await tester.enterText(find.byType(TextFormField).at(2), 'main');
    await f.tap(find.text('Save'));
    await f.until(find.textContaining(' · main · '));
    f.git(['commit', '-q', '-am', 'Add lib']);

    await f.tap(find.byTooltip('Open in a new tab'));
    expect(f.opened.map(p.normalize), [p.join(f.repo, 'lib')]);

    File(p.join(f.repo, 'lib', 'mine.txt')).writeAsStringSync('mine');
    await f.tap(find.byTooltip('Submodules'));
    await f.until(find.text('1 changed'));
    await f.tap(find.byTooltip('Remove submodule'));
    expect(find.textContaining('will be lost: 1 changed files'), findsOneWidget);
    await f.tap(find.text('Remove'));
    await f.until(find.textContaining('No submodules yet'));
    expect(Directory(p.join(f.repo, 'lib')).existsSync(), isFalse);
    expect(
      f.git(['status', '--porcelain']),
      'D  .gitmodules\nD  lib',
    );
  });

  test('suggests a folder from the address', () {
    expect(suggestSubmoduleFolder('https://host/team/lib.git'), 'lib');
    expect(suggestSubmoduleFolder('git@host:lib.git'), 'lib');
    expect(suggestSubmoduleFolder(r'C:\repos\lib\'), 'lib');
    expect(suggestSubmoduleFolder(''), '');
  });
}
