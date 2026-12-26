import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/painting.dart' show TextRange;

/// Longer lines aren't compared by word: it would be slow, and there is
/// little to see in them.
const int maxWordDiffLength = 1000;

/// The most work one pair of lines is worth, in pairs of words.
const int _maxCells = 60000;

/// Lines with less in common than this are different lines, not a changed
/// one, and highlighting nearly all of it would say nothing.
const double _minSimilarity = 0.35;

const String _cjk =
    r'\p{Script=Han}\p{Script=Hiragana}\p{Script=Katakana}';

/// Spaces, words, and all else one character at a time. Chinese and Japanese
/// have no spaces between words, so they go by character too. Accents and
/// joined emoji stay with the character they belong to.
final RegExp _token = RegExp(
  r'\s+'
  '|[$_cjk]\\p{M}*'
  '|(?:(?![$_cjk])[\\p{L}\\p{N}\\p{M}_\\u200c\\u200d])+'
  r'|\p{Regional_Indicator}{2}'
  r'|.(?:[\p{M}\p{Emoji_Modifier}]|\u200d.)*',
  unicode: true,
  dotAll: true,
);

/// The words, spaces and signs of [line], which together are all of it.
List<String> diffTokens(String line) =>
    [for (final match in _token.allMatches(line)) match[0]!];

bool _isSpace(String token) => token.trim().isEmpty;

/// How much of two lines is the same, from 0 to 1, whatever the order.
/// A quick guess for finding which old line became which new one.
double lineSimilarity(List<String> old, List<String> now) {
  final counts = <String, int>{};
  var size = 0;
  for (final token in old) {
    if (_isSpace(token)) continue;
    counts[token] = (counts[token] ?? 0) + 1;
    size += token.length;
  }
  var common = 0;
  for (final token in now) {
    if (_isSpace(token)) continue;
    size += token.length;
    final left = counts[token] ?? 0;
    if (left == 0) continue;
    counts[token] = left - 1;
    common += token.length;
  }
  return size == 0 ? 0 : 2 * common / size;
}

/// What changed within a line.
typedef WordChanges = ({List<TextRange> old, List<TextRange> now});

const WordChanges _none = (old: [], now: []);

/// The parts of [old] and [now] that the other one doesn't have. Nothing if
/// the lines are too long or too different to compare.
WordChanges wordChanges(String old, String now) {
  if (old == now ||
      old.length > maxWordDiffLength ||
      now.length > maxWordDiffLength) {
    return _none;
  }
  final a = diffTokens(old);
  final b = diffTokens(now);
  if (lineSimilarity(a, b) < _minSimilarity) return _none;

  // Most changes are small, so what is left between the same start and end
  // is little to compare.
  var start = 0;
  while (start < a.length && start < b.length && a[start] == b[start]) {
    start++;
  }
  var endA = a.length;
  var endB = b.length;
  while (endA > start && endB > start && a[endA - 1] == b[endB - 1]) {
    endA--;
    endB--;
  }
  final m = endA - start;
  final n = endB - start;
  if (m * n > _maxCells) return _none;

  // The longest common part, where words count for more than spaces.
  final width = n + 1;
  final best = Uint16List((m + 1) * width);
  for (var i = m - 1; i >= 0; i--) {
    final token = a[start + i];
    final weight = _isSpace(token) ? 1 : 2 * token.length;
    for (var j = n - 1; j >= 0; j--) {
      var score = math.max(best[(i + 1) * width + j], best[i * width + j + 1]);
      if (token == b[start + j]) {
        score = math.max(score, best[(i + 1) * width + j + 1] + weight);
      }
      best[i * width + j] = score;
    }
  }
  final keptA = List.filled(a.length, true)..fillRange(start, endA, false);
  final keptB = List.filled(b.length, true)..fillRange(start, endB, false);
  for (var i = 0, j = 0; i < m && j < n;) {
    final score = best[i * width + j];
    if (score == best[(i + 1) * width + j]) {
      i++;
    } else if (score == best[i * width + j + 1]) {
      j++;
    } else {
      keptA[start + i++] = true;
      keptB[start + j++] = true;
    }
  }
  return (old: _ranges(a, keptA), now: _ranges(b, keptB));
}

/// Where the tokens that aren't [kept] are. Two changed words with only a
/// space between them are one change.
List<TextRange> _ranges(List<String> tokens, List<bool> kept) {
  final ranges = <TextRange>[];
  var offset = 0;
  for (var i = 0; i < tokens.length; i++) {
    final end = offset + tokens[i].length;
    final joins = i > 0 &&
        i < tokens.length - 1 &&
        !kept[i - 1] &&
        !kept[i + 1] &&
        _isSpace(tokens[i]);
    if (!kept[i] || joins) {
      if (ranges.isNotEmpty && ranges.last.end == offset) {
        ranges.last = TextRange(start: ranges.last.start, end: end);
      } else {
        ranges.add(TextRange(start: offset, end: end));
      }
    }
    offset = end;
  }
  return ranges;
}
