import 'dart:convert';
import 'dart:isolate';

import 'git_actions.dart';
import 'git_ffi.dart';
import 'merge.dart';
import 'models.dart';

/// The checked-out commit, which can be amended or undone.
class LastCommit {
  const LastCommit({
    required this.id,
    required this.message,
    required this.pushed,
    required this.canUndo,
  });

  LastCommit.fromJson(Map<String, dynamic> json)
      : id = json['id'] as String,
        message = json['message'] as String,
        pushed = json['pushed'] as bool,
        canUndo = json['can_undo'] as bool;

  final String id;
  final String message;

  /// Already on a remote, so changing it needs a force push.
  final bool pushed;

  /// Not for the first commit or a merge.
  final bool canUndo;

  String get summary => message.split('\n').first;
}

/// What the commit form in Changes starts with when it's opened from
/// History; taken once.
class CommitDraft {
  /// The message of a commit that was undone.
  String? message;

  /// Whether to amend the last commit.
  bool amend = false;
}

/// Calls into the core that change what was committed, run off the UI
/// thread and logged in Activity.
class CommitActions {
  CommitActions._();

  /// Null before the first commit.
  static Future<LastCommit?> last(String repo) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) return null;
    final json = await Isolate.run(() => ffi.lastCommit(repo));
    return json == null ? null : LastCommit.fromJson(json);
  }

  /// Gives [commit], still the last one, a new [message] and adds [paths].
  static Future<GitActionResult> amend(
    String repo,
    LastCommit commit,
    String message,
    CommitPaths paths, {
    bool skipHooks = false,
    bool unsigned = false,
  }) {
    final options = jsonEncode({
      'commit_id': commit.id,
      'message': message,
      ...paths.toJson(),
      'skip_hooks': skipHooks,
    });
    return GitActions.run('amend commit', (ffi) {
      ffi.amend(repo, options);
      return null;
    }, unsigned: unsigned);
  }

  /// Takes back the last commit [id], keeping its changes staged.
  static Future<GitActionResult> undo(String repo, String id) =>
      GitActions.run('undo commit', (ffi) => ffi.undoCommit(repo, id));

  /// Stages (or with [staged], unstages) lines picked from the diff
  /// [patch] of [file], by their new or old line numbers.
  static Future<GitActionResult> stageLines(
    String repo,
    String file, {
    required bool staged,
    required String patch,
    required List<int> added,
    required List<int> deleted,
  }) {
    final options = jsonEncode({
      'staged': staged,
      'patch': patch,
      'added': added,
      'deleted': deleted,
    });
    return GitActions.run(
      '${staged ? 'unstage' : 'stage'} lines of $file',
      (ffi) => ffi.stageLines(repo, file, options),
    );
  }

  /// Throws a [GitFfiException] on failure, like [cherryPick].
  static Future<MergeOutcome> revert(
    String repo,
    CommitEntry commit, {
    bool unsigned = false,
  }) {
    final id = commit.id;
    return MergeActions.outcome(
      'revert ${commit.shortId}',
      (ffi) => ffi.revertCommit(repo, id),
      unsigned: unsigned,
    );
  }

  static Future<MergeOutcome> cherryPick(
    String repo,
    CommitEntry commit, {
    bool unsigned = false,
  }) {
    final id = commit.id;
    return MergeActions.outcome(
      'cherry-pick ${commit.shortId}',
      (ffi) => ffi.cherryPick(repo, id),
      unsigned: unsigned,
    );
  }

}
