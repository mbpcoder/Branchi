import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;

import '../logs/action_log.dart';
import 'branch_base_prefs.dart';
import 'git_ffi.dart';
import '../report/report_data.dart';
import 'models.dart';

/// Result of a git action: whether it succeeded and, on failure, a message
/// suitable for showing to the user.
class GitActionResult {
  const GitActionResult.success()
      : error = null,
        hook = null,
        signing = null,
        rejected = null;
  const GitActionResult.failure(
    this.error, {
    this.hook,
    this.signing,
    this.rejected,
  });

  final String? error;

  /// The git hook that stopped it, if one did.
  final HookFailure? hook;

  /// Set when a commit or tag couldn't be signed.
  final SigningFailure? signing;

  /// Set for a push that the server's branch is in the way of.
  final PushRejected? rejected;
  bool get isSuccess => error == null;
}

/// Git operations for the start-page actions (open/init/clone), backed by
/// the Rust core (`core/src/git.rs`, via `core/src/ffi.rs`) rather than
/// shelling out to a `git` binary.
class GitActions {
  GitActions._();

  static bool isGitRepository(String path) {
    final ffi = GitFfi.instanceOrNull;
    if (ffi != null) return ffi.isRepository(path);

    // Fallback if the native library hasn't been built yet: a plain
    // filesystem check is still correct, just less thorough than opening
    // the repo (it won't catch a corrupt .git directory).
    return Directory(p.join(path, '.git')).existsSync() ||
        File(p.join(path, '.git')).existsSync();
  }

  static Future<GitActionResult> init(String path) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) return const GitActionResult.failure(_missingLibraryError);

    final error = ffi.init(path);
    ActionLog.instance.record(
      'init $path',
      success: error == null,
      detail: error,
    );
    return error == null
        ? const GitActionResult.success()
        : GitActionResult.failure(error);
  }

  /// Clones on a background isolate: a clone can take a while (network,
  /// large history) and the FFI call blocks its calling isolate for the
  /// duration, so running it on the UI isolate would freeze the app.
  static Future<GitActionResult> clone({
    required String sourceUrl,
    required String destinationDirectory,
  }) async {
    if (GitFfi.instanceOrNull == null) {
      return const GitActionResult.failure(_missingLibraryError);
    }

    final error = await Isolate.run(
      () => GitFfi.instanceOrNull!.clone(sourceUrl, destinationDirectory),
    );
    ActionLog.instance.record(
      'clone $sourceUrl -> $destinationDirectory',
      success: error == null,
      detail: error,
    );
    return error == null
        ? const GitActionResult.success()
        : GitActionResult.failure(error);
  }

  /// Derives a repository directory name from a clone URL, e.g.
  /// `https://github.com/user/repo.git` -> `repo`.
  static String repoNameFromUrl(String url) {
    var name = url.trim();
    if (name.endsWith('/')) {
      name = name.substring(0, name.length - 1);
    }
    name = name.split('/').last.split('\\').last;
    if (name.endsWith('.git')) {
      name = name.substring(0, name.length - 4);
    }
    return name;
  }

  /// Commit history reachable from HEAD, newest first, at most [limit]
  /// entries. Runs on a background isolate since it walks repo history.
  static Future<List<CommitEntry>> log(String path, {int limit = 200}) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) throw StateError(_missingLibraryErrorWithPaths());

    final raw = await Isolate.run(() => ffi.log(path, limit));
    return raw
        .cast<Map<String, dynamic>>()
        .map(CommitEntry.fromJson)
        .toList();
  }

  /// A page of the commit log, newest first: from [rev] (null for HEAD),
  /// only commits matching [search], passing over the first [skip].
  static Future<LogPage> logPage(
    String path, {
    String? rev,
    String search = '',
    int skip = 0,
    required int limit,
  }) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) throw StateError(_missingLibraryErrorWithPaths());

    final options = jsonEncode({
      'rev': rev,
      'search': search,
      'skip': skip,
      'limit': limit,
    });
    return LogPage.fromJson(
      await Isolate.run(() => ffi.logPage(path, options)),
    );
  }

  /// Commits that changed [file] (relative to the repository), newest first.
  /// [from] is the previous page's `next`.
  static Future<FileHistoryPage> fileHistory(
    String path,
    String file, {
    List<dynamic> from = const [],
    required int limit,
  }) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) throw StateError(_missingLibraryErrorWithPaths());

    final options = jsonEncode({'file': file, 'from': from, 'limit': limit});
    return FileHistoryPage.fromJson(
      await Isolate.run(() => ffi.fileHistory(path, options)),
    );
  }

  /// What [commit] changed in its file.
  static Future<List<DiffFileEntry>> fileCommitDiff(
    String path,
    FileCommit commit,
  ) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) throw StateError(_missingLibraryErrorWithPaths());

    final (id, file, oldFile) = (commit.commit.id, commit.file, commit.oldFile);
    final raw = await Isolate.run(
      () => ffi.fileCommitDiff(path, id, file, oldFile ?? ''),
    );
    return raw
        .cast<Map<String, dynamic>>()
        .map(DiffFileEntry.fromJson)
        .toList();
  }

  /// The Report section's data for [period]: its commits with line
  /// counts, the previous period's commit count, every author's span and
  /// the local branches compared with the base branch. Runs on a
  /// background isolate since it diffs every commit in the period.
  static Future<ReportData> report(String path, ReportPeriod period) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) throw StateError(_missingLibraryErrorWithPaths());

    final since = period.sinceSeconds;
    final until = period.untilSeconds;
    final previousSince = period.previousSinceSeconds;
    final (stats, branchReport) = await Isolate.run(
      () => (
        ffi.commitStats(path, since, until, previousSince),
        ffi.branchReport(path),
      ),
    );
    final authors = (stats['authors'] as List<dynamic>)
        .map((a) => AuthorSpan.fromJson(a as Map<String, dynamic>));
    return ReportData(
      period: period,
      commits: (stats['commits'] as List<dynamic>)
          .map((c) => ReportCommit.fromJson(c as Map<String, dynamic>))
          .toList(),
      previousCount: period.isAll ? 0 : stats['previous_count'] as int,
      authors: {for (final a in authors) a.key: a},
      baseBranch: branchReport['base'] as String?,
      branches: (branchReport['branches'] as List<dynamic>)
          .map((b) => BranchStat.fromJson(b as Map<String, dynamic>))
          .toList(),
    );
  }

  /// Local and remote-tracking branches. Local ones are compared with the
  /// repo's chosen base branch (see [BranchBasePrefs]).
  static Future<List<BranchEntry>> branches(String path) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) throw StateError(_missingLibraryErrorWithPaths());

    final compareBase = await BranchBasePrefs.load(path);
    final raw = await Isolate.run(
      () => ffi.branches(path, compareBase: compareBase),
    );
    return raw
        .cast<Map<String, dynamic>>()
        .map(BranchEntry.fromJson)
        .toList();
  }

  /// The file-level diff of [commitId] against its first parent.
  static Future<List<DiffFileEntry>> commitDiff(
    String path,
    String commitId,
  ) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) throw StateError(_missingLibraryErrorWithPaths());

    final raw = await Isolate.run(() => ffi.commitDiff(path, commitId));
    return raw
        .cast<Map<String, dynamic>>()
        .map(DiffFileEntry.fromJson)
        .toList();
  }

  /// The net file-level change of the commits [oldest] through [newest]:
  /// the first parent of [oldest] against [newest].
  static Future<List<DiffFileEntry>> commitRangeDiff(
    String path, {
    required String oldest,
    required String newest,
  }) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) throw StateError(_missingLibraryErrorWithPaths());

    final raw = await Isolate.run(
      () => ffi.commitRangeDiff(path, oldest, newest),
    );
    return raw
        .cast<Map<String, dynamic>>()
        .map(DiffFileEntry.fromJson)
        .toList();
  }

  /// The patch of [file] in the diff of the commits [oldest] through
  /// [newest], which is left out of [commitDiff] and [commitRangeDiff] when
  /// they are large.
  static Future<String> filePatch(
    String path,
    String file, {
    required String oldest,
    required String newest,
  }) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) throw StateError(_missingLibraryErrorWithPaths());

    return Isolate.run(() => ffi.commitFilePatch(path, oldest, newest, file));
  }

  /// Unified-diff patch of the uncommitted changes to [filePath]: staged
  /// (index vs HEAD) or unstaged (working tree vs index).
  static Future<String> workingDiff(
    String path,
    String filePath, {
    required bool staged,
  }) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) throw StateError(_missingLibraryErrorWithPaths());

    return Isolate.run(
      () => ffi.workingDiff(path, filePath, staged: staged),
    );
  }

  /// Checks out local branch [name].
  static Future<GitActionResult> checkoutBranch(String path, String name) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) return const GitActionResult.failure(_missingLibraryError);

    final error = await Isolate.run(() => ffi.checkoutBranch(path, name));
    ActionLog.instance.record(
      'checkout $name',
      success: error == null,
      detail: error,
    );
    return error == null
        ? const GitActionResult.success()
        : GitActionResult.failure(error);
  }

  /// Creates local branch [name] starting at [from]: a remote branch (e.g.
  /// `origin/feature`, which it then tracks) or a local one; at HEAD when
  /// [from] is null.
  static Future<GitActionResult> createBranch(
    String path,
    String name, {
    String? from,
  }) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) return const GitActionResult.failure(_missingLibraryError);

    final error =
        await Isolate.run(() => ffi.createBranch(path, name, from: from));
    ActionLog.instance.record(
      from == null ? 'branch $name' : 'branch $name (from $from)',
      success: error == null,
      detail: error,
    );
    return error == null
        ? const GitActionResult.success()
        : GitActionResult.failure(error);
  }

  /// Deletes branch [name]. With [isRemote] it's a remote branch (e.g.
  /// `origin/feature`), deleted on the server for everyone.
  static Future<GitActionResult> deleteBranch(
    String path,
    String name, {
    required bool isRemote,
  }) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) return const GitActionResult.failure(_missingLibraryError);

    final error = await Isolate.run(
      () => ffi.deleteBranch(path, name, isRemote: isRemote),
    );
    ActionLog.instance.record(
      'delete ${isRemote ? 'remote ' : ''}branch $name',
      success: error == null,
      detail: error,
    );
    return error == null
        ? const GitActionResult.success()
        : GitActionResult.failure(error);
  }

  /// How many commits deleting local branch [name] would lose, and the
  /// branch they were compared with ([base], or the default branch).
  /// Null when it can't be worked out.
  static Future<({int commits, String? base})?> unmergedCommits(
    String path,
    String name, {
    String? base,
  }) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) return null;
    try {
      final json =
          await Isolate.run(() => ffi.unmergedCommits(path, name, base));
      return (commits: json['commits'] as int, base: json['base'] as String?);
    } catch (_) {
      return null;
    }
  }

  /// Updates branch [name] from its remote ([isRemote] selects a
  /// remote-tracking branch, which is just re-fetched; a local branch is
  /// fast-forwarded to its upstream). In the [background] it fails rather
  /// than ask the user to sign in.
  static Future<GitActionResult> updateBranch(
    String path,
    String name, {
    required bool isRemote,
    bool background = false,
  }) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) return const GitActionResult.failure(_missingLibraryError);

    // A local branch's counts are what the fast-forward brought in.
    final (error, stats) = await Isolate.run(() {
      final ref = 'refs/heads/$name';
      final before = isRemote ? null : _tryResolve(ffi, path, ref);
      final error = ffi.updateBranch(
        path,
        name,
        isRemote: isRemote,
        background: background,
      );
      final stats = error == null && before != null
          ? _tryStats(ffi, path, before, ref)
          : null;
      return (error, stats);
    });
    ActionLog.instance.record(
      'update ${isRemote ? 'remote ' : ''}branch $name',
      success: error == null,
      detail: error,
      stats: stats,
    );
    return error == null
        ? const GitActionResult.success()
        : GitActionResult.failure(error);
  }

  /// Fetches every configured remote (equivalent to `git fetch --all`),
  /// updating remote-tracking branches without touching local ones.
  static Future<GitActionResult> fetch(String path) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) return const GitActionResult.failure(_missingLibraryError);

    List<RemoteEntry> remoteList;
    try {
      remoteList = await remotes(path);
    } catch (e) {
      final error = e.toString();
      ActionLog.instance.record('fetch', success: false, detail: error);
      return GitActionResult.failure(error);
    }
    if (remoteList.isEmpty) {
      const error = 'No remotes configured.';
      ActionLog.instance.record('fetch', success: false, detail: error);
      return const GitActionResult.failure(error);
    }

    final errors = <String>[];
    for (final remote in remoteList) {
      // The core takes `<remote>/HEAD` as the remote of that name, and
      // fetches all of it.
      final remoteBranch = '${remote.name}/HEAD';
      final error = await Isolate.run(
        () => ffi.updateBranch(path, remoteBranch, isRemote: true),
      );
      if (error != null) errors.add(error);
    }
    final error = errors.isEmpty ? null : errors.join('\n');
    ActionLog.instance.record(
      remoteList.length == 1 ? 'fetch ${remoteList.first.name}' : 'fetch all',
      success: error == null,
      detail: error,
    );
    return error == null
        ? const GitActionResult.success()
        : GitActionResult.failure(error);
  }

  /// Working-tree/index status of every changed file.
  static Future<List<StatusEntry>> status(String path) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) throw StateError(_missingLibraryErrorWithPaths());

    final raw = await Isolate.run(() => ffi.status(path));
    return raw
        .cast<Map<String, dynamic>>()
        .map(StatusEntry.fromJson)
        .toList();
  }

  /// Files left out by `.gitignore`: all of them, a fully ignored folder
  /// being one entry ending in `/`, or with [folder] what is directly
  /// inside that one.
  static Future<List<String>> ignored(String path, [String folder = '']) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) throw StateError(_missingLibraryErrorWithPaths());

    final raw = await Isolate.run(() => ffi.ignored(path, folder));
    return raw.cast<String>();
  }

  /// Stages [filePath] (equivalent to `git add <filePath>`).
  static Future<GitActionResult> stage(String path, String filePath) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) return const GitActionResult.failure(_missingLibraryError);

    final error = await Isolate.run(() => ffi.stage(path, filePath));
    ActionLog.instance.record(
      'stage $filePath',
      success: error == null,
      detail: error,
    );
    return error == null
        ? const GitActionResult.success()
        : GitActionResult.failure(error);
  }

  /// Unstages [filePath], leaving the working tree unchanged.
  static Future<GitActionResult> unstage(String path, String filePath) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) return const GitActionResult.failure(_missingLibraryError);

    final error = await Isolate.run(() => ffi.unstage(path, filePath));
    ActionLog.instance.record(
      'unstage $filePath',
      success: error == null,
      detail: error,
    );
    return error == null
        ? const GitActionResult.success()
        : GitActionResult.failure(error);
  }

  /// Discards working-tree changes to [filePath].
  static Future<GitActionResult> revertFile(
    String path,
    String filePath,
  ) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) return const GitActionResult.failure(_missingLibraryError);

    final error = await Isolate.run(() => ffi.revertFile(path, filePath));
    ActionLog.instance.record(
      'revert $filePath',
      success: error == null,
      detail: error,
    );
    return error == null
        ? const GitActionResult.success()
        : GitActionResult.failure(error);
  }

  /// Discards working-tree changes to all of [filePaths]; untracked files
  /// among them are deleted.
  static Future<GitActionResult> discardFiles(
    String path,
    List<String> filePaths,
  ) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) return const GitActionResult.failure(_missingLibraryError);

    final pathsJson = jsonEncode(filePaths);
    final error = await Isolate.run(() => ffi.discardFiles(path, pathsJson));
    ActionLog.instance.record(
      'discard ${filePaths.length} files',
      success: error == null,
      detail: error,
    );
    return error == null
        ? const GitActionResult.success()
        : GitActionResult.failure(error);
  }

  /// Commits [paths], or without them the current index, with [message],
  /// using the repository's configured `user.name`/`user.email`.
  static Future<GitActionResult> commit(
    String path,
    String message, {
    CommitPaths? paths,
    bool skipHooks = false,
    bool unsigned = false,
  }) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) return const GitActionResult.failure(_missingLibraryError);

    String? error;
    HookFailure? hook;
    SigningFailure? signing;
    ActionStats? stats;
    try {
      stats = await Isolate.run(() {
        final before = _tryResolve(ffi, path, 'HEAD');
        ffi.withoutSigning(
          unsigned,
          () => paths == null
              ? ffi.commit(path, message, skipHooks: skipHooks)
              : ffi.commitSelected(
                  path,
                  message,
                  jsonEncode(paths),
                  skipHooks: skipHooks,
                ),
        );
        return _tryStats(ffi, path, before, 'HEAD', withCommits: false);
      });
    } on GitFfiException catch (e) {
      error = e.message;
      hook = e.hook;
      signing = e.signing;
    } catch (e) {
      error = e.toString();
    }
    ActionLog.instance.record(
      'commit',
      success: error == null,
      detail: error,
      stats: stats,
    );
    return error == null
        ? const GitActionResult.success()
        : GitActionResult.failure(error, hook: hook, signing: signing);
  }

  /// Runs a core call that returns an error or null, or throws a
  /// [GitFfiException], off the UI thread, and logs it in Activity as
  /// [label]. With [unsigned], what it commits or tags isn't signed.
  static Future<GitActionResult> run(
    String label,
    String? Function(GitFfi ffi) call, {
    bool unsigned = false,
  }) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) return const GitActionResult.failure(_missingLibraryError);

    final (error, hook, signing) = await Isolate.run(() {
      try {
        return (ffi.withoutSigning(unsigned, () => call(ffi)), null, null);
      } on GitFfiException catch (e) {
        return (e.message, e.hook, e.signing);
      }
    });
    ActionLog.instance.record(label, success: error == null, detail: error);
    return error == null
        ? const GitActionResult.success()
        : GitActionResult.failure(error, hook: hook, signing: signing);
  }

  /// Pushes local branch [name] to [remote], or to its upstream's remote
  /// when null. Without an upstream it's published there (null for the
  /// default remote).
  static Future<GitActionResult> push(
    String path,
    String name, {
    String? remote,
    bool skipHooks = false,
  }) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) return const GitActionResult.failure(_missingLibraryError);

    // Counted before pushing: what the remote doesn't have yet.
    final target =
        remote == null ? '$name@{upstream}' : 'refs/remotes/$remote/$name';
    final (error, hook, rejected, stats) = await Isolate.run(() {
      final stats = _tryStats(ffi, path, target, 'refs/heads/$name');
      try {
        ffi.push(path, name, remote, skipHooks: skipHooks);
        return (null, null, null, stats);
      } on GitFfiException catch (e) {
        return (e.message, e.hook, e.rejected, stats);
      }
    });
    ActionLog.instance.record(
      remote == null ? 'push $name' : 'push $name to $remote',
      success: error == null,
      detail: error,
      stats: stats,
    );
    return error == null
        ? const GitActionResult.success()
        : GitActionResult.failure(error, hook: hook, rejected: rejected);
  }

  /// [rev]'s commit id, or null if it doesn't resolve or can't be read.
  static String? _tryResolve(GitFfi ffi, String path, String rev) {
    try {
      return ffi.resolveCommit(path, rev);
    } catch (_) {
      return null;
    }
  }

  /// Activity-panel counts for [from]..[to]; null if they can't be worked
  /// out, so a failure here never fails the action itself.
  static ActionStats? _tryStats(
    GitFfi ffi,
    String path,
    String? from,
    String to, {
    bool withCommits = true,
  }) {
    try {
      return ActionStats.fromJson(
        ffi.changeStats(path, from, to),
        withCommits: withCommits,
      );
    } catch (_) {
      return null;
    }
  }

  /// This repository's configured remotes.
  static Future<List<RemoteEntry>> remotes(String path) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) throw StateError(_missingLibraryErrorWithPaths());

    final raw = await Isolate.run(() => ffi.remotes(path));
    return raw
        .cast<Map<String, dynamic>>()
        .map(RemoteEntry.fromJson)
        .toList();
  }

  /// Adds a new remote [name] pointing at [url].
  static Future<GitActionResult> addRemote(
    String path,
    String name,
    String url,
  ) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) return const GitActionResult.failure(_missingLibraryError);

    final error = await Isolate.run(() => ffi.addRemote(path, name, url));
    ActionLog.instance.record(
      'add remote $name -> $url',
      success: error == null,
      detail: error,
    );
    return error == null
        ? const GitActionResult.success()
        : GitActionResult.failure(error);
  }

  /// Changes the URL of existing remote [name].
  static Future<GitActionResult> setRemoteUrl(
    String path,
    String name,
    String url,
  ) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) return const GitActionResult.failure(_missingLibraryError);

    final error = await Isolate.run(() => ffi.setRemoteUrl(path, name, url));
    ActionLog.instance.record(
      'set remote $name url -> $url',
      success: error == null,
      detail: error,
    );
    return error == null
        ? const GitActionResult.success()
        : GitActionResult.failure(error);
  }

  /// Renames remote [name] to [newName].
  static Future<GitActionResult> renameRemote(
    String path,
    String name,
    String newName,
  ) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) return const GitActionResult.failure(_missingLibraryError);

    final error =
        await Isolate.run(() => ffi.renameRemote(path, name, newName));
    ActionLog.instance.record(
      'rename remote $name -> $newName',
      success: error == null,
      detail: error,
    );
    if (error != null) return GitActionResult.failure(error);

    // Branches may be compared with one of its branches, saved by name.
    final base = await BranchBasePrefs.load(path);
    if (base != null && base.startsWith('$name/')) {
      await BranchBasePrefs.save(
        path,
        '$newName${base.substring(name.length)}',
      );
    }
    return const GitActionResult.success();
  }

  /// Removes remote [name].
  static Future<GitActionResult> removeRemote(String path, String name) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) return const GitActionResult.failure(_missingLibraryError);

    final error = await Isolate.run(() => ffi.removeRemote(path, name));
    ActionLog.instance.record(
      'remove remote $name',
      success: error == null,
      detail: error,
    );
    return error == null
        ? const GitActionResult.success()
        : GitActionResult.failure(error);
  }

  /// The `user.name`/`user.email` identity from git's global config.
  static Future<GlobalGitIdentity> globalGitConfig() async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) throw StateError(_missingLibraryErrorWithPaths());

    final raw = await Isolate.run(() => ffi.globalConfigGet());
    return GlobalGitIdentity(
      name: raw['name'] as String?,
      email: raw['email'] as String?,
    );
  }

  /// Writes [name]/[email] into git's global config. Pass an empty string
  /// to leave a field unset.
  static Future<GitActionResult> setGlobalGitConfig(
    String name,
    String email,
  ) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) return const GitActionResult.failure(_missingLibraryError);

    final error = await Isolate.run(() => ffi.globalConfigSet(name, email));
    ActionLog.instance.record(
      'set global git config',
      success: error == null,
      detail: error,
    );
    return error == null
        ? const GitActionResult.success()
        : GitActionResult.failure(error);
  }

  /// The proxy used by repositories without one of their own, or null.
  static Future<String?> globalProxy() async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) throw StateError(_missingLibraryErrorWithPaths());

    final raw = await Isolate.run(() => ffi.globalProxyGet());
    return raw['url'] as String?;
  }

  /// Sets the proxy used by repositories without one of their own. Pass an
  /// empty string to remove it.
  static Future<GitActionResult> setGlobalProxy(String url) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) return const GitActionResult.failure(_missingLibraryError);

    final error = await Isolate.run(() => ffi.globalProxySet(url));
    // The address may hold a password, so it isn't logged.
    ActionLog.instance.record(
      'set global git proxy',
      success: error == null,
      detail: error,
    );
    return error == null
        ? const GitActionResult.success()
        : GitActionResult.failure(error);
  }

  /// The proxy setting of the repository at [path] itself, or of its
  /// [remote] alone.
  static Future<RepoProxy> repoProxy(String path, {String? remote}) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) throw StateError(_missingLibraryErrorWithPaths());

    return RepoProxy.fromJson(
      await Isolate.run(() => ffi.repoProxyGet(path, remote ?? '')),
    );
  }

  /// Changes the proxy setting of the repository at [path], or of its
  /// [remote] alone. [url] is only used with [RepoProxyMode.custom].
  static Future<GitActionResult> setRepoProxy(
    String path,
    RepoProxyMode mode,
    String url, {
    String? remote,
  }) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) return const GitActionResult.failure(_missingLibraryError);

    final error = await Isolate.run(
      () => ffi.repoProxySet(path, remote ?? '', mode.name, url),
    );
    // The address may hold a password, so it isn't logged.
    ActionLog.instance.record(
      remote == null
          ? 'set repository proxy (${mode.name})'
          : 'set proxy of $remote (${mode.name})',
      success: error == null,
      detail: error,
    );
    return error == null
        ? const GitActionResult.success()
        : GitActionResult.failure(error);
  }

  /// Whether Git Credential Manager, which signs in to hosts, is installed.
  static Future<GcmStatus> gcmStatus() async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) throw StateError(_missingLibraryErrorWithPaths());

    return GcmStatus.fromJson(await Isolate.run(() => ffi.gcmStatus()));
  }

  /// The hosts whose sign-in is set up in the global git config.
  static Future<List<CredentialHost>> credentialHosts() async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) throw StateError(_missingLibraryErrorWithPaths());

    final raw = await Isolate.run(() => ffi.credentialHosts());
    return [
      for (final host in raw)
        CredentialHost.fromJson(host as Map<String, dynamic>),
    ];
  }

  /// Saves how to sign in to a host. [replaces] is the host it was saved
  /// for before, if any.
  static Future<GitActionResult> setCredentialHost(
    CredentialHost settings, {
    String? replaces,
  }) {
    final json = settings.toJson();
    return _credentialAction(
      'set up sign-in for ${settings.host}',
      (ffi) =>
          () => ffi.credentialHostSet(json, replaces ?? ''),
    );
  }

  /// Removes the sign-in settings of [host].
  static Future<GitActionResult> removeCredentialHost(String host) =>
      _credentialAction(
        'remove sign-in settings for $host',
        (ffi) => () => ffi.credentialHostRemove(host),
      );

  /// Signs in to [host], which waits for the user; with [repoPath], to the
  /// account that repository uses.
  static Future<GitActionResult> signIn(String host, {String? repoPath}) =>
      _credentialAction('sign in to $host', (ffi) {
        return () {
          try {
            ffi.signIn(host, repoPath ?? '');
            return null;
          } catch (e) {
            return e.toString();
          }
        };
      });

  /// Removes the stored logins for [host]; [repoPath] is as for [signIn].
  static Future<GitActionResult> signOut(String host, {String? repoPath}) =>
      _credentialAction(
        'forget login for $host',
        (ffi) =>
            () => ffi.signOut(host, repoPath ?? ''),
      );

  /// The accounts the repository at [path] uses on the hosts of its remotes.
  static Future<List<RepoAccount>> repoAccounts(String path) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) throw StateError(_missingLibraryErrorWithPaths());

    final raw = await Isolate.run(() => ffi.repoAccounts(path));
    return [
      for (final account in raw)
        RepoAccount.fromJson(account as Map<String, dynamic>),
    ];
  }

  /// Changes the account the repository at [path] uses on [host]; an empty
  /// [account] goes back to the default.
  static Future<GitActionResult> setRepoAccount(
    String path,
    String host,
    String account,
  ) => _credentialAction(
    'set repository account for $host',
    (ffi) =>
        () => ffi.repoAccountSet(path, host, account),
  );

  /// The key pairs in `~/.ssh`.
  static Future<List<SshKey>> sshKeys() async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) throw StateError(_missingLibraryErrorWithPaths());

    final raw = await Isolate.run(() => ffi.sshKeys());
    return [
      for (final key in raw) SshKey.fromJson(key as Map<String, dynamic>),
    ];
  }

  /// Signing in git's global config.
  static Future<SigningSettings> globalSigning() async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) throw StateError(_missingLibraryErrorWithPaths());
    return SigningSettings.fromJson(
      await Isolate.run(() => ffi.globalSigningGet()),
    );
  }

  static Future<GitActionResult> setGlobalSigning(SigningSettings settings) {
    final json = jsonEncode(settings);
    return run('set commit signing', (ffi) => ffi.globalSigningSet(json));
  }

  /// The user's GPG keys that can sign.
  static Future<List<GpgKey>> gpgKeys() async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) throw StateError(_missingLibraryErrorWithPaths());
    final raw = await Isolate.run(() => ffi.gpgKeys());
    return [
      for (final key in raw) GpgKey.fromJson(key as Map<String, dynamic>),
    ];
  }

  /// Creates a key pair in `~/.ssh`; [kind] is `ed25519` or `rsa`.
  static Future<GitActionResult> createSshKey({
    required String name,
    required String kind,
    required String comment,
    required String passphrase,
  }) => _credentialAction('create SSH key $name', (ffi) {
    return () {
      try {
        ffi.sshCreateKey(name, kind, comment, passphrase);
        return null;
      } catch (e) {
        return e.toString();
      }
    };
  });

  /// The hosts with a key of their own in `~/.ssh/config`.
  static Future<List<SshHostKey>> sshHostKeys() async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) throw StateError(_missingLibraryErrorWithPaths());

    final raw = await Isolate.run(() => ffi.sshHostKeys());
    return [
      for (final host in raw)
        SshHostKey.fromJson(host as Map<String, dynamic>),
    ];
  }

  /// Has [host] use the key at [path], or the default ones.
  static Future<GitActionResult> setSshHostKey(String host, String? path) =>
      _credentialAction(
        'set SSH key for $host',
        (ffi) =>
            () => ffi.sshSetHostKey(host, path ?? ''),
      );

  /// The key the repository at [path] uses for SSH.
  static Future<RepoSshKey> repoSshKey(String path) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) throw StateError(_missingLibraryErrorWithPaths());

    return RepoSshKey.fromJson(await Isolate.run(() => ffi.repoSshKey(path)));
  }

  /// Has the repository at [path] use the key at [keyPath], or the default.
  static Future<GitActionResult> setRepoSshKey(String path, String? keyPath) =>
      _credentialAction(
        'set repository SSH key',
        (ffi) =>
            () => ffi.repoSshKeySet(path, keyPath ?? ''),
      );

  /// Runs what [prepare] returns in an isolate; it returns an error or null.
  static Future<GitActionResult> _credentialAction(
    String name,
    String? Function() Function(GitFfi ffi) prepare,
  ) async {
    final ffi = GitFfi.instanceOrNull;
    if (ffi == null) return const GitActionResult.failure(_missingLibraryError);

    final error = await Isolate.run(prepare(ffi));
    ActionLog.instance.record(name, success: error == null, detail: error);
    return error == null
        ? const GitActionResult.success()
        : GitActionResult.failure(error);
  }

  static const _missingLibraryError =
      'branchi_core native library not found. Build it with '
      '`cargo build -p branchi-core` and rerun the app.';

  /// [_missingLibraryError] plus the exact paths that were tried, so a
  /// failure report says where to look instead of just "not found".
  static String _missingLibraryErrorWithPaths() {
    final tried = GitFfi.lastAttemptedPaths;
    if (tried.isEmpty) return _missingLibraryError;
    return '$_missingLibraryError\nTried:\n${tried.map((p) => '  $p').join('\n')}';
  }
}
