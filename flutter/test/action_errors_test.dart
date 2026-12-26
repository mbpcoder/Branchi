import 'dart:io';

import 'package:branchi/logs/action_log.dart';
import 'package:branchi/logs/logs_panel.dart';
import 'package:branchi/repo/git_actions.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('Activity says why a fetch or push failed', (tester) async {
    final dir = Directory.systemTemp.createTempSync('branchi_errors');
    addTearDown(() => dir.deleteSync(recursive: true));
    addTearDown(ActionLog.instance.clear);
    void git(List<String> args) {
      final result = Process.runSync(
        'git',
        ['-c', 'user.name=a', '-c', 'user.email=a@b', ...args],
        workingDirectory: dir.path,
      );
      expect(result.exitCode, 0, reason: '${result.stderr}');
    }

    git(['init', '-b', 'main']);
    git(['commit', '--allow-empty', '-m', 'first']);
    // Nothing listens on port 1.
    git(['remote', 'add', 'old', 'https://me:secret@127.0.0.1:1/app.git']);
    git(['config', 'http.proxy', '']);

    await tester.runAsync(() async {
      await GitActions.fetch(dir.path);
      await GitActions.push(dir.path, 'main', remote: 'old');
    });
    final [push, fetch] = ActionLog.instance.entries;
    expect(fetch.detail, startsWith('failed to fetch remote: old: '));
    expect(fetch.detail, contains('127.0.0.1'));
    expect(push.detail, startsWith('failed to push branch: main: '));
    expect(push.detail, isNot(contains('secret')));

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Align(
            child: SizedBox(
              width: 320,
              child: LogsPanel(
                height: 300,
                onHeightChanged: (_) {},
                onHide: () {},
              ),
            ),
          ),
        ),
      ),
    );
    expect(find.text(fetch.detail!), findsOneWidget);
    expect(find.text(push.detail!), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });
}
