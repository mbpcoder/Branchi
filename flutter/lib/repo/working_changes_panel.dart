import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../l10n/app_locale.dart';
import '../theme/app_theme.dart';
import '../widgets/context_menu.dart';
import 'changes/commit_helpers.dart';
import 'changes/commit_message.dart';
import 'changes/commit_selection.dart';
import 'changes/diff_view_options.dart';
import 'changes/image_diff_view.dart';
import 'changes/unified_diff_view.dart';
import 'commit_actions.dart';
import 'image_diff.dart';
import 'merge.dart';
import 'models.dart';
import 'patches/patch_menu_button.dart';
import 'patches/patches.dart';
import 'path_tree.dart';

/// Status bar shown at the top of the commit-log column: summarizes the
/// working tree's uncommitted changes and, when tapped, switches the third
/// column to show them.
class WorkingChangesBar extends StatelessWidget {
  const WorkingChangesBar({
    super.key,
    required this.status,
    required this.selected,
    required this.onTap,
  });

  final List<StatusEntry> status;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final count = status.length;
    final staged = status.where((e) => e.isStaged).length;

    return Material(
      color: selected ? scheme.primaryContainer : scheme.surfaceContainerHigh,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          child: Row(
            children: [
              Icon(
                Icons.pending_actions,
                size: 18,
                color: count == 0 ? scheme.onSurfaceVariant : scheme.primary,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  count == 0
                      ? 'No uncommitted changes'
                      : '$count changed file${count == 1 ? '' : 's'}'
                          '${staged > 0 ? ' · $staged staged' : ''}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontWeight: FontWeight.w500),
                ),
              ),
              const Icon(Icons.chevron_right, size: 18),
            ],
          ),
        ),
      ),
    );
  }
}

/// Third-column pane shown for the Changes section: a 380px column listing
/// staged and unstaged files with the commit form underneath, and a detail
/// pane on the right with the selected file's diff and stage/unstage/discard
/// actions.
class WorkingChangesDetail extends StatefulWidget {
  const WorkingChangesDetail({
    super.key,
    required this.status,
    required this.isLoading,
    required this.error,
    required this.canPush,
    required this.onStage,
    required this.onUnstage,
    required this.onRevert,
    required this.onDiscard,
    required this.onCommit,
    required this.onCommitAndPush,
    required this.onOpenFile,
    this.onShowHistory,
    this.onTrackInLfs,
    required this.onRefresh,
    this.branchName,
    required this.selection,
    required this.asTree,
    required this.onAsTreeChanged,
    required this.showIgnored,
    required this.onShowIgnoredChanged,
    required this.ignored,
    required this.loadIgnoredFolder,
    this.header,
    this.loadDiff,
    this.loadImages,
    this.mergeState,
    this.onResolveConflict,
    this.onAbortMerge,
    this.onSkipRebaseCommit,
    this.onKeepPatch,
    this.onApplyPatch,
    this.onSavePatch,
    this.lastCommit,
    this.onAmend,
    this.draft,
    this.onStageLines,
    this.loadCommitSuggestions,
  });

  /// Loads the people and scopes offered by the commit form.
  final LoadCommitSuggestions? loadCommitSuggestions;

  /// The commit "Amend last commit" is about; null when there is none.
  final LastCommit? lastCommit;
  final Future<bool> Function(
    LastCommit commit,
    String message,
    CommitPaths paths,
  )? onAmend;

  /// What to fill the commit form with; emptied when used.
  final CommitDraft? draft;

  /// Stages (or with `staged`, unstages) lines picked from the diff `patch`
  /// of `entry`, by their new (`added`) and old (`deleted`) numbers.
  final Future<void> Function(
    StatusEntry entry, {
    required bool staged,
    required String patch,
    required List<int> added,
    required List<int> deleted,
  })? onStageLines;

  /// Shown above the file list.
  final Widget? header;

  final List<StatusEntry> status;
  final bool isLoading;
  final String? error;
  final bool canPush;
  final FutureOr<void> Function(StatusEntry entry) onStage;
  final FutureOr<void> Function(StatusEntry entry) onUnstage;
  final FutureOr<void> Function(StatusEntry entry) onRevert;

  /// Discards the unstaged changes of several files, after asking.
  final Future<void> Function(List<StatusEntry> entries) onDiscard;

  /// Commits the given files, or everything staged when `paths` is null (to
  /// finish a merge or rebase).
  final Future<bool> Function(String message, CommitPaths? paths) onCommit;
  final Future<bool> Function(String message, CommitPaths? paths)
      onCommitAndPush;

  /// The files ticked for the next commit; changed in place.
  final CommitSelection selection;

  /// Whether the files are grouped by directory.
  final bool asTree;
  final ValueChanged<bool> onAsTreeChanged;

  /// Whether [ignored] files are listed too. Folders in it end in `/`;
  /// [loadIgnoredFolder] lists what is directly inside one.
  final bool showIgnored;
  final ValueChanged<bool> onShowIgnoredChanged;
  final List<String> ignored;
  final Future<List<String>> Function(String folder) loadIgnoredFolder;
  final ValueChanged<StatusEntry> onOpenFile;
  final ValueChanged<StatusEntry>? onShowHistory;

  /// Offers to keep files like this one in Git LFS.
  final void Function(StatusEntry entry)? onTrackInLfs;
  final VoidCallback onRefresh;

  /// The checked-out branch, shown on the commit button ("Commit to main").
  final String? branchName;

  /// Loads the unified-diff patch of [entry]'s staged (index vs HEAD) or
  /// unstaged (working tree vs index) changes. When null the diff pane shows
  /// a placeholder instead.
  final Future<String?> Function(StatusEntry entry, {required bool staged})?
      loadDiff;

  /// Loads both sides of a changed image, for the same change.
  final Future<ImageDiff> Function(StatusEntry entry, {required bool staged})?
      loadImages;

  /// A merge waiting to be finished: shows a banner, the conflicted files
  /// with resolve buttons, and turns Commit into "Finish merge".
  final MergeState? mergeState;
  final Future<void> Function(String file, String side)? onResolveConflict;
  final Future<void> Function()? onAbortMerge;
  final Future<void> Function()? onSkipRebaseCommit;

  /// Finishes a patch without a commit.
  final Future<void> Function()? onKeepPatch;

  final VoidCallback? onApplyPatch;

  /// Saves changes as a patch file; null hides everything about patches.
  final ValueChanged<ChangesToSave>? onSavePatch;

  @override
  State<WorkingChangesDetail> createState() => _WorkingChangesDetailState();
}

/// Identifies a row in the file list: the same path can appear in both the
/// staged and the unstaged section.
typedef _Selection = ({String path, _Section section});

enum _Section { staged, unstaged, ignored }

class _WorkingChangesDetailState extends State<WorkingChangesDetail> {
  final _summaryController = TextEditingController();
  final _descriptionController = TextEditingController();
  final _summaryFocus = FocusNode();
  bool _isCommitting = false;
  bool _isBulkUpdating = false;

  _Selection? _selected;

  /// Folders collapsed in the tree, as `section:path`.
  final Set<String> _collapsed = {};

  /// What is inside the expanded ignored folders; null while loading.
  final Map<String, List<String>?> _ignoredFolders = {};

  /// Finishing a merge or rebase commits everything staged, so there is
  /// nothing to tick then.
  bool get _canPick => widget.mergeState == null;

  CommitPaths? get _commitPaths =>
      _canPick ? widget.selection.paths(widget.status) : null;

  // Diff of the selected row.
  int _diffRequest = 0;
  bool _isDiffLoading = false;
  String? _diffError;
  ParsedDiff? _diff;

  /// The text [_diff] was parsed from.
  String? _patch;

  /// Lines of [_diff] picked for staging, and the one last clicked, where a
  /// Shift+click range starts.
  Set<DiffLine> _pickedLines = {};
  DiffLine? _pickAnchor;

  /// The commit being amended, while that is ticked.
  LastCommit? _amending;

  /// Its co-authors that were added to a message the user had already
  /// written.
  List<CoAuthor> _keptCoAuthors = const [];

  void _setAmending(LastCommit? commit) {
    final previous = _amending;
    _amending = commit;
    for (final author in _keptCoAuthors) {
      _descriptionController.value =
          CommitTrailers.remove(_descriptionController.value, author);
    }
    _keptCoAuthors = const [];
    if (commit != null) {
      final written = CommitTrailers.of(_descriptionController.text);
      // Never over something the user wrote.
      if (_message.isEmpty) {
        _fillForm(commit.message);
      } else if (_summaryController.text.trim().isEmpty &&
          written.isOnlyCoAuthors) {
        // Only picked co-authors so far: they join those of the commit.
        _fillForm(commit.message);
        _addCoAuthors(written.coAuthors);
      } else {
        _keptCoAuthors = _addCoAuthors(
          CommitTrailers.of(_descriptionOf(commit.message)).coAuthors,
        );
      }
    } else if (previous != null && _message == previous.message.trim()) {
      _fillForm('');
    }
  }

  /// Returns those that weren't in the description yet.
  List<CoAuthor> _addCoAuthors(List<CoAuthor> authors) {
    final named = {
      for (final a in CommitTrailers.of(_descriptionController.text).coAuthors)
        a.key,
    };
    final added = authors.where((a) => !named.contains(a.key)).toList();
    for (final author in added) {
      _descriptionController.value =
          CommitTrailers.add(_descriptionController.value, author);
    }
    return added;
  }

  static String _descriptionOf(String message) {
    final split = message.indexOf('\n');
    return split == -1 ? '' : message.substring(split + 1).trim();
  }

  void _takeDraft() {
    final draft = widget.draft;
    if (draft == null) return;
    final message = draft.message;
    if (message != null) _fillForm(message);
    if (draft.amend) _setAmending(widget.lastCommit);
    draft
      ..message = null
      ..amend = false;
  }

  void _fillForm(String message) {
    final split = message.indexOf('\n');
    _summaryController.text =
        split == -1 ? message : message.substring(0, split).trim();
    _descriptionController.text = _descriptionOf(message);
  }

  List<StatusEntry> get _staged =>
      widget.status.where((e) => e.staged != null).toList();
  List<StatusEntry> get _unstaged => widget.status
      .where((e) => e.unstaged != null && !_conflicts.contains(e.path))
      .toList();

  StatusEntry? _statusOf(String path) =>
      widget.status.where((e) => e.path == path).firstOrNull;

  Set<String> get _conflicts => {...?widget.mergeState?.conflicts};

  /// The merge message the form was last filled with, and at which step of a
  /// rebase, so it's filled once.
  (int, String)? _filledMergeMessage;

  /// Puts the merge's message into the commit form when a merge shows up.
  void _fillMergeMessage() {
    final merge = widget.mergeState;
    final filled = _filledMergeMessage;
    if (merge == null) {
      _filledMergeMessage = null;
      // Aborted. Not something the user wrote.
      if (filled != null && _message == filled.$2.trim()) _fillForm('');
      return;
    }
    if (filled == (merge.step, merge.message)) return;
    _filledMergeMessage = (merge.step, merge.message);
    _fillForm(merge.message);
  }

  @override
  void initState() {
    super.initState();
    _fillMergeMessage();
    _takeDraft();
    _syncSelection();
  }

  @override
  void didUpdateWidget(covariant WorkingChangesDetail oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Something else was committed, or a merge has to be finished first.
    if (_amending != null &&
        (_amending!.id != widget.lastCommit?.id || !_canPick)) {
      _setAmending(null);
    }
    _fillMergeMessage();
    _takeDraft();
    if (!widget.showIgnored) {
      _ignoredFolders.clear();
    } else if (!identical(oldWidget.ignored, widget.ignored)) {
      _reloadIgnoredFolders();
    }
    if (!identical(oldWidget.status, widget.status) ||
        oldWidget.loadDiff != widget.loadDiff) {
      _syncSelection(force: true);
    }
  }

  @override
  void dispose() {
    _summaryController.dispose();
    _descriptionController.dispose();
    _summaryFocus.dispose();
    super.dispose();
  }

  StatusEntry? _entryFor(_Selection? sel) {
    if (sel == null) return null;
    if (sel.section == _Section.ignored) {
      final listed = widget.ignored.contains(sel.path) ||
          _ignoredFolders.values.any((c) => c?.contains(sel.path) ?? false);
      return listed ? _ignoredEntry(sel.path) : null;
    }
    for (final e in widget.status) {
      if (e.path != sel.path) continue;
      if (_statusIn(e, sel.section) != null) return e;
    }
    return null;
  }

  static FileChangeStatus? _statusIn(StatusEntry entry, _Section section) =>
      section == _Section.staged ? entry.staged : entry.unstaged;

  /// Ignored files have no status of their own; they'd be added.
  static StatusEntry _ignoredEntry(String path) =>
      StatusEntry(path: path, staged: null, unstaged: FileChangeStatus.new_);

  /// Loads what is inside an ignored [folder], which expands it.
  Future<void> _loadIgnoredFolder(String folder) async {
    try {
      final children = await widget.loadIgnoredFolder(folder);
      // Collapsed again meanwhile.
      if (!mounted || !_ignoredFolders.containsKey(folder)) return;
      setState(() {
        _ignoredFolders[folder] = children;
        widget.selection.syncIgnored(folder, children);
      });
    } catch (_) {
      // Deleted, or not readable.
      if (!mounted) return;
      setState(() => _ignoredFolders.remove(folder));
    }
  }

  void _reloadIgnoredFolders() {
    for (final folder in _ignoredFolders.keys.toList()) {
      unawaited(_loadIgnoredFolder(folder));
    }
  }

  void _toggleIgnoredFolder(String folder) {
    if (_ignoredFolders.containsKey(folder)) {
      setState(() => _ignoredFolders.remove(folder));
      return;
    }
    setState(() => _ignoredFolders[folder] = null);
    unawaited(_loadIgnoredFolder(folder));
  }

  /// Keeps [_selected] pointing at an existing row: if the selected file
  /// moved sections (e.g. after staging it) follow it, else fall back to the
  /// first row.
  void _syncSelection({bool force = false}) {
    final previous = _selected;
    _Selection? next;
    if (_entryFor(previous) != null) {
      next = previous;
    } else {
      final candidates = <_Selection>[
        if (previous != null) ...[
          (path: previous.path, section: _Section.staged),
          (path: previous.path, section: _Section.unstaged),
        ],
        if (_staged.isNotEmpty)
          (path: _staged.first.path, section: _Section.staged),
        if (_unstaged.isNotEmpty)
          (path: _unstaged.first.path, section: _Section.unstaged),
      ];
      next = candidates.where((c) => _entryFor(c) != null).firstOrNull;
    }
    if (force || next != previous) {
      if (next != previous) _setPatch(null);
      _selected = next;
      _loadDiff();
    }
  }

  void _select(_Selection sel) {
    if (sel == _selected) return;
    setState(() {
      _selected = sel;
      _setPatch(null);
      _loadDiff();
    });
  }

  /// Shows [patch]; picked lines stay picked when it's still the same.
  void _setPatch(String? patch) {
    if (patch == _patch && patch != null) return;
    _patch = patch;
    _diff = patch == null ? null : ParsedDiff.parse(patch);
    _pickedLines = {};
    _pickAnchor = null;
  }

  void _pickLine(DiffLine line) {
    final anchor = _pickAnchor;
    setState(() {
      if (HardwareKeyboard.instance.isShiftPressed && anchor != null) {
        final lines = [
          for (final hunk in _diff!.hunks) ...hunk.changedLines,
        ];
        final ends = [lines.indexOf(anchor), lines.indexOf(line)]..sort();
        _pickedLines.addAll(lines.getRange(ends.first, ends.last + 1));
      } else if (!_pickedLines.remove(line)) {
        _pickedLines.add(line);
      }
      _pickAnchor = line;
    });
  }

  /// Whether parts of the selected file can be staged or unstaged.
  bool get _canPickLines {
    final entry = _entryFor(_selected);
    return widget.onStageLines != null &&
        entry != null &&
        _selected!.section != _Section.ignored &&
        entry.unstaged != FileChangeStatus.conflicted &&
        !_isBulkUpdating &&
        !_isCommitting;
  }

  /// Stages [lines] of the shown diff, or unstages them if it's the staged
  /// one.
  Future<void> _stageLines(Iterable<DiffLine> lines) async {
    final entry = _entryFor(_selected);
    final patch = _patch;
    if (entry == null || patch == null || !_canPickLines) return;
    List<int> numbers(DiffLineKind kind) => [
          for (final line in lines)
            if (line.kind == kind) line.number!,
        ];
    final added = numbers(DiffLineKind.add);
    final deleted = numbers(DiffLineKind.del);
    setState(() => _isBulkUpdating = true);
    try {
      await widget.onStageLines!(
        entry,
        staged: _selected!.section == _Section.staged,
        patch: patch,
        added: added,
        deleted: deleted,
      );
    } finally {
      if (mounted) setState(() => _isBulkUpdating = false);
    }
  }

  void _loadDiff() {
    final request = ++_diffRequest;
    final entry = _entryFor(_selected);
    final load = widget.loadDiff;
    if (entry == null || load == null) {
      _isDiffLoading = false;
      _diffError = null;
      _setPatch(null);
      return;
    }
    _isDiffLoading = true;
    _diffError = null;
    final staged = _selected!.section == _Section.staged;
    () async {
      try {
        final patch = await load(entry, staged: staged);
        if (!mounted || request != _diffRequest) return;
        setState(() {
          _isDiffLoading = false;
          _setPatch(patch);
        });
      } catch (error) {
        if (!mounted || request != _diffRequest) return;
        setState(() {
          _isDiffLoading = false;
          _setPatch(null);
          _diffError = error.toString();
        });
      }
    }();
  }

  String get _message {
    final summary = _summaryController.text.trim();
    final description = _descriptionController.text.trim();
    return description.isEmpty ? summary : '$summary\n\n$description';
  }

  bool get _canCommit =>
      !_isCommitting &&
      _summaryController.text.trim().isNotEmpty &&
      _conflicts.isEmpty &&
      // A merge can be finished even when it changed nothing, and amending
      // can change just the message.
      (_canPick
          ? _amending != null || !_commitPaths!.isEmpty
          : widget.status.any((e) => e.isStaged) ||
              !widget.mergeState!.needsChange);

  /// Text of the Commit button while a merge, squash or rebase waits.
  String _finishLabel(MergeState merge) => translate(merge.isRebase
      ? 'rebase_continue'
      : merge.isPatchCommits
      ? 'patch_continue'
      : merge.isPatch
      ? 'patch_finish'
      : merge.isSquash
          ? 'merge_finish_squash'
          : merge.isRevert
              ? 'revert_finish'
              : merge.isCherryPick
                  ? 'cherry_pick_finish'
                  : 'merge_finish');

  Future<void> _commit({required bool push}) async {
    if (!_canCommit) return;
    setState(() => _isCommitting = true);
    final message = _message;
    final paths = _commitPaths;
    final amending = _amending;
    final ok = amending != null
        ? await widget.onAmend!(amending, message, paths!)
        : push
        ? await widget.onCommitAndPush(message, paths)
        : await widget.onCommit(message, paths);
    if (!mounted) return;
    setState(() => _isCommitting = false);
    if (ok) {
      _amending = null;
      _keptCoAuthors = const [];
      _summaryController.clear();
      _descriptionController.clear();
    }
  }

  Future<void> _bulk(
    List<StatusEntry> entries,
    FutureOr<void> Function(StatusEntry) action,
  ) async {
    if (entries.isEmpty || _isBulkUpdating) return;
    setState(() => _isBulkUpdating = true);
    try {
      // Sequential: each call writes the index, which git locks.
      for (final e in entries) {
        await action(e);
        if (!mounted) return;
      }
    } finally {
      if (mounted) setState(() => _isBulkUpdating = false);
    }
  }

  /// Not while a merge or rebase waits, where it could lose resolved work.
  bool get _canDiscard =>
      widget.mergeState == null &&
      !_isBulkUpdating &&
      !_isCommitting &&
      !widget.isLoading;

  Future<void> _discard(List<StatusEntry> entries) async {
    final files = entries
        .where((e) => e.unstaged != FileChangeStatus.conflicted)
        .toList();
    if (files.isEmpty || !_canDiscard) return;
    setState(() => _isBulkUpdating = true);
    try {
      await widget.onDiscard(files);
    } finally {
      if (mounted) setState(() => _isBulkUpdating = false);
    }
  }

  Future<String?> _showMenuAt(
    Offset position,
    List<PopupMenuEntry<String>> items,
  ) {
    return showContextMenu<String>(
      context,
      position,
      items: items,
    );
  }

  Future<void> _showFolderMenu(
    Offset position,
    List<StatusEntry> entries,
  ) async {
    final action = await _showMenuAt(position, [
      PopupMenuItem(
        value: 'discard',
        enabled: _canDiscard,
        child: Text(translate('changes_discard_folder')),
      ),
    ]);
    if (mounted && action == 'discard') await _discard(entries);
  }

  Future<void> _showRowMenu(
    Offset position,
    StatusEntry entry,
    _Section section,
  ) async {
    final staged = section == _Section.staged;
    // Offered on a ticked file, for all the ticked ones.
    final ticked = section == _Section.unstaged &&
            _canPick &&
            _isTicked(entry.path, section)
        ? _unstaged.where((e) => _isTicked(e.path, section)).toList()
        : const <StatusEntry>[];
    final action = await _showMenuAt(
      position,
      [
        PopupMenuItem(
            value: 'open', child: Text(translate('changes_open_in_editor'))),
        // A new file has none.
        if (widget.onShowHistory != null &&
            section != _Section.ignored &&
            entry.staged != FileChangeStatus.new_ &&
            entry.unstaged != FileChangeStatus.new_)
          PopupMenuItem(
              value: 'history', child: Text(translate('history_show'))),
        if (staged)
          PopupMenuItem(
              value: 'unstage', child: Text(translate('changes_unstage_file')))
        else
          PopupMenuItem(
              value: 'stage', child: Text(translate('changes_stage_file'))),
        if (entry.unstaged != null && section != _Section.ignored)
          PopupMenuItem(
              value: 'revert', child: Text(translate('changes_discard'))),
        if (widget.onTrackInLfs != null &&
            section != _Section.ignored &&
            entry.staged != FileChangeStatus.deleted &&
            entry.unstaged != FileChangeStatus.deleted)
          PopupMenuItem(value: 'lfs', child: Text(translate('lfs_track_file'))),
        if (widget.onSavePatch != null)
          PopupMenuItem(value: 'patch', child: Text(translate('patch_save'))),
        if (ticked.length > 1)
          PopupMenuItem(
            value: 'discard_selected',
            enabled: _canDiscard,
            child: Text(translate('changes_discard_selected')
                .replaceAll('{count}', '${ticked.length}')),
          ),
      ],
    );
    if (!mounted) return;
    switch (action) {
      case 'open':
        widget.onOpenFile(entry);
      case 'history':
        widget.onShowHistory!(entry);
      case 'lfs':
        widget.onTrackInLfs!(entry);
      case 'patch':
        // What its diff shows.
        widget.onSavePatch!((
          paths: CommitPaths(
            staged: [if (staged) entry.path],
            worktree: [if (!staged) entry.path],
          ),
          unstagedOnly: !staged,
        ));
      case 'stage':
        await widget.onStage(entry);
      case 'unstage':
        await widget.onUnstage(entry);
      case 'revert':
        await widget.onRevert(entry);
      case 'discard_selected':
        await _discard(ticked);
    }
  }

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    return ColoredBox(
      color: b.bg,
      child: DefaultTextStyle.merge(
        style: TextStyle(color: b.fg, fontSize: 13),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              width: 380,
              decoration: BoxDecoration(
                border: BorderDirectional(end: b.hairline),
              ),
              child: LayoutBuilder(
                builder: (context, constraints) => Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    ?widget.header,
                    _buildToolbar(context),
                    Expanded(child: _buildFileList(context)),
                    // Scrolls when low, leaving room for the rows above.
                    ConstrainedBox(
                      constraints: BoxConstraints(
                        maxHeight: math.max(0, constraints.maxHeight - 160),
                      ),
                      child: SingleChildScrollView(
                        child: _buildCommitForm(context),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            Expanded(child: _buildDetail(context)),
          ],
        ),
      ),
    );
  }

  Widget _buildFileList(BuildContext context) {
    final b = context.branchi;
    if (widget.isLoading && widget.status.isEmpty) {
      return const Center(
        child: SizedBox(
          width: 20,
          height: 20,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      );
    }
    if (widget.error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Text(
            translate('changes_load_failed')
                .replaceAll('{error}', widget.error!),
            style: TextStyle(color: b.del),
            textAlign: TextAlign.center,
          ),
        ),
      );
    }
    if (widget.status.isEmpty &&
        widget.mergeState == null &&
        !widget.showIgnored) {
      return Center(
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(translate('changes_no_changes'),
                  style: TextStyle(color: b.muted)),
              const SizedBox(height: 8),
              _TextAction(
                label: translate('changes_refresh'),
                onTap: widget.onRefresh,
              ),
            ],
          ),
        ),
      );
    }

    final staged = _staged;
    final unstaged = _unstaged;
    final busy = _isBulkUpdating || widget.isLoading;
    final merge = widget.mergeState;
    return ListView(
      padding: const EdgeInsets.only(bottom: 12),
      children: [
        if (merge != null) ...[
          _MergeBanner(
            state: merge,
            onAbort: busy ? null : widget.onAbortMerge,
            onSkip:
                busy || !merge.isReplaying ? null : widget.onSkipRebaseCommit,
            onKeep: busy || !merge.isPatch || merge.conflicts.isNotEmpty
                ? null
                : widget.onKeepPatch,
          ),
          if (merge.conflicts.isNotEmpty) ...[
            _SectionHeader(
              top: 14,
              label:
                  '${translate('merge_conflicts')} · ${merge.conflicts.length}',
              action: '',
              onAction: null,
            ),
            for (final path in merge.conflicts)
              _ConflictRow(
                path: path,
                selected: _selected?.path == path,
                onTap: () => _select((path: path, section: _Section.unstaged)),
                onResolve: busy || widget.onResolveConflict == null
                    ? null
                    : (side) => widget.onResolveConflict!(path, side),
                onOpen: () {
                  final entry = _statusOf(path);
                  if (entry != null) widget.onOpenFile(entry);
                },
                onMarkResolved: busy
                    ? null
                    : () async {
                        final entry = _statusOf(path);
                        if (entry != null) await widget.onStage(entry);
                      },
              ),
          ],
        ],
        _SectionHeader(
          top: 18,
          label: '${translate('changes_staged')} · ${staged.length}',
          action: translate('changes_unstage_all'),
          onAction: busy || staged.isEmpty
              ? null
              : () => _bulk(staged, widget.onUnstage),
          checkbox: _groupCheckbox(staged, _Section.staged),
        ),
        ..._rows(staged, _Section.staged),
        _SectionHeader(
          top: 22,
          label: '${translate('changes_unstaged')} · ${unstaged.length}',
          action: translate('changes_stage_all'),
          onAction: busy || unstaged.isEmpty
              ? null
              : () => _bulk(unstaged, widget.onStage),
          dangerAction: translate('changes_discard_all'),
          onDangerAction: !_canDiscard || unstaged.isEmpty
              ? null
              : () => _discard(unstaged),
          checkbox: _groupCheckbox(unstaged, _Section.unstaged),
        ),
        ..._rows(unstaged, _Section.unstaged),
        if (widget.showIgnored) ...[
          _SectionHeader(
            top: 22,
            label:
                '${translate('changes_ignored')} · ${widget.ignored.length}',
            action: '',
            onAction: null,
          ),
          if (widget.asTree)
            ..._ignoredTree(buildPathTree(widget.ignored, (f) => f), 0)
          else
            for (final path in widget.ignored) ..._ignoredRow(path, 0),
        ],
      ],
    );
  }

  /// The view switches above the file list.
  Widget _buildToolbar(BuildContext context) {
    final b = context.branchi;
    return Container(
      padding: const EdgeInsetsDirectional.fromSTEB(20, 6, 14, 6),
      decoration: BoxDecoration(border: Border(bottom: b.hairline)),
      child: Row(
        children: [
          Expanded(
            child: Text(
              translate('changes_files'),
              style: TextStyle(color: b.muted, fontSize: 12),
            ),
          ),
          _IconAction(
            icon: Icons.account_tree_outlined,
            tooltip: translate(
                widget.asTree ? 'changes_show_flat' : 'changes_show_tree'),
            active: widget.asTree,
            onTap: () => widget.onAsTreeChanged(!widget.asTree),
          ),
          const SizedBox(width: 4),
          _IconAction(
            icon: widget.showIgnored
                ? Icons.visibility_outlined
                : Icons.visibility_off_outlined,
            tooltip: translate(widget.showIgnored
                ? 'changes_hide_ignored'
                : 'changes_show_ignored'),
            active: widget.showIgnored,
            onTap: () => widget.onShowIgnoredChanged(!widget.showIgnored),
          ),
          const SizedBox(width: 4),
          if (widget.onSavePatch != null) ...[
            PatchMenuButton(
              status: widget.status,
              ticked: _commitPaths,
              onApply: widget.mergeState == null && !_isCommitting
                  ? widget.onApplyPatch
                  : null,
              onSave: widget.onSavePatch!,
            ),
            const SizedBox(width: 4),
          ],
          _IconAction(
            icon: Icons.refresh,
            tooltip: translate('changes_refresh'),
            onTap: widget.isLoading ? null : widget.onRefresh,
          ),
        ],
      ),
    );
  }

  bool _isTicked(String path, _Section section) => section == _Section.staged
      ? widget.selection.isStagedTicked(path)
      : widget.selection.isUnstagedTicked(path);

  void _setTicked(Iterable<StatusEntry> entries, _Section section, bool on) {
    setState(() {
      for (final e in entries) {
        section == _Section.staged
            ? widget.selection.setStaged(e.path, on)
            : widget.selection.setUnstaged(e.path, on);
      }
    });
  }

  /// Ticks or unticks all of [entries]; half-ticked when only some are.
  Widget? _groupCheckbox(Iterable<StatusEntry> entries, _Section section) {
    if (!_canPick || entries.isEmpty) return null;
    final ticked = entries.where((e) => _isTicked(e.path, section)).length;
    final all = ticked == entries.length;
    return _Tick(
      value: all ? true : (ticked == 0 ? false : null),
      onChanged: _isCommitting
          ? null
          : () => _setTicked(entries, section, !all),
    );
  }

  List<Widget> _rows(List<StatusEntry> entries, _Section section) =>
      widget.asTree
          ? _treeRows(buildPathTree(entries, (e) => e.path), section, 0)
          : [for (final e in entries) _row(e, section)];

  List<Widget> _treeRows(
    PathNode<StatusEntry> node,
    _Section section,
    int depth,
  ) =>
      [
        for (final dir in node.sortedDirs)
          ..._dirRows(
            dir,
            section,
            depth,
            checkbox: _groupCheckbox(dir.allFiles.toList(), section),
            children: () => _treeRows(dir, section, depth + 1),
            onSecondaryTap: section == _Section.unstaged
                ? (pos) => _showFolderMenu(pos, dir.allFiles.toList())
                : null,
          ),
        for (final e in node.sortedFiles) _row(e, section, depth: depth),
      ];

  List<Widget> _dirRows(
    PathNode<Object?> dir,
    _Section section,
    int depth, {
    required List<Widget> Function() children,
    Widget? checkbox,
    ValueChanged<Offset>? onSecondaryTap,
  }) {
    final key = '${section.name}:${dir.path}';
    final expanded = !_collapsed.contains(key);
    return [
      _FolderRow(
        key: ValueKey(key),
        label: dir.name,
        path: dir.path,
        depth: depth,
        expanded: expanded,
        checkbox: checkbox,
        reserveCheckbox: _canPick,
        onTap: () => setState(() {
          if (!_collapsed.remove(key)) _collapsed.add(key);
        }),
        onSecondaryTap: onSecondaryTap,
      ),
      if (expanded) ...children(),
    ];
  }

  Widget _row(StatusEntry entry, _Section section, {int depth = 0}) {
    final sel = (path: entry.path, section: section);
    return _FileRow(
      key: ValueKey(sel),
      entry: entry,
      status: _statusIn(entry, section)!,
      selected: sel == _selected,
      depth: depth,
      showDirectory: !widget.asTree,
      checkbox: _canPick
          ? _Tick(
              label: entry.path,
              value: _isTicked(entry.path, section),
              onChanged: _isCommitting
                  ? null
                  : () => _setTicked(
                        [entry],
                        section,
                        !_isTicked(entry.path, section),
                      ),
            )
          : null,
      onTap: () => _select(sel),
      onSecondaryTap: (pos) => _showRowMenu(pos, entry, section),
    );
  }

  List<Widget> _ignoredTree(PathNode<String> node, int depth) => [
        for (final dir in node.sortedDirs)
          ..._dirRows(
            dir,
            _Section.ignored,
            depth,
            children: () => _ignoredTree(dir, depth + 1),
          ),
        for (final path in node.sortedFiles) ..._ignoredRow(path, depth),
      ];

  /// An ignored file, or folder with (when expanded) what is inside.
  List<Widget> _ignoredRow(String path, int depth, {bool nested = false}) {
    final state = widget.selection.ignoredState(path);
    final checkbox = _canPick
        ? _Tick(
            label: path,
            value: state,
            // Included through its folder: untick that one instead.
            onChanged: _isCommitting ||
                    widget.selection.isInsideTickedIgnored(path)
                ? null
                : () => setState(
                      () => widget.selection.setIgnored(path, state != true),
                    ),
          )
        : null;
    if (path.endsWith('/')) {
      final expanded = _ignoredFolders.containsKey(path);
      return [
        _FolderRow(
          key: ValueKey('ignored-folder:$path'),
          label: nested || widget.asTree ? baseName(path) : trimSlash(path),
          path: path,
          depth: depth,
          expanded: expanded,
          checkbox: checkbox,
          reserveCheckbox: _canPick,
          onTap: () => _toggleIgnoredFolder(path),
        ),
        for (final child in _ignoredFolders[path] ?? const <String>[])
          ..._ignoredRow(child, depth + 1, nested: true),
      ];
    }
    final entry = _ignoredEntry(path);
    final sel = (path: path, section: _Section.ignored);
    return [
      _FileRow(
        key: ValueKey(sel),
        entry: entry,
        status: null,
        selected: sel == _selected,
        depth: depth,
        showDirectory: !widget.asTree && !nested,
        checkbox: checkbox,
        onTap: () => _select(sel),
        onSecondaryTap: (pos) => _showRowMenu(pos, entry, _Section.ignored),
      ),
    ];
  }

  /// "Commit 2 files to main".
  String _commitLabel() {
    if (_amending != null) return translate('amend_last');
    final branch = widget.branchName ?? '';
    // A ticked folder holds any number of files.
    final count =
        widget.selection.hasFolder ? 0 : _commitPaths?.length ?? 0;
    if (branch.isEmpty) return translate('changes_commit');
    return translate(switch (count) {
      0 => 'changes_commit_to',
      1 => 'changes_commit_one_to',
      _ => 'changes_commit_files_to',
    }).replaceAll('{count}', '$count').replaceAll('{branch}', branch);
  }

  Widget _buildCommitForm(BuildContext context) {
    final b = context.branchi;
    final merge = widget.mergeState;
    final commitLabel = merge != null ? _finishLabel(merge) : _commitLabel();
    final canCommit = _canCommit;
    return Container(
      padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
      decoration: BoxDecoration(border: Border(top: b.hairline)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _FieldLabel(
            translate('changes_summary'),
            action: CommitTypeButton(
              summary: _summaryController,
              summaryFocus: _summaryFocus,
              onChanged: () => setState(() {}),
              load: widget.loadCommitSuggestions,
            ),
          ),
          TextField(
            controller: _summaryController,
            focusNode: _summaryFocus,
            // Else coming back from the type picker selects the message, and
            // the next key replaces it.
            selectAllOnFocus: false,
            style: TextStyle(color: b.fg, fontSize: 13),
            textAlignVertical: TextAlignVertical.center,
            decoration: _inputDecoration(b).copyWith(
              constraints: const BoxConstraints.tightFor(height: 36),
              contentPadding: const EdgeInsets.symmetric(horizontal: 12),
            ),
            onChanged: (_) => setState(() {}),
            onSubmitted: (_) => _commit(push: false),
          ),
          const SizedBox(height: 10),
          _FieldLabel(
            translate('changes_description'),
            action: CoAuthorsButton(
              description: _descriptionController,
              load: widget.loadCommitSuggestions,
            ),
          ),
          TextField(
            controller: _descriptionController,
            style: TextStyle(color: b.fg, fontSize: 13),
            minLines: 3,
            maxLines: 3,
            decoration: _inputDecoration(b).copyWith(
              hintText: translate('changes_optional'),
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            ),
          ),
          if (_canPick &&
              widget.onAmend != null &&
              widget.lastCommit != null) ...[
            const SizedBox(height: 10),
            _buildAmendToggle(context, widget.lastCommit!),
          ],
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: _AccentButton(
                  label: commitLabel,
                  busy: _isCommitting,
                  onPressed: canCommit ? () => _commit(push: false) : null,
                ),
              ),
              const SizedBox(width: 8),
              SizedBox(
                height: 36,
                child: OutlinedButton(
                  onPressed: canCommit &&
                          widget.canPush &&
                          _amending == null &&
                          !(merge?.isReplaying ?? false)
                      ? () => _commit(push: true)
                      : null,
                  child: Text(translate('changes_commit_and_push')),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildAmendToggle(BuildContext context, LastCommit last) {
    final b = context.branchi;
    void toggle() =>
        setState(() => _setAmending(_amending == null ? last : null));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Tooltip(
          message: last.summary,
          child: InkWell(
            onTap: _isCommitting ? null : toggle,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _Tick(
                  value: _amending != null,
                  label: translate('amend_last'),
                  onChanged: _isCommitting ? null : toggle,
                ),
                const SizedBox(width: 8),
                Text(translate('amend_last')),
              ],
            ),
          ),
        ),
        if (_amending?.pushed ?? false)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              translate('amend_pushed'),
              style: TextStyle(color: b.mod, fontSize: 12),
            ),
          ),
      ],
    );
  }

  InputDecoration _inputDecoration(BranchiColors b) {
    OutlineInputBorder border(Color color) => OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: BorderSide(color: color),
        );
    return InputDecoration(
      isDense: true,
      filled: false,
      hintStyle: TextStyle(color: b.muted, fontSize: 13),
      border: border(b.line),
      enabledBorder: border(b.line),
      focusedBorder: border(b.accent),
    );
  }

  Widget _buildDetail(BuildContext context) {
    final b = context.branchi;
    final sel = _selected;
    final entry = _entryFor(sel);
    if (sel == null || entry == null) {
      return Center(
        child: Text(
          widget.status.isEmpty ? '' : translate('changes_select_file'),
          style: TextStyle(color: b.muted),
        ),
      );
    }
    final diff = _diff;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 14),
          decoration: BoxDecoration(border: Border(bottom: b.hairline)),
          child: LayoutBuilder(builder: (context, constraints) => Row(
            children: [
              Flexible(
                child: Text(
                  entry.path,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textDirection: TextDirection.ltr,
                  style: b.mono(fontSize: 12),
                ),
              ),
              // The buttons need the room when it's narrow.
              if (diff != null &&
                  !diff.isBinary &&
                  constraints.maxWidth >= 440) ...[
                const SizedBox(width: 12),
                Text('+${diff.additions}',
                    style: TextStyle(color: b.add, fontSize: 12)),
                const SizedBox(width: 6),
                Text('−${diff.deletions}',
                    style: TextStyle(color: b.del, fontSize: 12)),
              ],
              const Spacer(),
              if (diff != null && diff.hunks.isNotEmpty)
                const DiffViewToggles(),
              _IconAction(
                icon: Icons.open_in_new,
                tooltip: translate('changes_open_in_editor'),
                onTap: () => widget.onOpenFile(entry),
              ),
              if (sel.section == _Section.unstaged) ...[
                const SizedBox(width: 6),
                _OutlinedSmallButton(
                  label: translate('changes_discard'),
                  color: b.del,
                  onTap: () => widget.onRevert(entry),
                ),
              ],
              const SizedBox(width: 6),
              _OutlinedSmallButton(
                label: _pickedLines.isNotEmpty
                    ? translate(sel.section == _Section.staged
                            ? 'unstage_lines'
                            : 'stage_lines')
                        .replaceAll('{count}', '${_pickedLines.length}')
                    : translate(sel.section == _Section.staged
                        ? 'changes_unstage_file'
                        : 'changes_stage_file'),
                onTap: () => _pickedLines.isNotEmpty
                    ? _stageLines(_pickedLines)
                    : sel.section == _Section.staged
                        ? widget.onUnstage(entry)
                        : widget.onStage(entry),
              ),
            ],
          )),
        ),
        Expanded(
          child: FileDiffView(
            key: ValueKey(sel),
            path: entry.path,
            revision: _diffRequest,
            padding: const EdgeInsets.symmetric(horizontal: 32, vertical: 20),
            loadImages: widget.loadImages == null
                ? null
                : () => widget.loadImages!(
                      entry,
                      staged: sel.section == _Section.staged,
                    ),
            text: _buildDiffBody(context),
          ),
        ),
      ],
    );
  }

  Widget _buildDiffBody(BuildContext context) {
    final b = context.branchi;
    if (widget.loadDiff == null) {
      return Center(
        child: Text(
          translate('changes_diff_unavailable'),
          style: TextStyle(color: b.muted),
        ),
      );
    }
    if (_isDiffLoading && _diff == null) {
      return const Center(
        child: SizedBox(
          width: 20,
          height: 20,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      );
    }
    if (_diffError != null) {
      return Center(
        child: Text(
          translate('changes_diff_failed').replaceAll('{error}', _diffError!),
          style: TextStyle(color: b.del),
        ),
      );
    }
    final diff = _diff;
    if (diff == null) {
      return Center(
        child: Text(translate('changes_no_diff'),
            style: TextStyle(color: b.muted)),
      );
    }
    final canPick = _canPickLines;
    return UnifiedDiffView(
      diff: diff,
      selected: _pickedLines,
      onPick: canPick ? _pickLine : null,
      hunkAction: widget.onStageLines == null ||
              _selected?.section == _Section.ignored
          ? null
          : translate(_selected?.section == _Section.staged
              ? 'unstage_hunk'
              : 'stage_hunk'),
      onHunk: canPick ? (hunk) => _stageLines(hunk.changedLines) : null,
    );
  }
}

/// "Merging … · 2 files still have conflicts" with an Abort button.
class _MergeBanner extends StatelessWidget {
  const _MergeBanner({
    required this.state,
    required this.onAbort,
    required this.onSkip,
    required this.onKeep,
  });

  final MergeState state;
  final Future<void> Function()? onAbort;

  /// Rebase and patches only: drop the commit being replayed.
  final Future<void> Function()? onSkip;

  /// A patch without commits only: leave the files as they are now.
  final Future<void> Function()? onKeep;

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    final count = state.conflicts.length;
    final title = state.isRebase
        ? translate(state.isInteractive ? 'irebase_banner' : 'rebase_banner')
            .replaceAll('{branch}', state.branch ?? 'HEAD')
            .replaceAll('{onto}', state.onto ?? '?')
            .replaceAll('{step}', '${state.step}')
            .replaceAll('{total}', '${state.total}')
        : state.isPatchCommits
        ? translate('patch_commits_banner')
            .replaceAll('{step}', '${state.step}')
            .replaceAll('{total}', '${state.total}')
            .replaceAll('{message}', state.message.split('\n').first)
        : state.isPatch
        ? translate('patch_banner')
        : state.isCherryPick
            ? translate('cherry_pick_banner')
                .replaceAll('{message}', state.message.split('\n').first)
            : state.message.split('\n').first;
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 12, 12, 0),
      padding: const EdgeInsetsDirectional.fromSTEB(12, 10, 4, 2),
      decoration: BoxDecoration(
        color: b.mod.withValues(alpha: 0.08),
        border: Border.all(color: b.mod.withValues(alpha: 0.35)),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 1),
                child: Icon(
                  state.isEditing || state.isUnapplied
                      ? Icons.pause_circle_outline
                      : count == 0
                      ? Icons.check_circle_outline
                      : Icons.warning_amber,
                  size: 16,
                  color: count == 0 && !state.isEditing && !state.isUnapplied
                      ? b.add
                      : b.mod,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: b.fg,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      state.isEditing
                          ? translate('irebase_editing')
                          : state.isUnapplied
                          ? translate('patch_unapplied')
                          : count == 0
                          ? translate('merge_all_resolved')
                          : translate('merge_conflicts_left')
                              .replaceAll('{count}', '$count'),
                      style: TextStyle(color: b.muted, fontSize: 12),
                    ),
                  ],
                ),
              ),
            ],
          ),
          Wrap(
            alignment: WrapAlignment.end,
            children: [
              if (state.isReplaying && !state.isEditing)
                Tooltip(
                  message: translate(
                    state.isRebase ? 'rebase_skip_tip' : 'patch_skip_tip',
                  ),
                  child: TextButton(
                    onPressed: onSkip == null ? null : () => onSkip!(),
                    child: Text(translate(
                      state.isRebase ? 'rebase_skip' : 'patch_skip',
                    )),
                  ),
                ),
              if (state.isPatch)
                Tooltip(
                  message: translate('patch_keep_tip'),
                  child: TextButton(
                    onPressed: onKeep == null ? null : () => onKeep!(),
                    child: Text(translate('patch_keep')),
                  ),
                ),
              TextButton(
                onPressed: onAbort == null ? null : () => onAbort!(),
                style: TextButton.styleFrom(foregroundColor: b.del),
                child: Text(translate(state.isRebase
                    ? 'rebase_abort'
                    : state.isPatch || state.isPatchCommits
                    ? 'patch_abort'
                    : state.isSquash
                        ? 'merge_abort_squash'
                        : state.isRevert
                            ? 'revert_abort'
                            : state.isCherryPick
                                ? 'cherry_pick_abort'
                                : 'merge_abort')),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// A conflicted file with "Use mine / Use theirs / Open".
class _ConflictRow extends StatelessWidget {
  const _ConflictRow({
    required this.path,
    required this.selected,
    required this.onTap,
    required this.onResolve,
    required this.onOpen,
    required this.onMarkResolved,
  });

  final String path;
  final VoidCallback? onMarkResolved;
  final bool selected;
  final VoidCallback onTap;
  final void Function(String side)? onResolve;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    Widget button(String label, VoidCallback? onPressed, {String? tip}) =>
        Tooltip(
          message: tip ?? '',
          child: OutlinedButton(
            onPressed: onPressed,
            style: OutlinedButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 8),
              minimumSize: const Size(0, 26),
              textStyle: const TextStyle(fontSize: 11),
              foregroundColor: b.fg,
              side: BorderSide(color: b.line),
            ),
            child: Text(label),
          ),
        );
    final slash = path.lastIndexOf('/');
    return Material(
      color: selected ? b.hover : Colors.transparent,
      child: InkWell(
        onTap: onTap,
        onDoubleTap: onOpen,
        child: Padding(
          padding: const EdgeInsetsDirectional.fromSTEB(20, 6, 12, 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Text('C',
                      style: b.mono(fontSize: 11, color: b.del)
                          .copyWith(fontWeight: FontWeight.w700)),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text.rich(
                      TextSpan(children: [
                        TextSpan(text: path.substring(slash + 1)),
                        if (slash > 0)
                          TextSpan(
                            text: '  ${path.substring(0, slash)}',
                            style: TextStyle(color: b.muted, fontSize: 11),
                          ),
                      ]),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              Padding(
                padding: const EdgeInsetsDirectional.only(start: 18),
                child: Wrap(
                  spacing: 6,
                  children: [
                    button(
                      translate('merge_use_mine'),
                      onResolve == null ? null : () => onResolve!('ours'),
                      tip: translate('merge_use_mine_tip'),
                    ),
                    button(
                      translate('merge_use_theirs'),
                      onResolve == null ? null : () => onResolve!('theirs'),
                      tip: translate('merge_use_theirs_tip'),
                    ),
                    button(
                      translate('merge_open'),
                      onOpen,
                      tip: translate('merge_open_tip'),
                    ),
                    button(
                      translate('merge_mark_resolved'),
                      onMarkResolved,
                      tip: translate('merge_mark_resolved_tip'),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({
    required this.top,
    required this.label,
    required this.action,
    required this.onAction,
    this.dangerAction,
    this.onDangerAction,
    this.checkbox,
  });

  final double top;
  final String label;
  final String action;
  final VoidCallback? onAction;

  /// A second, destructive action, shown in red before [action].
  final String? dangerAction;
  final VoidCallback? onDangerAction;
  final Widget? checkbox;

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    return Padding(
      padding: EdgeInsetsDirectional.fromSTEB(20, top, 20, 8),
      child: Row(
        children: [
          if (checkbox != null) ...[checkbox!, const SizedBox(width: 10)],
          Expanded(
            child: Text(
              label,
              style: TextStyle(
                color: b.muted,
                fontSize: 11,
                letterSpacing: 0.44,
              ),
            ),
          ),
          if (dangerAction != null) ...[
            _TextAction(
              label: dangerAction!,
              onTap: onDangerAction,
              color: b.del,
            ),
            const SizedBox(width: 14),
          ],
          _TextAction(label: action, onTap: onAction),
        ],
      ),
    );
  }
}

class _TextAction extends StatefulWidget {
  const _TextAction({required this.label, required this.onTap, this.color});

  final String label;
  final VoidCallback? onTap;

  /// Muted when null.
  final Color? color;

  @override
  State<_TextAction> createState() => _TextActionState();
}

class _TextActionState extends State<_TextAction> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    final enabled = widget.onTap != null;
    return MouseRegion(
      cursor: enabled ? SystemMouseCursors.click : MouseCursor.defer,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        onTap: widget.onTap,
        child: Text(
          widget.label,
          style: TextStyle(
            fontSize: 12,
            color: !enabled
                ? b.muted.withValues(alpha: 0.5)
                : _hover
                    ? b.fg
                    : widget.color ?? b.muted,
          ),
        ),
      ),
    );
  }
}

class _IconAction extends StatelessWidget {
  const _IconAction({
    required this.icon,
    required this.tooltip,
    required this.onTap,
    this.active = false,
  });

  final IconData icon;
  final String tooltip;
  final VoidCallback? onTap;

  /// Shown in the accent color, for a switch that is on.
  final bool active;

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    return Tooltip(
      message: tooltip,
      child: InkWell(
        borderRadius: BorderRadius.circular(6),
        hoverColor: b.hover,
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(5),
          child: Icon(
            icon,
            size: 16,
            color: onTap == null
                ? b.off
                : active
                    ? b.accent
                    : b.muted,
          ),
        ),
      ),
    );
  }
}

const double _treeIndent = 16;

/// The compact checkbox in front of files, folders and sections.
class _Tick extends StatelessWidget {
  const _Tick({required this.value, required this.onChanged, this.label});

  /// Null when only part of a group is ticked.
  final bool? value;
  final VoidCallback? onChanged;
  final String? label;

  @override
  Widget build(BuildContext context) {
    return SizedBox.square(
      dimension: 16,
      child: Transform.scale(
        scale: 0.85,
        child: Checkbox(
          value: value,
          tristate: true,
          semanticLabel: label,
          materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
          visualDensity: VisualDensity.compact,
          onChanged: onChanged == null ? null : (_) => onChanged!(),
        ),
      ),
    );
  }
}

/// A folder that expands and collapses.
class _FolderRow extends StatelessWidget {
  const _FolderRow({
    super.key,
    required this.label,
    required this.path,
    required this.depth,
    required this.expanded,
    required this.checkbox,
    required this.reserveCheckbox,
    required this.onTap,
    this.onSecondaryTap,
  });

  final String label;
  final String path;
  final int depth;
  final bool expanded;
  final Widget? checkbox;

  /// Keeps the checkbox's space when there is none, so names line up.
  final bool reserveCheckbox;
  final VoidCallback onTap;
  final ValueChanged<Offset>? onSecondaryTap;

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        onTap: onTap,
        onSecondaryTapUp: onSecondaryTap == null
            ? null
            : (d) => onSecondaryTap!(d.globalPosition),
        hoverColor: b.hover,
        child: Tooltip(
          message: path,
          waitDuration: const Duration(milliseconds: 700),
          child: Padding(
            padding: EdgeInsetsDirectional.fromSTEB(
                20 + depth * _treeIndent, 7, 20, 7),
            child: Row(
              children: [
                if (reserveCheckbox) ...[
                  checkbox ?? const SizedBox(width: 16),
                  const SizedBox(width: 8),
                ],
                Icon(
                  expanded ? Icons.expand_more : Icons.chevron_right,
                  size: 16,
                  color: b.muted,
                ),
                const SizedBox(width: 4),
                Icon(Icons.folder_outlined, size: 14, color: b.muted),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: b.fg, fontSize: 13),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _FileRow extends StatefulWidget {
  const _FileRow({
    super.key,
    required this.entry,
    required this.status,
    required this.selected,
    required this.depth,
    required this.showDirectory,
    required this.checkbox,
    required this.onTap,
    required this.onSecondaryTap,
  });

  final StatusEntry entry;

  /// Null for an ignored file.
  final FileChangeStatus? status;

  /// Nesting in the directory tree.
  final int depth;
  final bool showDirectory;
  final Widget? checkbox;
  final bool selected;
  final VoidCallback onTap;
  final ValueChanged<Offset> onSecondaryTap;

  @override
  State<_FileRow> createState() => _FileRowState();
}

class _FileRowState extends State<_FileRow> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    final path = widget.entry.path;
    final slash = path.lastIndexOf('/');
    final name = slash < 0 ? path : path.substring(slash + 1);
    final dir = slash < 0 ? '' : path.substring(0, slash);
    final status = widget.status;
    final (letter, color) =
        status == null ? ('I', b.muted) : statusLetter(b, status);

    return MouseRegion(
      cursor: SystemMouseCursors.click,
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: widget.onTap,
        onSecondaryTapUp: (d) => widget.onSecondaryTap(d.globalPosition),
        child: Tooltip(
          message: path,
          waitDuration: const Duration(milliseconds: 700),
          child: Container(
            padding: EdgeInsetsDirectional.fromSTEB(
                18 + widget.depth * _treeIndent, 8, 20, 8),
            decoration: BoxDecoration(
              color: widget.selected || _hover ? b.hover : null,
              border: BorderDirectional(
                start: BorderSide(
                  width: 2,
                  color: widget.selected ? b.accent : Colors.transparent,
                ),
              ),
            ),
            child: Row(
              children: [
                if (widget.checkbox != null) ...[
                  widget.checkbox!,
                  const SizedBox(width: 10),
                ],
                SizedBox(
                  width: 14,
                  child: Text(letter, style: b.mono(fontSize: 11, color: color)),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    name,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: b.fg, fontSize: 13),
                  ),
                ),
                if (widget.showDirectory && dir.isNotEmpty) ...[
                  const SizedBox(width: 10),
                  Flexible(
                    child: Text(
                      dir,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      textDirection: TextDirection.ltr,
                      style: TextStyle(color: b.muted, fontSize: 12),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// The one-letter status code and its color for [status].
(String, Color) statusLetter(BranchiColors b, FileChangeStatus status) =>
    switch (status) {
      FileChangeStatus.new_ => ('A', b.add),
      FileChangeStatus.modified => ('M', b.mod),
      FileChangeStatus.deleted => ('D', b.del),
      FileChangeStatus.renamed => ('R', b.accent),
      FileChangeStatus.typechange => ('T', b.mod),
      FileChangeStatus.conflicted => ('!', b.del),
    };

class _FieldLabel extends StatelessWidget {
  const _FieldLabel(this.text, {required this.action});

  final String text;

  /// At the other end of the line.
  final Widget action;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 3),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(
            text,
            style: TextStyle(color: context.branchi.muted, fontSize: 11),
          ),
          const SizedBox(width: 12),
          Flexible(child: action),
        ],
      ),
    );
  }
}

class _AccentButton extends StatelessWidget {
  const _AccentButton({
    required this.label,
    required this.busy,
    required this.onPressed,
  });

  final String label;
  final bool busy;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    final enabled = onPressed != null;
    return Opacity(
      opacity: enabled || busy ? 1 : 0.45,
      child: Material(
        color: b.accent,
        borderRadius: BorderRadius.circular(8),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onPressed,
          child: SizedBox(
            height: 36,
            child: Center(
              child: busy
                  ? const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: Colors.white,
                      ),
                    )
                  : Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      // A long branch name is cut off.
                      child: Tooltip(
                        message: label,
                        child: Text(
                          label,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                            color: Colors.white,
                            fontSize: 13,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                    ),
            ),
          ),
        ),
      ),
    );
  }
}

class _OutlinedSmallButton extends StatelessWidget {
  const _OutlinedSmallButton({
    required this.label,
    required this.onTap,
    this.color,
  });

  final String label;
  final VoidCallback onTap;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    return Material(
      type: MaterialType.transparency,
      child: InkWell(
        borderRadius: BorderRadius.circular(6),
        hoverColor: b.hover,
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
          decoration: BoxDecoration(
            border: Border.fromBorderSide(b.hairline),
            borderRadius: BorderRadius.circular(6),
          ),
          child: Text(
            label,
            style: TextStyle(fontSize: 12, color: color ?? b.fg),
          ),
        ),
      ),
    );
  }
}
