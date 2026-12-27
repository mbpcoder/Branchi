import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

/// Thrown by [GitFfi]'s JSON-returning calls (log/branches/commitDiff) when
/// the underlying git operation fails.
class GitFfiException implements Exception {
  GitFfiException(this.message, {this.hook, this.rejected, this.signing});

  final String message;

  /// The git hook that stopped it, if one did.
  final HookFailure? hook;

  /// Set for a push that the server's branch is in the way of.
  final PushRejected? rejected;

  /// Set when a commit or tag couldn't be signed.
  final SigningFailure? signing;

  @override
  String toString() => message;
}

/// Why an ordinary push was refused: the server's branch has commits that
/// aren't known here yet, or that are but aren't in the local branch.
enum PushRejected { fetchFirst, diverged }

/// A git hook that refused an action, and what it printed.
class HookFailure {
  const HookFailure({required this.name, required this.output});

  HookFailure.fromJson(Map<String, dynamic> json)
      : name = json['name'] as String,
        output = json['output'] as String;

  final String name;
  final String output;
}

/// Why a commit or tag couldn't be signed.
class SigningFailure {
  const SigningFailure({required this.output, this.rebaseStopped = false});

  SigningFailure.fromJson(Map<String, dynamic> json)
      : output = json['output'] as String,
        rebaseStopped = json['rebase_stopped'] as bool;

  final String output;

  /// A rebase went on until there: it is to be continued, without a message,
  /// instead of doing the same again.
  final bool rebaseStopped;
}

typedef _InitLoggingNative = Void Function();
typedef _InitLoggingDart = void Function();

/// Core functions taking strings, some also a flag.
typedef _Strings1 = Pointer<Utf8> Function(Pointer<Utf8>);
typedef _Strings2 = Pointer<Utf8> Function(Pointer<Utf8>, Pointer<Utf8>);
typedef _Strings3 = Pointer<Utf8> Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>);
typedef _Strings4 = Pointer<Utf8> Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>);
typedef _Strings2FlagNative = Pointer<Utf8> Function(Pointer<Utf8>, Pointer<Utf8>, Bool);
typedef _Strings2Flag = Pointer<Utf8> Function(Pointer<Utf8>, Pointer<Utf8>, bool);

typedef _Strings3FlagNative = Pointer<Utf8> Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>, Bool);
typedef _Strings3Flag = Pointer<Utf8> Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>, bool);
typedef _Strings4FlagNative = Pointer<Utf8> Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>, Bool);
typedef _Strings4Flag = Pointer<Utf8> Function(Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>, Pointer<Utf8>, bool);

typedef _InitNative = Pointer<Utf8> Function(Pointer<Utf8> path);
typedef _InitDart = Pointer<Utf8> Function(Pointer<Utf8> path);

typedef _CloneNative = Pointer<Utf8> Function(
  Pointer<Utf8> url,
  Pointer<Utf8> path,
);
typedef _CloneDart = Pointer<Utf8> Function(
  Pointer<Utf8> url,
  Pointer<Utf8> path,
);

typedef _MoveToTrashNative = Pointer<Utf8> Function(Pointer<Utf8> path);
typedef _MoveToTrashDart = Pointer<Utf8> Function(Pointer<Utf8> path);

typedef _FindFilesNative = Pointer<Utf8> Function(
  Pointer<Utf8> root,
  Pointer<Utf8> query,
  IntPtr limit,
  Bool refresh,
);
typedef _FindFilesDart = Pointer<Utf8> Function(
  Pointer<Utf8> root,
  Pointer<Utf8> query,
  int limit,
  bool refresh,
);

typedef _SearchContentNative = Pointer<Utf8> Function(
  Pointer<Utf8> root,
  Pointer<Utf8> query,
  Bool regex,
  Bool caseSensitive,
  Bool wholeWord,
  IntPtr maxMatches,
);
typedef _SearchContentDart = Pointer<Utf8> Function(
  Pointer<Utf8> root,
  Pointer<Utf8> query,
  bool regex,
  bool caseSensitive,
  bool wholeWord,
  int maxMatches,
);

typedef _BlameNative = Pointer<Utf8> Function(
  Pointer<Utf8> path,
  Pointer<Utf8> relPath,
  Pointer<Utf8> contents,
);
typedef _BlameDart = Pointer<Utf8> Function(
  Pointer<Utf8> path,
  Pointer<Utf8> relPath,
  Pointer<Utf8> contents,
);

typedef _SetPruneOnFetchNative = Void Function(Bool enabled);
typedef _SetPruneOnFetchDart = void Function(bool enabled);

typedef _IsRepositoryNative = Bool Function(Pointer<Utf8> path);
typedef _IsRepositoryDart = bool Function(Pointer<Utf8> path);

typedef _LogNative = Pointer<Utf8> Function(Pointer<Utf8> path, IntPtr limit);
typedef _LogDart = Pointer<Utf8> Function(Pointer<Utf8> path, int limit);

typedef _CommitStatsNative = Pointer<Utf8> Function(
  Pointer<Utf8> path,
  Int64 since,
  Int64 until,
  Int64 previousSince,
);
typedef _CommitStatsDart = Pointer<Utf8> Function(
  Pointer<Utf8> path,
  int since,
  int until,
  int previousSince,
);

typedef _BranchReportNative = Pointer<Utf8> Function(Pointer<Utf8> path);
typedef _BranchReportDart = Pointer<Utf8> Function(Pointer<Utf8> path);

typedef _BranchesNative = Pointer<Utf8> Function(
  Pointer<Utf8> path,
  Pointer<Utf8> compareBase,
);
typedef _BranchesDart = Pointer<Utf8> Function(
  Pointer<Utf8> path,
  Pointer<Utf8> compareBase,
);

typedef _CommitDiffNative = Pointer<Utf8> Function(
  Pointer<Utf8> path,
  Pointer<Utf8> commitId,
);
typedef _CommitDiffDart = Pointer<Utf8> Function(
  Pointer<Utf8> path,
  Pointer<Utf8> commitId,
);

typedef _CommitRangeDiffNative = Pointer<Utf8> Function(
  Pointer<Utf8> path,
  Pointer<Utf8> oldest,
  Pointer<Utf8> newest,
);
typedef _CommitRangeDiffDart = Pointer<Utf8> Function(
  Pointer<Utf8> path,
  Pointer<Utf8> oldest,
  Pointer<Utf8> newest,
);

typedef _CheckoutBranchNative = Pointer<Utf8> Function(
  Pointer<Utf8> path,
  Pointer<Utf8> name,
);
typedef _CheckoutBranchDart = Pointer<Utf8> Function(
  Pointer<Utf8> path,
  Pointer<Utf8> name,
);

typedef _CreateBranchNative = Pointer<Utf8> Function(
  Pointer<Utf8> path,
  Pointer<Utf8> name,
  Pointer<Utf8> from,
);
typedef _CreateBranchDart = Pointer<Utf8> Function(
  Pointer<Utf8> path,
  Pointer<Utf8> name,
  Pointer<Utf8> from,
);

typedef _DeleteBranchNative = Pointer<Utf8> Function(
  Pointer<Utf8> path,
  Pointer<Utf8> name,
  Bool isRemote,
);
typedef _DeleteBranchDart = Pointer<Utf8> Function(
  Pointer<Utf8> path,
  Pointer<Utf8> name,
  bool isRemote,
);

typedef _UpdateBranchNative = Pointer<Utf8> Function(
  Pointer<Utf8> path,
  Pointer<Utf8> name,
  Bool isRemote,
  Bool background,
);
typedef _UpdateBranchDart = Pointer<Utf8> Function(
  Pointer<Utf8> path,
  Pointer<Utf8> name,
  bool isRemote,
  bool background,
);

typedef _StatusNative = Pointer<Utf8> Function(Pointer<Utf8> path);
typedef _StatusDart = Pointer<Utf8> Function(Pointer<Utf8> path);

typedef _Str1 = Pointer<Utf8> Function(Pointer<Utf8> a);
typedef _Str2 = Pointer<Utf8> Function(Pointer<Utf8> a, Pointer<Utf8> b);
typedef _Str3 = Pointer<Utf8> Function(
  Pointer<Utf8> a,
  Pointer<Utf8> b,
  Pointer<Utf8> c,
);
typedef _Str4 = Pointer<Utf8> Function(
  Pointer<Utf8> a,
  Pointer<Utf8> b,
  Pointer<Utf8> c,
  Pointer<Utf8> d,
);
typedef _StageNative = Pointer<Utf8> Function(
  Pointer<Utf8> path,
  Pointer<Utf8> filePath,
);
typedef _StageDart = Pointer<Utf8> Function(
  Pointer<Utf8> path,
  Pointer<Utf8> filePath,
);

typedef _UnstageNative = Pointer<Utf8> Function(
  Pointer<Utf8> path,
  Pointer<Utf8> filePath,
);
typedef _UnstageDart = Pointer<Utf8> Function(
  Pointer<Utf8> path,
  Pointer<Utf8> filePath,
);

typedef _WorkingDiffNative = Pointer<Utf8> Function(
  Pointer<Utf8> path,
  Pointer<Utf8> filePath,
  Bool staged,
);
typedef _WorkingDiffDart = Pointer<Utf8> Function(
  Pointer<Utf8> path,
  Pointer<Utf8> filePath,
  bool staged,
);

typedef _ResolveCommitNative = Pointer<Utf8> Function(
  Pointer<Utf8> path,
  Pointer<Utf8> rev,
);
typedef _ResolveCommitDart = Pointer<Utf8> Function(
  Pointer<Utf8> path,
  Pointer<Utf8> rev,
);

typedef _ChangeStatsNative = Pointer<Utf8> Function(
  Pointer<Utf8> path,
  Pointer<Utf8> from,
  Pointer<Utf8> to,
);
typedef _ChangeStatsDart = Pointer<Utf8> Function(
  Pointer<Utf8> path,
  Pointer<Utf8> from,
  Pointer<Utf8> to,
);

typedef _RemotesNative = Pointer<Utf8> Function(Pointer<Utf8> path);
typedef _RemotesDart = Pointer<Utf8> Function(Pointer<Utf8> path);

typedef _AddRemoteNative = Pointer<Utf8> Function(
  Pointer<Utf8> path,
  Pointer<Utf8> name,
  Pointer<Utf8> url,
);
typedef _AddRemoteDart = Pointer<Utf8> Function(
  Pointer<Utf8> path,
  Pointer<Utf8> name,
  Pointer<Utf8> url,
);

typedef _SetRemoteUrlNative = Pointer<Utf8> Function(
  Pointer<Utf8> path,
  Pointer<Utf8> name,
  Pointer<Utf8> url,
);
typedef _SetRemoteUrlDart = Pointer<Utf8> Function(
  Pointer<Utf8> path,
  Pointer<Utf8> name,
  Pointer<Utf8> url,
);

typedef _RemoveRemoteNative = Pointer<Utf8> Function(
  Pointer<Utf8> path,
  Pointer<Utf8> name,
);
typedef _RemoveRemoteDart = Pointer<Utf8> Function(
  Pointer<Utf8> path,
  Pointer<Utf8> name,
);

typedef _SshPromptNative = Void Function(Uint64 id, Pointer<Utf8> prompt);

typedef _GlobalConfigGetNative = Pointer<Utf8> Function();
typedef _GlobalConfigGetDart = Pointer<Utf8> Function();

typedef _GlobalConfigSetNative = Pointer<Utf8> Function(
  Pointer<Utf8> name,
  Pointer<Utf8> email,
);
typedef _GlobalConfigSetDart = Pointer<Utf8> Function(
  Pointer<Utf8> name,
  Pointer<Utf8> email,
);

typedef _FreeStringNative = Void Function(Pointer<Utf8> ptr);
typedef _FreeStringDart = void Function(Pointer<Utf8> ptr);

/// Loads the `branchi_core` cdylib and exposes its C ABI (see
/// `core/src/ffi.rs`) as typed Dart functions.
///
/// This is a hand-written binding rather than a generated one (e.g. via
/// `flutter_rust_bridge`) to keep the surface small and explicit; if the
/// bridged surface grows much beyond init/clone/open, switch to codegen.
class GitFfi {
  GitFfi._(DynamicLibrary lib)
      : _initLogging = lib.lookupFunction<_InitLoggingNative,
            _InitLoggingDart>('branchi_init_logging'),
        _init = lib.lookupFunction<_InitNative, _InitDart>('branchi_init'),
        _clone =
            lib.lookupFunction<_CloneNative, _CloneDart>('branchi_clone'),
        _isRepository = lib.lookupFunction<_IsRepositoryNative,
            _IsRepositoryDart>('branchi_is_repository'),
        _log = lib.lookupFunction<_LogNative, _LogDart>('branchi_log'),
        _commitStats =
            lib.lookupFunction<_CommitStatsNative, _CommitStatsDart>(
          'branchi_commit_stats',
        ),
        _branchReport =
            lib.lookupFunction<_BranchReportNative, _BranchReportDart>(
          'branchi_branch_report',
        ),
        _branches = lib.lookupFunction<_BranchesNative, _BranchesDart>(
          'branchi_branches_compared_with',
        ),
        _commitDiff =
            lib.lookupFunction<_CommitDiffNative, _CommitDiffDart>(
          'branchi_commit_diff',
        ),
        _commitRangeDiff =
            lib.lookupFunction<_CommitRangeDiffNative, _CommitRangeDiffDart>(
          'branchi_commit_range_diff',
        ),
        _checkoutBranch =
            lib.lookupFunction<_CheckoutBranchNative, _CheckoutBranchDart>(
          'branchi_checkout_branch',
        ),
        _createBranch =
            lib.lookupFunction<_CreateBranchNative, _CreateBranchDart>(
          'branchi_create_branch',
        ),
        _deleteBranch =
            lib.lookupFunction<_DeleteBranchNative, _DeleteBranchDart>(
          'branchi_delete_branch',
        ),
        _updateBranch =
            lib.lookupFunction<_UpdateBranchNative, _UpdateBranchDart>(
          'branchi_update_branch',
        ),
        _status =
            lib.lookupFunction<_StatusNative, _StatusDart>('branchi_status'),
        _stage =
            lib.lookupFunction<_StageNative, _StageDart>('branchi_stage'),
        _unstage = lib.lookupFunction<_UnstageNative, _UnstageDart>(
          'branchi_unstage',
        ),
        _discardFiles = lib.lookupFunction<_Strings2, _Strings2>(
          'branchi_discard_files',
        ),
        _discards = lib.lookupFunction<_Strings1, _Strings1>(
          'branchi_discards',
        ),
        _discardDiff = lib.lookupFunction<_Strings2, _Strings2>(
          'branchi_discard_diff',
        ),
        _discardFilePatch = lib.lookupFunction<_Strings3, _Strings3>(
          'branchi_discard_file_patch',
        ),
        _restoreDiscard = lib.lookupFunction<_Strings3FlagNative, _Strings3Flag>(
          'branchi_restore_discard',
        ),
        _deleteDiscard = lib.lookupFunction<_Strings2, _Strings2>(
          'branchi_delete_discard',
        ),
        _deleteOldDiscards = lib.lookupFunction<_Strings1, _Strings1>(
          'branchi_delete_old_discards',
        ),
        _stashes = lib.lookupFunction<_Strings1, _Strings1>(
          'branchi_stashes',
        ),
        _stashFiles = lib.lookupFunction<_Strings2, _Strings2>(
          'branchi_stash_files',
        ),
        _stashSave = lib.lookupFunction<_Strings2, _Strings2>(
          'branchi_stash_save',
        ),
        _stashApply = lib.lookupFunction<_Strings2FlagNative, _Strings2Flag>(
          'branchi_stash_apply',
        ),
        _stashDrop = lib.lookupFunction<_Strings2, _Strings2>(
          'branchi_stash_drop',
        ),
        _stashBranch = lib.lookupFunction<_Strings3, _Strings3>(
          'branchi_stash_branch',
        ),
        _worktrees = lib.lookupFunction<_Strings1, _Strings1>(
          'branchi_worktrees',
        ),
        _addWorktree = lib.lookupFunction<_Strings4, _Strings4>(
          'branchi_add_worktree',
        ),
        _lockWorktree = lib.lookupFunction<_Strings2FlagNative, _Strings2Flag>(
          'branchi_lock_worktree',
        ),
        _removeWorktree = lib.lookupFunction<_Strings2FlagNative, _Strings2Flag>(
          'branchi_remove_worktree',
        ),
        _workingDiff =
            lib.lookupFunction<_WorkingDiffNative, _WorkingDiffDart>(
          'branchi_working_diff',
        ),
        _commit = lib.lookupFunction<_Strings2FlagNative, _Strings2Flag>(
          'branchi_commit',
        ),
        _push = lib.lookupFunction<_Strings3FlagNative, _Strings3Flag>(
          'branchi_push',
        ),
        _forcePushPreview = lib.lookupFunction<_Strings2, _Strings2>(
          'branchi_force_push_preview',
        ),
        _forcePush = lib.lookupFunction<_Strings3FlagNative, _Strings3Flag>(
          'branchi_force_push',
        ),
        _hooks = lib.lookupFunction<_Strings1, _Strings1>('branchi_hooks'),
        _readHook = lib.lookupFunction<_Strings2, _Strings2>(
          'branchi_read_hook',
        ),
        _saveHook = lib.lookupFunction<_Strings3, _Strings3>(
          'branchi_save_hook',
        ),
        _enableHook = lib.lookupFunction<_Strings2FlagNative, _Strings2Flag>(
          'branchi_enable_hook',
        ),
        _deleteHook = lib.lookupFunction<_Strings2, _Strings2>(
          'branchi_delete_hook',
        ),
        _lfsState = lib.lookupFunction<_Strings1, _Strings1>(
          'branchi_lfs_state',
        ),
        _lfsPatterns = lib.lookupFunction<_Strings1, _Strings1>(
          'branchi_lfs_patterns',
        ),
        _lfsTrack = lib.lookupFunction<_Strings2FlagNative, _Strings2Flag>(
          'branchi_lfs_track',
        ),
        _lfsUntrack = lib.lookupFunction<_Strings3, _Strings3>(
          'branchi_lfs_untrack',
        ),
        _lfsDownload = lib.lookupFunction<_Strings1, _Strings1>(
          'branchi_lfs_download',
        ),
        _submodules = lib.lookupFunction<_Strings1, _Strings1>(
          'branchi_submodules',
        ),
        _updateSubmodules = lib.lookupFunction<_Strings2, _Strings2>(
          'branchi_update_submodules',
        ),
        _addSubmodule = lib.lookupFunction<_Strings4, _Strings4>(
          'branchi_add_submodule',
        ),
        _setSubmodule = lib.lookupFunction<_Strings4, _Strings4>(
          'branchi_set_submodule',
        ),
        _syncSubmodule = lib.lookupFunction<_Strings2, _Strings2>(
          'branchi_sync_submodule',
        ),
        _removeSubmodule =
            lib.lookupFunction<_Strings2FlagNative, _Strings2Flag>(
          'branchi_remove_submodule',
        ),
        _resolveCommit =
            lib.lookupFunction<_ResolveCommitNative, _ResolveCommitDart>(
          'branchi_resolve_commit',
        ),
        _changeStats =
            lib.lookupFunction<_ChangeStatsNative, _ChangeStatsDart>(
          'branchi_change_stats',
        ),
        _remotes = lib.lookupFunction<_RemotesNative, _RemotesDart>(
          'branchi_remotes',
        ),
        _addRemote = lib.lookupFunction<_AddRemoteNative, _AddRemoteDart>(
          'branchi_add_remote',
        ),
        _setRemoteUrl =
            lib.lookupFunction<_SetRemoteUrlNative, _SetRemoteUrlDart>(
          'branchi_set_remote_url',
        ),
        _renameRemote = lib.lookupFunction<_Strings3, _Strings3>(
          'branchi_rename_remote',
        ),
        _removeRemote =
            lib.lookupFunction<_RemoveRemoteNative, _RemoveRemoteDart>(
          'branchi_remove_remote',
        ),
        _globalConfigGet = lib.lookupFunction<_GlobalConfigGetNative,
            _GlobalConfigGetDart>('branchi_global_config_get'),
        _globalConfigSet = lib.lookupFunction<_GlobalConfigSetNative,
            _GlobalConfigSetDart>('branchi_global_config_set'),
        _commitSelected =
            lib.lookupFunction<_Strings3FlagNative, _Strings3Flag>(
          'branchi_commit_selected',
        ),
        _ignored = lib.lookupFunction<_Str2, _Str2>('branchi_ignored'),
        _globalProxyGet = lib.lookupFunction<_GlobalConfigGetNative,
            _GlobalConfigGetDart>('branchi_global_proxy_get'),
        _globalProxySet =
            lib.lookupFunction<_Str1, _Str1>('branchi_global_proxy_set'),
        _repoProxyGet =
            lib.lookupFunction<_Str2, _Str2>('branchi_repo_proxy_get'),
        _repoProxySet =
            lib.lookupFunction<_Str4, _Str4>('branchi_repo_proxy_set'),
        _blame = lib.lookupFunction<_BlameNative, _BlameDart>('branchi_blame'),
        _gcmStatus = lib.lookupFunction<_GlobalConfigGetNative,
            _GlobalConfigGetDart>('branchi_gcm_status'),
        _credentialHosts = lib.lookupFunction<_GlobalConfigGetNative,
            _GlobalConfigGetDart>('branchi_credential_hosts'),
        _credentialHostSet =
            lib.lookupFunction<_Str2, _Str2>('branchi_credential_host_set'),
        _credentialHostRemove =
            lib.lookupFunction<_Str1, _Str1>('branchi_credential_host_remove'),
        _signIn = lib.lookupFunction<_Str2, _Str2>('branchi_sign_in'),
        _signOut = lib.lookupFunction<_Str2, _Str2>('branchi_sign_out'),
        _repoAccounts =
            lib.lookupFunction<_Str1, _Str1>('branchi_repo_accounts'),
        _repoAccountSet =
            lib.lookupFunction<_Str3, _Str3>('branchi_repo_account_set'),
        _setSshPromptHandler = lib.lookupFunction<
            Void Function(Pointer<NativeFunction<_SshPromptNative>>),
            void Function(Pointer<NativeFunction<_SshPromptNative>>)>(
          'branchi_set_ssh_prompt_handler',
        ),
        _sshAnswer = lib.lookupFunction<Void Function(Uint64, Pointer<Utf8>),
            void Function(int, Pointer<Utf8>)>('branchi_ssh_answer'),
        _sshKeys = lib.lookupFunction<_GlobalConfigGetNative,
            _GlobalConfigGetDart>('branchi_ssh_keys'),
        _sshCreateKey =
            lib.lookupFunction<_Str4, _Str4>('branchi_ssh_create_key'),
        _sshHostKeys = lib.lookupFunction<_GlobalConfigGetNative,
            _GlobalConfigGetDart>('branchi_ssh_host_keys'),
        _sshSetHostKey =
            lib.lookupFunction<_Str2, _Str2>('branchi_ssh_set_host_key'),
        _repoSshKey = lib.lookupFunction<_Str1, _Str1>('branchi_repo_ssh_key'),
        _repoSshKeySet =
            lib.lookupFunction<_Str2, _Str2>('branchi_repo_ssh_key_set'),
        _mergePreview = lib.lookupFunction<_Str2, _Str2>(
          'branchi_merge_preview',
        ),
        _merge = lib.lookupFunction<_Strings4FlagNative, _Strings4Flag>(
          'branchi_merge',
        ),
        _mergeState = lib.lookupFunction<_Str1, _Str1>('branchi_merge_state'),
        _abortMerge = lib.lookupFunction<_Str1, _Str1>('branchi_abort_merge'),
        _resolveConflict = lib.lookupFunction<_Str3, _Str3>(
          'branchi_resolve_conflict',
        ),
        _rebase = lib.lookupFunction<_Str2, _Str2>('branchi_rebase'),
        _unmergedCommits = lib.lookupFunction<_Str3, _Str3>(
          'branchi_unmerged_commits',
        ),
        _continueRebase = lib.lookupFunction<_Str2, _Str2>(
          'branchi_continue_rebase',
        ),
        _skipRebase = lib.lookupFunction<_Str1, _Str1>(
          'branchi_skip_rebase_commit',
        ),
        _rebaseRange =
            lib.lookupFunction<_Str2, _Str2>('branchi_rebase_range'),
        _interactiveRebase =
            lib.lookupFunction<_Str2, _Str2>('branchi_interactive_rebase'),
        _saveCommitsAsPatch = lib
            .lookupFunction<_Str2, _Str2>('branchi_save_commits_as_patch'),
        _saveChangesAsPatch = lib
            .lookupFunction<_Str2, _Str2>('branchi_save_changes_as_patch'),
        _patchInfo = lib.lookupFunction<_Str1, _Str1>('branchi_patch_info'),
        _applyPatch = lib.lookupFunction<_Str2, _Str2>('branchi_apply_patch'),
        _fileHistory =
            lib.lookupFunction<_Str2, _Str2>('branchi_file_history'),
        _fileCommitDiff =
            lib.lookupFunction<_Str4, _Str4>('branchi_file_commit_diff'),
        _commitFilePatch =
            lib.lookupFunction<_Str4, _Str4>('branchi_commit_file_patch'),
        _imageDiff = lib.lookupFunction<_Str2, _Str2>('branchi_image_diff'),
        _logPage = lib.lookupFunction<_Str2, _Str2>('branchi_log_page'),
        _lastCommit = lib.lookupFunction<_Str1, _Str1>('branchi_last_commit'),
        _commitSuggestions =
            lib.lookupFunction<_Str1, _Str1>('branchi_commit_suggestions'),
        _amend = lib.lookupFunction<_Str2, _Str2>('branchi_amend'),
        _undoCommit = lib.lookupFunction<_Str2, _Str2>('branchi_undo_commit'),
        _revertCommit = lib.lookupFunction<_Str2, _Str2>('branchi_revert_commit'),
        _cherryPick = lib.lookupFunction<_Str2, _Str2>('branchi_cherry_pick'),
        _stageLines = lib.lookupFunction<_Str3, _Str3>('branchi_stage_lines'),
        _renameBranch =
            lib.lookupFunction<_Str3, _Str3>('branchi_rename_branch'),
        _checkoutDetached =
            lib.lookupFunction<_Str2, _Str2>('branchi_checkout_detached'),
        _detachedHead =
            lib.lookupFunction<_Str1, _Str1>('branchi_detached_head'),
        _tags = lib.lookupFunction<_Str1, _Str1>('branchi_tags'),
        _createTag = lib.lookupFunction<_Str4, _Str4>('branchi_create_tag'),
        _skipSigning = lib.lookupFunction<Void Function(Bool), void Function(bool)>(
            'branchi_skip_signing'),
        _globalSigningGet = lib.lookupFunction<_GlobalConfigGetNative,
            _GlobalConfigGetDart>('branchi_global_signing_get'),
        _globalSigningSet =
            lib.lookupFunction<_Str1, _Str1>('branchi_global_signing_set'),
        _gpgKeys = lib.lookupFunction<_GlobalConfigGetNative,
            _GlobalConfigGetDart>('branchi_gpg_keys'),
        _commitSignature =
            lib.lookupFunction<_Str2, _Str2>('branchi_commit_signature'),
        _deleteTag = lib.lookupFunction<_Str3, _Str3>('branchi_delete_tag'),
        _pushTag = lib.lookupFunction<_Strings3FlagNative, _Strings3Flag>(
          'branchi_push_tag',
        ),
        _setPruneOnFetch =
            lib.lookupFunction<_SetPruneOnFetchNative, _SetPruneOnFetchDart>(
          'branchi_set_prune_on_fetch',
        ),
        _searchContent =
            lib.lookupFunction<_SearchContentNative, _SearchContentDart>(
          'branchi_search_content',
        ),
        _findFiles = lib.lookupFunction<_FindFilesNative, _FindFilesDart>(
          'branchi_find_files',
        ),
        _moveToTrash =
            lib.lookupFunction<_MoveToTrashNative, _MoveToTrashDart>(
          'branchi_move_to_trash',
        ),
        _freeString = lib.lookupFunction<_FreeStringNative, _FreeStringDart>(
          'branchi_free_string',
        );

  static GitFfi? _instance;

  /// Paths tried by the most recent [instanceOrNull] lookup that didn't
  /// already have a cached instance. Populated even on success, so a
  /// caller can report exactly where it looked when diagnosing a failure.
  static List<String> lastAttemptedPaths = const [];

  /// The loaded binding, or null if the native library couldn't be found
  /// (e.g. it hasn't been built yet during development).
  static GitFfi? get instanceOrNull {
    if (_instance != null) return _instance;
    final lib = _tryLoadLibrary();
    if (lib == null) return null;
    final instance = GitFfi._(lib);
    instance._initLogging();
    return _instance = instance;
  }

  final _InitLoggingDart _initLogging;
  final _InitDart _init;
  final _CloneDart _clone;
  final _IsRepositoryDart _isRepository;
  final _LogDart _log;
  final _CommitStatsDart _commitStats;
  final _BranchReportDart _branchReport;
  final _BranchesDart _branches;
  final _CommitDiffDart _commitDiff;
  final _CommitRangeDiffDart _commitRangeDiff;
  final _CheckoutBranchDart _checkoutBranch;
  final _CreateBranchDart _createBranch;
  final _DeleteBranchDart _deleteBranch;
  final _UpdateBranchDart _updateBranch;
  final _StatusDart _status;
  final _StageDart _stage;
  final _UnstageDart _unstage;
  final _Strings2 _discardFiles;
  final _Strings1 _discards;
  final _Strings2 _discardDiff;
  final _Strings3 _discardFilePatch;
  final _Strings3Flag _restoreDiscard;
  final _Strings2 _deleteDiscard;
  final _Strings1 _deleteOldDiscards;
  final _Strings1 _stashes;
  final _Strings2 _stashFiles;
  final _Strings2 _stashSave;
  final _Strings2Flag _stashApply;
  final _Strings2 _stashDrop;
  final _Strings3 _stashBranch;
  final _Strings1 _worktrees;
  final _Strings4 _addWorktree;
  final _Strings2Flag _lockWorktree;
  final _Strings2Flag _removeWorktree;
  final _WorkingDiffDart _workingDiff;
  final _Strings2Flag _commit;
  final _Strings3Flag _push;
  final _Strings2 _forcePushPreview;
  final _Strings3Flag _forcePush;
  final _Strings1 _hooks;
  final _Strings2 _readHook;
  final _Strings3 _saveHook;
  final _Strings2Flag _enableHook;
  final _Strings2 _deleteHook;
  final _Strings1 _lfsState;
  final _Strings1 _lfsPatterns;
  final _Strings2Flag _lfsTrack;
  final _Strings3 _lfsUntrack;
  final _Strings1 _lfsDownload;
  final _Strings1 _submodules;
  final _Strings2 _updateSubmodules;
  final _Strings4 _addSubmodule;
  final _Strings4 _setSubmodule;
  final _Strings2 _syncSubmodule;
  final _Strings2Flag _removeSubmodule;
  final _ResolveCommitDart _resolveCommit;
  final _ChangeStatsDart _changeStats;
  final _RemotesDart _remotes;
  final _AddRemoteDart _addRemote;
  final _SetRemoteUrlDart _setRemoteUrl;
  final _Strings3 _renameRemote;
  final _RemoveRemoteDart _removeRemote;
  final _GlobalConfigGetDart _globalConfigGet;
  final _GlobalConfigSetDart _globalConfigSet;
  final _Strings3Flag _commitSelected;
  final _Str2 _ignored;
  final _GlobalConfigGetDart _globalProxyGet;
  final _Str1 _globalProxySet;
  final _Str2 _repoProxyGet;
  final _Str4 _repoProxySet;
  final _GlobalConfigGetDart _gcmStatus;
  final _GlobalConfigGetDart _credentialHosts;
  final _Str2 _credentialHostSet;
  final _Str1 _credentialHostRemove;
  final _Str2 _signIn;
  final _Str2 _signOut;
  final _Str1 _repoAccounts;
  final _Str3 _repoAccountSet;
  final void Function(Pointer<NativeFunction<_SshPromptNative>>)
      _setSshPromptHandler;
  final void Function(int, Pointer<Utf8>) _sshAnswer;
  final _GlobalConfigGetDart _sshKeys;
  final _Str4 _sshCreateKey;
  final _GlobalConfigGetDart _sshHostKeys;
  final _Str2 _sshSetHostKey;
  final _Str1 _repoSshKey;
  final _Str2 _repoSshKeySet;
  final _MoveToTrashDart _moveToTrash;
  final _FindFilesDart _findFiles;
  final _SearchContentDart _searchContent;
  final _BlameDart _blame;
  final _SetPruneOnFetchDart _setPruneOnFetch;
  final _Str2 _fileHistory;
  final _Str4 _fileCommitDiff;
  final _Str4 _commitFilePatch;
  final _Str2 _imageDiff;
  final _Str2 _logPage;
  final _Str1 _lastCommit;
  final _Str1 _commitSuggestions;
  final _Str2 _amend;
  final _Str2 _undoCommit;
  final _Str2 _revertCommit;
  final _Str2 _cherryPick;
  final _Str3 _stageLines;
  final _Str3 _renameBranch;
  final _Str2 _checkoutDetached;
  final _Str1 _detachedHead;
  final _Str1 _tags;
  final _Str4 _createTag;
  final void Function(bool) _skipSigning;
  final _GlobalConfigGetDart _globalSigningGet;
  final _Str1 _globalSigningSet;
  final _GlobalConfigGetDart _gpgKeys;
  final _Str2 _commitSignature;
  final _Str3 _deleteTag;
  final _Strings3Flag _pushTag;
  final _Str2 _mergePreview;
  final _Strings4Flag _merge;
  final _Str1 _mergeState;
  final _Str1 _abortMerge;
  final _Str3 _resolveConflict;
  final _Str3 _unmergedCommits;
  final _Str2 _rebase;
  final _Str2 _continueRebase;
  final _Str1 _skipRebase;
  final _Str2 _rebaseRange;
  final _Str2 _interactiveRebase;
  final _Str2 _saveCommitsAsPatch;
  final _Str2 _saveChangesAsPatch;
  final _Str1 _patchInfo;
  final _Str2 _applyPatch;

  /// Rebases the current branch onto [onto]; returns the decoded outcome.
  Map<String, dynamic> rebase(String path, String onto) =>
      _withStrings([path, onto], (p) => _consumeJsonMap(_rebase(p[0], p[1])));

  /// What deleting local branch [name] would lose: `{"commits": n,
  /// "base": "origin/master"}`, compared with [base] (null: the default
  /// branch).
  Map<String, dynamic> unmergedCommits(String path, String name, String? base) =>
      _withStrings([path, name, ?base], (p) {
        return _consumeJsonMap(
          _unmergedCommits(p[0], p[1], p.length > 2 ? p[2] : nullptr),
        );
      });

  /// Continues a stopped rebase; [message] null keeps the commit's own.
  Map<String, dynamic> continueRebase(String path, String? message) =>
      _withStrings([path, ?message], (p) {
        return _consumeJsonMap(
          _continueRebase(p[0], p.length > 1 ? p[1] : nullptr),
        );
      });

  /// Skips the commit the rebase stopped on.
  Map<String, dynamic> skipRebaseCommit(String path) =>
      _withStrings([path], (p) => _consumeJsonMap(_skipRebase(p[0])));

  /// The commits from [oldest] to the end of the current branch.
  Map<String, dynamic> rebaseRange(String path, String oldest) => _withStrings(
        [path, oldest],
        (p) => _consumeJsonMap(_rebaseRange(p[0], p[1])),
      );

  /// Starts an interactive rebase with [plan], in JSON; returns the decoded
  /// outcome.
  Map<String, dynamic> interactiveRebase(String path, String plan) =>
      _withStrings(
        [path, plan],
        (p) => _consumeJsonMap(_interactiveRebase(p[0], p[1])),
      );

  /// Writes commits to a patch file, as [options] says in JSON.
  Map<String, dynamic> saveCommitsAsPatch(String path, String options) =>
      _withStrings(
        [path, options],
        (p) => _consumeJsonMap(_saveCommitsAsPatch(p[0], p[1])),
      );

  /// Writes uncommitted changes to a patch file, as [options] says in JSON.
  void saveChangesAsPatch(String path, String options) => _withStrings(
        [path, options],
        (p) => _consumeJson(_saveChangesAsPatch(p[0], p[1])),
      );

  /// What is in patch file [file].
  Map<String, dynamic> patchInfo(String file) =>
      _withStrings([file], (p) => _consumeJsonMap(_patchInfo(p[0])));

  /// Applies a patch file, as [options] says in JSON; returns the decoded
  /// outcome.
  Map<String, dynamic> applyPatch(String path, String options) =>
      _withStrings(
        [path, options],
        (p) => _consumeJsonMap(_applyPatch(p[0], p[1])),
      );

  /// Runs [call] with [args] as native strings, freeing them afterwards.
  T _withStrings<T>(List<String> args, T Function(List<Pointer<Utf8>>) call) {
    final ptrs = [for (final a in args) a.toNativeUtf8()];
    try {
      return call(ptrs);
    } finally {
      for (final p in ptrs) {
        malloc.free(p);
      }
    }
  }

  /// What merging branch [source] into the current branch would bring in.
  Map<String, dynamic> mergePreview(String path, String source) =>
      _withStrings([path, source], (p) => _consumeJsonMap(_mergePreview(p[0], p[1])));

  /// Merges [source] into the current branch; [mode] is `merge`, `no_ff`
  /// or `squash`. Returns the decoded outcome.
  Map<String, dynamic> merge(
    String path,
    String source,
    String mode,
    String message, {
    bool skipHooks = false,
  }) =>
      _withStrings(
        [path, source, mode, message],
        (p) => _consumeJsonMap(_merge(p[0], p[1], p[2], p[3], skipHooks)),
      );

  /// The merge waiting to be finished, or null.
  Map<String, dynamic>? mergeState(String path) => _withStrings(
        [path],
        (p) => _consumeJson(_mergeState(p[0])) as Map<String, dynamic>?,
      );

  /// Aborts the merge in progress. Null on success, else the error.
  String? abortMerge(String path) =>
      _withStrings([path], (p) => _consumeError(_abortMerge(p[0])));

  /// Takes [side] (`ours` / `theirs`) whole for conflicted [file].
  String? resolveConflict(String path, String file, String side) =>
      _withStrings(
        [path, file, side],
        (p) => _consumeError(_resolveConflict(p[0], p[1], p[2])),
      );

  /// Whether fetches (Fetch, Pull, auto-pull) remove remote branches that
  /// were deleted on the remote. On by default in the core.
  void setPruneOnFetch(bool enabled) => _setPruneOnFetch(enabled);
  final _FreeStringDart _freeString;

  /// Runs `git init` at [path] via the Rust core. Returns null on success,
  /// or an error message on failure.
  String? init(String path) {
    final pathPtr = path.toNativeUtf8();
    try {
      final errPtr = _init(pathPtr);
      return _consumeError(errPtr);
    } finally {
      malloc.free(pathPtr);
    }
  }

  /// Clones [url] into [path] via the Rust core. Returns null on success,
  /// or an error message on failure.
  String? clone(String url, String path) {
    final urlPtr = url.toNativeUtf8();
    final pathPtr = path.toNativeUtf8();
    try {
      final errPtr = _clone(urlPtr, pathPtr);
      return _consumeError(errPtr);
    } finally {
      malloc.free(urlPtr);
      malloc.free(pathPtr);
    }
  }

  /// Whether [path] is the root of an openable git repository.
  bool isRepository(String path) {
    final pathPtr = path.toNativeUtf8();
    try {
      return _isRepository(pathPtr);
    } finally {
      malloc.free(pathPtr);
    }
  }

  /// Moves [path] (a file or directory) to the OS trash / Recycle Bin.
  /// Returns null on success, or an error message on failure.
  String? moveToTrash(String path) {
    final pathPtr = path.toNativeUtf8();
    try {
      return _consumeError(_moveToTrash(pathPtr));
    } finally {
      malloc.free(pathPtr);
    }
  }

  /// Fuzzy-finds files under [root] matching [query], best first. Each
  /// item is `{"path", "score", "positions"}`. [refresh] rebuilds the
  /// cached file list first. Throws [GitFfiException] on failure.
  List<dynamic> findFiles(
    String root,
    String query, {
    int limit = 50,
    bool refresh = false,
  }) {
    final rootPtr = root.toNativeUtf8();
    final queryPtr = query.toNativeUtf8();
    try {
      return _consumeJsonList(_findFiles(rootPtr, queryPtr, limit, refresh));
    } finally {
      malloc.free(rootPtr);
      malloc.free(queryPtr);
    }
  }

  /// Searches file contents under [root] for [query]. Returns
  /// `{"matches": [...], "truncated": bool}`; each match is
  /// `{"path", "line", "column", "text", "ranges"}`. Throws
  /// [GitFfiException] on failure, e.g. for an invalid regex.
  Map<String, dynamic> searchContent(
    String root,
    String query, {
    bool regex = false,
    bool caseSensitive = false,
    bool wholeWord = false,
    int maxMatches = 2000,
  }) {
    final rootPtr = root.toNativeUtf8();
    final queryPtr = query.toNativeUtf8();
    try {
      final resultPtr = _searchContent(
        rootPtr,
        queryPtr,
        regex,
        caseSensitive,
        wholeWord,
        maxMatches,
      );
      final text = resultPtr.toDartString();
      _freeString(resultPtr);
      final decoded = jsonDecode(text) as Map<String, dynamic>;
      if (decoded.containsKey('error')) {
        throw _exception(decoded);
      }
      return decoded['ok'] as Map<String, dynamic>;
    } finally {
      malloc.free(rootPtr);
      malloc.free(queryPtr);
    }
  }

  /// Blames [relPath] in the repository at [path]. With [contents], blames
  /// that text (e.g. the editor's) instead of the committed file. Each item
  /// is a hunk: `{"start_line", "lines", "commit_id", "author", "email",
  /// "time", "summary"}`. Throws [GitFfiException] on failure.
  List<dynamic> blame(String path, String relPath, {String? contents}) {
    final pathPtr = path.toNativeUtf8();
    final relPtr = relPath.toNativeUtf8();
    final contentsPtr = contents?.toNativeUtf8() ?? nullptr;
    try {
      return _consumeJsonList(_blame(pathPtr, relPtr, contentsPtr));
    } finally {
      malloc.free(pathPtr);
      malloc.free(relPtr);
      if (contentsPtr != nullptr) malloc.free(contentsPtr);
    }
  }

  String? _consumeError(Pointer<Utf8> errPtr) {
    if (errPtr == nullptr) return null;
    final message = errPtr.toDartString();
    _freeString(errPtr);
    return message;
  }

  /// Commit history reachable from HEAD (newest first, at most [limit]
  /// entries), as raw decoded JSON list entries. Throws a [GitFfiException]
  /// on failure.
  List<dynamic> log(String path, int limit) {
    final pathPtr = path.toNativeUtf8();
    try {
      return _consumeJsonList(_log(pathPtr, limit));
    } finally {
      malloc.free(pathPtr);
    }
  }

  /// Commits whose author date is in [since, until] (Unix seconds) with
  /// line counts, the commit count in [previousSince, since), and every
  /// author's whole-history span, as raw decoded JSON. Throws a
  /// [GitFfiException] on failure.
  Map<String, dynamic> commitStats(
    String path,
    int since,
    int until,
    int previousSince,
  ) {
    final pathPtr = path.toNativeUtf8();
    try {
      return _consumeJsonMap(
        _commitStats(pathPtr, since, until, previousSince),
      );
    } finally {
      malloc.free(pathPtr);
    }
  }

  /// Every local branch compared with the base branch, as raw decoded
  /// JSON. Throws a [GitFfiException] on failure.
  Map<String, dynamic> branchReport(String path) {
    final pathPtr = path.toNativeUtf8();
    try {
      return _consumeJsonMap(_branchReport(pathPtr));
    } finally {
      malloc.free(pathPtr);
    }
  }

  /// Local and remote-tracking branches, as raw decoded JSON list entries.
  /// Local branches are counted ahead/behind against [compareBase], or the
  /// default branch when it's null. Throws a [GitFfiException] on failure.
  List<dynamic> branches(String path, {String? compareBase}) {
    final pathPtr = path.toNativeUtf8();
    final basePtr = compareBase?.toNativeUtf8() ?? nullptr;
    try {
      return _consumeJsonList(_branches(pathPtr, basePtr));
    } finally {
      malloc.free(pathPtr);
      if (basePtr != nullptr) malloc.free(basePtr);
    }
  }

  /// The file-level diff of [commitId] against its first parent, as raw
  /// decoded JSON list entries. Throws a [GitFfiException] on failure.
  List<dynamic> commitDiff(String path, String commitId) {
    final pathPtr = path.toNativeUtf8();
    final commitIdPtr = commitId.toNativeUtf8();
    try {
      return _consumeJsonList(_commitDiff(pathPtr, commitIdPtr));
    } finally {
      malloc.free(pathPtr);
      malloc.free(commitIdPtr);
    }
  }

  /// The net file-level diff of the commits [oldest] through [newest], as
  /// raw decoded JSON list entries. Throws a [GitFfiException] on failure.
  List<dynamic> commitRangeDiff(String path, String oldest, String newest) {
    final pathPtr = path.toNativeUtf8();
    final oldestPtr = oldest.toNativeUtf8();
    final newestPtr = newest.toNativeUtf8();
    try {
      return _consumeJsonList(_commitRangeDiff(pathPtr, oldestPtr, newestPtr));
    } finally {
      malloc.free(pathPtr);
      malloc.free(oldestPtr);
      malloc.free(newestPtr);
    }
  }

  /// Checks out local branch [name]. Returns null on success, or an error
  /// message on failure.
  String? checkoutBranch(String path, String name) {
    final pathPtr = path.toNativeUtf8();
    final namePtr = name.toNativeUtf8();
    try {
      return _consumeError(_checkoutBranch(pathPtr, namePtr));
    } finally {
      malloc.free(pathPtr);
      malloc.free(namePtr);
    }
  }

  /// Creates local branch [name], starting from and tracking [from] (a
  /// remote-tracking branch like `origin/feature`) if given, or from HEAD
  /// otherwise. Returns null on success, or an error message on failure.
  String? createBranch(String path, String name, {String? from}) {
    final pathPtr = path.toNativeUtf8();
    final namePtr = name.toNativeUtf8();
    final fromPtr = (from ?? '').toNativeUtf8();
    try {
      return _consumeError(_createBranch(pathPtr, namePtr, fromPtr));
    } finally {
      malloc.free(pathPtr);
      malloc.free(namePtr);
      malloc.free(fromPtr);
    }
  }

  /// Deletes branch [name] ([isRemote] selects a remote-tracking branch, in
  /// which case only the local tracking ref is removed). Returns null on
  /// success, or an error message on failure.
  String? deleteBranch(String path, String name, {required bool isRemote}) {
    final pathPtr = path.toNativeUtf8();
    final namePtr = name.toNativeUtf8();
    try {
      return _consumeError(_deleteBranch(pathPtr, namePtr, isRemote));
    } finally {
      malloc.free(pathPtr);
      malloc.free(namePtr);
    }
  }

  /// Updates branch [name]: fetches its remote, and if it's a local branch,
  /// fast-forwards it to the fetched upstream. Returns null on success, or
  /// an error message on failure.
  String? updateBranch(
    String path,
    String name, {
    required bool isRemote,
    bool background = false,
  }) {
    final pathPtr = path.toNativeUtf8();
    final namePtr = name.toNativeUtf8();
    try {
      return _consumeError(
        _updateBranch(pathPtr, namePtr, isRemote, background),
      );
    } finally {
      malloc.free(pathPtr);
      malloc.free(namePtr);
    }
  }

  /// Working-tree/index status of every changed file, as raw decoded JSON
  /// list entries. Throws a [GitFfiException] on failure.
  List<dynamic> status(String path) {
    final pathPtr = path.toNativeUtf8();
    try {
      return _consumeJsonList(_status(pathPtr));
    } finally {
      malloc.free(pathPtr);
    }
  }

  /// Stages [filePath]. Returns null on success, or an error message on
  /// failure.
  String? stage(String path, String filePath) {
    final pathPtr = path.toNativeUtf8();
    final filePathPtr = filePath.toNativeUtf8();
    try {
      return _consumeError(_stage(pathPtr, filePathPtr));
    } finally {
      malloc.free(pathPtr);
      malloc.free(filePathPtr);
    }
  }

  /// Unstages [filePath], leaving the working tree unchanged. Returns null
  /// on success, or an error message on failure.
  String? unstage(String path, String filePath) {
    final pathPtr = path.toNativeUtf8();
    final filePathPtr = filePath.toNativeUtf8();
    try {
      return _consumeError(_unstage(pathPtr, filePathPtr));
    } finally {
      malloc.free(pathPtr);
      malloc.free(filePathPtr);
    }
  }

  /// Discards working-tree changes to several files; [pathsJson] is a JSON
  /// array. Returns the discard's id, null if nothing changed. This and the
  /// calls about discards below throw a [GitFfiException] on failure.
  String? discardFiles(String path, String pathsJson) => _withStrings(
        [path, pathsJson],
        (p) => _consumeJson(_discardFiles(p[0], p[1])) as String?,
      );

  List<dynamic> discards(String path) =>
      _withStrings([path], (p) => _consumeJsonList(_discards(p[0])));

  List<dynamic> discardDiff(String path, String id) => _withStrings(
      [path, id], (p) => _consumeJsonList(_discardDiff(p[0], p[1])));

  String discardFilePatch(String path, String id, String file) => _withStrings(
      [path, id, file],
      (p) => _consumeJsonString(_discardFilePatch(p[0], p[1], p[2])));

  /// [filesJson] is a JSON array, or `null` for all files.
  Map<String, dynamic> restoreDiscard(
    String path,
    String id,
    String filesJson,
    bool overwrite,
  ) =>
      _withStrings(
        [path, id, filesJson],
        (p) => _consumeJsonMap(_restoreDiscard(p[0], p[1], p[2], overwrite)),
      );

  void deleteDiscard(String path, String id) =>
      _withStrings([path, id], (p) => _orThrow(_deleteDiscard(p[0], p[1])));

  void deleteOldDiscards(String path) =>
      _withStrings([path], (p) => _orThrow(_deleteOldDiscards(p[0])));

  /// Every stash, newest first. This and the calls below throw a
  /// [GitFfiException] on failure unless they return an error message.
  List<dynamic> stashes(String path) =>
      _withStrings([path], (p) => _consumeJsonList(_stashes(p[0])));

  List<dynamic> stashFiles(String path, String id) => _withStrings(
      [path, id], (p) => _consumeJsonList(_stashFiles(p[0], p[1])));

  void _orThrow(Pointer<Utf8> errPtr) {
    final error = _consumeError(errPtr);
    if (error != null) throw GitFfiException(error);
  }

  void stashSave(String path, String optionsJson) => _withStrings(
      [path, optionsJson], (p) => _orThrow(_stashSave(p[0], p[1])));

  /// Returns the files left in conflict.
  List<dynamic> stashApply(String path, String id, bool pop) => _withStrings(
      [path, id], (p) => _consumeJsonList(_stashApply(p[0], p[1], pop)));

  void stashDrop(String path, String id) =>
      _withStrings([path, id], (p) => _orThrow(_stashDrop(p[0], p[1])));

  void stashBranch(String path, String id, String name) => _withStrings(
      [path, id, name], (p) => _orThrow(_stashBranch(p[0], p[1], p[2])));

  List<dynamic> worktrees(String path) =>
      _withStrings([path], (p) => _consumeJsonList(_worktrees(p[0])));

  /// An empty [start] means [branch] exists already. Null on success, else
  /// the error, like the next two.
  String? addWorktree(
    String path,
    String folder,
    String branch,
    String start,
  ) =>
      _withStrings(
        [path, folder, branch, start],
        (p) => _consumeError(_addWorktree(p[0], p[1], p[2], p[3])),
      );

  String? lockWorktree(String path, String folder, bool locked) => _withStrings(
      [path, folder], (p) => _consumeError(_lockWorktree(p[0], p[1], locked)));

  String? removeWorktree(String path, String folder, bool force) =>
      _withStrings([path, folder],
          (p) => _consumeError(_removeWorktree(p[0], p[1], force)));

  /// Unified-diff patch of the uncommitted changes to [filePath]: the index
  /// against HEAD when [staged], else the working tree against the index.
  /// Throws a [GitFfiException] on failure.
  String workingDiff(String path, String filePath, {required bool staged}) {
    final pathPtr = path.toNativeUtf8();
    final filePathPtr = filePath.toNativeUtf8();
    try {
      return _consumeJsonString(_workingDiff(pathPtr, filePathPtr, staged));
    } finally {
      malloc.free(pathPtr);
      malloc.free(filePathPtr);
    }
  }

  /// Commits the current index with [message], using the repository's
  /// configured `user.name`/`user.email`. Returns the new commit id. Throws
  /// a [GitFfiException] on failure.
  String commit(String path, String message, {bool skipHooks = false}) =>
      _withStrings(
        [path, message],
        (p) => _consumeJsonString(_commit(p[0], p[1], skipHooks)),
      );

  /// Commits only some files; [pathsJson] is an encoded `CommitPaths`.
  /// Returns the new commit id. Throws a [GitFfiException] on failure.
  String commitSelected(
    String path,
    String message,
    String pathsJson, {
    bool skipHooks = false,
  }) =>
      _withStrings(
        [path, message, pathsJson],
        (p) =>
            _consumeJsonString(_commitSelected(p[0], p[1], p[2], skipHooks)),
      );

  /// Ignored files: all of them (whole folders as one entry ending in `/`)
  /// when [folder] is empty, else what is directly inside [folder]. Throws
  /// a [GitFfiException] on failure.
  List<dynamic> ignored(String path, String folder) =>
      _withStrings([path, folder], (p) => _consumeJsonList(_ignored(p[0], p[1])));

  /// Pushes local branch [name] to [remote], or to its upstream's remote
  /// when null. Without an upstream it's published there (null for the
  /// default remote).
  /// Throws a [GitFfiException] on failure.
  void push(
    String path,
    String name,
    String? remote, {
    bool skipHooks = false,
  }) =>
      _withOptional(
        [path, name],
        remote,
        (p, remote) => _consumeJson(_push(p[0], p[1], remote, skipHooks)),
      );

  /// What force pushing local branch [name] would do, as raw decoded JSON.
  /// Throws a [GitFfiException] on failure.
  Map<String, dynamic> forcePushPreview(String path, String name) =>
      _withStrings(
        [path, name],
        (p) => _consumeJsonMap(_forcePushPreview(p[0], p[1])),
      );

  /// Force pushes local branch [name] if the server's is still on commit
  /// [lease]. Throws a [GitFfiException] on failure.
  void forcePush(
    String path,
    String name,
    String lease, {
    bool skipHooks = false,
  }) =>
      _withStrings(
        [path, name, lease],
        (p) => _consumeJson(_forcePush(p[0], p[1], p[2], skipHooks)),
      );

  /// The hooks folder and its hooks, as raw decoded JSON. Throws a
  /// [GitFfiException] on failure.
  Map<String, dynamic> hooks(String path) =>
      _withStrings([path], (p) => _consumeJsonMap(_hooks(p[0])));

  String readHook(String path, String name) =>
      _withStrings([path, name], (p) => _consumeJsonString(_readHook(p[0], p[1])));

  /// Null on success, else the error, like the next two.
  String? saveHook(String path, String name, String text) => _withStrings(
        [path, name, text],
        (p) => _consumeError(_saveHook(p[0], p[1], p[2])),
      );

  String? enableHook(String path, String name, bool enabled) => _withStrings(
        [path, name],
        (p) => _consumeError(_enableHook(p[0], p[1], enabled)),
      );

  String? deleteHook(String path, String name) =>
      _withStrings([path, name], (p) => _consumeError(_deleteHook(p[0], p[1])));

  Map<String, dynamic> lfsState(String path) =>
      _withStrings([path], (p) => _consumeJsonMap(_lfsState(p[0])));

  List<dynamic> lfsPatterns(String path) =>
      _withStrings([path], (p) => _consumeJsonList(_lfsPatterns(p[0])));

  /// Null on success, else the error, like the next ones.
  String? lfsTrack(String path, String pattern, bool exact) => _withStrings(
        [path, pattern],
        (p) => _consumeError(_lfsTrack(p[0], p[1], exact)),
      );

  String? lfsUntrack(String path, String pattern, String file) => _withStrings(
        [path, pattern, file],
        (p) => _consumeError(_lfsUntrack(p[0], p[1], p[2])),
      );

  String? lfsDownload(String path) =>
      _withStrings([path], (p) => _consumeError(_lfsDownload(p[0])));

  List<dynamic> submodules(String path) =>
      _withStrings([path], (p) => _consumeJsonList(_submodules(p[0])));

  /// An empty [name] means all of them. Null on success, else the error,
  /// like the next ones.
  String? updateSubmodules(String path, String name) => _withStrings(
        [path, name],
        (p) => _consumeError(_updateSubmodules(p[0], p[1])),
      );

  String? addSubmodule(String path, String url, String folder, String branch) =>
      _withStrings(
        [path, url, folder, branch],
        (p) => _consumeError(_addSubmodule(p[0], p[1], p[2], p[3])),
      );

  String? setSubmodule(String path, String name, String url, String branch) =>
      _withStrings(
        [path, name, url, branch],
        (p) => _consumeError(_setSubmodule(p[0], p[1], p[2], p[3])),
      );

  String? syncSubmodule(String path, String name) => _withStrings(
        [path, name],
        (p) => _consumeError(_syncSubmodule(p[0], p[1])),
      );

  String? removeSubmodule(String path, String name, bool force) =>
      _withStrings(
        [path, name],
        (p) => _consumeError(_removeSubmodule(p[0], p[1], force)),
      );

  /// A page of the commit log, as raw decoded JSON (`commits`, `tip`,
  /// `next`). Throws a [GitFfiException] on failure, like the calls below
  /// that return something.
  Map<String, dynamic> logPage(String path, String options) =>
      _withStrings([path, options], (p) => _consumeJsonMap(_logPage(p[0], p[1])));

  /// Commits that changed one file, as raw decoded JSON (`commits`, `next`).
  Map<String, dynamic> fileHistory(String path, String options) => _withStrings(
        [path, options],
        (p) => _consumeJsonMap(_fileHistory(p[0], p[1])),
      );

  /// The patch of [file] in the diff of the commits [oldest] through
  /// [newest], for one that [commitDiff] or [commitRangeDiff] left out.
  String commitFilePatch(
    String path,
    String oldest,
    String newest,
    String file,
  ) =>
      _withStrings(
        [path, oldest, newest, file],
        (p) => _consumeJson(_commitFilePatch(p[0], p[1], p[2], p[3])) as String,
      );

  /// What [commitId] changed in [file], as raw decoded JSON list entries.
  /// [oldFile] is its path before the commit, or empty if that's the same.
  List<dynamic> fileCommitDiff(
    String path,
    String commitId,
    String file,
    String oldFile,
  ) =>
      _withStrings(
        [path, commitId, file, oldFile],
        (p) => _consumeJsonList(_fileCommitDiff(p[0], p[1], p[2], p[3])),
      );

  /// Both sides of a changed image, as raw decoded JSON (`old`, `new`).
  /// [options] is a JSON `ImageDiffQuery`.
  Map<String, dynamic> imageDiff(String path, String options) => _withStrings(
        [path, options],
        (p) => _consumeJsonMap(_imageDiff(p[0], p[1])),
      );

  /// The checked-out commit; null before the first one.
  Map<String, dynamic>? lastCommit(String path) => _withStrings(
        [path],
        (p) => _consumeJson(_lastCommit(p[0])) as Map<String, dynamic>?,
      );

  /// People and scopes to pick from while writing a commit message.
  Map<String, dynamic> commitSuggestions(String path) => _withStrings(
        [path],
        (p) => _consumeJsonMap(_commitSuggestions(p[0])),
      );

  /// Returns the new commit's id.
  String amend(String path, String options) =>
      _withStrings([path, options], (p) => _consumeJsonString(_amend(p[0], p[1])));

  String? undoCommit(String path, String id) =>
      _withStrings([path, id], (p) => _consumeError(_undoCommit(p[0], p[1])));

  Map<String, dynamic> revertCommit(String path, String id) =>
      _withStrings([path, id], (p) => _consumeJsonMap(_revertCommit(p[0], p[1])));

  Map<String, dynamic> cherryPick(String path, String id) =>
      _withStrings([path, id], (p) => _consumeJsonMap(_cherryPick(p[0], p[1])));

  String? stageLines(String path, String file, String options) => _withStrings(
        [path, file, options],
        (p) => _consumeError(_stageLines(p[0], p[1], p[2])),
      );

  String? renameBranch(String path, String name, String newName) =>
      _withStrings(
        [path, name, newName],
        (p) => _consumeError(_renameBranch(p[0], p[1], p[2])),
      );

  /// Checks out commit or tag ref [rev] without a branch.
  String? checkoutDetached(String path, String rev) => _withStrings(
        [path, rev],
        (p) => _consumeError(_checkoutDetached(p[0], p[1])),
      );

  /// Where HEAD is when it's on no branch; null when it's on one.
  Map<String, dynamic>? detachedHead(String path) => _withStrings(
        [path],
        (p) => _consumeJson(_detachedHead(p[0])) as Map<String, dynamic>?,
      );

  List<dynamic> tags(String path) =>
      _withStrings([path], (p) => _consumeJsonList(_tags(p[0])));

  void createTag(String path, String name, String commitId, String message) =>
      _withStrings(
        [path, name, commitId, message],
        (p) => _consumeJson(_createTag(p[0], p[1], p[2], p[3])),
      );

  /// Deletes tag [name] here, or on [remote] when given.
  String? deleteTag(String path, String name, String? remote) => _withOptional(
        [path, name],
        remote,
        (p, remote) => _consumeError(_deleteTag(p[0], p[1], remote)),
      );

  /// Throws a [GitFfiException] on failure.
  void pushTag(
    String path,
    String name,
    String remote, {
    bool skipHooks = false,
  }) =>
      _withStrings(
        [path, name, remote],
        (p) => _consumeJson(_pushTag(p[0], p[1], p[2], skipHooks)),
      );

  /// Like [_withStrings], with one more string that may be null.
  T _withOptional<T>(
    List<String> strings,
    String? optional,
    T Function(List<Pointer<Utf8>> p, Pointer<Utf8> optional) run,
  ) =>
      _withStrings(
        [...strings, ?optional],
        (p) => run(p, optional == null ? nullptr : p.last),
      );

  /// The commit id [rev] resolves to, or null if it doesn't resolve.
  /// Throws a [GitFfiException] if the repository can't be opened.
  String? resolveCommit(String path, String rev) {
    final pathPtr = path.toNativeUtf8();
    final revPtr = rev.toNativeUtf8();
    try {
      final resultPtr = _resolveCommit(pathPtr, revPtr);
      final text = resultPtr.toDartString();
      _freeString(resultPtr);
      final decoded = jsonDecode(text) as Map<String, dynamic>;
      if (decoded.containsKey('error')) {
        throw _exception(decoded);
      }
      return decoded['ok'] as String?;
    } finally {
      malloc.free(pathPtr);
      malloc.free(revPtr);
    }
  }

  /// What [to] adds on top of [from] (everything reachable from [to] when
  /// [from] is null): `commits`, `files`, `insertions`, `deletions`.
  /// Throws a [GitFfiException] on failure.
  Map<String, dynamic> changeStats(String path, String? from, String to) {
    final pathPtr = path.toNativeUtf8();
    final fromPtr = from == null ? nullptr : from.toNativeUtf8();
    final toPtr = to.toNativeUtf8();
    try {
      return _consumeJsonMap(_changeStats(pathPtr, fromPtr, toPtr));
    } finally {
      malloc.free(pathPtr);
      if (fromPtr != nullptr) malloc.free(fromPtr);
      malloc.free(toPtr);
    }
  }

  /// This repository's configured remotes, as raw decoded JSON list
  /// entries. Throws a [GitFfiException] on failure.
  List<dynamic> remotes(String path) {
    final pathPtr = path.toNativeUtf8();
    try {
      return _consumeJsonList(_remotes(pathPtr));
    } finally {
      malloc.free(pathPtr);
    }
  }

  /// Adds a new remote [name] pointing at [url]. Returns null on success,
  /// or an error message on failure.
  String? addRemote(String path, String name, String url) {
    final pathPtr = path.toNativeUtf8();
    final namePtr = name.toNativeUtf8();
    final urlPtr = url.toNativeUtf8();
    try {
      return _consumeError(_addRemote(pathPtr, namePtr, urlPtr));
    } finally {
      malloc.free(pathPtr);
      malloc.free(namePtr);
      malloc.free(urlPtr);
    }
  }

  /// Changes the URL of existing remote [name]. Returns null on success, or
  /// an error message on failure.
  String? setRemoteUrl(String path, String name, String url) {
    final pathPtr = path.toNativeUtf8();
    final namePtr = name.toNativeUtf8();
    final urlPtr = url.toNativeUtf8();
    try {
      return _consumeError(_setRemoteUrl(pathPtr, namePtr, urlPtr));
    } finally {
      malloc.free(pathPtr);
      malloc.free(namePtr);
      malloc.free(urlPtr);
    }
  }

  /// Renames remote [name] to [newName]. Returns null on success, or an
  /// error message on failure.
  String? renameRemote(String path, String name, String newName) =>
      _withStrings(
        [path, name, newName],
        (p) => _consumeError(_renameRemote(p[0], p[1], p[2])),
      );

  /// Removes remote [name]. Returns null on success, or an error message on
  /// failure.
  String? removeRemote(String path, String name) {
    final pathPtr = path.toNativeUtf8();
    final namePtr = name.toNativeUtf8();
    try {
      return _consumeError(_removeRemote(pathPtr, namePtr));
    } finally {
      malloc.free(pathPtr);
      malloc.free(namePtr);
    }
  }

  /// The `user.name`/`user.email` identity from git's global config, as a
  /// raw decoded JSON map (`name`/`email` may be null). Throws a
  /// [GitFfiException] on failure.
  Map<String, dynamic> globalConfigGet() {
    return _consumeJsonMap(_globalConfigGet());
  }

  /// Writes [name]/[email] into git's global config. Pass an empty string
  /// to leave a field unset. Returns null on success, or an error message
  /// on failure.
  String? globalConfigSet(String name, String email) {
    final namePtr = name.toNativeUtf8();
    final emailPtr = email.toNativeUtf8();
    try {
      return _consumeError(_globalConfigSet(namePtr, emailPtr));
    } finally {
      malloc.free(namePtr);
      malloc.free(emailPtr);
    }
  }

  /// Whether Git Credential Manager is installed, as a raw decoded JSON map.
  Map<String, dynamic> gcmStatus() => _consumeJsonMap(_gcmStatus());

  /// The hosts whose sign-in is set up in git's global config, as raw
  /// decoded JSON. Throws a [GitFfiException] on failure.
  List<dynamic> credentialHosts() => _consumeJsonList(_credentialHosts());

  /// Saves [settings] in git's global config in place of the ones of the
  /// host [replaces], if not empty. Returns null on success, or an error
  /// message on failure.
  String? credentialHostSet(Map<String, dynamic> settings, String replaces) =>
      _withStrings(
        [jsonEncode(settings), replaces],
        (p) => _consumeError(_credentialHostSet(p[0], p[1])),
      );

  /// Removes the settings of [host] from git's global config. Returns null
  /// on success, or an error message on failure.
  String? credentialHostRemove(String host) => _withStrings(
        [host],
        (p) => _consumeError(_credentialHostRemove(p[0])),
      );

  /// Signs in to [host], waiting for the user; a non-empty [path] signs in
  /// to the account of that repository. Returns the user name, or throws a
  /// [GitFfiException].
  String signIn(String host, String path) => _withStrings(
        [host, path],
        (p) => _consumeJsonString(_signIn(p[0], p[1])),
      );

  /// Removes the stored logins for [host]; [path] is as for [signIn].
  /// Returns null on success, or an error message on failure.
  String? signOut(String host, String path) =>
      _withStrings([host, path], (p) => _consumeError(_signOut(p[0], p[1])));

  /// The accounts a repository uses, as raw decoded JSON. Throws a
  /// [GitFfiException] on failure.
  List<dynamic> repoAccounts(String path) =>
      _withStrings([path], (p) => _consumeJsonList(_repoAccounts(p[0])));

  /// Changes the account a repository uses on [host]; an empty [account]
  /// goes back to the default. Returns null on success, or an error message
  /// on failure.
  String? repoAccountSet(String path, String host, String account) =>
      _withStrings(
        [path, host, account],
        (p) => _consumeError(_repoAccountSet(p[0], p[1], p[2])),
      );

  /// Has [show] called with each question of ssh, as raw decoded JSON.
  /// [sshAnswer] must follow for its id. Call once, on the main isolate.
  void onSshPrompt(void Function(int id, Map<String, dynamic> prompt) show) {
    final callable = NativeCallable<_SshPromptNative>.listener(
      (int id, Pointer<Utf8> prompt) => show(id, _consumeJsonMap(prompt)),
    );
    // Never closed: ssh may ask as long as the app runs.
    _setSshPromptHandler(callable.nativeFunction);
  }

  /// Answers the question [id] of ssh; null cancels the connection.
  void sshAnswer(int id, String? answer) {
    if (answer == null) return _sshAnswer(id, nullptr);
    _withStrings([answer], (p) => _sshAnswer(id, p[0]));
  }

  /// The key pairs in `~/.ssh`, as raw decoded JSON. Throws a
  /// [GitFfiException] on failure.
  List<dynamic> sshKeys() => _consumeJsonList(_sshKeys());

  /// Creates a key pair in `~/.ssh`. Throws a [GitFfiException] on failure.
  void sshCreateKey(
    String name,
    String kind,
    String comment,
    String passphrase,
  ) =>
      _withStrings(
        [name, kind, comment, passphrase],
        (p) => _consumeJsonMap(_sshCreateKey(p[0], p[1], p[2], p[3])),
      );

  /// The hosts with a key of their own, as raw decoded JSON. Throws a
  /// [GitFfiException] on failure.
  List<dynamic> sshHostKeys() => _consumeJsonList(_sshHostKeys());

  /// Has [host] use the key file [key]; an empty one removes its key.
  /// Returns null on success, or an error message on failure.
  String? sshSetHostKey(String host, String key) => _withStrings(
        [host, key],
        (p) => _consumeError(_sshSetHostKey(p[0], p[1])),
      );

  /// The key the repository at [path] uses, as raw decoded JSON. Throws a
  /// [GitFfiException] on failure.
  Map<String, dynamic> repoSshKey(String path) =>
      _withStrings([path], (p) => _consumeJsonMap(_repoSshKey(p[0])));

  /// Has the repository at [path] use the key file [key]; an empty one goes
  /// back to the default. Returns null on success, or an error message on
  /// failure.
  String? repoSshKeySet(String path, String key) => _withStrings(
        [path, key],
        (p) => _consumeError(_repoSshKeySet(p[0], p[1])),
      );

  /// Runs [call], which must not be async, leaving the commits and tags it
  /// makes unsigned with [skip].
  T withoutSigning<T>(bool skip, T Function() call) {
    if (!skip) return call();
    // Set for the thread, which stays the same until this returns.
    _skipSigning(true);
    try {
      return call();
    } finally {
      _skipSigning(false);
    }
  }

  /// Signing in git's global config, as a raw decoded JSON map. Throws a
  /// [GitFfiException] on failure.
  Map<String, dynamic> globalSigningGet() =>
      _consumeJsonMap(_globalSigningGet());

  /// Changes what [globalSigningGet] returns; [settings] is JSON of the same
  /// shape. Returns null on success, or an error message on failure.
  String? globalSigningSet(String settings) =>
      _withStrings([settings], (p) => _consumeError(_globalSigningSet(p[0])));

  /// The GPG keys to sign with, as raw decoded JSON. Throws a
  /// [GitFfiException] on failure.
  List<dynamic> gpgKeys() => _consumeJsonList(_gpgKeys());

  /// Checks the signature of commit [id], as raw decoded JSON; null without
  /// one. Can take some seconds. Throws a [GitFfiException] on failure.
  Map<String, dynamic>? commitSignature(String path, String id) => _withStrings(
        [path, id],
        (p) =>
            _consumeJson(_commitSignature(p[0], p[1])) as Map<String, dynamic>?,
      );

  /// The proxy from git's global config, as a raw decoded JSON map (`url`
  /// is null when there is none). Throws a [GitFfiException] on failure.
  Map<String, dynamic> globalProxyGet() => _consumeJsonMap(_globalProxyGet());

  /// Writes the proxy into git's global config; an empty [url] removes it.
  /// Returns null on success, or an error message on failure.
  String? globalProxySet(String url) =>
      _withStrings([url], (p) => _consumeError(_globalProxySet(p[0])));

  /// The repository's own proxy setting, or the one of [remote] if not empty, as a raw decoded JSON map
  /// (`mode`/`url`). Throws a [GitFfiException] on failure.
  Map<String, dynamic> repoProxyGet(String path, String remote) => _withStrings(
        [path, remote],
        (p) => _consumeJsonMap(_repoProxyGet(p[0], p[1])),
      );

  /// Changes the setting that [repoProxyGet] returns. Returns null on success,
  /// or an error message on failure.
  String? repoProxySet(String path, String remote, String mode, String url) =>
      _withStrings(
        [path, remote, mode, url],
        (p) => _consumeError(_repoProxySet(p[0], p[1], p[2], p[3])),
      );

  /// The exception for an `{"error": ..., "hook": ...}` response.
  static GitFfiException _exception(Map<String, dynamic> response) {
    final hook = response['hook'] as Map<String, dynamic>?;
    final signing = response['signing'] as Map<String, dynamic>?;
    return GitFfiException(
      response['error'] as String,
      hook: hook == null ? null : HookFailure.fromJson(hook),
      signing: signing == null ? null : SigningFailure.fromJson(signing),
      rejected: switch (response['rejected']) {
        'fetch_first' => PushRejected.fetchFirst,
        'diverged' => PushRejected.diverged,
        _ => null,
      },
    );
  }

  /// Decodes a `{"ok": [...]}` / `{"error": "..."}` response, freeing the
  /// native string in the process.
  List<dynamic> _consumeJsonList(Pointer<Utf8> resultPtr) {
    final text = resultPtr.toDartString();
    _freeString(resultPtr);

    final decoded = jsonDecode(text) as Map<String, dynamic>;
    if (decoded.containsKey('error')) {
      throw _exception(decoded);
    }
    return decoded['ok'] as List<dynamic>;
  }

  /// Decodes a `{"ok": ...}` / `{"error": "..."}` response, freeing the
  /// native string in the process.
  dynamic _consumeJson(Pointer<Utf8> resultPtr) {
    final text = resultPtr.toDartString();
    _freeString(resultPtr);

    final decoded = jsonDecode(text) as Map<String, dynamic>;
    if (decoded.containsKey('error')) {
      throw _exception(decoded);
    }
    return decoded['ok'];
  }

  /// Decodes a `{"ok": <string>}` / `{"error": "..."}` response, freeing the
  /// native string in the process.
  String _consumeJsonString(Pointer<Utf8> resultPtr) {
    final text = resultPtr.toDartString();
    _freeString(resultPtr);

    final decoded = jsonDecode(text) as Map<String, dynamic>;
    if (decoded.containsKey('error')) {
      throw _exception(decoded);
    }
    return decoded['ok'] as String;
  }

  /// Decodes a `{"ok": {...}}` / `{"error": "..."}` response, freeing the
  /// native string in the process.
  Map<String, dynamic> _consumeJsonMap(Pointer<Utf8> resultPtr) {
    final text = resultPtr.toDartString();
    _freeString(resultPtr);

    final decoded = jsonDecode(text) as Map<String, dynamic>;
    if (decoded.containsKey('error')) {
      throw _exception(decoded);
    }
    return decoded['ok'] as Map<String, dynamic>;
  }

  static DynamicLibrary? _tryLoadLibrary() {
    final tried = <String>[];
    for (final candidate in _candidatePaths()) {
      tried.add(candidate);
      try {
        final lib = DynamicLibrary.open(candidate);
        lastAttemptedPaths = tried;
        return lib;
      } on ArgumentError {
        continue;
      }
    }
    lastAttemptedPaths = tried;
    return null;
  }

  /// Library names/locations to try, in order. In a packaged app the
  /// native library ships alongside the executable (wired up by the
  /// platform build, e.g. CMakeLists.txt / Podfile); during `flutter run`
  /// from this repo it instead lives in the cargo workspace's shared
  /// `target/<profile>/` directory (this crate is a workspace member, not
  /// a standalone one, so the output isn't under `core/target/`).
  ///
  /// The process's working directory during `flutter run` is not
  /// necessarily the `flutter/` source directory: on Windows/Linux desktop
  /// it's typically the build output directory (e.g.
  /// `build/windows/x64/runner/Debug`), an unpredictable number of levels
  /// below the repo root. So rather than guessing a fixed number of `..`
  /// segments, walk upward from both the current directory and the
  /// executable's directory looking for `target/<profile>/<libName>`.
  static Iterable<String> _candidatePaths() sync* {
    final libName = Platform.isWindows
        ? 'branchi_core.dll'
        : Platform.isMacOS
            ? 'libbranchi_core.dylib'
            : 'libbranchi_core.so';

    yield libName;

    // Packaged Linux bundle (tarball/snap): native libs live in `lib/`
    // next to the executable. dlopen() won't search there on its own.
    final exeDir = p.dirname(Platform.resolvedExecutable);
    yield p.join(exeDir, 'lib', libName);
    yield p.join(exeDir, libName);
    // Packaged macOS app: `Branchi.app/Contents/Frameworks/`, next to
    // `Contents/MacOS/` where the executable lives.
    if (Platform.isMacOS) {
      yield p.join(p.dirname(exeDir), 'Frameworks', libName);
    }

    final searchRoots = <String>{
      Directory.current.path,
      p.dirname(Platform.resolvedExecutable),
    };

    for (final root in searchRoots) {
      for (final profile in ['debug', 'release']) {
        yield* _ancestorCandidates(root, profile, libName);
      }
    }
  }

  /// `root`, `root/..`, `root/../..`, ... up to a reasonable depth, each
  /// joined with `target/<profile>/<libName>`.
  static Iterable<String> _ancestorCandidates(
    String root,
    String profile,
    String libName,
  ) sync* {
    var dir = p.normalize(root);
    for (var i = 0; i < 10; i++) {
      yield p.join(dir, 'target', profile, libName);
      final parent = p.dirname(dir);
      if (parent == dir) break;
      dir = parent;
    }
  }
}
