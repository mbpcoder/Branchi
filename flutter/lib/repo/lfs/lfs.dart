import 'dart:isolate';

import '../git_actions.dart';
import '../git_ffi.dart';

/// How a repository uses Git LFS, which keeps large files out of git.
class LfsState {
  LfsState.fromJson(Map<String, dynamic> json)
    : used = json['used'] as bool,
      installed = json['installed'] as bool,
      missing = (json['missing'] as List).cast<String>(),
      manual = json['manual'] as bool;

  final bool used;

  /// Not looked up unless it's [used].
  final bool installed;

  /// Files of which only the pointer is there, not the content.
  final List<String> missing;

  /// Git is set up not to download them by itself.
  final bool manual;
}

/// Which files are kept in Git LFS: a line of the `.gitattributes` [file].
class LfsPattern {
  LfsPattern.fromJson(Map<String, dynamic> json)
    : pattern = json['pattern'] as String,
      file = json['file'] as String;

  final String pattern;
  final String file;
}

/// Git LFS calls into the core, run off the UI thread; changes and downloads
/// are logged in Activity.
class LfsActions {
  LfsActions._();

  /// Throws a [GitFfiException] on failure, like [patterns].
  static Future<LfsState> state(String repo) async {
    final ffi = _ffi();
    return LfsState.fromJson(await Isolate.run(() => ffi.lfsState(repo)));
  }

  static Future<List<LfsPattern>> patterns(String repo) async {
    final ffi = _ffi();
    return [
      for (final json in await Isolate.run(() => ffi.lfsPatterns(repo)))
        LfsPattern.fromJson(json as Map<String, dynamic>),
    ];
  }

  /// With [exact], [pattern] is the path of one file.
  static Future<GitActionResult> track(
    String repo,
    String pattern, {
    bool exact = false,
  }) => GitActions.run(
    'lfs track $pattern',
    (ffi) => ffi.lfsTrack(repo, pattern, exact),
  );

  static Future<GitActionResult> untrack(String repo, LfsPattern pattern) {
    final (name, file) = (pattern.pattern, pattern.file);
    return GitActions.run(
      'lfs untrack $name',
      (ffi) => ffi.lfsUntrack(repo, name, file),
    );
  }

  static Future<GitActionResult> download(String repo) =>
      GitActions.run('lfs pull', (ffi) => ffi.lfsDownload(repo));

  static GitFfi _ffi() =>
      GitFfi.instanceOrNull ??
      (throw GitFfiException('branchi_core library not loaded'));
}
