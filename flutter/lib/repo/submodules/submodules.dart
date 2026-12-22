import 'dart:isolate';

import '../git_actions.dart';
import '../git_ffi.dart';

enum SubmoduleState {
  /// Its files aren't here yet.
  notCloned,

  /// At the commit this repository wants.
  current,

  /// At another commit.
  moved,
}

/// Another repository kept in a folder of this one, at a fixed commit.
class Submodule {
  Submodule.fromJson(Map<String, dynamic> json)
      : name = json['name'] as String,
        path = json['path'] as String,
        folder = json['folder'] as String,
        url = json['url'] as String?,
        branch = json['branch'] as String?,
        state = switch (json['state']) {
          'not_cloned' => SubmoduleState.notCloned,
          'current' => SubmoduleState.current,
          _ => SubmoduleState.moved,
        },
        commitId = json['commit_id'] as String?,
        currentId = json['current_id'] as String?,
        urlChanged = json['url_changed'] as bool,
        changedFiles = _local(json, 'changed_files'),
        unpushedCommits = _local(json, 'unpushed_commits'),
        stashes = _local(json, 'stashes');

  static int _local(Map<String, dynamic> json, String key) =>
      (json['local'] as Map<String, dynamic>)[key] as int;

  final String name;

  /// Relative to the repository; [folder] is the full one.
  final String path;
  final String folder;

  /// Null when `.gitmodules` doesn't list it.
  final String? url;
  final String? branch;
  final SubmoduleState state;

  /// The commit this repository wants, and the one checked out.
  final String? commitId;
  final String? currentId;

  /// Cloned from another address than `.gitmodules` has now.
  final bool urlChanged;

  /// What exists only here.
  final int changedFiles;
  final int unpushedCommits;
  final int stashes;

  bool get hasLocalWork => changedFiles + unpushedCommits + stashes > 0;
}

/// Submodule calls into the core, run off the UI thread; changes are logged
/// in Activity.
class SubmoduleActions {
  SubmoduleActions._();

  /// Throws a [GitFfiException] on failure.
  static Future<List<Submodule>> list(String repo) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) throw GitFfiException('branchi_core library not loaded');
    final raw = await Isolate.run(() => ffi.submodules(repo));
    return [
      for (final json in raw) Submodule.fromJson(json as Map<String, dynamic>),
    ];
  }

  /// Clones [name], or all of them, where needed and checks out the wanted
  /// commit.
  static Future<GitActionResult> update(String repo, [String? name]) =>
      GitActions.run(
        name == null ? 'update submodules' : 'update submodule $name',
        (ffi) => ffi.updateSubmodules(repo, name ?? ''),
      );

  /// Without a [branch] the default one is used.
  static Future<GitActionResult> add(
    String repo, {
    required String url,
    required String path,
    required String branch,
  }) =>
      GitActions.run(
        'add submodule $path',
        (ffi) => ffi.addSubmodule(repo, url, path, branch),
      );

  static Future<GitActionResult> edit(
    String repo,
    String name, {
    required String url,
    required String branch,
  }) =>
      GitActions.run(
        'edit submodule $name',
        (ffi) => ffi.setSubmodule(repo, name, url, branch),
      );

  /// Uses the address `.gitmodules` has now.
  static Future<GitActionResult> sync(String repo, String name) =>
      GitActions.run(
        'sync submodule $name',
        (ffi) => ffi.syncSubmodule(repo, name),
      );

  /// Without [force], not when work that exists only here would be lost.
  static Future<GitActionResult> remove(
    String repo,
    String name, {
    required bool force,
  }) =>
      GitActions.run(
        'remove submodule $name',
        (ffi) => ffi.removeSubmodule(repo, name, force),
      );
}

/// The folder suggested for a submodule cloned from [url].
String suggestSubmoduleFolder(String url) => url
    .trim()
    .replaceFirst(RegExp(r'[/\\]+$'), '')
    .split(RegExp(r'[/\\:]'))
    .last
    .replaceFirst(RegExp(r'\.git$'), '');
