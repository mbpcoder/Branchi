import 'dart:io';

import 'package:branchi/repo/branch_base_prefs.dart';
import 'package:branchi/repo/choose_remote.dart';
import 'package:branchi/repo/git_actions.dart';
import 'package:branchi/repo/models.dart';
import 'package:branchi/repo/remotes_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  late Directory dir;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    dir = Directory.systemTemp.createTempSync('branchi_remotes');
    Process.runSync('git', ['init', dir.path]);
    Process.runSync(
      'git',
      ['remote', 'add', 'origin', 'https://example.com/a.git'],
      workingDirectory: dir.path,
    );
  });
  tearDown(() => dir.deleteSync(recursive: true));

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 5; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pump(const Duration(milliseconds: 300));
    }
  }

  Future<void> open(
    WidgetTester tester,
    void Function(BuildContext context) onOpen,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => onOpen(context),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await settle(tester);
  }

  testWidgets('editing a remote can change its name and URL', (tester) async {
    await tester.runAsync(() => BranchBasePrefs.save(dir.path, 'origin/main'));
    var changes = 0;
    await open(
      tester,
      (context) => showRemotesDialog(
        context,
        dir.path,
        onChanged: () => changes++,
      ),
    );

    await tester.tap(find.byTooltip('Edit remote'));
    await settle(tester);
    await tester.enterText(
      find.widgetWithText(TextFormField, 'origin'),
      'upstream',
    );
    await tester.enterText(
      find.widgetWithText(TextFormField, 'https://example.com/a.git'),
      'https://example.com/b.git',
    );
    await tester.tap(
      find.descendant(
        of: find.byType(AlertDialog).last,
        matching: find.text('Save'),
      ),
    );
    await settle(tester);

    final remotes =
        (await tester.runAsync(() => GitActions.remotes(dir.path)))!;
    expect(remotes.single.name, 'upstream');
    expect(remotes.single.url, 'https://example.com/b.git');
    expect(changes, 1);
    final base = await tester.runAsync(() => BranchBasePrefs.load(dir.path));
    expect(base, 'upstream/main');
  });

  testWidgets('"Push to…" asks for the remote of a tracked branch', (
    tester,
  ) async {
    Process.runSync(
      'git',
      ['remote', 'add', 'backup', 'https://example.com/b.git'],
      workingDirectory: dir.path,
    );
    const branch = BranchEntry(
      name: 'main',
      isHead: true,
      isRemote: false,
    );
    final pushedTo = <String?>[];
    Future<GitActionResult> push(String? remote, bool skipHooks) async {
      pushedTo.add(remote);
      return const GitActionResult.success();
    }

    await open(
      tester,
      (context) =>
          pushBranch(context, dir.path, branch, push, chooseTarget: true),
    );
    await tester.tap(find.text('backup'));
    await settle(tester);
    expect(pushedTo, ['backup']);

    // An ordinary push doesn't ask.
    await open(
      tester,
      (context) => pushBranch(context, dir.path, branch, push),
    );
    expect(pushedTo, ['backup', null]);
  });
}
