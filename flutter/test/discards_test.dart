import 'dart:io';

import 'package:branchi/l10n/app_locale.dart';
import 'package:branchi/l10n/translations.dart';
import 'package:branchi/repo/discards/discards.dart';
import 'package:branchi/repo/git_ffi.dart';
import 'package:branchi/repo/models.dart';
import 'package:branchi/repo/changes/discard_dialog.dart';
import 'package:branchi/repo/repo_controller.dart';
import 'package:branchi/repo/repository_view.dart';
import 'package:branchi/repo/stash/stash_view.dart';
import 'package:branchi/theme/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  final hasCore = GitFfi.instanceOrNull != null;
  late Directory dir;

  File file(String name) => File('${dir.path}/$name');

  void git(List<String> args) {
    final result = Process.runSync('git', args, workingDirectory: dir.path);
    expect(result.exitCode, 0, reason: '${result.stderr}');
  }

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    dir = Directory.systemTemp.createTempSync('discards');
    git(['init', '-q', '-b', 'main']);
    for (final (name, value) in [
      ('user.name', 'Me'),
      ('user.email', 'me@example.com'),
      ('commit.gpgsign', 'false'),
      ('core.autocrlf', 'false'),
    ]) {
      git(['config', name, value]);
    }
    file('a.txt').writeAsStringSync('one\n');
    file('b.txt').writeAsStringSync('one\n');
    git(['add', '-A']);
    git(['commit', '-qm', 'one']);
  });
  tearDown(() => dir.deleteSync(recursive: true));

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 16; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 25)),
      );
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> show(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1300, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.dark(kDefaultAccent),
      home: Scaffold(
        body: RepositoryView(
          path: dir.path,
          controller: RepoController(dir.path)..section = RepoSection.changes,
        ),
      ),
    ));
    await settle(tester);
  }

  Future<void> discardAll(WidgetTester tester) async {
    await tester.tap(find.text('Discard all'));
    await tester.pumpAndSettle();
    expect(find.textContaining('30 days'), findsOneWidget);
    await tester.tap(find.widgetWithText(FilledButton, 'Discard'));
    await tester.pump();
    await settle(tester);
  }

  testWidgets('undoes a discard from the message about it', (tester) async {
    file('a.txt').writeAsStringSync('two\n');
    file('b.txt').writeAsStringSync('two\n');
    await show(tester);
    await discardAll(tester);
    expect(file('a.txt').readAsStringSync(), 'one\n');
    expect(find.text('Files discarded: 2'), findsOneWidget);

    await tester.tap(find.text('Undo'));
    await settle(tester);
    expect(file('a.txt').readAsStringSync(), 'two\n');
    expect(file('b.txt').readAsStringSync(), 'two\n');
    expect(find.text('The discarded changes are back.'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  }, skip: !hasCore);

  testWidgets('restores one file, and asks before replacing newer changes',
      (tester) async {
    file('a.txt').writeAsStringSync('two\n');
    file('b.txt').writeAsStringSync('two\n');
    await show(tester);
    await discardAll(tester);
    file('a.txt').writeAsStringSync('newer\n');

    await tester.tap(find.byTooltip('Recent discards'));
    await settle(tester);
    expect(find.text('a.txt, b.txt'), findsOneWidget);
    expect(find.text('two', findRichText: true), findsWidgets);

    await tester.tap(find.text('b.txt').last);
    await tester.pump();
    await tester.tap(find.textContaining('Restore \u2068b.txt'));
    await settle(tester);
    expect(file('a.txt').readAsStringSync(), 'newer\n');
    expect(file('b.txt').readAsStringSync(), 'two\n');

    await tester.tap(find.text('Restore all'));
    await settle(tester);
    expect(find.text('Replace newer changes?'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await settle(tester);
    expect(file('a.txt').readAsStringSync(), 'newer\n');

    await tester.tap(find.text('Restore all'));
    await settle(tester);
    await tester.tap(find.text('Replace'));
    await settle(tester);
    expect(file('a.txt').readAsStringSync(), 'two\n');
    // What was replaced can be restored as well.
    expect(find.textContaining('Replaced by a restore'), findsWidgets);

    await tester.tap(find.widgetWithText(OutlinedButton, 'Delete'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
    await settle(tester);
    final left = await tester.runAsync(() => DiscardActions.list(dir.path));
    expect(left!, hasLength(1));
    await tester.pumpWidget(const SizedBox());
  }, skip: !hasCore);

  testWidgets('discards nothing and says why when saving fails',
      (tester) async {
    file('a.txt').writeAsStringSync('two\n');
    file('.git/branchi').writeAsStringSync('in the way');
    await show(tester);
    await discardAll(tester);
    expect(file('a.txt').readAsStringSync(), 'two\n');
    expect(find.textContaining('Nothing was discarded'), findsOneWidget);
    expect(find.text('Undo'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  }, skip: !hasCore);

  testWidgets('a single new file is named and needs no tick', (tester) async {
    List<String>? paths;
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.dark(kDefaultAccent),
      home: Builder(
        builder: (context) => TextButton(
          onPressed: () async => paths = await showDiscardDialog(context, const [
            StatusEntry(
              path: 'src/new.txt',
              staged: null,
              unstaged: FileChangeStatus.new_,
            ),
          ]),
          child: const Text('open'),
        ),
      ),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.text('src/new.txt'), findsOneWidget);
    expect(find.byType(CheckboxListTile), findsNothing);
    await tester.tap(find.widgetWithText(FilledButton, 'Discard'));
    await tester.pumpAndSettle();
    expect(paths, ['src/new.txt']);
  });

  testWidgets('the switch above the files fits in every language',
      (tester) async {
    addTearDown(() => AppLocale.languageCode.value = 'en');
    for (final code in translations.keys) {
      AppLocale.languageCode.value = code;
      await tester.pumpWidget(MaterialApp(
        theme: AppTheme.dark(kDefaultAccent),
        home: Center(
          child: SizedBox(
            width: 380,
            child: Material(
              child: ChangesSwitch(
                key: ValueKey(code),
                files: 9,
                stashes: 0,
                showStashes: false,
                onChanged: (_) {},
                onStash: () {},
                onShowDiscards: () {},
              ),
            ),
          ),
        ),
      ));
      expect(tester.takeException(), isNull, reason: code);
    }
  });
}
