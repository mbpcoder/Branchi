import 'dart:io';

import 'package:branchi/repo/commit_actions.dart';
import 'package:branchi/repo/git_actions.dart';
import 'package:branchi/repo/git_ffi.dart';
import 'package:branchi/repo/hooks/hook_failure.dart';
import 'package:branchi/repo/merge.dart';
import 'package:branchi/repo/models.dart';
import 'package:branchi/repo/tags/tags.dart';
import 'package:branchi/settings/signing_section.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const signing = GitActionResult.failure(
    'no key',
    signing: SigningFailure(output: 'no key'),
  );
  const hook = GitActionResult.failure(
    'refused',
    hook: HookFailure(name: 'pre-commit', output: 'refused'),
  );

  /// Runs [run] with a context on screen.
  Future<void> start(
    WidgetTester tester,
    Future<void> Function(BuildContext context) run,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => run(context),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  testWidgets('goes on without hooks, then without signing', (tester) async {
    final calls = <(bool, bool)>[];
    GitActionResult? result;
    await start(tester, (context) async {
      result = await runCommit(context, (skipHooks, unsigned) async {
        calls.add((skipHooks, unsigned));
        if (!skipHooks) return hook;
        return unsigned ? const GitActionResult.success() : signing;
      });
    });
    await tester.tap(find.text('Skip hooks and continue'));
    await tester.pumpAndSettle();
    expect(find.text("Couldn't sign this"), findsOneWidget);
    expect(find.text('no key'), findsOneWidget);
    await tester.tap(find.text('Continue without signing'));
    await tester.pumpAndSettle();
    expect(result!.isSuccess, isTrue);
    expect(calls, [(false, false), (true, false), (true, true)]);
  });

  testWidgets('leaves it when the dialog is closed', (tester) async {
    var calls = 0;
    GitActionResult? result = const GitActionResult.success();
    await start(tester, (context) async {
      result = await runCommit(context, (_, _) async {
        calls++;
        return signing;
      });
    });
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect((result, calls), (null, 1));
  });

  testWidgets('tells what failed when it runs again', (tester) async {
    final failures = <SigningFailure?>[];
    MergeOutcome? outcome;
    const failure = SigningFailure(output: 'no key', rebaseStopped: true);
    await start(tester, (context) async {
      outcome = await runSigned<MergeOutcome>(context, (failed) async {
        failures.add(failed);
        if (failed == null) throw GitFfiException('x', signing: failure);
        return (result: 'committed', conflicts: const <String>[]);
      });
    });
    await tester.tap(find.text('Continue without signing'));
    await tester.pumpAndSettle();
    expect(outcome!.result, 'committed');
    expect(failures, [null, failure]);
  });

  final hasCore = GitFfi.instanceOrNull != null;

  test('commits and tags only without the signature', () async {
    final dir = await Directory.systemTemp.createTemp('signing');
    addTearDown(() => dir.delete(recursive: true));
    final repo = dir.path;
    String git(List<String> args) {
      final result = Process.runSync('git', args, workingDirectory: repo);
      expect(result.exitCode, 0, reason: '${result.stderr}');
      return (result.stdout as String).trim();
    }

    git(['init', '-q']);
    for (final (name, value) in [
      ('user.name', 'Me'),
      ('user.email', 'me@example.com'),
      ('commit.gpgsign', 'true'),
      ('tag.gpgsign', 'true'),
      ('gpg.format', 'ssh'),
      ('gpg.ssh.program', 'ssh-keygen'),
      ('user.signingkey', '$repo/nothing'),
    ]) {
      git(['config', name, value]);
    }
    File('$repo/a').writeAsStringSync('a');
    const paths = CommitPaths(staged: [], worktree: ['a']);
    final failed = await GitActions.commit(repo, 'one', paths: paths);
    expect(failed.signing!.output, contains('nothing'));
    expect(git(['status', '--porcelain']), '?? a');
    final done = await GitActions.commit(
      repo,
      'one',
      paths: paths,
      unsigned: true,
    );
    expect(done.error, null);

    final last = (await CommitActions.last(repo))!;
    final amended = await CommitActions.amend(repo, last, 'two', paths);
    expect(amended.signing, isNotNull);
    final tagged = await TagActions.create(repo, 'v1', last.id, 'One');
    expect(tagged.signing, isNotNull);
    expect(git(['tag']), '');
    await TagActions.create(repo, 'v1', last.id, 'One', unsigned: true);
    expect(git(['tag']), 'v1');
    expect(git(['cat-file', '-p', 'HEAD']), isNot(contains('gpgsig')));
  }, skip: !hasCore);

  testWidgets('shows the settings', (tester) async {
    tester.view.physicalSize = const Size(900, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      const MaterialApp(home: Scaffold(body: SigningSection())),
    );
    for (var i = 0; i < 8; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 100)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('Sign commits'), findsOneWidget);
    expect(find.text('Sign tags'), findsOneWidget);
    expect(find.text('GPG'), findsOneWidget);
    expect(tester.takeException(), null);
  }, skip: !hasCore);
}
