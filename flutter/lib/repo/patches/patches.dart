import 'dart:convert';
import 'dart:isolate';

import 'package:file_picker/file_picker.dart';
import 'package:path/path.dart' as p;

import '../../logs/action_log.dart';
import '../git_ffi.dart';
import '../merge.dart';
import '../models.dart';

/// A file as a patch changes it.
class PatchedFile {
  PatchedFile.fromJson(Map<String, dynamic> json)
      : entry = DiffFileEntry.fromJson(json),
        oldPath = json['old_path'] as String?,
        isBinary = json['binary'] as bool;

  /// Its patch is null if there was too much to show.
  final DiffFileEntry entry;

  /// Its name before, if the patch renames or copies it.
  final String? oldPath;
  final bool isBinary;
}

/// The commit that a mail in a patch file stands for.
class PatchCommit {
  PatchCommit.fromJson(Map<String, dynamic> json)
      : message = json['message'] as String,
        author = json['author'] as String,
        email = json['email'] as String,
        time = switch (json['time']) {
          final int seconds => DateTime.fromMillisecondsSinceEpoch(
              seconds * 1000,
              isUtc: true,
            ),
          _ => null,
        };

  final String message;
  final String author;
  final String email;
  final DateTime? time;

  String get summary => message.split('\n').first;
}

/// The changes that belong together in a patch file: of one mail, or all.
class PatchPart {
  PatchPart.fromJson(Map<String, dynamic> json)
      : commit = switch (json['commit']) {
          final Map<String, dynamic> commit => PatchCommit.fromJson(commit),
          _ => null,
        },
        files = [
          for (final file in json['files'] as List)
            PatchedFile.fromJson(file as Map<String, dynamic>),
        ];

  /// Null if it can only be applied as changes.
  final PatchCommit? commit;
  final List<PatchedFile> files;
}

/// What is in a patch file.
class PatchInfo {
  PatchInfo.fromJson(Map<String, dynamic> json)
      : digest = json['digest'] as String,
        parts = [
          for (final part in json['parts'] as List)
            PatchPart.fromJson(part as Map<String, dynamic>),
        ];

  /// Tells the core which content was shown.
  final String digest;
  final List<PatchPart> parts;

  bool get hasCommits => parts.every((part) => part.commit != null);
}

/// Uncommitted changes to save: [paths], and whether only what isn't staged
/// of them instead of everything since the last commit.
typedef ChangesToSave = ({CommitPaths paths, bool unstagedOnly});

/// Patch calls into the core, run off the UI thread and logged in Activity.
/// They throw a [GitFfiException] on failure.
class PatchActions {
  PatchActions._();

  static GitFfi get _ffi =>
      GitFfi.instanceOrNull ??
      (throw StateError('branchi_core library not loaded'));

  static Future<PatchInfo> read(String file) {
    final ffi = _ffi;
    return Isolate.run(() => PatchInfo.fromJson(ffi.patchInfo(file)));
  }

  /// Applies [file], which must still be as in [info].
  static Future<MergeOutcome> apply(
    String repo,
    String file,
    PatchInfo info, {
    required bool asCommits,
    bool unsigned = false,
  }) {
    final options = jsonEncode({
      'file': file,
      'digest': info.digest,
      'as_commits': asCommits,
    });
    return MergeActions.outcome(
      'apply patch ${p.basename(file)}',
      (ffi) => ffi.applyPatch(repo, options),
      unsigned: unsigned,
    );
  }

  /// Writes [commits], newest first, to [file]. Returns how many of them no
  /// patch can hold.
  static Future<int> saveCommits(
    String repo,
    List<CommitEntry> commits,
    String file,
  ) {
    final options = jsonEncode({
      'commits': [for (final commit in commits) commit.id],
      'file': file,
    });
    return _save(
      file,
      (ffi) => ffi.saveCommitsAsPatch(repo, options)['left_out'] as int,
    );
  }

  static Future<int> saveChanges(
    String repo,
    ChangesToSave changes,
    String file,
  ) {
    final options = jsonEncode({
      ...changes.paths.toJson(),
      'unstaged_only': changes.unstagedOnly,
      'file': file,
    });
    return _save(file, (ffi) {
      ffi.saveChangesAsPatch(repo, options);
      return 0;
    });
  }

  static Future<int> _save(String file, int Function(GitFfi ffi) call) async {
    final ffi = _ffi;
    final label = 'save patch ${p.basename(file)}';
    try {
      final leftOut = await Isolate.run(() => call(ffi));
      ActionLog.instance.record(label, success: true);
      return leftOut;
    } on GitFfiException catch (e) {
      ActionLog.instance.record(label, success: false, detail: e.message);
      rethrow;
    }
  }

  /// Asks where to save a patch; null when cancelled.
  static Future<String?> pickTarget(String name) =>
      FilePicker.platform.saveFile(fileName: name);
}

/// A name for the patch of [commits] of the repository at [repo]; for a
/// single one the name `git format-patch` would give it.
String patchNameOfCommits(String repo, List<CommitEntry> commits) =>
    commits.length == 1
        ? '0001-${_fileName(commits.single.summary)}.patch'
        : '${_fileName(p.basename(repo))}-${commits.length}-commits.patch';

String patchNameOfChanges(String repo, CommitPaths paths) {
  final all = {...paths.staged, ...paths.worktree};
  return all.length == 1 && !all.single.endsWith('/')
      ? '${_fileName(p.posix.basename(all.single))}.patch'
      : '${_fileName(p.basename(repo))}-changes.patch';
}

/// Keeps only what every system takes in a file name, letters of any
/// language included.
String _fileName(String text) {
  final name = text
      .replaceAll(RegExp(r'[^\p{L}\p{M}\p{N}._]+', unicode: true), '-')
      .replaceAll(RegExp(r'\.\.+'), '.');
  final short = String.fromCharCodes(name.runes.take(52));
  final trimmed = short.replaceAll(RegExp(r'^[-.]+|[-.]+$'), '');
  return trimmed.isEmpty ? 'patch' : trimmed;
}
