import 'dart:io';

import 'package:branchi/repo/file_history_dialog.dart';
import 'package:branchi/theme/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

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
  final opened = <String>[];

  setUp(() {
    opened.clear();
    dir = Directory.systemTemp.createTempSync('branchi_file_history');
    git(List<String> args) {
      final result = Process.runSync('git', [
        ...['-C', dir.path, '-c', 'user.name=Sara'],
        ...['-c', 'user.email=sara@example.com', ...args],
      ]);
      expect(result.exitCode, 0, reason: '${result.stderr}');
    }

    commit(String file, String text, String message) {
      File('${dir.path}/$file').writeAsStringSync(text);
      git(['add', '-A']);
      git(['commit', '-m', message]);
    }

    git(['init']);
    commit('old.txt', 'one\ntwo\nthree\n', 'Add it');
    commit('other.txt', 'x', 'Unrelated');
    git(['mv', 'old.txt', 'new.txt']);
    git(['commit', '-m', 'Rename it']);
    commit('new.txt', 'one\ntwo\nfour\n', 'Change it');
  });
  tearDown(() => dir.deleteSync(recursive: true));

  Future<void> open(WidgetTester tester, String file) async {
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(Colors.blue),
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => showFileHistory(
              context,
              dir.path,
              file,
              onOpenCommit: (commit) => opened.add(commit.summary),
              onOpenFile: () => opened.add(file),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await settle(tester);
  }

  testWidgets('lists the commits of a file, across a rename', (tester) async {
    await open(tester, 'new.txt');
    // In the list, and as the header of the selected commit.
    expect(find.text('Change it'), findsNWidgets(2));
    expect(find.text('Rename it'), findsOneWidget);
    expect(find.text('Add it'), findsOneWidget);
    expect(find.text('Unrelated'), findsNothing);
    expect(find.text('four'), findsOneWidget);
    expect(find.text('1 file changed'), findsOneWidget);

    await tester.tap(find.text('Rename it'));
    await settle(tester);
    expect(find.text('Renamed from old.txt'), findsOneWidget);

    await tester.tap(find.text('Add it'));
    await settle(tester);
    expect(find.text('old.txt'), findsOneWidget);
    await tester.tap(find.text('Show in History'));
    await tester.pumpAndSettle();
    expect(opened, ['Add it']);
    expect(find.byType(Dialog), findsNothing);
  });

  testWidgets('says so when no commit has the file', (tester) async {
    await open(tester, 'missing.txt');
    expect(find.text('No commit has changed this file yet.'), findsOneWidget);
  });
}
