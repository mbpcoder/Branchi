import 'dart:isolate';

import 'package:flutter/foundation.dart';

import '../code/content_search_panel.dart';
import '../l10n/app_locale.dart';
import '../repo/git_ffi.dart';

/// The kinds of notes looked for, in the order they're shown.
const kTodoTags = ['TODO', 'FIXME', 'HACK', 'XXX'];

/// A TODO, FIXME, HACK or XXX note in a file.
class TodoItem {
  const TodoItem({
    required this.path,
    required this.line,
    required this.column,
    required this.tag,
    required this.text,
    this.owner,
  });

  /// Reads the note out of a line that matched [pattern].
  factory TodoItem.fromMatch(ContentSearchMatch match) {
    final start = match.ranges.isEmpty ? 0 : match.ranges.first.$1;
    // The core counts characters, not UTF-16 units.
    final line = String.fromCharCodes(match.text.runes.skip(start));
    final tag = _tag.firstMatch(line);
    if (tag == null) {
      return TodoItem(
        path: match.path,
        line: match.line,
        column: match.column,
        tag: kTodoTags.first,
        text: match.text,
      );
    }
    return TodoItem(
      path: match.path,
      line: match.line,
      column: match.column + tag.start,
      tag: tag[1]!.toUpperCase(),
      owner: tag[2],
      text: line.substring(tag.end).replaceFirst(_commentEnd, '').trim(),
    );
  }

  /// Notes at the start of a comment, `@todo` as in PHPDoc, and `TODO:`
  /// anywhere: the bare word in code or prose is no note.
  static final String pattern = [
    '(?://+|\\*+|#+|<!--+|--+|;+|%+|"""|\'\'\')[ \\t!]*@?$_anyTag\\b',
    r'@(?i:todo|fixme)\b',
    '\\b$_anyTag(?:\\([^)\\n]*\\))?:',
  ].join('|');

  static final String _anyTag = '(?:${kTodoTags.join('|')})';

  /// The tag, an optional `(name)` and what separates them from the text.
  static final _tag = RegExp(
    '\\b(${kTodoTags.join('|')})\\b(?:\\(([^)]*)\\))?[\\s:-]*',
    caseSensitive: false,
  );
  static final _commentEnd = RegExp(
    r'''\s*(?:\*+/|--+>|--\}\}|"""|\'\'\')\s*$''',
  );

  /// Relative to the repository, `/`-separated.
  final String path;

  /// 1-based.
  final int line;

  /// 0-based, where the tag starts.
  final int column;

  /// One of [kTodoTags].
  final String tag;

  /// The name in `TODO(name)`.
  final String? owner;

  /// What follows the tag; may be empty.
  final String text;
}

/// The TODO section's notes and filters, kept while the tab is open.
class TodoController extends ChangeNotifier {
  TodoController(this.repoPath);

  final String repoPath;

  List<TodoItem> _items = const [];

  /// All notes, sorted by file and line.
  List<TodoItem> get items => _items;

  /// Whether there are more notes than [items].
  bool get isTruncated => _isTruncated;
  bool _isTruncated = false;

  bool get isLoading => _isLoading;
  bool _isLoading = false;

  /// Whether a scan has finished.
  bool get isLoaded => _isLoaded;
  bool _isLoaded = false;

  String? get error => _error;
  String? _error;

  /// Files whose notes are folded away.
  final Set<String> collapsed = {};

  /// The only kind shown; null shows all.
  String? get tag => _tag;
  String? _tag;
  set tag(String? value) {
    _tag = value;
    notifyListeners();
  }

  /// Only notes with this in their text, file or owner are shown.
  String get query => _query;
  String _query = '';
  set query(String value) {
    _query = value;
    notifyListeners();
  }

  void toggleCollapsed(String path) {
    if (!collapsed.remove(path)) collapsed.add(path);
    notifyListeners();
  }

  /// The notes that contain [query], of any kind.
  List<TodoItem> get matching {
    final wanted = _query.trim().toLowerCase();
    if (wanted.isEmpty) return _items;
    return [
      for (final item in _items)
        if ('${item.path}\n${item.owner ?? ''}\n${item.text}'
            .toLowerCase()
            .contains(wanted))
          item,
    ];
  }

  bool _isDisposed = false;

  /// Scans the working tree again.
  Future<void> load() async {
    if (_isLoading) return;
    _isLoading = true;
    notifyListeners();
    try {
      final ffi = GitFfi.instanceOrNull;
      if (ffi == null) throw StateError(translate('file_search_unavailable'));
      final result = await _scan(ffi, repoPath, TodoItem.pattern);
      _items = [
        for (final match in result['matches'] as List)
          TodoItem.fromMatch(
            ContentSearchMatch.fromJson(match as Map<String, dynamic>),
          ),
      ];
      _isTruncated = result['truncated'] as bool;
      _error = null;
    } on StateError catch (e) {
      _error = e.message;
    } catch (e) {
      _error = e.toString();
    }
    _isLoading = false;
    _isLoaded = true;
    if (!_isDisposed) notifyListeners();
  }

  @override
  void dispose() {
    _isDisposed = true;
    super.dispose();
  }
}

/// Top-level so the isolate captures only its arguments.
Future<Map<String, dynamic>> _scan(GitFfi ffi, String root, String pattern) =>
    Isolate.run(
      () => ffi.searchContent(
        root,
        pattern,
        regex: true,
        caseSensitive: true,
        wholeWord: false,
      ),
    );
