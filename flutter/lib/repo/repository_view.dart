import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../code/code_view.dart';
import '../report/report_data.dart';
import '../report/report_view.dart';
import 'branch_sidebar.dart';
import 'choose_remote.dart';
import 'column_resize_handle.dart';
import 'commit_actions.dart';
import 'commit_detail.dart';
import 'commit_list.dart';
import 'detached_head.dart';
import 'file_history.dart';
import 'git_actions.dart';
import 'image_diff.dart';
import 'git_ffi.dart';
import 'hooks/hook_failure.dart';
import 'interactive_rebase.dart';
import 'lfs/lfs_banner.dart';
import 'lfs/lfs_dialog.dart';
import 'merge.dart';
import 'changes/commit_helpers.dart';
import 'changes/commit_selection.dart';
import 'changes/discard_dialog.dart';
import 'discards/discards.dart';
import 'discards/discards_view.dart';
import 'discards/restore_discard.dart';
import 'models.dart';
import 'panel_layout_store.dart';
import 'patches/apply_patch_dialog.dart';
import 'patches/patches.dart';
import 'repo_controller.dart';
import 'confirm_dialog.dart';
import 'signature_status.dart';
import 'stash/stash.dart';
import 'stash/stash_dialog.dart';
import 'stash/stash_view.dart';
import 'tags/tags.dart';
import '../l10n/app_locale.dart';
import '../theme/app_theme.dart';
import '../todo/todo_view.dart';
import '../widgets/context_menu.dart';
import 'working_changes_panel.dart';

const double _defaultSidebarWidth = 220;
const double _defaultCommitListWidth = 440;
const double _minColumnWidth = 160;
const double _maxColumnWidth = 640;

/// What the columns leave for the commit's details, where they can.
const double _minDetailWidth = 260;

/// Commits loaded at a time.
const int _logPageSize = 200;

/// The main view for an opened repository. Which section is shown
/// (History: branches + commit log + commit detail; Changes: working
/// changes; Files: file tree + editor) is driven by [controller]'s
/// [RepoController.section], switched from the window's top bar.
class RepositoryView extends StatefulWidget {
  const RepositoryView({
    super.key,
    required this.path,
    required this.controller,
    this.onLanguageChanged,
    this.onOpenInTerminal,
  });

  final String path;

  /// Shared with the top bar: section, branch info, changes count, the
  /// auto-pull watcher and remote actions.
  final RepoController controller;

  /// Forwarded to the Code tab so the app's bottom bar can show the active
  /// file's detected type.
  final ValueChanged<String?>? onLanguageChanged;

  /// Opens a new built-in terminal tab in the repository folder.
  final VoidCallback? onOpenInTerminal;

  @override
  State<RepositoryView> createState() => RepositoryViewState();
}

class RepositoryViewState extends State<RepositoryView> {
  List<CommitEntry> _commits = [];
  List<BranchEntry> _branches = [];
  List<TagEntry> _tags = const [];

  /// The commit or tag checked out without a branch, if so.
  DetachedHead? _detached;

  /// The branch or tag whose history is shown (a full ref name), and what
  /// it's called; null for the checked-out branch.
  ({String ref, String label})? _logOf;
  String _logSearch = '';

  /// The file whose history is shown instead of the branch's.
  FileHistory? _fileHistory;

  /// Where the next page of [_commits] continues; see [LogPage].
  String? _logTip;
  int? _logNext;
  bool _isLogLoading = false;
  bool _isLoadingMore = false;

  /// Bumped whenever [_commits] is loaded anew, so older loads are dropped.
  int _logRequest = 0;

  LastCommit? _lastCommit;
  final CommitDraft _commitDraft = CommitDraft();
  bool _isLoading = true;
  String? _loadError;

  /// The selected commits, newest first (in log order).
  List<CommitEntry> _selectedCommits = [];
  List<DiffFileEntry> _diffFiles = [];

  /// Bumped per selection, so a slow diff for an earlier one is dropped.
  int _diffRequest = 0;
  bool _isDiffLoading = false;
  String? _diffError;
  String? _selectedFilePath;

  /// Whether History groups changed files by directory.
  bool _filesAsTree = true;

  /// Whether Changes groups files by directory.
  bool _changesAsTree = false;

  /// Whether Changes also lists ignored files.
  bool _showIgnored = false;
  List<String> _ignored = const [];

  /// The files ticked for the next commit.
  CommitSelection _commitSelection = CommitSelection();

  List<StatusEntry> _status = [];
  bool _isStatusLoading = false;
  String? _statusError;

  /// A merge stopped on conflicts, shown in Changes until finished.
  MergeState? _mergeState;

  List<StashEntry> _stashes = const [];

  /// Whether Changes shows the stashes instead of the files.
  bool _showStashes = false;
  bool _isStashBusy = false;

  /// Whether Changes shows the recent discards instead.
  bool _showDiscards = false;

  /// Bumped to load them anew.
  int _discardsVersion = 0;

  double _sidebarWidth = _defaultSidebarWidth;
  double _commitListWidth = _defaultCommitListWidth;

  final GlobalKey<CodeViewState> _codeViewKey = GlobalKey();

  StreamSubscription<void>? _repositoryChangedSubscription;
  late RepoSection _lastSection;

  RepoController get _controller => widget.controller;
  RepoSection get _section => _controller.section;
  bool get _isViewingChanges => _section == RepoSection.changes;

  @override
  void initState() {
    super.initState();
    _attachController();
    _loadRepository();
    unawaited(DiscardActions.deleteOld(widget.path));
    _loadPanelLayout();
  }

  @override
  void didUpdateWidget(covariant RepositoryView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.controller != widget.controller) {
      _detachController(oldWidget.controller);
      _attachController();
    }
    if (oldWidget.path != widget.path) {
      _selectedCommits = [];
      _commits = [];
      _logOf = null;
      _fileHistory = null;
      _logSearch = '';
      _lastCommit = null;
      _diffFiles = [];
      _selectedFilePath = null;
      _commitSelection = CommitSelection();
      _ignored = const [];
      _stashes = const [];
      _showStashes = false;
      _showDiscards = false;
      _loadRepository();
      unawaited(DiscardActions.deleteOld(widget.path));
    }
  }

  @override
  void dispose() {
    _detachController(widget.controller);
    super.dispose();
  }

  void _attachController() {
    _lastSection = _controller.section;
    _controller.addListener(_onControllerChanged);
    _controller.watcher.addListener(_onWatcherChanged);
    _repositoryChangedSubscription = _controller.repositoryChanged.listen((_) {
      if (mounted) _loadRepository(showSpinner: false);
    });
  }

  void _detachController(RepoController controller) {
    controller.removeListener(_onControllerChanged);
    controller.watcher.removeListener(_onWatcherChanged);
    _repositoryChangedSubscription?.cancel();
    _repositoryChangedSubscription = null;
  }

  void _onWatcherChanged() {
    if (mounted) setState(() {});
  }

  /// Reacts to section switches from the top bar (and rebuilds for branch /
  /// busy-state changes).
  void _onControllerChanged() {
    if (!mounted) return;
    final previous = _lastSection;
    final current = _controller.section;
    _lastSection = current;
    if (previous != current) {
      if (previous == RepoSection.files) {
        widget.onLanguageChanged?.call(null);
        // Files edited in the editor change the working tree.
        unawaited(_loadStatus());
      }
      if (current == RepoSection.changes) {
        _selectedCommits = [];
        unawaited(_loadStatus());
      } else if (current == RepoSection.history &&
          _selectedCommits.isEmpty &&
          _shownCommits.isNotEmpty) {
        _selectCommit(_shownCommits.first);
      }
    }
    setState(() {});
  }

  /// The commits listed in History.
  List<CommitEntry> get _shownCommits => _fileHistory?.commits ?? _commits;

  void _setSection(RepoSection section) {
    _controller.section = section;
  }

  /// Switches to History with [commit] selected (from the Report).
  void _showCommit(ReportCommit commit) {
    _fileHistory = null;
    _setSection(RepoSection.history);
    final listed = _commits.where((c) => c.id == commit.id);
    _selectCommit(
      listed.isNotEmpty
          ? listed.first
          : CommitEntry(
              id: commit.id,
              summary: commit.summary,
              author: commit.author,
              email: commit.email,
              time: commit.time.toUtc(),
              parentIds: const [],
            ),
    );
  }

  /// Switches to History with the commit [id] selected, e.g. from line
  /// blame in the editor. The other fields describe it when it's older
  /// than the loaded history.
  void _showCommitById(
    String id, {
    required String summary,
    required String author,
    required String email,
    DateTime? time,
  }) {
    _fileHistory = null;
    _setSection(RepoSection.history);
    final listed = _commits.where((c) => c.id == id);
    _selectCommit(
      listed.isNotEmpty
          ? listed.first
          : CommitEntry(
              id: id,
              summary: summary,
              author: author,
              email: email,
              time: (time ?? DateTime.now()).toUtc(),
              parentIds: const [],
            ),
    );
  }

  /// Checks out [branchName] and reloads.
  Future<void> checkoutBranch(String branchName) async {
    if (!await leaveDetachedHead(context, widget.path) || !mounted) return;
    final result = await GitActions.checkoutBranch(widget.path, branchName);
    if (!mounted) return;
    if (result.isSuccess) {
      await _loadRepository(showSpinner: false);
    } else {
      _showError(result.error!);
    }
  }

  Future<void> _loadPanelLayout() async {
    final results = await Future.wait([
      PanelLayoutStore.loadSidebarWidth(),
      PanelLayoutStore.loadCommitListWidth(),
    ]);
    final filesAsTree = await PanelLayoutStore.loadHistoryFilesAsTree();
    final changesAsTree = await PanelLayoutStore.loadChangesFilesAsTree();
    if (!mounted) return;
    setState(() {
      _sidebarWidth = results[0] ?? _defaultSidebarWidth;
      _commitListWidth = results[1] ?? _defaultCommitListWidth;
      _filesAsTree = filesAsTree ?? true;
      _changesAsTree = changesAsTree ?? false;
    });
  }

  /// The column widths as shown: narrower than the chosen ones where the
  /// window has no room for those, such as at a high zoom.
  ({double sidebar, double commitList}) _fitColumns(double available) {
    // 12 for the two resize handles.
    final room = available - _minDetailWidth - 12;
    double fit(double width, double max) =>
        width <= max ? width : max.clamp(_minColumnWidth, width);
    final sidebar = fit(_sidebarWidth, room - _commitListWidth);
    final commitList = fit(_commitListWidth, room - sidebar);
    return _shownColumns = (sidebar: sidebar, commitList: commitList);
  }

  ({double sidebar, double commitList}) _shownColumns = (
    sidebar: _defaultSidebarWidth,
    commitList: _defaultCommitListWidth,
  );

  void _resizeSidebar(double delta) {
    setState(() {
      _sidebarWidth = (_shownColumns.sidebar + delta).clamp(
        _minColumnWidth,
        _maxColumnWidth,
      );
    });
  }

  void _resizeCommitList(double delta) {
    setState(() {
      _commitListWidth = (_shownColumns.commitList + delta).clamp(
        _minColumnWidth,
        _maxColumnWidth,
      );
    });
  }

  /// Loads the log and branches. [showSpinner] replaces the whole view with
  /// a progress indicator, which is only wanted for the initial load, not
  /// for background refreshes (e.g. after an auto-pull).
  Future<void> _loadRepository({bool showSpinner = true}) async {
    setState(() {
      if (showSpinner || _loadError != null) _isLoading = true;
      _loadError = null;
    });

    final request = ++_logRequest;
    try {
      final (branches, tags, detached) = await (
        GitActions.branches(widget.path),
        TagActions.list(widget.path),
        HeadActions.detached(widget.path),
      ).wait;
      if (!mounted) return;
      final head =
          branches.where((b) => !b.isRemote && b.isHead).firstOrNull?.name;
      // Another branch was checked out: show that one.
      if (head != _controller.currentBranch) _logOf = null;
      final page = await _firstLogPage();
      if (!mounted) return;
      setState(() {
        // Else a newer load has it.
        if (request == _logRequest) _setLog(page);
        _branches = branches;
        _tags = tags;
        _detached = detached;
        _isLoading = false;
      });
      _notifyBranchInfo();
      unawaited(_loadStatus());
      if (_fileHistory case final history?) {
        unawaited(_refreshFileHistory(history));
      } else if (_commits.isNotEmpty && !_isViewingChanges && _logSearch.isEmpty) {
        final listedIds = {for (final c in _commits) c.id};
        final stillListed =
            _selectedCommits.isNotEmpty &&
            _selectedCommits.every((c) => listedIds.contains(c.id));
        if (!stillListed) _selectCommit(_commits.first);
      }
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _isLoading = false;
        _loadError = error.toString();
      });
    }
  }

  /// The start of the shown history: as much as was loaded before, so
  /// refreshing doesn't lose the place in the list.
  Future<LogPage> _firstLogPage() async {
    Future<LogPage> load() => GitActions.logPage(
          widget.path,
          rev: _logOf?.ref,
          search: _logSearch,
          limit: math.max(_logPageSize, _commits.length),
        );
    try {
      return await load();
    } on GitFfiException {
      if (_logOf == null) rethrow;
      // The branch or tag is gone.
      _logOf = null;
      return load();
    }
  }

  void _setLog(LogPage page) {
    _commits = page.commits;
    _logTip = page.tip;
    _logNext = page.next;
    _isLogLoading = false;
    _isLoadingMore = false;
  }

  /// Loads the history anew after what is shown of it changed.
  Future<void> _reloadLog() async {
    final request = ++_logRequest;
    setState(() {
      _commits = [];
      _logNext = null;
      _isLogLoading = true;
    });
    try {
      final page = await _firstLogPage();
      if (!mounted || request != _logRequest) return;
      setState(() => _setLog(page));
    } catch (error) {
      if (!mounted || request != _logRequest) return;
      setState(() => _isLogLoading = false);
      _showError('$error');
    }
  }

  Future<void> _loadMoreLog() async {
    final next = _logNext;
    if (next == null || _isLoadingMore) return;
    _isLoadingMore = true;
    final request = _logRequest;
    try {
      final page = await GitActions.logPage(
        widget.path,
        rev: _logTip,
        search: _logSearch,
        skip: next,
        limit: _logPageSize,
      );
      if (!mounted || request != _logRequest) return;
      setState(() {
        _commits = [..._commits, ...page.commits];
        _logNext = page.next;
        _isLoadingMore = false;
      });
    } catch (error) {
      if (!mounted || request != _logRequest) return;
      setState(() {
        // Not again on every frame; a refresh starts over.
        _logNext = null;
        _isLoadingMore = false;
      });
      _showError('$error');
    }
  }

  void _searchLog(String search) {
    if (search == _logSearch) return;
    _logSearch = search;
    unawaited(_reloadLog());
  }

  /// Shows the history of a branch or tag, or with null the checked-out
  /// branch's again.
  Future<void> _showHistoryOf(({String ref, String label})? of) async {
    if (of?.label == _controller.currentBranch &&
        (of?.ref.startsWith('refs/heads/') ?? false)) {
      of = null;
    }
    final wasFile = _fileHistory != null;
    _fileHistory = null;
    if (of == _logOf) {
      if (wasFile) _closeFileHistory();
      return;
    }
    _logOf = of;
    await _reloadLog();
    if (mounted && _commits.isNotEmpty) await _selectCommit(_commits.first);
  }

  Future<void> _showCommitMenu(CommitEntry commit, Offset position) async {
    if (!_selectedCommits.any((c) => c.id == commit.id)) {
      unawaited(_selectCommit(commit));
    }
    final last = _lastCommit;
    final isLast = last?.id == commit.id && _mergeState == null;
    final branch = _controller.currentBranch;
    final history = _fileHistory;
    final isCheckedOut =
        history == null ? _logOf == null : history.tip == null;
    final canRebase = isCheckedOut && branch != null && _mergeState == null;
    final selected = _selectedCommits;
    final action = await showContextMenu<String>(
      context,
      position,
      items: [
        if (isLast)
          PopupMenuItem(value: 'amend', child: Text(translate('commit_amend'))),
        if (isLast && last!.canUndo)
          PopupMenuItem(value: 'undo', child: Text(translate('commit_undo'))),
        if (isCheckedOut)
          PopupMenuItem(
            value: 'revert',
            child: Text(translate('commit_revert')),
          )
        else
          PopupMenuItem(
            value: 'cherry_pick',
            child: Text(translate('commit_cherry_pick')
                .replaceAll('{branch}', branch ?? 'HEAD')),
          ),
        if (_detached?.commitId != commit.id)
          PopupMenuItem(
            value: 'checkout',
            child: Text(translate('detached_checkout_commit')),
          ),
        if (canRebase && canSquash(selected) && selected.contains(commit))
          PopupMenuItem(
            value: 'squash',
            child: Text(translate('irebase_squash_commits')
                .replaceAll('{count}', '${selected.length}')),
          ),
        if (canRebase && !commit.isMergeCommit)
          PopupMenuItem(
            value: 'rebase',
            child: Text(translate('irebase_menu')),
          ),
        PopupMenuItem(value: 'tag', child: Text(translate('commit_new_tag'))),
        // A merge has no patch.
        if (selected.any((c) => !c.isMergeCommit))
          PopupMenuItem(
            value: 'patch',
            child: Text(selected.length == 1
                ? translate('patch_save')
                : translate('patch_save_count')
                    .replaceAll('{count}', '${selected.length}')),
          ),
        if (history != null)
          PopupMenuItem(
            value: 'whole',
            child: Text(translate('file_history_whole_commit')),
          ),
      ],
    );
    if (!mounted) return;
    switch (action) {
      case 'amend':
        _commitDraft.amend = true;
        _openChanges();
      case 'undo':
        await _undoCommit(last!);
      case 'revert':
        await _applyCommit(
          (failed) => CommitActions.revert(
            widget.path,
            commit,
            unsigned: failed != null,
          ),
          done: translate('commit_reverted'),
        );
      case 'cherry_pick':
        await _applyCommit(
          (failed) => CommitActions.cherryPick(
            widget.path,
            commit,
            unsigned: failed != null,
          ),
          done: translate('commit_cherry_picked')
              .replaceAll('{branch}', branch ?? 'HEAD'),
        );
      case 'checkout':
        await _checkoutDetached(commit.id, commit.shortId);
      case 'squash':
        await _rebaseInteractively(
          selected.last,
          squash: {for (final c in selected) c.id},
        );
      case 'rebase':
        await _rebaseInteractively(commit);
      case 'tag':
        await _createTag(commit);
      case 'patch':
        await _savePatch(
          patchNameOfCommits(widget.path, selected),
          (file) => PatchActions.saveCommits(widget.path, selected, file),
        );
      case 'whole':
        _closeFileHistory(select: commit);
    }
  }

  /// Checks out commit id or tag ref [rev], called [name], without a
  /// branch, after explaining what that means.
  Future<void> _checkoutDetached(String rev, String name) async {
    if (!await confirmDetachedCheckout(context, name) || !mounted) return;
    if (!await leaveDetachedHead(context, widget.path) || !mounted) return;
    final result = await HeadActions.checkout(widget.path, rev, name);
    if (!mounted) return;
    if (result.isSuccess) {
      _logOf = null;
    } else {
      _showError(result.error!);
    }
    await _loadRepository(showSpinner: false);
  }

  Future<void> _rebaseInteractively(
    CommitEntry oldest, {
    Set<String> squash = const {},
  }) async {
    final branch = _controller.currentBranch ?? 'HEAD';
    final outcome = await showInteractiveRebase(
      context,
      repo: widget.path,
      oldest: oldest.id,
      squash: squash,
    );
    if (!mounted) return;
    if (_isStopped(outcome)) {
      _openChanges();
    } else if (outcome != null) {
      _showError(translate('irebase_done').replaceAll('{branch}', branch));
    }
    // Also when cancelled: maybe because the branch had changed.
    await _loadRepository(showSpinner: false);
  }

  /// Whether a rebase waits for the user in Changes.
  static bool _isStopped(MergeOutcome? outcome) =>
      outcome?.result == 'conflicts' || outcome?.result == 'stopped';

  void _openChanges() {
    setState(() => _showStashes = _showDiscards = false);
    _setSection(RepoSection.changes);
  }

  /// Takes the last commit back and puts its message into the commit form.
  Future<void> _undoCommit(LastCommit last) async {
    if (last.pushed) {
      final confirmed = await confirmDanger(
        context,
        title: translate('undo_pushed_title'),
        body: translate('undo_pushed_body')
            .replaceAll('{commit}', last.summary),
        action: translate('undo_anyway'),
      );
      if (!confirmed || !mounted) return;
    }
    final result = await CommitActions.undo(widget.path, last.id);
    if (!mounted) return;
    if (!result.isSuccess) {
      _showError(result.error!);
      return;
    }
    _commitDraft.message = last.message;
    _openChanges();
    await _loadRepository(showSpinner: false);
  }

  /// Runs a revert or cherry-pick; conflicts are resolved in Changes.
  Future<void> _applyCommit(
    Future<MergeOutcome> Function(SigningFailure? failed) run, {
    required String done,
  }) async {
    try {
      final outcome = await runSigned(context, run);
      if (!mounted || outcome == null) return;
      if (outcome.result == 'conflicts') {
        _openChanges();
      } else {
        _showError(outcome.result == 'up_to_date'
            ? translate('commit_already_applied')
            : done);
      }
    } on GitFfiException catch (e) {
      if (mounted) _showError(e.message);
    }
    if (mounted) await _loadRepository(showSpinner: false);
  }

  Future<void> _createTag(CommitEntry commit) async {
    final tag = await showNewTagDialog(context, commit);
    if (tag == null || !mounted) return;
    final result = await runCommit(
      context,
      (_, unsigned) => TagActions.create(
        widget.path,
        tag.name,
        commit.id,
        tag.message,
        unsigned: unsigned,
      ),
    );
    if (!mounted || result == null) return;
    if (!result.isSuccess) _showError(result.error!);
    await _loadRepository(showSpinner: false);
  }

  /// Asks where to save a patch called [name], and says how that went.
  /// [save] returns how many commits had to be left out.
  Future<void> _savePatch(
    String name,
    Future<int> Function(String file) save,
  ) async {
    final file = await PatchActions.pickTarget(name);
    if (file == null) return;
    String message;
    try {
      final leftOut = await save(file);
      message = translate(leftOut == 0 ? 'patch_saved' : 'patch_saved_without')
          .replaceAll('{count}', '$leftOut')
          .replaceAll('{file}', p.basename(file));
    } on GitFfiException catch (e) {
      message = e.message;
    }
    if (!mounted) return;
    _showError(message);
    // It may have been saved in the repository.
    await _loadStatus();
  }

  Future<void> _applyPatch() async {
    final outcome = await pickAndApplyPatch(
      context,
      repo: widget.path,
      branch: _controller.currentBranch,
    );
    if (!mounted || outcome == null) return;
    if (!_isStopped(outcome)) {
      _showError(translate(outcome.result == 'up_to_date'
          ? 'commit_already_applied'
          : 'patch_applied'));
    }
    await Future.wait([_loadStatus(), _loadRepository(showSpinner: false)]);
  }

  Future<bool> _amend(
    LastCommit commit,
    String message,
    CommitPaths paths,
  ) async {
    final result = await runCommit(
      context,
      (skipHooks, unsigned) => CommitActions.amend(
        widget.path,
        commit,
        message,
        paths,
        skipHooks: skipHooks,
        unsigned: unsigned,
      ),
    );
    if (!mounted) return false;
    if (result == null) {
      // A hook may have changed files.
      await _loadStatus();
      return false;
    }
    if (result.isSuccess) {
      _commitSelection.onCommitted();
    } else {
      _showError(result.error!);
    }
    await _loadRepository(showSpinner: false);
    return result.isSuccess;
  }

  Future<void> _stageLines(
    StatusEntry entry, {
    required bool staged,
    required String patch,
    required List<int> added,
    required List<int> deleted,
  }) async {
    final result = await CommitActions.stageLines(
      widget.path,
      entry.path,
      staged: staged,
      patch: patch,
      added: added,
      deleted: deleted,
    );
    if (!mounted) return;
    if (!result.isSuccess) _showError(result.error!);
    // Also after a failure: the file may have changed.
    await _loadStatus();
  }

  void _notifyBranchInfo() {
    String? head;
    for (final branch in _branches) {
      if (!branch.isRemote && branch.isHead) {
        head = branch.name;
        break;
      }
    }
    _controller.updateBranchInfo(head, _branches, detached: _detached);
  }

  Future<void> _loadStatus() async {
    setState(() {
      _isStatusLoading = true;
      _statusError = null;
    });
    try {
      final status = await GitActions.status(widget.path);
      final mergeState = await MergeActions.state(widget.path);
      final stashes = await StashActions.list(widget.path);
      final lastCommit = await CommitActions.last(widget.path);
      final ignored = _showIgnored
          ? await GitActions.ignored(widget.path)
          : const <String>[];
      if (!mounted) return;
      _commitSelection.syncStatus(status);
      // Not when the toggle changed meanwhile: that loads again.
      if (_showIgnored) _commitSelection.syncIgnored('', ignored);
      setState(() {
        _ignored = ignored;
        _status = status;
        _mergeState = mergeState;
        _stashes = stashes;
        _lastCommit = lastCommit;
        _isStatusLoading = false;
      });
      _controller.updateChangesCount(status.length);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _isStatusLoading = false;
        _statusError = error.toString();
      });
    }
  }

  void _selectWorkingChanges() {
    if (_isViewingChanges) {
      unawaited(_loadStatus());
      return;
    }
    // _onControllerChanged clears the selection and reloads the status.
    _setSection(RepoSection.changes);
  }

  /// Resolves a conflicted file by taking one side (`ours` / `theirs`).
  Future<void> _resolveConflict(String file, String side) async {
    // During a rebase git's "ours" is the new base; the user's own
    // commit is "theirs".
    if (_mergeState?.isRebase ?? false) {
      side = side == 'ours' ? 'theirs' : 'ours';
    }
    final error = await MergeActions.resolve(widget.path, file, side);
    if (!mounted) return;
    if (error != null) _showError(error);
    await _loadStatus();
  }

  Future<void> _abortMerge() async {
    final merge = _mergeState;
    // At a commit to edit, all of these are the user's own.
    if (merge != null &&
        merge.isEditing &&
        _status.any(
            (e) => e.staged != null || e.unstaged != FileChangeStatus.new_)) {
      final confirmed = await confirmDanger(
        context,
        title: translate('irebase_abort_title'),
        body: translate('irebase_abort_body')
            .replaceAll('{branch}', merge.branch ?? 'HEAD'),
        action: translate('rebase_abort'),
      );
      if (!confirmed || !mounted) return;
    }
    final error = await MergeActions.abort(widget.path);
    if (!mounted) return;
    if (error != null) _showError(error);
    await Future.wait([_loadStatus(), _loadRepository(showSpinner: false)]);
  }

  Future<bool> _stage(StatusEntry entry) async {
    final result = await GitActions.stage(widget.path, entry.path);
    if (!mounted) return false;
    if (result.isSuccess) {
      await _loadStatus();
    } else {
      _showError(result.error!);
    }
    return result.isSuccess;
  }

  Future<bool> _unstage(StatusEntry entry) async {
    final result = await GitActions.unstage(widget.path, entry.path);
    if (!mounted) return false;
    if (result.isSuccess) {
      await _loadStatus();
    } else {
      _showError(result.error!);
    }
    return result.isSuccess;
  }

  /// Discards the unstaged changes of [entries] in one go, after asking.
  Future<void> _discardFiles(List<StatusEntry> entries) async {
    final paths = await showDiscardDialog(context, entries);
    if (paths == null || !mounted) return;
    final repo = widget.path;
    final messenger = ScaffoldMessenger.of(context);
    // Undo still works when another tab is opened meanwhile.
    final root = Navigator.of(context).context;
    try {
      final id = await DiscardActions.discard(repo, paths);
      if (id != null) {
        showDiscarded(messenger, files: paths.length, onUndo: () async {
          await restoreDiscard(root, repo, id);
          if (!mounted) return;
          setState(() => _discardsVersion++);
          await _loadStatus();
        });
      }
    } on GitFfiException catch (e) {
      if (mounted) _showError(e.message);
    }
    if (!mounted) return;
    // Also after a failure, which may have discarded some of them.
    await _loadStatus();
  }

  Future<void> _restoreDiscard(DiscardEntry entry, List<String>? files) async {
    final root = Navigator.of(context).context;
    await restoreDiscard(root, widget.path, entry.id, files: files);
    if (mounted) await _loadStatus();
  }

  Future<void> _deleteDiscard(DiscardEntry entry) async {
    try {
      await DiscardActions.delete(widget.path, entry.id);
    } on GitFfiException catch (e) {
      if (mounted) _showError(e.message);
    }
  }

  /// Runs a stash action, one at a time, then reloads. True on success.
  Future<bool> _runStash(Future<void> Function() action) async {
    if (_isStashBusy) return false;
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    setState(() => _isStashBusy = true);
    var ok = false;
    try {
      await action();
      ok = true;
    } on GitFfiException catch (e) {
      if (mounted) _showError(e.message);
    }
    if (!mounted) return ok;
    setState(() => _isStashBusy = false);
    await _loadStatus();
    return ok;
  }

  Future<void> _stash() async {
    final request = await showStashDialog(
      context,
      status: _status,
      ticked: {
        for (final e in _status)
          if (e.staged != null && _commitSelection.isStagedTicked(e.path) ||
              e.unstaged != null && _commitSelection.isUnstagedTicked(e.path))
            e.path,
      },
    );
    if (request == null || !mounted) return;
    await _runStash(() => StashActions.save(widget.path, request));
  }

  Future<void> _applyStash(StashEntry stash, {required bool pop}) async {
    var conflicts = const <String>[];
    final ok = await _runStash(() async {
      conflicts = await StashActions.apply(widget.path, stash, pop: pop);
    });
    if (!ok || !mounted) return;
    setState(() => _showStashes = false);
    if (conflicts.isNotEmpty) {
      _showError(translate('stash_conflicts')
          .replaceAll('{files}', conflicts.join(', ')));
    }
  }

  Future<void> _dropStash(StashEntry stash) async {
    final confirmed = await confirmDanger(
      context,
      title: translate('stash_drop_title'),
      body: translate('stash_drop_body')
          .replaceAll('{name}', stash.message)
          .replaceAll('{count}', '${stash.files}'),
      action: translate('stash_drop'),
    );
    if (!confirmed || !mounted) return;
    await _runStash(() => StashActions.drop(widget.path, stash));
  }

  Future<void> _branchFromStash(StashEntry stash) async {
    final name = await askBranchName(
      context,
      title: translate('stash_branch_title'),
    );
    if (name == null || !mounted) return;
    if (!await leaveDetachedHead(context, widget.path) || !mounted) return;
    final ok = await _runStash(
      () => StashActions.branch(widget.path, stash, name),
    );
    if (!mounted) return;
    if (ok) setState(() => _showStashes = false);
    await _loadRepository(showSpinner: false);
  }

  /// Continues (or with [skip], skips a commit of) a stopped rebase.
  Future<bool> _continueRebase(String? message, {bool skip = false}) async {
    try {
      final outcome = await runSigned(context, (failed) {
        if (skip && failed == null) {
          return MergeActions.skipRebaseCommit(widget.path);
        }
        return MergeActions.continueRebase(
          widget.path,
          // It may be a later commit that is made now.
          failed?.rebaseStopped ?? false ? null : message,
          unsigned: failed != null,
        );
      });
      if (!mounted) return false;
      if (outcome == null) {
        await _loadStatus();
        return false;
      }
      await Future.wait([_loadStatus(), _loadRepository(showSpinner: false)]);
      return !_isStopped(outcome);
    } on GitFfiException catch (e) {
      if (!mounted) return false;
      _showError(e.message);
      // It may have got further before that.
      await Future.wait([_loadStatus(), _loadRepository(showSpinner: false)]);
      return false;
    }
  }

  Future<bool> _commit(String message, CommitPaths? paths) async {
    if (_mergeState?.isReplaying ?? false) return _continueRebase(message);
    final result = await runCommit(
      context,
      (skipHooks, unsigned) => GitActions.commit(
        widget.path,
        message,
        paths: paths,
        skipHooks: skipHooks,
        unsigned: unsigned,
      ),
    );
    if (!mounted) return false;
    if (result == null) {
      // A hook may have changed files.
      await _loadStatus();
      return false;
    }
    if (result.isSuccess) {
      _commitSelection.onCommitted();
      await Future.wait([_loadStatus(), _loadRepository(showSpinner: false)]);
    } else {
      _showError(result.error!);
    }
    return result.isSuccess;
  }

  Future<bool> _commitAndPush(String message, CommitPaths? paths) async {
    final committed = await _commit(message, paths);
    if (!committed || !mounted) return committed;

    String? headBranch;
    for (final branch in _branches) {
      if (!branch.isRemote && branch.isHead) {
        headBranch = branch.name;
        break;
      }
    }
    if (headBranch == null) {
      _showError('No current branch to push.');
      return true;
    }

    final result = await pushBranch(
      context,
      widget.path,
      _controller.currentBranchEntry,
      (remote, skipHooks) =>
          _controller.push(remote: remote, skipHooks: skipHooks),
      onChanged: _controller.refresh,
      onConflicts: () => _setSection(RepoSection.changes),
    );
    if (!mounted) return true;
    if (result != null && !result.isSuccess) {
      _showError(result.error!);
    }
    return true;
  }

  /// Switches to Code mode and opens [relativePath] (relative to the repo
  /// root) in the editor, at [line] (1-based) if given, e.g. from a diff or working-changes file list.
  void _openFileInEditor(
    String relativePath, {
    int? line,
    int column = 0,
    int length = 0,
  }) {
    final absolutePath = p.join(widget.path, relativePath);
    _setSection(RepoSection.files);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _codeViewKey.currentState?.openFile(
        absolutePath,
        line: line,
        column: column,
        length: length,
      );
    });
  }

  /// Shows the commits that changed [file] (relative to the repository) in
  /// History, from [tip] on or else the checked-out commit.
  Future<void> _showFileHistory(String file, {String? tip}) async {
    final history = FileHistory(widget.path, file, tip: tip);
    setState(() {
      _fileHistory = history;
      _selectedCommits = [];
      _diffFiles = [];
    });
    _setSection(RepoSection.history);
    await _loadFileHistory(history);
  }

  Future<void> _loadFileHistory(FileHistory history) async {
    try {
      await history.load(
        onFound: () {
          if (!mounted || !identical(history, _fileHistory)) return false;
          setState(() {});
          if (_selectedCommits.isEmpty &&
              _section == RepoSection.history &&
              history.commits.isNotEmpty) {
            unawaited(_selectCommit(history.commits.first));
          }
          return true;
        },
      );
    } catch (error) {
      if (!mounted || !identical(history, _fileHistory)) return;
      setState(() {});
      _showError('$error');
    }
  }

  /// Loads the shown file's history anew, keeping the place in it.
  Future<void> _refreshFileHistory(FileHistory old) async {
    final history = FileHistory(widget.path, old.file, tip: old.tip);
    bool isCurrent() => mounted && identical(old, _fileHistory);
    try {
      await history.load(atLeast: old.commits.length, onFound: isCurrent);
    } catch (error) {
      if (isCurrent()) _showError('$error');
      return;
    }
    if (!isCurrent()) return;
    setState(() => _fileHistory = history);
    if (_section == RepoSection.history &&
        history.commits.isNotEmpty &&
        !_selectedCommits.every((c) => history.find(c.id) != null)) {
      await _selectCommit(history.commits.first);
    }
  }

  /// Back to the branch's history, with all changes of [select] or else of
  /// the selected commits.
  void _closeFileHistory({CommitEntry? select}) {
    setState(() => _fileHistory = null);
    final commits = select == null ? _selectedCommits : [select];
    if (commits.isNotEmpty) {
      unawaited(_selectCommits(commits));
    } else if (_commits.isNotEmpty) {
      unawaited(_selectCommit(_commits.first));
    }
  }

  void _showError(String message) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _selectCommit(CommitEntry commit) => _selectCommits([commit]);

  /// Selects [commits] (newest first) and loads their diff: a single
  /// commit against its parent, or for several, their net change from the
  /// oldest one's parent to the newest one.
  Future<void> _selectCommits(List<CommitEntry> commits) async {
    if (_section == RepoSection.changes) {
      _lastSection = RepoSection.history;
      _controller.section = RepoSection.history;
    }
    final request = ++_diffRequest;
    setState(() {
      _selectedCommits = commits;
      _diffFiles = [];
      _selectedFilePath = null;
      _isDiffLoading = true;
      _diffError = null;
    });

    try {
      final history = _fileHistory;
      final diff = history != null
          ? await history.diff(commits)
          : commits.length == 1
          ? await GitActions.commitDiff(widget.path, commits.single.id)
          : await GitActions.commitRangeDiff(
              widget.path,
              oldest: commits.last.id,
              newest: commits.first.id,
            );
      if (!mounted || request != _diffRequest) return;
      setState(() {
        _diffFiles = diff;
        _isDiffLoading = false;
      });
    } catch (error) {
      if (!mounted || request != _diffRequest) return;
      setState(() {
        _isDiffLoading = false;
        _diffError = error.toString();
      });
    }
  }

  void _setChangesAsTree(bool asTree) {
    setState(() => _changesAsTree = asTree);
    unawaited(PanelLayoutStore.saveChangesFilesAsTree(asTree));
  }

  void _setShowIgnored(bool show) {
    setState(() {
      _showIgnored = show;
      // Nothing that isn't shown gets committed.
      if (!show) {
        _ignored = const [];
        _commitSelection.clearIgnored();
      }
    });
    if (show) unawaited(_loadStatus());
  }

  void _setFilesAsTree(bool asTree) {
    setState(() => _filesAsTree = asTree);
    unawaited(PanelLayoutStore.saveHistoryFilesAsTree(asTree));
  }

  @override
  Widget build(BuildContext context) {
    if (_isLoading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_loadError != null) {
      return Center(child: Text('Failed to load repository: $_loadError'));
    }

    if (_section == RepoSection.report) {
      return ReportView(
        controller: _controller.report,
        onOpenCommit: _showCommit,
        onOpenFile: _openFileInEditor,
      );
    }
    if (_section == RepoSection.todo) {
      return TodoView(
        controller: _controller.todo,
        onOpen: (item) => _openFileInEditor(
          item.path,
          line: item.line,
          column: item.column,
          length: item.tag.length,
        ),
      );
    }
    if (_section == RepoSection.files) {
      return CodeView(
        key: _codeViewKey,
        onOpenCommit: (hunk) => _showCommitById(
          hunk.commitId!,
          summary: hunk.summary,
          author: hunk.author,
          email: hunk.email,
          time: hunk.time,
        ),
        onShowHistory: (path) => unawaited(
          _showFileHistory(
            p.split(p.relative(path, from: widget.path)).join('/'),
          ),
        ),
        repoPath: widget.path,
        rebasing: _mergeState?.isRebase ?? false,
        onLanguageChanged: widget.onLanguageChanged,
      );
    }
    return Column(
      children: [
        LfsBanner(
          repo: widget.path,
          status: _status,
          onDownloaded: () => unawaited(_loadStatus()),
        ),
        Expanded(child: _buildGitView(context)),
      ],
    );
  }

  Map<String, List<String>> get _tagsByCommit {
    final byCommit = <String, List<String>>{};
    for (final tag in _tags) {
      byCommit.putIfAbsent(tag.commitId, () => []).add(tag.name);
    }
    return byCommit;
  }

  Widget _buildGitView(BuildContext context) {
    // Changes is its own full-width screen: file lists + diff + commit box.
    if (_isViewingChanges) {
      final header = ChangesSwitch(
        files: _status.length,
        stashes: _stashes.length,
        showStashes: _showStashes,
        onChanged: (v) => setState(() {
          _showStashes = v;
          _showDiscards = false;
        }),
        showDiscards: _showDiscards,
        onShowDiscards: () => setState(() => _showDiscards = true),
        onStash: _status.isEmpty || _mergeState != null || _isStashBusy
            ? null
            : _stash,
      );
      final files = WorkingChangesDetail(
        header: header,
        branchName: _controller.currentBranch,
        selection: _commitSelection,
        asTree: _changesAsTree,
        onAsTreeChanged: _setChangesAsTree,
        showIgnored: _showIgnored,
        onShowIgnoredChanged: _setShowIgnored,
        ignored: _ignored,
        loadIgnoredFolder: (folder) =>
            GitActions.ignored(widget.path, folder),
        status: _status,
        isLoading: _isStatusLoading,
        error: _statusError,
        canPush: _branches.any((b) => !b.isRemote && b.isHead),
        onStage: _stage,
        onUnstage: _unstage,
        onRevert: (entry) => _discardFiles([entry]),
        onDiscard: _discardFiles,
        onCommit: _commit,
        onCommitAndPush: _commitAndPush,
        onOpenFile: (entry) => _openFileInEditor(entry.path),
        onShowHistory: (entry) => unawaited(_showFileHistory(entry.path)),
        onTrackInLfs: (entry) => unawaited(showLfsDialog(
          context,
          repo: widget.path,
          file: entry.path,
          onChanged: () => unawaited(_loadStatus()),
        )),
        onRefresh: () => unawaited(_loadStatus()),
        lastCommit: _lastCommit,
        onAmend: _amend,
        draft: _commitDraft,
        loadCommitSuggestions: () => CommitSuggestions.load(widget.path),
        onStageLines: _stageLines,
        mergeState: _mergeState,
        onResolveConflict: _resolveConflict,
        onAbortMerge: _abortMerge,
        onSkipRebaseCommit: () async {
          await _continueRebase(null, skip: true);
        },
        onKeepPatch: () async {
          await _continueRebase(null);
        },
        onApplyPatch: () => unawaited(_applyPatch()),
        onSavePatch: (changes) => unawaited(_savePatch(
          patchNameOfChanges(widget.path, changes.paths),
          (file) => PatchActions.saveChanges(widget.path, changes, file),
        )),
        loadDiff: (entry, {required staged}) =>
            GitActions.workingDiff(widget.path, entry.path, staged: staged),
        loadImages: (entry, {required staged}) =>
            ImageDiff.working(widget.path, entry.path, staged: staged),
      );
      // Both stay, so a half-written commit message does too.
      return IndexedStack(
        sizing: StackFit.expand,
        index: _showDiscards || _showStashes ? 1 : 0,
        children: [
          files,
          _showDiscards
              ? DiscardsView(
                  key: ValueKey((widget.path, _discardsVersion)),
                  header: header,
                  load: () => DiscardActions.list(widget.path),
                  loadFiles: (entry) =>
                      DiscardActions.files(widget.path, entry.id),
                  loadPatch: (entry, file) =>
                      DiscardActions.filePatch(widget.path, entry.id, file),
                  loadImages: (entry, file) =>
                      ImageDiff.discard(widget.path, entry.id, file),
                  onRestore: _restoreDiscard,
                  onDelete: _deleteDiscard,
                  onOpenFile: _openFileInEditor,
                  filesAsTree: _filesAsTree,
                  onFilesAsTreeChanged: _setFilesAsTree,
                )
              : _showStashes
              ? StashView(
                  header: header,
                  stashes: _stashes,
                  busy: _isStashBusy,
                  loadFiles: (stash) =>
                      StashActions.files(widget.path, stash.id),
                  loadImages: (stash, file) =>
                      ImageDiff.stash(widget.path, stash.id, file),
                  onApply: _applyStash,
                  onDrop: _dropStash,
                  onBranch: _branchFromStash,
                  onOpenFile: _openFileInEditor,
                  filesAsTree: _filesAsTree,
                  onFilesAsTreeChanged: _setFilesAsTree,
                )
              : const SizedBox(),
        ],
      );
    }
    final history = _fileHistory;
    final renamedFrom = _selectedCommits.length == 1
        ? history?.find(_selectedCommits.single.id)?.oldFile
        : null;
    return LayoutBuilder(builder: (context, constraints) {
    final columns = _fitColumns(constraints.maxWidth);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        BranchSidebar(
          repoPath: widget.path,
          branches: _branches,
          tags: _tags,
          onShowHistory: (ref, label) =>
              unawaited(_showHistoryOf((ref: ref, label: label))),
          onCheckoutTag: (tag) => unawaited(
            _checkoutDetached('refs/tags/${tag.name}', tag.name),
          ),
          width: columns.sidebar,
          onChanged: _loadRepository,
          watchIntervalMinutes: _controller.watcher.intervalMinutes,
          onWatchIntervalChanged: _controller.watcher.setIntervalMinutes,
          onOpenInTerminal: widget.onOpenInTerminal,
          onMergeConflicts: () => _setSection(RepoSection.changes),
          isUpdatingCurrentBranch: _controller.isPulling,
          onUpdateCurrentBranch: () async {
            final result = await _controller.pull();
            if (mounted && !result.isSuccess) _showError(result.error!);
          },
        ),
        ColumnResizeHandle(
          onDrag: _resizeSidebar,
          onDragEnd: () => PanelLayoutStore.saveSidebarWidth(_sidebarWidth),
        ),
        SizedBox(
          width: columns.commitList,
          child: DecoratedBox(
            decoration: BoxDecoration(
              border: Border(
                right: BorderSide(color: Theme.of(context).dividerColor),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                WorkingChangesBar(
                  status: _status,
                  selected: _isViewingChanges,
                  onTap: _selectWorkingChanges,
                ),
                const Divider(height: 1),
                if (_detached case final detached?)
                  DetachedHeadBar(
                    head: detached,
                    onNewBranch: () async {
                      await continueOnNewBranch(context, widget.path, detached);
                      if (mounted) await _loadRepository(showSpinner: false);
                    },
                  ),
                if (history != null)
                  _HistoryOfBar(
                    label: history.file,
                    closeTooltip: translate('close'),
                    onClose: _closeFileHistory,
                  )
                else if (_logOf != null)
                  _HistoryOfBar(
                    label: _logOf!.label,
                    closeTooltip: translate('history_back'),
                    onClose: () => unawaited(_showHistoryOf(null)),
                  ),
                Expanded(
                  child: CommitList(
                    key: ValueKey((widget.path, history?.file)),
                    commits: _shownCommits,
                    // The commits between a file's are missing.
                    showGraph: history == null,
                    emptyText: history == null
                        ? null
                        : translate('file_history_empty'),
                    search: history == null ? _logSearch : '',
                    onSearch: history == null ? _searchLog : null,
                    isLoading: history?.hasMore ?? _isLogLoading,
                    hasMore: history?.hasMore ?? _logNext != null,
                    onLoadMore: history == null
                        ? _loadMoreLog
                        : () => unawaited(_loadFileHistory(history)),
                    tags: _tagsByCommit,
                    onMenu: _showCommitMenu,
                    selectedIds: _isViewingChanges
                        ? const {}
                        : {for (final c in _selectedCommits) c.id},
                    onSelect: _selectCommits,
                  ),
                ),
              ],
            ),
          ),
        ),
        ColumnResizeHandle(
          onDrag: _resizeCommitList,
          onDragEnd: () =>
              PanelLayoutStore.saveCommitListWidth(_commitListWidth),
        ),
        Expanded(
          child: CommitDetail(
            subheader: history == null || _selectedCommits.isEmpty
                ? null
                : _FileCommitBar(
                    renamedFrom: renamedFrom,
                    onShowWhole: _closeFileHistory,
                  ),
            commits: _selectedCommits,
            diffFiles: _diffFiles,
            isLoading: _isDiffLoading,
            error: _diffError,
            selectedFilePath: _selectedFilePath,
            filesAsTree: _filesAsTree,
            onSelectFile: (path) => setState(() => _selectedFilePath = path),
            onOpenFile: _openFileInEditor,
            loadSignature: (commit) =>
                CommitSignature.check(widget.path, commit.id),
            loadPatch: (file) => GitActions.filePatch(
              widget.path,
              file.path,
              oldest: _selectedCommits.last.id,
              newest: _selectedCommits.first.id,
            ),
            loadImages: (file) => ImageDiff.commits(
              widget.path,
              file.path,
              oldFile: renamedFrom,
              oldest: _selectedCommits.last.id,
              newest: _selectedCommits.first.id,
            ),
            onShowHistory: history != null
                ? null
                : (path) => unawaited(
                    _showFileHistory(path, tip: _logOf == null ? null : _logTip),
                  ),
            onFilesAsTreeChanged: history == null ? _setFilesAsTree : null,
          ),
        ),
      ],
    );
    });
  }
}

/// Above a commit's change to one file: its name before, if the commit
/// renamed it, and a way to the commit's other changes.
class _FileCommitBar extends StatelessWidget {
  const _FileCommitBar({required this.renamedFrom, required this.onShowWhole});

  final String? renamedFrom;
  final VoidCallback onShowWhole;

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(32, 8, 24, 0),
      child: Row(
        children: [
          Expanded(
            child: Text(
              renamedFrom == null
                  ? ''
                  : translate(
                      'file_history_renamed',
                    ).replaceAll('{path}', renamedFrom!),
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12, color: b.mod),
            ),
          ),
          TextButton(
            onPressed: onShowWhole,
            child: Text(translate('file_history_whole_commit')),
          ),
        ],
      ),
    );
  }
}

/// Says that another branch's, a tag's or a file's history is shown, and
/// goes back.
class _HistoryOfBar extends StatelessWidget {
  const _HistoryOfBar({
    required this.label,
    required this.closeTooltip,
    required this.onClose,
  });

  final String label;
  final String closeTooltip;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    return Container(
      padding: const EdgeInsetsDirectional.fromSTEB(16, 4, 8, 4),
      color: b.hover,
      child: Row(
        children: [
          Expanded(
            child: Text(
              translate('history_showing').replaceAll('{name}', label),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12, color: b.accent),
            ),
          ),
          IconButton(
            tooltip: closeTooltip,
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.close, size: 14),
            onPressed: onClose,
          ),
        ],
      ),
    );
  }
}
