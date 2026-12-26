import 'dart:io';

import 'package:branchi/repo/commit_list.dart';
import 'package:branchi/repo/repo_controller.dart';
import 'package:branchi/repo/repository_view.dart';
import 'package:branchi/theme/app_theme.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Lets the native calls (run in isolates) finish, then rebuilds.
Future<void> settle(WidgetTester tester) async {
  for (var i = 0; i < 5; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  late Directory dir;

  void git(List<String> args) {
    final result = Process.runSync('git', [
      ...['-C', dir.path, '-c', 'user.name=Sara'],
      ...['-c', 'user.email=sara@example.com', ...args],
    ]);
    expect(result.exitCode, 0, reason: '${result.stderr}');
  }

  void commit(String file, String text, String message) {
    File('${dir.path}/$file').writeAsStringSync(text);
    git(['add', '-A']);
    git(['commit', '-m', message]);
  }

  setUp(() {
    dir = Directory.systemTemp.createTempSync('branchi_file_history');
    git(['init']);
    commit('old.txt', 'one\ntwo\nthree\n', 'Add it');
    commit('other.txt', 'x', 'Unrelated');
    git(['mv', 'old.txt', 'new.txt']);
    git(['commit', '-m', 'Rename it']);
    commit('new.txt', 'one\ntwo\nfour\n', 'Change it');
  });
  tearDown(() => dir.deleteSync(recursive: true));

  Future<RepoController> open(WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final controller = RepoController(dir.path);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      controller.dispose();
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(Colors.blue),
        home: Scaffold(
          body: RepositoryView(path: dir.path, controller: controller),
        ),
      ),
    );
    await settle(tester);
    return controller;
  }

  Finder listed(String summary) => find.descendant(
    of: find.byType(CommitList),
    matching: find.text(summary),
  );

  testWidgets('lists the commits of a file, across a rename', (tester) async {
    final controller = await open(tester);
    controller.section = RepoSection.files;
    await settle(tester);
    await tester.tap(find.text('new.txt'), buttons: kSecondaryButton);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Show history'));
    await settle(tester);

    expect(controller.section, RepoSection.history);
    expect(find.text('History of new.txt'), findsOneWidget);
    expect(listed('Change it'), findsOneWidget);
    expect(listed('Rename it'), findsOneWidget);
    expect(listed('Add it'), findsOneWidget);
    expect(listed('Unrelated'), findsNothing);
    expect(find.text('four'), findsOneWidget);

    await tester.tap(listed('Rename it'));
    await settle(tester);
    expect(find.text('Renamed from old.txt'), findsOneWidget);
    expect(find.text('1 file changed'), findsOneWidget);

    // The whole commit, in the branch's history.
    await tester.tap(find.text('Show whole commit'));
    await settle(tester);
    expect(find.text('History of new.txt'), findsNothing);
    expect(listed('Unrelated'), findsOneWidget);
    expect(find.text('2 files changed'), findsOneWidget);
  });

  testWidgets('follows new commits, and closes', (tester) async {
    final controller = await open(tester);
    // The button beside the changed file.
    await tester.tap(find.byTooltip('Show history'));
    await settle(tester);
    expect(find.text('History of new.txt'), findsOneWidget);
    await tester.tap(listed('Add it'));
    await settle(tester);

    commit('new.txt', 'five', 'Change it again');
    commit('other.txt', 'y', 'Unrelated too');
    controller.refresh();
    await settle(tester);
    expect(listed('Change it again'), findsOneWidget);
    expect(listed('Unrelated too'), findsNothing);
    // Still selected.
    expect(find.text('Add it'), findsNWidgets(2));

    await tester.tap(find.byTooltip('Close'));
    await settle(tester);
    expect(find.text('History of new.txt'), findsNothing);
    expect(listed('Unrelated too'), findsOneWidget);
  });
}
