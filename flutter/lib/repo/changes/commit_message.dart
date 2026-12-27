import 'dart:math' as math;

import 'package:flutter/services.dart';

/// The types offered for `type(scope): summary`, from Conventional Commits
/// and the Angular convention. `commit_type_<name>` explains each.
const commitTypes = [
  'feat',
  'fix',
  'docs',
  'style',
  'refactor',
  'perf',
  'test',
  'build',
  'ci',
  'chore',
  'revert',
];

/// The `type(scope)!: ` in front of a summary.
class CommitPrefix {
  const CommitPrefix(this.type, {this.scope = '', this.breaking = false});

  final String type;
  final String scope;
  final bool breaking;

  // Only the types above: "README: fix a typo" isn't a prefix to replace.
  static final _pattern = RegExp(
    '^\\s*(${commitTypes.join('|')})(?:\\(([^()\\r\\n]*)\\))?(!)?:[ \\t]*',
    caseSensitive: false,
  );

  /// The one [summary] starts with, also when it was typed by hand.
  static CommitPrefix? of(String summary) {
    final match = _pattern.firstMatch(summary);
    if (match == null) return null;
    return CommitPrefix(
      match[1]!.toLowerCase(),
      scope: match[2]?.trim() ?? '',
      breaking: match[3] != null,
    );
  }

  /// Without the colon.
  String get label =>
      '$type${scope.isEmpty ? '' : '($scope)'}${breaking ? '!' : ''}';

  /// Puts [prefix] in front of [summary] in place of the one that is there,
  /// or only takes that away when null. The cursor stays in the text.
  static TextEditingValue apply(
    TextEditingValue summary,
    CommitPrefix? prefix,
  ) {
    final old = _pattern.firstMatch(summary.text)?.end ?? 0;
    final added = prefix == null ? '' : '${prefix.label}: ';
    final text = added + summary.text.substring(old);
    int move(int offset) => math.max(offset - old, 0) + added.length;
    final selection = summary.selection;
    return TextEditingValue(
      text: text,
      selection: selection.isValid
          ? selection.copyWith(
              baseOffset: move(selection.baseOffset),
              extentOffset: move(selection.extentOffset),
            )
          : TextSelection.collapsed(offset: text.length),
    );
  }
}

/// Someone named in a `Co-authored-by` trailer.
class CoAuthor {
  /// Drops what would end the line or the email, so that a name can't add
  /// trailers of its own.
  CoAuthor(String name, String email)
      : name = name.replaceAll(_unsafe, ' ').replaceAll(_spaces, ' ').trim(),
        email = email.replaceAll(_unsafe, '').replaceAll(_spaces, '');

  static final _unsafe = RegExp('[\x00-\x1f\x7f-\x9f\u2028\u2029<>]');
  static final _spaces = RegExp(r'\s+');
  static final _typed = RegExp(r'^\s*([^<>]*[^<>\s])\s*<\s*([^<>\s]+@[^<>\s]+)\s*>\s*$');

  /// Reads `Name <email>`; null when [text] is anything else.
  static CoAuthor? parse(String text) {
    final match = _typed.firstMatch(text);
    if (match == null) return null;
    final author = CoAuthor(match[1]!, match[2]!);
    return author.isValid ? author : null;
  }

  final String name;
  final String email;

  bool get isValid => name.isNotEmpty && email.isNotEmpty;

  /// Two with the same email are the same person.
  String get key => email.toLowerCase();

  String get trailer => 'Co-authored-by: $name <$email>';

  bool matches(String query) =>
      '$name <$email>'.toLowerCase().contains(query.trim().toLowerCase());
}

/// The trailers at the end of a commit message's description, found the way
/// git does it (`find_trailer_block_start` in its trailer.c). The summary is
/// a paragraph of its own, so the description can be all trailers.
class CommitTrailers {
  CommitTrailers._(this._text, this._lines, this._first, this._end);

  factory CommitTrailers.of(String description) {
    final lines = <({int start, int end})>[];
    for (var start = 0; start <= description.length;) {
      final newline = description.indexOf('\n', start);
      final end = newline == -1 ? description.length : newline;
      lines.add((start: start, end: end));
      start = end + 1;
    }
    String at(int i) => description.substring(lines[i].start, lines[i].end);

    int? end;
    var first = lines.length;
    var trailers = 0, others = 0, continuations = 0;
    var fromGit = false;
    for (var i = lines.length - 1; i >= 0; i--) {
      final line = at(i);
      if (line.startsWith('#')) {
        others += continuations;
        continuations = 0;
        continue;
      }
      if (line.trim().isEmpty) {
        if (end == null) continue;
        break;
      }
      end ??= i + 1;
      first = i;
      if (line.startsWith('Signed-off-by: ') ||
          line.startsWith('(cherry picked from commit ')) {
        fromGit = true;
        trailers++;
        continuations = 0;
      } else if (_trailer.hasMatch(line)) {
        trailers++;
        continuations = 0;
      } else if (_indented.hasMatch(line)) {
        continuations++;
      } else {
        others += continuations + 1;
        continuations = 0;
      }
    }
    others += continuations;
    final found = trailers > 0 &&
        (others == 0 || (fromGit && trailers * 3 >= others));
    return CommitTrailers._(
      description,
      lines,
      found ? first : 0,
      found ? end! : 0,
    );
  }

  static final _trailer = RegExp(r'^[A-Za-z0-9-]+[ \t]*:');
  static final _indented = RegExp(r'^\s');
  static final _coAuthor =
      RegExp(r'^co-authored-by[ \t]*:', caseSensitive: false);
  static final _person = RegExp(r'^([^<]*)<([^>]*)>');

  final String _text;
  final List<({int start, int end})> _lines;

  /// The lines of the block; equal when there is none.
  final int _first;
  final int _end;

  String _line(int i) => _text.substring(_lines[i].start, _lines[i].end);

  /// Each co-author with the lines of the trailer, which can be folded.
  Iterable<({CoAuthor author, int first, int end})> get _coAuthors sync* {
    for (var i = _first; i < _end; i++) {
      final match = _coAuthor.matchAsPrefix(_line(i));
      if (match == null) continue;
      var value = _line(i).substring(match.end);
      var end = i + 1;
      while (end < _end && _indented.hasMatch(_line(end))) {
        value += ' ${_line(end++).trim()}';
      }
      final person = _person.firstMatch(value);
      if (person == null) continue;
      final author = CoAuthor(person[1]!, person[2]!);
      if (author.email.isEmpty) continue;
      yield (author: author, first: i, end: end);
    }
  }

  /// Without those named twice.
  List<CoAuthor> get coAuthors {
    final seen = <String>{};
    return [
      for (final (:author, first: _, end: _) in _coAuthors)
        if (seen.add(author.key)) author,
    ];
  }

  /// Whether the description says nothing else.
  bool get isOnlyCoAuthors {
    final covered = {
      for (final c in _coAuthors)
        for (var i = c.first; i < c.end; i++) i,
    };
    return covered.isNotEmpty &&
        Iterable<int>.generate(_lines.length)
            .every((i) => covered.contains(i) || _line(i).trim().isEmpty);
  }

  /// [description] with [author] as its last trailer, unless already named.
  static TextEditingValue add(TextEditingValue description, CoAuthor author) {
    final trailers = CommitTrailers.of(description.text);
    if (!author.isValid ||
        trailers.coAuthors.any((a) => a.key == author.key)) {
      return description;
    }
    if (trailers._end > 0) {
      final at = trailers._lines[trailers._end - 1].end;
      return _splice(description, at, at, '\n${author.trailer}');
    }
    // In an empty description this leaves room to write above it.
    return _splice(
      description,
      description.text.trimRight().length,
      description.text.length,
      '\n\n${author.trailer}',
    );
  }

  /// [description] without the trailers that name [author].
  static TextEditingValue remove(
    TextEditingValue description,
    CoAuthor author,
  ) {
    var value = description;
    while (true) {
      final trailers = CommitTrailers.of(value.text);
      final found = trailers._coAuthors
          .where((c) => c.author.key == author.key)
          .firstOrNull;
      if (found == null) return value;
      final end = trailers._lines[found.end - 1].end;
      final start = trailers._lines[found.first].start;
      final before = value.text.substring(0, start);
      value = found.first > trailers._first
          ? _splice(value, start - 1, end, '')
          : found.end < trailers._end
              ? _splice(value, start, end + 1, '')
              // The last one takes the blank line above it along.
              : _splice(value, before.trimRight().length, end, '');
    }
  }

  /// Replaces a part of the text, with the cursor staying where it was.
  static TextEditingValue _splice(
    TextEditingValue value,
    int start,
    int end,
    String replacement,
  ) {
    int move(int offset) => offset <= start
        ? offset
        : offset < end || end == value.text.length
            ? start
            : offset - (end - start) + replacement.length;
    final selection = value.selection;
    return TextEditingValue(
      text: value.text.replaceRange(start, end, replacement),
      selection: selection.isValid
          ? selection.copyWith(
              baseOffset: move(selection.baseOffset),
              extentOffset: move(selection.extentOffset),
            )
          : const TextSelection.collapsed(offset: 0),
    );
  }
}
