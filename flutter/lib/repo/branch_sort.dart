import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'models.dart';

/// How the sidebar orders branches within each group.
enum BranchSort {
  name,

  /// Newest last commit first. (Git doesn't record when a branch was
  /// created, so recent activity is the closest useful order.)
  lastCommit,
}

/// Orders [branches] by [sort]; names break ties, case-insensitively.
List<BranchEntry> sortBranches(List<BranchEntry> branches, BranchSort sort) {
  // Lower-cased once per branch, as there can be thousands.
  final keyed = [for (final b in branches) (b, b.name.toLowerCase())];
  keyed.sort((x, y) {
    if (sort == BranchSort.lastCommit) {
      final at = x.$1.lastCommitTime;
      final bt = y.$1.lastCommitTime;
      if (at != null && bt != null && at != bt) return bt.compareTo(at);
      if ((at == null) != (bt == null)) return at == null ? 1 : -1;
    }
    return x.$2.compareTo(y.$2);
  });
  return [for (final (branch, _) in keyed) branch];
}

/// The branch order chosen in the sidebar, for all repositories.
class BranchSortPrefs {
  BranchSortPrefs._();

  static const _key = 'branchi_branch_sort';

  /// Earlier versions saved it for each repository.
  static const _oldKeyPrefix = 'branchi_branch_sort_';

  /// Shared, so other open repositories follow a change at once.
  static final ValueNotifier<BranchSort> sort = ValueNotifier(BranchSort.name);

  static Future<void> load() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      var saved = prefs.getString(_key);
      if (saved == null) {
        // Whoever chose the other order in some repository wants it.
        final chosen = prefs.getKeys().any((key) =>
            key.startsWith(_oldKeyPrefix) &&
            prefs.getString(key) == BranchSort.lastCommit.name);
        if (chosen) saved = BranchSort.lastCommit.name;
      }
      sort.value = BranchSort.values.asNameMap()[saved] ?? BranchSort.name;
    } catch (_) {
      // Keep the current order.
    }
  }

  static Future<void> save(BranchSort value) async {
    sort.value = value;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_key, value.name);
    } catch (_) {
      // Applies for now; not remembered.
    }
  }
}
