import 'dart:io';

import 'package:branchi/repo/git_actions.dart';
import 'package:branchi/repo/models.dart';
import 'package:branchi/repo/remotes_dialog.dart';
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
  test('proxyDisplayUrl hides the user name and password', () {
    expect(proxyDisplayUrl('http://me:secret@host:8080'), 'http://host:8080');
    expect(proxyDisplayUrl('http://me:s@cret@host:8080'), 'http://host:8080');
    expect(proxyDisplayUrl('http://host:8080'), 'http://host:8080');
  });

  testWidgets('git config dialog changes the repository proxy', (tester) async {
    final dir = Directory.systemTemp.createTempSync('branchi_proxy');
    addTearDown(() => dir.deleteSync(recursive: true));
    Process.runSync('git', ['init', dir.path]);
    Future<RepoProxy> proxy() async =>
        (await tester.runAsync(() => GitActions.repoProxy(dir.path)))!;

    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => TextButton(
            onPressed: () => showRemotesDialog(context, dir.path),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await settle(tester);

    await tester.tap(find.text('Custom'));
    await tester.pump();
    await tester.enterText(find.byType(TextField), 'socks5://localhost:1080');
    await tester.pump();
    await tester.tap(find.text('Save'));
    await settle(tester);
    expect(find.textContaining('only http://'), findsOneWidget);
    expect((await proxy()).mode, RepoProxyMode.inherit);

    await tester.enterText(find.byType(TextField), 'localhost:8080');
    await tester.pump();
    await tester.tap(find.text('Save'));
    await settle(tester);
    expect((await proxy()).url, 'http://localhost:8080');
    expect(find.text('http://localhost:8080'), findsOneWidget);

    await tester.tap(find.text('None'));
    await tester.pump();
    await tester.tap(find.text('Save'));
    await settle(tester);
    expect((await proxy()).mode, RepoProxyMode.none);
  });
}
