import 'dart:convert';
import 'dart:isolate';

import '../../logs/action_log.dart';
import '../git_ffi.dart';
import '../models.dart';

/// Changes that were put aside.
class StashEntry {
  const StashEntry({
    required this.index,
    required this.id,
    required this.message,
    required this.branch,
    required this.time,
    required this.files,
  });

  StashEntry.fromJson(Map<String, dynamic> json)
      : index = json['index'] as int,
        id = json['id'] as String,
        message = json['message'] as String,
        branch = json['branch'] as String?,
        time = DateTime.parse(json['time'] as String),
        files = json['files'] as int;

  /// Its position now: `stash@{index}`.
  final int index;
  final String id;
  final String message;

  /// The branch it was made on; null when HEAD was detached.
  final String? branch;
  final DateTime time;
  final int files;
}

/// What to put into a new stash.
class StashRequest {
  const StashRequest({
    required this.message,
    required this.paths,
    required this.includeNew,
    required this.keepStaged,
  });

  final String message;

  /// Only these files; everything when null.
  final List<String>? paths;
  final bool includeNew;
  final bool keepStaged;

  Map<String, dynamic> toJson() => {
        'message': message,
        'paths': paths,
        'include_untracked': includeNew,
        'keep_index': keepStaged,
      };
}

/// Stash calls into the core, run off the UI thread and logged in Activity.
/// The ones that change something throw a [GitFfiException] on failure.
class StashActions {
  StashActions._();

  static GitFfi get _ffi =>
      GitFfi.instanceOrNull ??
      (throw GitFfiException('branchi_core library not loaded'));

  static Future<T> _logged<T>(String label, Future<T> Function() run) async {
    try {
      final result = await run();
      ActionLog.instance.record(label, success: true);
      return result;
    } on GitFfiException catch (e) {
      ActionLog.instance.record(label, success: false, detail: e.message);
      rethrow;
    }
  }

  static Future<List<StashEntry>> list(String repo) async {
    if (GitFfi.instanceOrNull == null) return const [];
    final ffi = _ffi;
    final raw = await Isolate.run(() => ffi.stashes(repo));
    return [
      for (final json in raw) StashEntry.fromJson(json as Map<String, dynamic>),
    ];
  }

  static Future<List<DiffFileEntry>> files(String repo, String id) async {
    final ffi = _ffi;
    final raw = await Isolate.run(() => ffi.stashFiles(repo, id));
    return [
      for (final json in raw)
        DiffFileEntry.fromJson(json as Map<String, dynamic>),
    ];
  }

  static Future<void> save(String repo, StashRequest request) {
    final ffi = _ffi;
    final options = jsonEncode(request.toJson());
    return _logged(
      'stash',
      () => Isolate.run(() => ffi.stashSave(repo, options)),
    );
  }

  /// Brings the changes back; [pop] then drops the stash. Returns the files
  /// left in conflict, in which case the stash is kept.
  static Future<List<String>> apply(
    String repo,
    StashEntry stash, {
    required bool pop,
  }) {
    final ffi = _ffi;
    final id = stash.id;
    return _logged(
      '${pop ? 'pop' : 'apply'} stash "${stash.message}"',
      () => Isolate.run(() => ffi.stashApply(repo, id, pop).cast<String>()),
    );
  }

  static Future<void> drop(String repo, StashEntry stash) {
    final ffi = _ffi;
    final id = stash.id;
    return _logged(
      'drop stash "${stash.message}"',
      () => Isolate.run(() => ffi.stashDrop(repo, id)),
    );
  }

  /// Checks out new branch [name] with the stash applied, and drops it.
  static Future<void> branch(String repo, StashEntry stash, String name) {
    final ffi = _ffi;
    final id = stash.id;
    return _logged(
      'branch $name from stash "${stash.message}"',
      () => Isolate.run(() => ffi.stashBranch(repo, id, name)),
    );
  }
}
