import 'dart:io';

import 'package:branchi/repo/git_actions.dart';
import 'package:branchi/repo/remotes_dialog.dart';
import 'package:branchi/repo/ssh_prompt.dart';
import 'package:branchi/settings/ssh_section.dart';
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

/// A button that opens a dialog with [open].
Widget opener(Future<void> Function(BuildContext context) open) => MaterialApp(
  home: Scaffold(
    body: Builder(
      builder: (context) =>
          TextButton(onPressed: () => open(context), child: const Text('open')),
    ),
  ),
);

void main() {
  Future<String? Function()> ask(WidgetTester tester, SshPrompt prompt) async {
    String? answer = 'nothing yet';
    await tester.pumpWidget(
      opener((context) async {
        answer = await showDialog<String>(
          context: context,
          builder: (_) => SshPromptDialog(prompt: prompt),
        );
      }),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    return () => answer;
  }

  testWidgets('a passphrase is asked for hidden, and again when wrong', (
    tester,
  ) async {
    final prompt = SshPrompt.fromJson(const {
      'kind': 'passphrase',
      'text': "Enter passphrase for key '/k': ",
      'retry': true,
    });
    final answer = await ask(tester, prompt);
    expect(find.text("Enter passphrase for key '/k':"), findsOneWidget);
    expect(find.text('That was not right, try again.'), findsOneWidget);
    expect(
      tester.widget<TextField>(find.byType(TextField)).obscureText,
      isTrue,
    );
    await tester.enterText(find.byType(TextField), ' secret ');
    await tester.pump();
    await tester.tap(find.text('Connect'));
    await tester.pumpAndSettle();
    expect(answer(), ' secret ');
  });

  testWidgets('an unknown host is only trusted when the user says so', (
    tester,
  ) async {
    const prompt = SshPrompt(kind: SshPromptKind.confirm, text: 'New host');
    var answer = await ask(tester, prompt);
    expect(find.byType(TextField), findsNothing);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(answer(), isNull);

    answer = await ask(tester, prompt);
    await tester.tap(find.text('Connect'));
    await tester.pumpAndSettle();
    expect(answer(), 'yes');
  });

  testWidgets('a new key needs the same passphrase twice', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: SshKeyDialog()));
    await tester.tap(find.text('RSA 4096'));
    await tester.pump();
    expect(find.text('id_rsa'), findsOneWidget);
    await tester.enterText(find.byType(TextField).at(2), 'secret1');
    await tester.enterText(find.byType(TextField).at(3), 'secret2');
    await tester.tap(find.text('Create'));
    await tester.pump();
    expect(find.text('The passphrases are different.'), findsOneWidget);
  });

  testWidgets('git config dialog changes the key of a repository', (
    tester,
  ) async {
    final dir = Directory.systemTemp.createTempSync('branchi_ssh');
    addTearDown(() => dir.deleteSync(recursive: true));
    git(List<String> args) => Process.runSync('git', ['-C', dir.path, ...args]);
    git(['init']);
    git(['remote', 'add', 'origin', 'git@git.example:a.git']);
    final key = File('${dir.path}/key')..writeAsStringSync('');
    final result = await tester.runAsync(
      () => GitActions.setRepoSshKey(dir.path, key.path),
    );
    expect(result!.error, isNull);

    await tester.pumpWidget(
      opener((context) => showRemotesDialog(context, dir.path)),
    );
    await tester.tap(find.text('open'));
    await settle(tester);
    await tester.ensureVisible(find.text(key.path));
    await tester.tap(find.text(key.path));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Default').last);
    await tester.pumpAndSettle();
    await settle(tester);
    expect(find.text(key.path), findsNothing);
    expect(git(['config', '--local', 'core.sshCommand']).stdout, isEmpty);
  });

  testWidgets('a fetch asks for the passphrase it needs', (tester) async {
    final server = Directory.systemTemp.createTempSync('branchi_ssh_server');
    final dir = Directory.systemTemp.createTempSync('branchi_ssh');
    addTearDown(() => dir.deleteSync(recursive: true));
    addTearDown(() => server.deleteSync(recursive: true));
    git(Directory dir, List<String> args) =>
        Process.runSync('git', ['-C', dir.path, ...args]);
    git(server, ['init', '-b', 'main']);
    git(server, [
      ...['-c', 'user.name=a', '-c', 'user.email=a@example.com'],
      ...['commit', '--allow-empty', '-m', 'one'],
    ]);
    git(dir, ['init']);
    git(dir, ['remote', 'add', 'origin', 'git@git.example:${server.path}']);
    // In place of ssh: asks, then runs the command for the server here.
    git(dir, [
      'config',
      'core.sshCommand',
      r'f() { test "$("$SSH_ASKPASS" "passphrase for test: ")" = right || '
          r'return 1; for last; do :; done; eval "$last"; }; f',
    ]);

    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(navigatorKey: navigator, home: const Scaffold()),
    );
    showSshPrompts(navigator);
    GitActionResult? result;
    await tester.runAsync(() async {
      GitActions.fetch(dir.path).then((r) => result = r);
    });
    await settle(tester);
    expect(find.text('passphrase for test:'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'right');
    await tester.pump();
    await tester.tap(find.text('Connect'));
    await settle(tester);
    expect(result?.error, isNull);
    expect(result, isNotNull);
    expect(git(dir, ['rev-parse', 'origin/main']).exitCode, 0);
  }, skip: Platform.isWindows);
}
