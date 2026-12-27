import 'dart:async';
import 'dart:convert';
import 'dart:isolate';

import '../../logs/action_log.dart';
import '../git_ffi.dart';
import '../models.dart';

/// What threw the files away, as in the core's `Cause`.
enum DiscardCause { discard, restore, abort, resolve }

/// Discarded changes that can still be restored.
class DiscardEntry {
  const DiscardEntry({
    required this.id,
    required this.time,
    required this.cause,
    required this.branch,
    required this.files,
    required this.names,
    required this.size,
  });

  DiscardEntry.fromJson(Map<String, dynamic> json)
      : id = json['id'] as String,
        time = DateTime.parse(json['time'] as String),
        cause = DiscardCause.values.byName(json['cause'] as String),
        branch = json['branch'] as String?,
        files = json['files'] as int,
        names = (json['names'] as List<dynamic>).cast<String>(),
        size = json['size'] as int;

  final String id;
  final DateTime time;
  final DiscardCause cause;

  /// The branch it was on; null when HEAD was detached.
  final String? branch;
  final int files;

  /// The paths of the first few files.
  final List<String> names;

  /// In bytes.
  final int size;
}

/// Calls into the core about discarded changes, run off the UI thread. They
/// throw a [GitFfiException] on failure.
class DiscardActions {
  DiscardActions._();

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

  /// Discards the unstaged changes of [files]; untracked ones among them are
  /// deleted. Returns the id to restore them by, null if nothing changed.
  static Future<String?> discard(String repo, List<String> files) async {
    final ffi = _ffi;
    final paths = jsonEncode(files);
    final id = await _logged(
      files.length == 1
          ? 'discard ${files.single}'
          : 'discard ${files.length} files',
      () => Isolate.run(() => ffi.discardFiles(repo, paths)),
    );
    unawaited(deleteOld(repo));
    return id;
  }

  static Future<List<DiscardEntry>> list(String repo) async {
    final ffi = _ffi;
    final raw = await Isolate.run(() => ffi.discards(repo));
    return [
      for (final json in raw)
        DiscardEntry.fromJson(json as Map<String, dynamic>),
    ];
  }

  static Future<List<DiffFileEntry>> files(String repo, String id) async {
    final ffi = _ffi;
    final raw = await Isolate.run(() => ffi.discardDiff(repo, id));
    return [
      for (final json in raw)
        DiffFileEntry.fromJson(json as Map<String, dynamic>),
    ];
  }

  static Future<String> filePatch(String repo, String id, String file) {
    final ffi = _ffi;
    return Isolate.run(() => ffi.discardFilePatch(repo, id, file));
  }

  /// Puts the files back, all when [files] is null. Returns those that have
  /// changed since; unless [overwrite], nothing is restored then.
  static Future<List<String>> restore(
    String repo,
    String id, {
    List<String>? files,
    required bool overwrite,
  }) {
    final ffi = _ffi;
    final paths = jsonEncode(files);
    return _logged(
      'restore discarded changes',
      () => Isolate.run(() {
        final result = ffi.restoreDiscard(repo, id, paths, overwrite);
        return (result['conflicts'] as List<dynamic>).cast<String>();
      }),
    );
  }

  static Future<void> delete(String repo, String id) {
    final ffi = _ffi;
    return _logged(
      'delete discarded changes',
      () => Isolate.run(() => ffi.deleteDiscard(repo, id)),
    );
  }

  /// Deletes what is too old to keep. Failing only means that it's tried
  /// again later.
  static Future<void> deleteOld(String repo) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) return;
    try {
      await Isolate.run(() => ffi.deleteOldDiscards(repo));
    } on GitFfiException catch (_) {}
  }
}
