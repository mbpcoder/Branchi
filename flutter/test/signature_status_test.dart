import 'dart:async';
import 'dart:io';

import 'package:branchi/l10n/app_locale.dart';
import 'package:branchi/repo/commit_detail.dart';
import 'package:branchi/repo/commit_list.dart';
import 'package:branchi/repo/git_actions.dart';
import 'package:branchi/repo/git_ffi.dart';
import 'package:branchi/repo/models.dart';
import 'package:branchi/repo/signature_status.dart';
import 'package:branchi/theme/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

CommitEntry _commit(String id, {bool signed = true}) => CommitEntry(
  id: id.padRight(40, '0'),
  summary: 'Commit $id',
  author: 'Author',
  email: 'author@example.com',
  time: DateTime.utc(2026, 11, 20),
  parentIds: const [],
  signed: signed,
);

Widget _app(Widget child) => MaterialApp(
  theme: AppTheme.light(Colors.blue),
  home: Scaffold(body: child),
);

Widget _detail(
  List<CommitEntry> commits,
  Future<CommitSignature?> Function(CommitEntry commit) load,
) => _app(
  CommitDetail(
    commits: commits,
    diffFiles: const [],
    isLoading: false,
    error: null,
    selectedFilePath: null,
    filesAsTree: false,
    onSelectFile: (_) {},
    onOpenFile: (_) {},
    loadSignature: load,
  ),
);

void main() {
  const wait = Duration(milliseconds: 250);

  testWidgets('the list only says that a commit is signed', (tester) async {
    await tester.pumpWidget(
      _app(
        CommitList(
          commits: [_commit('a'), _commit('b', signed: false)],
          selectedIds: const {},
          onSelect: (_) {},
        ),
      ),
    );
    expect(find.byTooltip('Signed'), findsOneWidget);
    expect(find.textContaining('erified'), findsNothing);
  });

  testWidgets('each result looks different', (tester) async {
    const signer = 'Sara <sara@example.com>';
    final seen = <String>{};
    Future<(String, Color)> show(CommitSignature signature) async {
      await tester.pumpWidget(_detail([_commit('a')], (_) async => signature));
      expect(find.text('Checking the signature…'), findsOneWidget);
      await tester.pump(wait);
      await tester.pump();
      final text = tester
          .widgetList<Text>(
            find.descendant(
              of: find.byType(SignatureStatus),
              matching: find.byType(Text),
            ),
          )
          .toList();
      final all = [for (final t in text) t.data!].join('\n');
      expect(seen.add(all), isTrue, reason: all);
      await tester.pumpWidget(const SizedBox());
      return (all.replaceAll(RegExp('[\u2068\u2069]'), ''), text[0].style!.color!);
    }

    final green = BranchiColors.light().add;
    final (good, color) = await show(
      const CommitSignature(
        kind: 'ssh',
        state: 'good',
        signer: signer,
        key: 'SHA256:x',
      ),
    );
    expect(good, 'Good signature by $signer\nSHA256:x');
    expect(color, green);

    for (final (state, reason, text) in [
      ('untrusted', null, 'from a key you don\'t trust'),
      ('bad', null, 'Bad signature'),
      ('expired_key', null, '$signer with a key that has expired'),
      ('expired_signature', null, 'by $signer has expired'),
      ('revoked_key', null, '$signer with a revoked key'),
      ('unchecked', 'missing_key', 'doesn\'t have the public key'),
      ('unchecked', 'program_missing', 'some detail was not found'),
      ('unchecked', 'program_of_repository', 'config sets some detail'),
      ('unchecked', 'no_allowed_signers', 'doesn\'t exist: some detail'),
      ('unchecked', 'timeout', 'some detail took too long'),
      ('unchecked', 'unsupported', 'this kind of signature'),
      ('unchecked', 'failed', '\nsome detail'),
      ('something new', null, 'can\'t be checked'),
    ]) {
      final (said, color) = await show(
        CommitSignature(
          kind: 'open_pgp',
          state: state,
          signer: reason == null ? signer : null,
          reason: reason,
          detail: reason == null ? null : 'some detail',
        ),
      );
      expect(said, contains(text));
      expect(said, isNot(contains('Good')));
      expect(color, isNot(green));
    }
  });

  testWidgets('drops the result of a commit left meanwhile', (tester) async {
    final checks = <String, Completer<CommitSignature?>>{};
    Future<CommitSignature?> load(CommitEntry commit) =>
        (checks[commit.summary] = Completer()).future;
    CommitSignature by(String signer) =>
        CommitSignature(kind: 'ssh', state: 'good', signer: signer);

    await tester.pumpWidget(_detail([_commit('a')], load));
    await tester.pump(wait);
    // Clicked through: not even started.
    await tester.pumpWidget(_detail([_commit('b')], load));
    await tester.pump(const Duration(milliseconds: 50));
    await tester.pumpWidget(_detail([_commit('c')], load));
    await tester.pump(wait);
    expect(checks.keys, ['Commit a', 'Commit c']);

    checks['Commit a']!.complete(by('Ann'));
    await tester.pump();
    expect(find.text('Checking the signature…'), findsOneWidget);
    checks['Commit c']!.complete(by('Cem'));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('Cem'), findsOneWidget);
    expect(find.textContaining('Ann'), findsNothing);

    // Nothing is checked for several commits or one without a signature.
    await tester.pumpWidget(_detail([_commit('d'), _commit('e')], load));
    await tester.pumpWidget(_detail([_commit('f', signed: false)], load));
    await tester.pump(wait);
    expect(checks, hasLength(2));
    expect(find.byType(SignatureStatus), findsNothing);
  });

  testWidgets('shows what went wrong, and reads from the right', (
    tester,
  ) async {
    AppLocale.languageCode.value = 'fa';
    addTearDown(() => AppLocale.languageCode.value = 'en');
    await tester.pumpWidget(
      Directionality(
        textDirection: TextDirection.rtl,
        child: _detail([_commit('a')], (_) async => throw 'broken'),
      ),
    );
    await tester.pump(wait);
    await tester.pump();
    expect(find.text('broken'), findsOneWidget);
    expect(tester.takeException(), null);
  });

  test('the core finds and checks signatures', () async {
    final dir = await Directory.systemTemp.createTemp('signature');
    addTearDown(() => dir.delete(recursive: true));
    final repo = dir.path;
    void run(String program, List<String> args) {
      final result = Process.runSync(program, args, workingDirectory: repo);
      expect(result.exitCode, 0, reason: '${result.stderr}');
    }

    run('git', ['init', '-q']);
    File('$repo/content').writeAsStringSync('''
tree 4b825dc642cb6eb9a060e54bf8d69288fbee4904
author A <a@example.com> 1700000000 +0000
committer A <a@example.com> 1700000000 +0000
gpgsig -----BEGIN SIGNED MESSAGE-----
 abc
 -----END SIGNED MESSAGE-----

Signed
''');
    run('git', ['hash-object', '-t', 'tree', '-w', '/dev/null']);
    final id =
        (Process.runSync('git', [
                  'hash-object',
                  '-t',
                  'commit',
                  '-w',
                  'content',
                ], workingDirectory: repo).stdout
                as String)
            .trim();
    run('git', ['update-ref', 'HEAD', id]);
    final page = await GitActions.logPage(repo, limit: 5);
    expect(page.commits.single.signed, isTrue);
    final signature = (await CommitSignature.check(repo, id))!;
    expect(
      (signature.kind, signature.state, signature.reason),
      ('x509', 'unchecked', 'unsupported'),
    );
  }, skip: GitFfi.instanceOrNull == null || Platform.isWindows);
}
