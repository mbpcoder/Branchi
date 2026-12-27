import 'package:branchi/repo/changes/parsed_diff.dart';
import 'package:branchi/repo/changes/word_diff.dart';
import 'package:flutter_test/flutter_test.dart';

/// "old|new" for each pair of the lines in [patch], without its header.
List<String> _pairs(String patch) => [
      for (final pair in ParsedDiff.parse('@@ -1,9 +1,9 @@\n$patch')
          .hunks
          .single
          .pairs)
        '${pair.old?.text ?? ''}|${pair.now?.text ?? ''}',
    ];

/// What [wordChanges] marks in both lines.
List<List<String>> _changed(String old, String now) {
  final changes = wordChanges(old, now);
  return [
    [for (final range in changes.old) range.textInside(old)],
    [for (final range in changes.now) range.textInside(now)],
  ];
}

void main() {
  group('parsing', () {
    test('numbers both sides', () {
      final lines = ParsedDiff.parse(
        'diff --git a/a b/a\n--- a/a\n+++ b/a\n'
        '@@ -5,3 +8,3 @@ here\n a\n-b\n+c\n d\n\\ No newline at end of file\n',
      ).hunks.single.lines;
      expect(
        [for (final l in lines) (l.kind.name, l.oldNumber, l.number)],
        [
          ('context', 5, 8),
          ('del', null, 6),
          ('add', null, 9),
          ('context', 7, 10),
          ('note', null, null),
        ],
      );
    });

    test('takes bare lines without a header', () {
      final diff = ParsedDiff.parse('+a\n b\n-c\n');
      expect(diff.hunks.single.header, '');
      expect(
        diff.hunks.single.lines.map((l) => l.number),
        [null, null, null],
      );
      expect((diff.additions, diff.deletions), (1, 1));
    });

    test('has nothing to show for an empty or binary patch', () {
      expect(ParsedDiff.parse('').hunks, isEmpty);
      expect(
        ParsedDiff.parse('diff --git a/a b/a\nBinary files differ\n').isBinary,
        isTrue,
      );
    });
  });

  group('pairing', () {
    test('context is on both sides, replaced lines are in order', () {
      expect(_pairs(' a\n-b\n-c\n+d\n+e\n f\n'), ['a|a', 'b|d', 'c|e', 'f|f']);
    });

    test('lines without a counterpart leave the other side empty', () {
      expect(_pairs(' a\n+b\n+c\n d\n-e\n'), ['a|a', '|b', '|c', 'd|d', 'e|']);
    });

    test('a line finds its changed version among new ones', () {
      expect(
        _pairs('-return a + b;\n+// Adds them.\n+// Both.\n+return a + c;\n'),
        ['|// Adds them.', '|// Both.', 'return a + b;|return a + c;'],
      );
      expect(
        _pairs('-one gone\n-call(first, x);\n+call(first, y);\n'),
        ['one gone|', 'call(first, x);|call(first, y);'],
      );
    });

    test('changes that follow each other stay apart', () {
      expect(_pairs('-a\n+b\n-c\n+d\n'), ['a|b', 'c|d']);
    });

    test('notes stay with the side they are about', () {
      const note = r'\ No newline at end of file';
      expect(_pairs('-end\n$note\n+end\n'), ['end|end', '$note|']);
      expect(_pairs(' end\n$note\n'), ['end|end', '$note|$note']);
    });

    test('keeps every line, in order, and is quick for large rewrites', () {
      final patch = StringBuffer();
      for (var i = 0; i < 20000; i++) {
        patch.writeln('-old line number $i of many');
      }
      for (var i = 0; i < 20001; i++) {
        patch.writeln('+new line number $i of many');
      }
      final watch = Stopwatch()..start();
      final pairs = _pairs('$patch');
      expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
      expect(pairs.length, 20001);
      expect(pairs.first,
          'old line number 0 of many|new line number 0 of many');
      expect(pairs.last, '|new line number 20000 of many');
    });
  });

  group('changed words', () {
    test('are the ones that differ', () {
      expect(
        _changed('final count = list.length;', 'final total = list.length;'),
        [['count'], ['total']],
      );
      expect(_changed('call(a, b)', 'call(a, x, b)'), [<String>[], ['x, ']]);
    });

    test('next to each other are one', () {
      expect(
        _changed(
          'the quick brown fox jumps over it',
          'the slow red fox jumps over it',
        ),
        [['quick brown'], ['slow red']],
      );
    });

    test('can be spaces', () {
      expect(_changed('  return a;', '    return a;'), [['  '], ['    ']]);
    });

    test('are left out of equal, very different and very long lines', () {
      const none = [<String>[], <String>[]];
      expect(_changed('same', 'same'), none);
      expect(_changed('', 'something'), none);
      expect(_changed('import a;', 'the end of it all'), none);
      final long = 'word ' * 300;
      expect(_changed('${long}a', '${long}b'), none);
      final many = [for (var i = 0; i < 400; i++) i % 7].join(' ');
      final other = [for (var i = 0; i < 400; i++) i * 3 % 8].join(' ');
      expect(_changed(many, other), none);
    });

    test('go by character in Chinese, by word in Arabic and Russian', () {
      expect(_changed('我喜欢红色的花', '我喜欢蓝色的花'), [['红'], ['蓝']]);
      expect(
        _changed('هذا كتاب جديد هنا', 'هذا قلم جديد هنا'),
        [['كتاب'], ['قلم']],
      );
      expect(_changed('это старый дом', 'это новый дом'), [['старый'], ['новый']]);
    });

    test('never split a character', () {
      const line = 'a👩‍👩‍👧 e\u0301 🇫🇷🇩🇪 👍🏽x';
      final tokens = diffTokens(line);
      expect(tokens.join(), line);
      expect(tokens, containsAll(['👩‍👩‍👧', 'e\u0301', '🇫🇷', '🇩🇪', '👍🏽']));
    });

    test('are found through the hunk, on both sides', () {
      final hunk =
          ParsedDiff.parse('@@ -1 +1 @@\n-let a = 1;\n+let a = 2;\n b\n')
              .hunks
              .single;
      final [old, now, context] = hunk.lines;
      expect(hunk.changedWords(now).single.textInside(now.text), '2');
      expect(hunk.changedWords(old).single.textInside(old.text), '1');
      expect(hunk.changedWords(context), isEmpty);
    });
  });
}
