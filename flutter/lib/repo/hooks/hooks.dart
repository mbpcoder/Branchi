import 'dart:isolate';

import '../git_actions.dart';
import '../git_ffi.dart';

/// A script git runs at a certain moment, e.g. before a commit.
class GitHook {
  GitHook.fromJson(Map<String, dynamic> json)
      : name = json['name'] as String,
        enabled = json['enabled'] as bool,
        runsHere = json['runs_here'] as bool;

  final String name;
  final bool enabled;

  /// Whether Branchi runs it too, or only git in a terminal.
  final bool runsHere;
}

class GitHooks {
  GitHooks.fromJson(Map<String, dynamic> json)
      : folder = json['folder'] as String,
        customFolder = json['custom_folder'] as bool,
        hooks = _list(json['hooks']),
        available = _list(json['available']);

  static List<GitHook> _list(dynamic json) => [
        for (final hook in json as List)
          GitHook.fromJson(hook as Map<String, dynamic>),
      ];

  final String folder;

  /// [folder] was set with `core.hooksPath`, e.g. by Husky.
  final bool customFolder;
  final List<GitHook> hooks;

  /// Hooks that could be added.
  final List<GitHook> available;
}

/// Hook calls into the core, run off the UI thread; changes are logged in
/// Activity.
class HookActions {
  HookActions._();

  /// Throws a [GitFfiException] on failure, like [read].
  static Future<GitHooks> list(String repo) async {
    final ffi = _ffi();
    return GitHooks.fromJson(await Isolate.run(() => ffi.hooks(repo)));
  }

  static Future<String> read(String repo, String name) {
    final ffi = _ffi();
    return Isolate.run(() => ffi.readHook(repo, name));
  }

  /// Creates or changes hook [name].
  static Future<GitActionResult> save(String repo, String name, String text) =>
      GitActions.run('save hook $name', (ffi) => ffi.saveHook(repo, name, text));

  static Future<GitActionResult> enable(
    String repo,
    String name,
    bool enabled,
  ) =>
      GitActions.run(
        '${enabled ? 'enable' : 'disable'} hook $name',
        (ffi) => ffi.enableHook(repo, name, enabled),
      );

  static Future<GitActionResult> delete(String repo, String name) =>
      GitActions.run('delete hook $name', (ffi) => ffi.deleteHook(repo, name));

  static GitFfi _ffi() =>
      GitFfi.instanceOrNull ??
      (throw GitFfiException('branchi_core library not loaded'));
}
