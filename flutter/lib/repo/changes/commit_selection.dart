import '../models.dart';

/// Which files of the Changes section are ticked for the next commit.
///
/// Staged files start ticked, unstaged and ignored ones don't. Kept outside
/// the widget so the ticks survive switching sections.
class CommitSelection {
  /// Staged files that were unticked.
  final Set<String> _excluded = {};
  final Set<String> _unstaged = {};

  /// Ignored files, and whole folders with a trailing `/`.
  final Set<String> _ignored = {};

  bool isStagedTicked(String path) => !_excluded.contains(path);

  bool isUnstagedTicked(String path) => _unstaged.contains(path);

  void setStaged(String path, bool ticked) {
    if (ticked) {
      _excluded.remove(path);
    } else {
      _excluded.add(path);
      // The unstaged part can't be committed without the staged one.
      _unstaged.remove(path);
    }
  }

  void setUnstaged(String path, bool ticked) {
    if (ticked) {
      _unstaged.add(path);
      _excluded.remove(path);
    } else {
      _unstaged.remove(path);
    }
  }

  /// Whether a folder that contains [path] is ticked as a whole.
  bool isInsideTickedIgnored(String path) =>
      _ignored.any((t) => t != path && t.endsWith('/') && path.startsWith(t));

  /// True, false, or null for a folder with only some of its files ticked.
  bool? ignoredState(String path) {
    if (_ignored.contains(path) || isInsideTickedIgnored(path)) return true;
    final some =
        path.endsWith('/') && _ignored.any((t) => t.startsWith(path));
    return some ? null : false;
  }

  void setIgnored(String path, bool ticked) {
    if (path.endsWith('/')) _ignored.removeWhere((t) => t.startsWith(path));
    if (ticked) {
      _ignored.add(path);
    } else {
      _ignored.remove(path);
    }
  }

  /// Forgets ticks of files that are no longer listed in [status].
  void syncStatus(List<StatusEntry> status) {
    final staged = {
      for (final e in status)
        if (e.staged != null) e.path,
    };
    final unstaged = {
      for (final e in status)
        if (e.unstaged != null) e.path,
    };
    _excluded.retainAll(staged);
    _unstaged.retainAll(unstaged);
  }

  /// Forgets ticks inside [folder] (empty for the repository) that its
  /// current [children] don't cover any more.
  void syncIgnored(String folder, List<String> children) {
    _ignored.removeWhere(
      (t) =>
          t != folder &&
          t.startsWith(folder) &&
          !children.any(
            (c) => t == c || (c.endsWith('/') && t.startsWith(c)),
          ),
    );
  }

  void clearIgnored() => _ignored.clear();

  /// After a commit: whatever was left out stays left out.
  void onCommitted() {
    _unstaged.clear();
    _ignored.clear();
  }

  /// Whether a whole ignored folder is ticked, so the number of files isn't
  /// known.
  bool get hasFolder => _ignored.any((t) => t.endsWith('/'));

  CommitPaths paths(List<StatusEntry> status) => CommitPaths(
    staged: [
      for (final e in status)
        if (e.staged != null &&
            isStagedTicked(e.path) &&
            !_unstaged.contains(e.path))
          e.path,
    ],
    worktree: [..._unstaged, ..._ignored],
  );
}
