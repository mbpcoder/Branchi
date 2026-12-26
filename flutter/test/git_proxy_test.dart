import 'dart:io';

import 'package:branchi/repo/git_actions.dart';
import 'package:branchi/repo/models.dart';
import 'package:branchi/repo/remotes_dialog.dart';
import 'package:branchi/repo/repo_proxy_form.dart';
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
    await tester.enterText(find.byType(TextField), 'socks4://localhost:1080');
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

  testWidgets('one remote gets a proxy of its own', (tester) async {
    final dir = Directory.systemTemp.createTempSync('branchi_proxy');
    addTearDown(() => dir.deleteSync(recursive: true));
    git(List<String> args) => Process.runSync('git', ['-C', dir.path, ...args]);
    git(['init']);
    git(['remote', 'add', 'origin', 'https://git.example/a.git']);
    git(['remote', 'add', 'old', 'https://old.example/a.git']);
    git(['remote', 'add', 'ssh', 'git@git.example:a.git']);
    config(String key) =>
        (git(['config', '--local', key]).stdout as String).trim();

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
    await settle(tester);
    final form = find.byType(RepoProxyForm);
    inForm(Finder finder) => find.descendant(of: form, matching: finder);

    await tester.ensureVisible(inForm(find.text('Save')));
    await tester.tap(inForm(find.text('All remotes')));
    await tester.pumpAndSettle();
    // The dialog lists it, the menu doesn't.
    expect(find.text('ssh'), findsOneWidget);
    await tester.tap(find.text('old').last);
    await tester.pumpAndSettle();
    await tester.tap(inForm(find.text('Custom')));
    await tester.pump();
    await tester.enterText(
      inForm(find.byType(TextField)),
      'socks5://127.0.0.1:1080',
    );
    await tester.pump();
    await tester.ensureVisible(inForm(find.text('Save')));
    await tester.tap(inForm(find.text('Save')));
    await settle(tester);

    expect(config('remote.old.proxy'), 'socks5://127.0.0.1:1080');
    expect(config('http.proxy'), isEmpty);
    expect(
      inForm(find.text('old · socks5://127.0.0.1:1080')),
      findsOneWidget,
    );
  });
}
