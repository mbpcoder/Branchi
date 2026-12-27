import 'dart:math' as math;

import 'package:flutter/painting.dart' show TextRange;

import 'code_width.dart';
import 'word_diff.dart';

/// [note] is git's "\ No newline at end of file", about the line before it.
enum DiffLineKind { context, add, del, note }

class DiffLine {
  const DiffLine(this.kind, this.number, this.text, {this.oldNumber});

  final DiffLineKind kind;

  /// New-side line number for context/added lines, old-side for deletions.
  final int? number;

  /// Old-side line number for context lines.
  final int? oldNumber;
  final String text;

  bool get isChange => kind == DiffLineKind.add || kind == DiffLineKind.del;
}

/// What the two sides show next to each other: the same line, a line and
/// what became of it, or a line that the other side doesn't have.
typedef DiffPair = ({DiffLine? old, DiffLine? now});

class DiffHunk {
  DiffHunk(this.header);

  /// Empty when the patch came without any.
  final String header;
  final List<DiffLine> lines = [];

  Iterable<DiffLine> get changedLines => lines.where((line) => line.isChange);

  /// The lines side by side; made when first asked for.
  late final List<DiffPair> pairs = pairLines(lines);

  /// Of the changed lines that have something next to them.
  late final Map<DiffLine, DiffPair> _pairOf = {
    for (final pair in pairs)
      if (pair.old != null && pair.now != null && pair.old != pair.now) ...{
        pair.old!: pair,
        pair.now!: pair,
      },
  };

  final Map<DiffLine, List<TextRange>> _changedWords = {};

  /// The parts of a changed [line] that differ from what it was or became.
  /// Worked out when the line is first shown.
  List<TextRange> changedWords(DiffLine line) {
    if (!line.isChange) return const [];
    final known = _changedWords[line];
    if (known != null) return known;
    final pair = _pairOf[line];
    if (pair == null) return const [];
    final changes = wordChanges(pair.old!.text, pair.now!.text);
    _changedWords[pair.old!] = changes.old;
    _changedWords[pair.now!] = changes.now;
    return _changedWords[line]!;
  }
}

/// Puts the lines of a hunk side by side. Where lines were replaced by as
/// many others, they pair up in order; otherwise similar ones do, and the
/// lines between those in order.
List<DiffPair> pairLines(List<DiffLine> lines) {
  final pairs = <DiffPair>[];
  final old = <DiffLine>[];
  final now = <DiffLine>[];
  // Comparing all lines with each other is slow, so a hunk only gets so much.
  var budget = 5000;

  void zip(int oldStart, int oldEnd, int nowStart, int nowEnd) {
    final count = math.max(oldEnd - oldStart, nowEnd - nowStart);
    for (var i = 0; i < count; i++) {
      pairs.add((
        old: oldStart + i < oldEnd ? old[oldStart + i] : null,
        now: nowStart + i < nowEnd ? now[nowStart + i] : null,
      ));
    }
  }

  void flush() {
    final work = old.length * now.length;
    var (i, j) = (0, 0);
    if (old.length != now.length && work > 0 && work <= math.min(budget, 900)) {
      budget -= work;
      for (final (a, b) in _similarLines(old, now)) {
        zip(i, a, j, b);
        pairs.add((old: old[a], now: now[b]));
        (i, j) = (a + 1, b + 1);
      }
    }
    zip(i, old.length, j, now.length);
    old.clear();
    now.clear();
  }

  DiffLineKind? last;
  for (final line in lines) {
    // A note goes with the line before it.
    final kind = line.kind == DiffLineKind.note ? last : line.kind;
    switch (kind) {
      case DiffLineKind.del:
        // Another change right after the last one.
        if (last == DiffLineKind.add) flush();
        old.add(line);
      case DiffLineKind.add:
        now.add(line);
      case _:
        flush();
        pairs.add((old: line, now: line));
    }
    last = kind;
  }
  flush();
  return pairs;
}

/// Pairs of similar lines, in order, by index; the best way to match them.
List<(int, int)> _similarLines(List<DiffLine> old, List<DiffLine> now) {
  List<String> tokens(DiffLine line) => line.text.length > maxWordDiffLength
      ? [line.text]
      : diffTokens(line.text);
  final oldTokens = [for (final line in old) tokens(line)];
  final nowTokens = [for (final line in now) tokens(line)];
  final similarity = [
    for (final a in oldTokens)
      [for (final b in nowTokens) lineSimilarity(a, b)],
  ];
  final best = List.generate(
    old.length + 1,
    (_) => List.filled(now.length + 1, 0.0),
  );
  bool matches(int i, int j) =>
      similarity[i][j] >= 0.5 &&
      best[i][j] == best[i + 1][j + 1] + similarity[i][j];
  for (var i = old.length - 1; i >= 0; i--) {
    for (var j = now.length - 1; j >= 0; j--) {
      best[i][j] = math.max(best[i + 1][j], best[i][j + 1]);
      if (similarity[i][j] >= 0.5) {
        best[i][j] =
            math.max(best[i][j], best[i + 1][j + 1] + similarity[i][j]);
      }
    }
  }
  final result = <(int, int)>[];
  for (var i = 0, j = 0; i < old.length && j < now.length;) {
    if (matches(i, j)) {
      result.add((i++, j++));
    } else if (best[i][j] == best[i + 1][j]) {
      i++;
    } else {
      j++;
    }
  }
  return result;
}

/// A unified diff (`git diff` style patch) parsed into hunks.
class ParsedDiff {
  ParsedDiff._(this.hunks, this.additions, this.deletions, this.isBinary) {
    for (final hunk in hunks) {
      headerColumns = math.max(headerColumns, codeColumns(hunk.header));
      for (final line in hunk.lines) {
        lineColumns = math.max(lineColumns, codeColumns(line.text));
        lastNumber = math.max(lastNumber, line.number ?? 0);
        lastNumber = math.max(lastNumber, line.oldNumber ?? 0);
      }
    }
  }

  factory ParsedDiff.parse(String patch) {
    final hunks = <DiffHunk>[];
    var additions = 0;
    var deletions = 0;
    var isBinary = false;
    DiffHunk? current;
    // Bare lines without a header have no numbers.
    final isBare = patch.startsWith(RegExp('[-+ ]'));
    if (isBare) hunks.add(current = DiffHunk(''));
    int? number(int n) => isBare ? null : n;
    var oldN = 0;
    var newN = 0;
    final header = RegExp(r'^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@');

    for (final raw in patch.split('\n')) {
      final line = raw.endsWith('\r') ? raw.substring(0, raw.length - 1) : raw;
      final match = header.firstMatch(line);
      if (match != null) {
        oldN = int.parse(match.group(1)!);
        newN = int.parse(match.group(2)!);
        current = DiffHunk(line);
        hunks.add(current);
        continue;
      }
      if (current == null) {
        if (line.startsWith('Binary files') || line.startsWith('GIT binary')) {
          isBinary = true;
        }
        continue;
      }
      if (line.startsWith('+')) {
        current.lines.add(
          DiffLine(DiffLineKind.add, number(newN++), line.substring(1)),
        );
        additions++;
      } else if (line.startsWith('-')) {
        current.lines.add(
          DiffLine(DiffLineKind.del, number(oldN++), line.substring(1)),
        );
        deletions++;
      } else if (line.startsWith(' ')) {
        current.lines.add(DiffLine(
          DiffLineKind.context,
          number(newN++),
          line.substring(1),
          oldNumber: number(oldN++),
        ));
      } else if (line.startsWith(r'\')) {
        current.lines.add(DiffLine(DiffLineKind.note, null, line));
      } else if (line.startsWith('diff --git')) {
        // Start of another file's patch: stop attaching lines to this hunk.
        current = null;
      }
    }
    return ParsedDiff._(hunks, additions, deletions, isBinary);
  }

  final List<DiffHunk> hunks;
  final int additions;
  final int deletions;
  final bool isBinary;

  /// Room for the longest line and header, in characters of a monospaced font.
  int lineColumns = 0;
  int headerColumns = 0;

  /// The highest line number.
  int lastNumber = 0;
}
