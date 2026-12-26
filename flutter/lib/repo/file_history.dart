import 'git_actions.dart';
import 'models.dart';

/// The commits that changed one file, loaded page by page.
class FileHistory {
  FileHistory(this.repoPath, this.file, {this.tip});

  static const _pageSize = 100;

  final String repoPath;

  /// Relative to the repository, with `/`.
  final String file;

  /// The commit the history starts at; null for the checked-out one.
  final String? tip;

  final Map<String, FileCommit> _byId = {};

  /// Newest first; a new list whenever more are found.
  List<CommitEntry> commits = const [];

  /// Where the history continues; null before the first page.
  List<dynamic>? _next;
  bool _isLoading = false;

  bool get hasMore => _next?.isNotEmpty ?? true;

  /// What a listed commit did with the file.
  FileCommit? find(String id) => _byId[id];

  /// Loads another page of commits, or more to have [atLeast] in all. Most
  /// commits of a repository don't touch the file, so that can take a few
  /// calls: [onFound] runs after each, and stops it by returning false.
  Future<void> load({int atLeast = 0, required bool Function() onFound}) async {
    if (_isLoading || !hasMore) return;
    _isLoading = true;
    var wanted = commits.length + _pageSize;
    if (wanted < atLeast) wanted = atLeast;
    try {
      while (hasMore && commits.length < wanted) {
        final page = await GitActions.fileHistory(
          repoPath,
          file,
          from:
              _next ??
              [
                if (tip != null) {'commit': tip, 'file': file},
              ],
          limit: wanted - commits.length,
        );
        _next = page.next;
        final found = [
          for (final c in page.commits)
            if (!_byId.containsKey(c.commit.id)) c,
        ];
        for (final c in found) {
          _byId[c.commit.id] = c;
        }
        commits = [...commits, for (final c in found) c.commit];
        if (!onFound()) return;
      }
    } catch (_) {
      // Not again on every frame; a refresh starts over.
      _next = const [];
      rethrow;
    } finally {
      _isLoading = false;
    }
  }

  /// What [selected] (newest first) changed in the file.
  Future<List<DiffFileEntry>> diff(List<CommitEntry> selected) async {
    if (selected.length == 1) {
      return GitActions.fileCommitDiff(repoPath, _byId[selected.single.id]!);
    }
    final names = {
      for (final c in selected) ...[_byId[c.id]?.file, _byId[c.id]?.oldFile],
    };
    final all = await GitActions.commitRangeDiff(
      repoPath,
      oldest: selected.last.id,
      newest: selected.first.id,
    );
    return [
      for (final f in all)
        if (names.contains(f.path)) f,
    ];
  }
}
