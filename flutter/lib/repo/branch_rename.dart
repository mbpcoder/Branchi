import '../settings/watcher_preferences.dart';
import 'branch_base_prefs.dart';
import 'branch_pins.dart';
import 'git_actions.dart';
import 'worktree/worktree.dart';

/// Renames local branch [name]. It keeps tracking the same remote branch,
/// which isn't renamed.
Future<GitActionResult> renameBranch(
  String repo,
  String name,
  String newName,
) async {
  final result = await GitActions.run(
    'rename branch $name -> $newName',
    (ffi) => ffi.renameBranch(repo, name, newName),
  );
  if (!result.isSuccess) return result;

  // Settings saved by branch name, for each folder of the repository.
  final folders = {repo};
  try {
    folders.addAll((await WorktreeActions.list(repo)).map((w) => w.path));
  } catch (_) {
    // Then only for this one.
  }
  for (final folder in folders) {
    await BranchPins.renameLocal(folder, name, newName);
    if (await BranchBasePrefs.load(folder) == name) {
      await BranchBasePrefs.save(folder, newName);
    }
    final watched = await WatcherPreferences.loadBranches(folder);
    if (watched != null && watched.remove(name)) {
      await WatcherPreferences.saveBranches(folder, watched..add(newName));
    }
  }
  return result;
}
