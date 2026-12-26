import 'dart:io';

import 'package:branchi/repo/git_actions.dart';
import 'package:branchi/repo/models.dart';
import 'package:branchi/repo/remotes_dialog.dart';
import 'package:branchi/settings/credentials_section.dart';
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

Finder field(String label) => find.descendant(
  of: find
      .ancestor(of: find.text(label), matching: find.byType(Column))
      .first,
  matching: find.byType(TextField),
);

void main() {
  test('only one sign-in method has a button', () {
    expect(SignInMethod.of(''), SignInMethod.ask);
    expect(SignInMethod.of('pat'), SignInMethod.token);
    expect(SignInMethod.of('browser,pat'), isNull);
  });

  testWidgets('a self-hosted GitLab asks for its OAuth application', (
    tester,
  ) async {
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: CredentialHostDialog())),
    );
    await tester.enterText(field('Host'), 'git.example.com');
    await tester.pump();
    expect(find.text('Application ID'), findsOneWidget);
    await tester.tap(find.text('Save'));
    await tester.pump();
    expect(
      find.text('Browser login needs the application ID.'),
      findsOneWidget,
    );

    await tester.enterText(field('Host'), 'gitlab.com');
    await tester.pump();
    expect(find.text('Application ID'), findsNothing);

    await tester.enterText(field('Host'), 'gitlab.com.example');
    await tester.pump();
    expect(find.text('Application ID'), findsOneWidget);
    await tester.tap(find.text('Token'));
    await tester.pump();
    expect(find.text('Application ID'), findsNothing);
    await tester.tap(find.text('Browser'));
    await tester.tap(find.text('GitHub'));
    await tester.pump();
    expect(find.text('Application ID'), findsNothing);
  });

  testWidgets('git config dialog changes the repository account', (
    tester,
  ) async {
    final dir = Directory.systemTemp.createTempSync('branchi_accounts');
    addTearDown(() => dir.deleteSync(recursive: true));
    git(List<String> args) => Process.runSync('git', ['-C', dir.path, ...args]);
    git(['init']);
    git(['remote', 'add', 'origin', 'https://git.example/a.git']);
    git(['remote', 'add', 'other', 'https://me@other.example/a.git']);
    Future<Map<String, String?>> accounts() async => {
      for (final a
          in (await tester.runAsync(() => GitActions.repoAccounts(dir.path)))!)
        a.host: a.account,
    };

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showRemotesDialog(context, dir.path),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await settle(tester);
    expect(find.text('me'), findsOneWidget);
    expect(find.text("Set in the remote's URL."), findsOneWidget);

    final account = find.byType(TextField).first;
    await tester.ensureVisible(account);
    await tester.enterText(account, 'bad/name');
    await tester.pump();
    await tester.tap(find.text('Save').first);
    await settle(tester);
    expect(find.text('invalid user name'), findsOneWidget);

    await tester.enterText(account, 'alice');
    await tester.pump();
    await tester.tap(find.text('Save').first);
    await settle(tester);
    expect(await accounts(), {'git.example': 'alice', 'other.example': null});

    await tester.enterText(account, '');
    await tester.pump();
    await tester.tap(find.text('Save').first);
    await settle(tester);
    expect(await accounts(), {'git.example': null, 'other.example': null});
  });
}
