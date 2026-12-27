import 'dart:convert';
import 'dart:io';

import 'package:branchi/repo/changes/commit_helpers.dart';
import 'package:branchi/repo/changes/commit_message.dart';
import 'package:branchi/repo/git_ffi.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// [text] with the cursor at `|`.
TextEditingValue _at(String text) => TextEditingValue(
      text: text.replaceFirst('|', ''),
      selection: TextSelection.collapsed(offset: text.indexOf('|')),
    );

String _show(TextEditingValue v) =>
    v.text.replaceRange(v.selection.start, v.selection.end, '|');

String _add(String text, CoAuthor author) =>
    CommitTrailers.add(TextEditingValue(text: text), author).text;

String _remove(String text, CoAuthor author) =>
    CommitTrailers.remove(TextEditingValue(text: text), author).text;

/// What git reads from a commit message.
Future<List<String>> _parse(String message) async {
  final git = await Process.start(
    'git',
    ['interpret-trailers', '--parse', '--no-divider'],
  );
  git.stdin.add(utf8.encode('$message\n'));
  await git.stdin.close();
  final out = await git.stdout.transform(utf8.decoder).join();
  expect(await git.exitCode, 0);
  return const LineSplitter().convert(out);
}

final _sara = CoAuthor('Sara', 'sara@example.com');
final _ali = CoAuthor('Ali Åström', 'ali@example.com');
const _saraLine = 'Co-authored-by: Sara <sara@example.com>';
const _aliLine = 'Co-authored-by: Ali Åström <ali@example.com>';

void main() {
  group('CommitPrefix', () {
    test('reads one typed by hand', () {
      String? of(String summary) => CommitPrefix.of(summary)?.label;
      expect(of('feat: x'), 'feat');
      expect(of('Fix(UI)!: x'), 'fix(UI)!');
      expect(of('docs:x'), 'docs');
      expect(of('feat(): x'), 'feat');
      expect(of('feat'), isNull);
      expect(of('feature: x'), isNull);
      expect(of('README: fix: x'), isNull);
      expect(of('fix the parser: again'), isNull);
    });

    test('is added, replaced and removed around the cursor', () {
      String apply(String text, CommitPrefix? prefix) =>
          _show(CommitPrefix.apply(_at(text), prefix));
      const feat = CommitPrefix('feat', scope: 'ui', breaking: true);
      expect(apply('Add |it', feat), 'feat(ui)!: Add |it');
      expect(apply('|', feat), 'feat(ui)!: |');
      expect(apply('|Add', feat), 'feat(ui)!: |Add');
      expect(apply('fix: Add |it', feat), 'feat(ui)!: Add |it');
      expect(apply('fi|x: Add', feat), 'feat(ui)!: |Add');
      expect(apply('feat(ui)!: Add| it', null), 'Add| it');
      expect(apply('Add| it', null), 'Add| it');
      expect(
        apply('README: x|', const CommitPrefix('docs')),
        'docs: README: x|',
      );
    });

    test('goes to the end of a field that had no cursor', () {
      final value = CommitPrefix.apply(
        const TextEditingValue(text: 'Add it'),
        const CommitPrefix('feat'),
      );
      expect(_show(value), 'feat: Add it|');
    });
  });

  group('CoAuthor', () {
    test('is read from Name <email>', () {
      expect(CoAuthor.parse(' Sara B  < sara@example.com> ')!.trailer,
          'Co-authored-by: Sara B <sara@example.com>');
      for (final bad in [
        '',
        'Sara',
        'sara@example.com',
        '<sara@example.com>',
        'Sara <sara>',
        'Sara <a@b> <c@d>',
        'Sara <a@b> x',
      ]) {
        expect(CoAuthor.parse(bad), isNull, reason: bad);
      }
    });

    test('can not add other trailers', () async {
      for (final author in [
        CoAuthor('Eve\nSigned-off-by: Boss <boss@example.com>', 'e@x.org'),
        CoAuthor('Eve\r\n\r\nFixes: #1', 'e@x.org'),
        CoAuthor('Eve\u2028Fixes: #1\u0085\u0000', 'e@x.org'),
        CoAuthor('Eve <boss@example.com>', 'e@x.org'),
        CoAuthor('Eve', 'e@x.org>\nFixes: #1 <'),
      ]) {
        expect('\n'.allMatches(author.trailer), isEmpty);
        expect('<'.allMatches(author.trailer), hasLength(1));
        expect('>'.allMatches(author.trailer), hasLength(1));
        final parsed = await _parse('S\n\n${_add('', author)}');
        expect(parsed, [author.trailer]);
      }
    });
  });

  group('CommitTrailers', () {
    test('are read by git as they were added', () async {
      final cases = {
        // What was there: the trailers git should find besides the new ones.
        '': <String>[],
        'Why.': <String>[],
        'Why.\n\n\n': <String>[],
        'Note this:\nit is no trailer': <String>[],
        'Why.\n\nSigned-off-by: Me <me@example.com>': [
          'Signed-off-by: Me <me@example.com>',
        ],
        'Signed-off-by: Me <me@example.com>\n': [
          'Signed-off-by: Me <me@example.com>',
        ],
        'Why.\n\nSee: a\n  b\n\n# Conflicts:\n#\ta.txt': ['See: a b'],
        // Git's own trailers may have some prose between them.
        'Why.\n\nSome prose\nSigned-off-by: Me <me@example.com>': [
          'Signed-off-by: Me <me@example.com>',
        ],
        'Why.\n\n1\n2\n3\n4\nSigned-off-by: Me <me@example.com>': <String>[],
        'Why.\n\nSome prose\nSee: x': <String>[],
        '#12 is fixed': <String>[],
        'Why.\r\n\r\nSee: x': ['See: x'],
      };
      for (final MapEntry(key: before, value: there) in cases.entries) {
        final text = _add(_add(_add(before, _sara), _ali), _sara);
        expect(await _parse('Summary\n\n${text.trim()}'),
            [...there, _saraLine, _aliLine],
            reason: before);
        expect(
          CommitTrailers.of(text).coAuthors.map((a) => a.trailer),
          [_saraLine, _aliLine],
        );
        expect(_remove(_remove(text, _ali), _sara).trim(), before.trim());
      }
    });

    test('that exist are recognized, in any case, and not repeated', () {
      const text = 'Why.\n\nco-Authored-By : S <SARA@example.com>\n'
          'Co-authored-by: Ali\n  <ali@example.com>\nSee: x';
      expect(
        CommitTrailers.of(text).coAuthors.map((a) => a.key),
        ['sara@example.com', 'ali@example.com'],
      );
      expect(_add(text, _sara), text);
      expect(_remove(text, _ali),
          'Why.\n\nco-Authored-By : S <SARA@example.com>\nSee: x');
      expect(_remove(text, _sara),
          'Why.\n\nCo-authored-by: Ali\n  <ali@example.com>\nSee: x');
      expect(_remove('$_saraLine\n$_saraLine', _sara), '');
    });

    test('leave the cursor where it was', () {
      expect(_show(CommitTrailers.add(_at('Why|'), _sara)),
          'Why|\n\n$_saraLine');
      expect(_show(CommitTrailers.add(_at('|'), _sara)), '|\n\n$_saraLine');
      expect(_show(CommitTrailers.remove(_at('W|hy\n\n$_saraLine'), _sara)),
          'W|hy');
      expect(_show(CommitTrailers.remove(_at('Why\n\n$_saraLine|'), _sara)),
          'Why|');
    });

    test('tell whether there is other text', () {
      expect(CommitTrailers.of('\n\n$_saraLine').isOnlyCoAuthors, isTrue);
      expect(CommitTrailers.of('').isOnlyCoAuthors, isFalse);
      expect(CommitTrailers.of('See: x\n$_saraLine').isOnlyCoAuthors, isFalse);
      expect(CommitTrailers.of('x\n\n$_saraLine').isOnlyCoAuthors, isFalse);
    });
  });

  test('suggestions come from the repository', () async {
    final dir = Directory.systemTemp.createTempSync('branchi_suggestions');
    addTearDown(() => dir.deleteSync(recursive: true));
    void git(List<String> args) {
      final result = Process.runSync('git', args, workingDirectory: dir.path);
      expect(result.exitCode, 0, reason: '${result.stderr}');
    }

    git(['init', '-q']);
    git(['config', 'user.name', 'Me']);
    git(['config', 'user.email', 'me@example.com']);
    git(['config', 'commit.gpgsign', 'false']);
    expect((await CommitSuggestions.load(dir.path)).people, isEmpty);
    for (final (author, message) in [
      ('Sara <sara@example.com>', 'feat(ui): a'),
      ('Me <me@example.com>', 'b'),
      ('Ali Åström <ali@example.com>', 'c'),
    ]) {
      git(['commit', '-q', '--allow-empty', '--author=$author', '-m', message]);
    }
    final found = await CommitSuggestions.load(dir.path);
    expect(found.people.map((p) => p.trailer), [_aliLine, _saraLine]);
    expect(found.scopes, ['ui']);
  }, skip: GitFfi.instanceOrNull == null ? 'native library not built' : false);
}
