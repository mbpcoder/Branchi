import 'dart:isolate';

import 'package:path/path.dart' as p;

import '../../logs/action_log.dart';
import '../git_ffi.dart';

/// A folder with one of the repository's branches checked out.
class Worktree {
  const Worktree({
    required this.path,
    required this.branch,
    required this.isMain,
    required this.isCurrent,
    required this.locked,
    required this.missing,
  });

  Worktree.fromJson(Map<String, dynamic> json)
      : path = p.normalize(json['path'] as String),
        branch = json['branch'] as String?,
        isMain = json['is_main'] as bool,
        isCurrent = json['is_current'] as bool,
        locked = json['locked'] as bool,
        missing = json['missing'] as bool;

  final String path;

  /// Null when HEAD is detached.
  final String? branch;

  /// The repository's own folder, which can't be removed.
  final bool isMain;

  /// The one that is open here.
  final bool isCurrent;
  final bool locked;

  /// Its folder is gone.
  final bool missing;

  String get name => p.basename(path);
}

/// The folder suggested for a worktree of [branch]: next to the [main] one.
String suggestWorktreeFolder(String main, String branch) {
  final last = branch
      .split('/')
      .last
      .replaceAll(RegExp(r'[<>:"\\|?*\s]+'), '-');
  return p.join(
    p.dirname(main),
    last.isEmpty ? p.basename(main) : '${p.basename(main)}-$last',
  );
}

/// Worktree calls into the core, run off the UI thread and logged in
/// Activity.
class WorktreeActions {
  WorktreeActions._();

  static const _missing = 'branchi_core library not loaded';

  static Future<List<Worktree>> list(String repo) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) return const [];
    final raw = await Isolate.run(() => ffi.worktrees(repo));
    return [
      for (final json in raw) Worktree.fromJson(json as Map<String, dynamic>),
    ];
  }

  /// Null on success, else the error.
  static Future<String?> _run(
    String label,
    String? Function(GitFfi ffi) call,
  ) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) return _missing;
    final error = await Isolate.run(() => call(ffi));
    ActionLog.instance.record(label, success: error == null, detail: error);
    return error;
  }

  /// With [start], [branch] is created from that branch first.
  static Future<String?> add(
    String repo, {
    required String folder,
    required String branch,
    String? start,
  }) =>
      _run(
        'add worktree $folder ($branch)',
        (ffi) => ffi.addWorktree(repo, folder, branch, start ?? ''),
      );

  static Future<String?> setLocked(String repo, String folder, bool locked) =>
      _run(
        '${locked ? 'lock' : 'unlock'} worktree $folder',
        (ffi) => ffi.lockWorktree(repo, folder, locked),
      );

  /// Deletes the folder; without [force] not when it has changes.
  static Future<String?> remove(
    String repo,
    String folder, {
    required bool force,
  }) =>
      _run(
        'remove worktree $folder',
        (ffi) => ffi.removeWorktree(repo, folder, force),
      );
}
