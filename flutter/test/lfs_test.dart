import 'dart:io';

import 'package:branchi/repo/commit_list.dart';
import 'package:branchi/repo/repo_controller.dart';
import 'package:branchi/repo/repository_view.dart';
import 'package:branchi/theme/app_theme.dart';
import 'package:branchi/widgets/app_top_bar.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

/// A real repository, shown in the real screen under the real top bar.
class _Fixture {
  _Fixture(this.tester)
      : root = Directory.systemTemp.createTempSync('branchi_lfs') {
    init(repo);
    write('a.txt', 'one\n');
    git(['lfs', 'track', '*.bin']);
    write('a.bin', 'large');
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
    git(['lfs', 'install', '--local'], path);
    // Not `--skip`, whatever the computer is set to.
    git(['config', 'filter.lfs.smudge', 'git-lfs smudge -- %f'], path);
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
  final hasLfs = Process.runSync('git', ['lfs', 'version']).exitCode == 0;

  /// Leaves only the pointers, as after a clone.
  void forget(_Fixture f) {
    Directory(p.join(f.repo, '.git', 'lfs', 'objects'))
        .deleteSync(recursive: true);
    File(p.join(f.repo, 'a.bin')).deleteSync();
    const off = ['-c', 'filter.lfs.process=git-lfs filter-process --skip'];
    f.git([...off, 'checkout', '--', 'a.bin']);
  }

  testWidgets('missing files are downloaded', (tester) async {
    final f = _Fixture(tester);
    final remote = p.join(f.root.path, 'remote');
    f.git(['clone', '-q', '--bare', f.repo, remote]);
    f.git(['remote', 'add', 'origin', remote]);
    f.git(['push', '-q', 'origin', 'main']);
    f.git(['lfs', 'push', '--all', 'origin']);
    forget(f);
    await f.open();
    final file = File(p.join(f.repo, 'a.bin'));
    for (var i = 0; i < 20 && file.readAsStringSync() != 'large'; i++) {
      await f.settle();
    }
    expect(file.readAsStringSync(), 'large');
    await f.settle();
    expect(find.textContaining('LFS files'), findsNothing);
  }, skip: !hasLfs);

  testWidgets('a failed download is told once and can be repeated',
      (tester) async {
    final f = _Fixture(tester);
    f.git(['remote', 'add', 'origin', p.join(f.root.path, 'nowhere')]);
    forget(f);
    await f.open();
    await f.until(find.text("Couldn't download Git LFS files: 1"));
    expect(find.textContaining('could not download'), findsOneWidget);
    await f.tap(find.byTooltip('Dismiss'));
    f.controller.refresh();
    await f.settle();
    expect(find.textContaining('LFS files'), findsNothing);
  }, skip: !hasLfs);

  testWidgets('tracks the files of a type from its menu', (tester) async {
    final f = _Fixture(tester);
    await f.open();
    f.write('big.psd', 'picture');
    f.controller.section = RepoSection.changes;
    await f.until(find.text('big.psd'));
    await tester.tap(find.text('big.psd').first, buttons: kSecondaryButton);
    await f.settle();
    await f.tap(find.text('Keep in Git LFS…'));
    await f.until(find.text('*.bin'));
    final field = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(TextField),
    );
    expect(tester.widget<TextField>(field).controller!.text, '*.psd');
    await f.tap(find.text('Track'));
    await f.until(find.textContaining('Commit .gitattributes'));
    expect(
      File(p.join(f.repo, '.gitattributes')).readAsStringSync(),
      contains('*.psd filter=lfs'),
    );
    await f.tap(find.byTooltip('Remove').first);
    await f.until(find.text('*.bin'), gone: true);
    await f.tap(find.text('Close'));
  }, skip: !hasLfs);
}
