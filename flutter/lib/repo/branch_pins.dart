import 'package:shared_preferences/shared_preferences.dart';

import 'models.dart';

/// The branches pinned to the top of the sidebar, saved for each repository
/// folder on this computer. Pins are full ref names ("refs/heads/main"), so
/// a local "origin/x" isn't mixed up with a remote one. Pins of branches
/// that no longer exist do nothing.
class BranchPins {
  BranchPins._();

  static const _keyPrefix = 'branchi_pinned_branches_';

  static String refOf(BranchEntry branch) => branch.isRemote
      ? 'refs/remotes/${branch.name}'
      : localRef(branch.name);

  static String localRef(String name) => 'refs/heads/$name';

  static Future<Set<String>> load(String repoPath) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return (prefs.getStringList(_keyPrefix + repoPath) ?? const []).toSet();
    } catch (_) {
      return {};
    }
  }

  static Future<void> save(String repoPath, Set<String> pins) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      if (pins.isEmpty) {
        await prefs.remove(_keyPrefix + repoPath);
      } else {
        await prefs.setStringList(_keyPrefix + repoPath, pins.toList()..sort());
      }
    } catch (_) {
      // Not remembered.
    }
  }

  /// Pins or unpins [ref]; returns all pins.
  static Future<Set<String>> set(
    String repoPath,
    String ref, {
    required bool pinned,
  }) async {
    final pins = await load(repoPath);
    if (pinned ? pins.add(ref) : pins.remove(ref)) await save(repoPath, pins);
    return pins;
  }

  /// Moves the pin of a renamed local branch. A pin left by an earlier
  /// branch called [newName] is dropped.
  static Future<void> renameLocal(
    String repoPath,
    String name,
    String newName,
  ) async {
    final pins = await load(repoPath);
    final stale = pins.remove(localRef(newName));
    final pinned = pins.remove(localRef(name));
    if (pinned) pins.add(localRef(newName));
    if (stale || pinned) await save(repoPath, pins);
  }

  /// Moves the pins of a renamed remote's branches.
  static Future<void> renameRemote(
    String repoPath,
    String name,
    String newName,
  ) async {
    final pins = await load(repoPath);
    final prefix = 'refs/remotes/$name/';
    if (!pins.any((pin) => pin.startsWith(prefix))) return;
    await save(repoPath, {
      for (final pin in pins)
        pin.startsWith(prefix)
            ? 'refs/remotes/$newName/${pin.substring(prefix.length)}'
            : pin,
    });
  }
}
