import 'dart:io';
import 'dart:typed_data';

import 'package:branchi/l10n/app_locale.dart';
import 'package:branchi/repo/changes/unified_diff_view.dart';
import 'package:branchi/repo/commit_list.dart';
import 'package:branchi/repo/models.dart';
import 'package:branchi/repo/patches/patches.dart';
import 'package:branchi/repo/repo_controller.dart';
import 'package:branchi/repo/repository_view.dart';
import 'package:branchi/theme/app_theme.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

/// Chooses [file] in every dialog, and remembers the name suggested to it.
class _Picker extends FilePicker {
  _Picker(this.file);

  final String file;
  String? suggested;

  @override
  Future<String?> saveFile({
    String? dialogTitle,
    String? fileName,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Uint8List? bytes,
    bool lockParentWindow = false,
  }) async {
    suggested = fileName;
    return file;
  }

  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    bool allowCompression = true,
    int compressionQuality = 30,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
  }) async =>
      FilePickerResult([
        PlatformFile(name: p.basename(file), path: file, size: 0),
      ]);
}

const _lines = '1\n2\n3\n4\n5\n6\n';

/// A real repository in the real screen.
class _Fixture {
  _Fixture(this.tester)
      : root = Directory.systemTemp.createTempSync('branchi_patches') {
    Directory(repo).createSync();
    git(['init', '-q', '-b', 'main']);
    git(['config', 'user.name', 'Me']);
    git(['config', 'user.email', 'me@example.com']);
    git(['config', 'commit.gpgsign', 'false']);
    git(['config', 'core.autocrlf', 'false']);
    commit('First', {'a.txt': _lines});
  }

  final WidgetTester tester;
  final Directory root;
  late final RepoController controller = RepoController(repo);
  late final _Picker picker = _Picker(p.join(root.path, 'p.patch'));

  String get repo => p.join(root.path, 'work');

  String git(List<String> args) {
    final result = Process.runSync('git', args, workingDirectory: repo);
    if (result.exitCode != 0) fail('git $args: ${result.stderr}');
    return (result.stdout as String).trimRight();
  }

  void write(String name, String text) =>
      File(p.join(repo, name)).writeAsStringSync(text);

  String read(String name) => File(p.join(repo, name)).readAsStringSync();

  void commit(String message, Map<String, String> files) {
    files.forEach(write);
    git(['add', '-A']);
    git(['commit', '-q', '-m', message, '--author', 'Ann <ann@example.com>']);
  }

  /// A patch file with two commits that `main` doesn't have; the first one
  /// changes line 5 of a.txt.
  void makePatches() {
    commit('Change five', {'a.txt': _lines.replaceFirst('5', 'five')});
    commit('Add b', {'b.txt': 'b\n'});
    File(picker.file).writeAsStringSync(
      '${git(['format-patch', '--stdout', 'HEAD~2'])}\n',
    );
    git(['reset', '-q', '--hard', 'HEAD~2']);
  }

  Future<void> open({TextDirection direction = TextDirection.ltr}) async {
    SharedPreferences.setMockInitialValues({});
    FilePicker.platform = picker;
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
      builder: (_, child) =>
          Directionality(textDirection: direction, child: child!),
      home: Scaffold(
        body: RepositoryView(path: repo, controller: controller),
      ),
    ));
    await until(find.byType(CommitList));
    await settle();
  }

  Future<void> openChanges() async {
    controller.section = RepoSection.changes;
    await settle();
  }

  Future<void> openPatch() async {
    await openChanges();
    await tap(find.byTooltip(translate('patch_menu')));
    await tap(find.text(translate('patch_apply')));
    await until(find.text(translate('patch_apply_action')));
  }

  Future<void> until(Finder finder) async {
    for (var i = 0; i < 250; i++) {
      if (finder.evaluate().isNotEmpty) return;
      await _pump();
    }
    fail('Timed out: $finder');
  }

  /// Waits for [finder] to find nothing any more.
  Future<void> untilGone(Finder finder) async {
    for (var i = 0; i < 250; i++) {
      if (finder.evaluate().isEmpty) return;
      await _pump();
    }
    fail('Still there: $finder');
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

  Future<void> tap(Finder finder, {int buttons = kPrimaryButton}) async {
    await until(finder);
    // A button does nothing until what it needs is loaded.
    await untilGone(find.ancestor(
      of: finder,
      matching: find.byWidgetPredicate(
        (widget) => widget is ButtonStyleButton && !widget.enabled,
      ),
    ));
    await tester.tap(finder, buttons: buttons);
    await settle();
  }
}

void main() {
  testWidgets('a commit is saved from History', (tester) async {
    final f = _Fixture(tester)..commit('Fix: a/b', {'a.txt': 'x\n'});
    await f.open();
    final row = find.descendant(
      of: find.byType(CommitList),
      matching: find.text('Fix: a/b'),
    );
    await f.tap(row, buttons: kSecondaryButton);
    await f.tap(find.text('Save as patch…'));
    await f.until(find.text('Saved p.patch'));
    expect(f.picker.suggested, '0001-Fix-a-b.patch');
    f.git(['reset', '-q', '--hard', 'HEAD~']);
    f.git(['am', '-q', f.picker.file]);
    expect(f.git(['log', '-1', '--format=%an %s']), 'Ann Fix: a/b');
  });

  testWidgets('changes are saved from the menu and a file', (tester) async {
    final f = _Fixture(tester)
      ..write('a.txt', _lines.replaceFirst('2', 'staged'))
      ..git(['add', 'a.txt'])
      ..write('new.txt', 'new\n');
    await f.open();
    await f.openChanges();
    // Saves with the menu item [label], and returns the patch.
    Future<String> save(String label) async {
      final file = File(f.picker.file);
      if (file.existsSync()) file.deleteSync();
      await f.tap(find.text(label));
      for (var i = 0; i < 250 && !file.existsSync(); i++) {
        await f.settle();
      }
      return file.readAsStringSync();
    }

    await f.tap(find.byTooltip('Patches'));
    expect(
      await save('Save staged changes as patch…'),
      allOf(contains('+staged'), isNot(contains('new.txt'))),
    );
    expect(f.picker.suggested, 'a.txt.patch');

    await f.tap(find.text('new.txt').first, buttons: kSecondaryButton);
    expect(
      await save('Save as patch…'),
      allOf(contains('+new'), isNot(contains('+staged'))),
    );

    // Staged files start ticked, others don't.
    await f.tap(find.byTooltip('Patches'));
    expect(
      await save('Save ticked files as patch…'),
      allOf(contains('+staged'), isNot(contains('new.txt'))),
    );
    expect(f.git(['status', '--porcelain']), 'M  a.txt\n?? new.txt');
  });

  testWidgets('shows a patch and applies its commits', (tester) async {
    final f = _Fixture(tester)..makePatches();
    await f.open();
    await f.openPatch();
    expect(find.text('Change five'), findsOneWidget);
    expect(find.textContaining('Ann · '), findsNWidgets(2));
    expect(find.text('Apply p.patch'), findsOneWidget);
    expect(find.textContaining('Adds these commits to main'), findsOneWidget);
    final diff = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(UnifiedDiffView),
    );
    expect(tester.widget<UnifiedDiffView>(diff).diff.additions, 1);
    await f.tap(find.text('b.txt'));
    expect(
      tester.widget<UnifiedDiffView>(diff).diff.hunks.single.lines.single.text,
      'b',
    );
    await f.tap(find.text('Apply'));
    await f.until(find.text('Patch applied'));
    expect(
      f.git(['log', '--format=%an %s']),
      'Ann Add b\nAnn Change five\nAnn First',
    );
  });

  testWidgets('applies a patch as changes', (tester) async {
    final f = _Fixture(tester)..makePatches();
    await f.open();
    await f.openPatch();
    await f.tap(find.text('As changes'));
    await f.tap(find.text('Apply'));
    await f.until(find.text('Patch applied'));
    expect(f.git(['status', '--porcelain']), ' M a.txt\n?? b.txt');
    expect(f.git(['log', '--format=%s']), 'First');
  });

  testWidgets('says what is wrong with a patch', (tester) async {
    final f = _Fixture(tester);
    File(f.picker.file).writeAsStringSync('no patch');
    await f.open();
    await f.openChanges();
    await f.tap(find.byTooltip('Patches'));
    await f.tap(find.text('Apply patch…'));
    await f.until(find.text('Close'));
    expect(find.text('Apply'), findsNothing);
    await f.tap(find.text('Close'));

    // One that doesn't fit stays open.
    f.makePatches();
    f.commit('Other', {'a.txt': 'other\n'});
    f.write('a.txt', 'dirty\n');
    await f.openPatch();
    await f.tap(find.text('Apply'));
    await f.until(find.textContaining('stash or discard your changes'));
    expect(f.read('a.txt'), 'dirty\n');
    await f.tap(find.text('Cancel'));
  });

  testWidgets('commits with conflicts are continued', (tester) async {
    final f = _Fixture(tester)
      ..makePatches()
      ..commit('Mine', {'a.txt': _lines.replaceFirst('5', 'mine')});
    await f.open();
    await f.openPatch();
    await f.tap(find.text('Apply'));
    await f.until(find.text('Applying patch 1 of 2 · Change five'));
    expect(find.text('Skip patch'), findsOneWidget);
    // The patch's side, unlike in a rebase, where they are swapped.
    await f.tap(find.text('Use theirs'));
    await f.untilGone(find.text('Use theirs'));
    expect(f.read('a.txt'), _lines.replaceFirst('5', 'five'));
    await f.tap(find.text('Continue'));
    await f.untilGone(find.textContaining('Applying patch'));
    expect(
      f.git(['log', '--format=%an %s']),
      'Ann Add b\nAnn Change five\nAnn Mine\nAnn First',
    );
  });

  testWidgets('commits with conflicts are skipped', (tester) async {
    final f = _Fixture(tester)
      ..makePatches()
      ..commit('Mine', {'a.txt': _lines.replaceFirst('5', 'mine')});
    await f.open();
    await f.openPatch();
    await f.tap(find.text('Apply'));
    await f.tap(find.text('Skip patch'));
    await f.untilGone(find.text('Skip patch'));
    expect(f.git(['log', '--format=%s']), 'Add b\nMine\nFirst');
  });

  testWidgets('changes with conflicts are kept or aborted', (tester) async {
    final f = _Fixture(tester)
      ..makePatches()
      ..commit('Mine', {'a.txt': _lines.replaceFirst('5', 'mine')});
    await f.open();
    Future<void> apply() async {
      await f.openPatch();
      await f.tap(find.text('As changes'));
      await f.tap(find.text('Apply'));
      await f.until(find.text('Applying a patch'));
    }

    await apply();
    await f.tap(find.text('Abort patch'));
    await f.untilGone(find.text('Applying a patch'));
    expect(f.git(['status', '--porcelain']), '');
    await apply();
    await f.tap(find.text('Use theirs'));
    await f.tap(find.text('Keep changes'));
    await f.untilGone(find.text('Applying a patch'));
    expect(f.git(['log', '--format=%s']), 'Mine\nFirst');
    expect(f.read('a.txt'), _lines.replaceFirst('5', 'five'));
  });

  testWidgets('paths stay left to right', (tester) async {
    final f = _Fixture(tester)..makePatches();
    await f.open(direction: TextDirection.rtl);
    await f.openPatch();
    final dialog = find.byType(AlertDialog);
    final path = find.descendant(of: dialog, matching: find.text('b.txt'));
    expect(Directionality.of(tester.element(path)), TextDirection.ltr);
    expect(tester.takeException(), isNull);
    await f.tap(find.text('Cancel'));
  });

  test('file names suit every system', () {
    CommitEntry commit(String summary) => CommitEntry(
          id: '1' * 40,
          summary: summary,
          author: '',
          email: '',
          time: DateTime(2024),
          parentIds: const [],
        );
    String name(String summary) => patchNameOfCommits('/r', [commit(summary)]);
    expect(name('feat(x): a <b> | "c"?*'), '0001-feat-x-a-b-c.patch');
    expect(name('رفع خطا'), '0001-رفع-خطا.patch');
    expect(name('../..'), '0001-patch.patch');
    expect(name('a' * 200).length, 63);
    final two = [commit('a'), commit('b')];
    expect(patchNameOfCommits('/x/my repo', two), 'my-repo-2-commits.patch');
    const paths = CommitPaths(staged: ['lib/a.dart'], worktree: ['lib/a.dart']);
    expect(patchNameOfChanges('/r', paths), 'a.dart.patch');
  });
}
