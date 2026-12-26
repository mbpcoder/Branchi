import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../l10n/app_locale.dart';
import '../theme/app_theme.dart';
import 'commit_detail.dart';
import 'commit_list.dart';
import 'git_actions.dart';
import 'models.dart';

/// Shows the commits that changed [file] (relative to the repository), each
/// with what it changed there. [onOpenCommit] and [onOpenFile] run after the
/// dialog closes.
Future<void> showFileHistory(
  BuildContext context,
  String repoPath,
  String file, {
  required ValueChanged<CommitEntry> onOpenCommit,
  required VoidCallback onOpenFile,
}) async {
  final next = await showDialog<VoidCallback>(
    context: context,
    builder: (_) => _FileHistoryDialog(
      repoPath: repoPath,
      file: file,
      onOpenCommit: onOpenCommit,
      onOpenFile: onOpenFile,
    ),
  );
  next?.call();
}

class _FileHistoryDialog extends StatefulWidget {
  const _FileHistoryDialog({
    required this.repoPath,
    required this.file,
    required this.onOpenCommit,
    required this.onOpenFile,
  });

  final String repoPath;
  final String file;
  final ValueChanged<CommitEntry> onOpenCommit;
  final VoidCallback onOpenFile;

  @override
  State<_FileHistoryDialog> createState() => _FileHistoryDialogState();
}

class _FileHistoryDialogState extends State<_FileHistoryDialog> {
  static const _pageSize = 100;

  /// Newest first; a new list for each change, as [CommitList] expects.
  List<FileCommit> _commits = const [];
  final Set<String> _ids = {};

  /// Where the history continues; null before the first page.
  List<dynamic>? _next;
  bool _isLoading = false;
  String? _error;

  FileCommit? _selected;
  List<DiffFileEntry> _diff = const [];
  bool _isDiffLoading = false;
  String? _diffError;

  @override
  void initState() {
    super.initState();
    unawaited(_loadMore());
  }

  /// Loads until there is a page of commits: most commits of a repository
  /// don't touch the file, so one call may find none.
  Future<void> _loadMore() async {
    if (_isLoading || (_next?.isEmpty ?? false)) return;
    setState(() => _isLoading = true);
    final wanted = _commits.length + _pageSize;
    try {
      do {
        final page = await GitActions.fileHistory(
          widget.repoPath,
          widget.file,
          from: _next ?? const [],
          limit: wanted - _commits.length,
        );
        if (!mounted) return;
        setState(() {
          _next = page.next;
          _commits = [
            ..._commits,
            for (final c in page.commits)
              if (_ids.add(c.commit.id)) c,
          ];
        });
        if (_selected == null && _commits.isNotEmpty) {
          unawaited(_select(_commits.first));
        }
      } while (_next!.isNotEmpty && _commits.length < wanted);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _next = const [];
      });
    }
    if (mounted) setState(() => _isLoading = false);
  }

  Future<void> _select(FileCommit commit) async {
    setState(() {
      _selected = commit;
      _diff = const [];
      _isDiffLoading = true;
      _diffError = null;
    });
    List<DiffFileEntry> diff = const [];
    String? error;
    try {
      diff = await GitActions.fileCommitDiff(widget.repoPath, commit);
    } catch (e) {
      error = e.toString();
    }
    if (!mounted || _selected != commit) return;
    setState(() {
      _diff = diff;
      _diffError = error;
      _isDiffLoading = false;
    });
  }

  /// One commit at a time: with several clicked, the one just added.
  void _onSelect(List<CommitEntry> clicked) {
    final id = clicked
        .firstWhere(
          (c) => c.id != _selected?.commit.id,
          orElse: () => clicked.first,
        )
        .id;
    unawaited(_select(_commits.firstWhere((c) => c.commit.id == id)));
  }

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    final size = MediaQuery.sizeOf(context);
    return Dialog(
      insetPadding: const EdgeInsets.all(32),
      clipBehavior: Clip.antiAlias,
      child: SizedBox(
        width: math.min(1200, size.width),
        height: math.min(820, size.height),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _header(b),
            Divider(height: 1, color: b.line),
            Expanded(child: _body(b)),
          ],
        ),
      ),
    );
  }

  Widget _header(BranchiColors b) {
    final selected = _selected;
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(20, 10, 10, 10),
      child: Row(
        children: [
          Icon(Icons.history, size: 18, color: b.muted),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              translate('history_showing').replaceAll('{name}', widget.file),
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontWeight: FontWeight.w600, color: b.fg),
            ),
          ),
          const SizedBox(width: 12),
          TextButton(
            onPressed: selected == null
                ? null
                : () => Navigator.of(
                    context,
                  ).pop<VoidCallback>(() => widget.onOpenCommit(selected.commit)),
            child: Text(translate('file_history_open_commit')),
          ),
          IconButton(
            icon: const Icon(Icons.close, size: 18),
            tooltip: translate('close'),
            onPressed: () => Navigator.of(context).pop(),
          ),
        ],
      ),
    );
  }

  Widget _body(BranchiColors b) {
    if (_commits.isEmpty && !_isLoading) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Text(
            _error ?? translate('file_history_empty'),
            style: TextStyle(color: _error == null ? b.muted : b.del),
          ),
        ),
      );
    }
    final selected = _selected;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Flexible(
          flex: 2,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Expanded(
                child: CommitList(
                  // The commits between them are missing.
                  showGraph: false,
                  commits: [for (final c in _commits) c.commit],
                  selectedIds: {if (selected != null) selected.commit.id},
                  onSelect: _onSelect,
                  isLoading: _isLoading,
                  hasMore: _next?.isNotEmpty ?? false,
                  onLoadMore: () => unawaited(_loadMore()),
                ),
              ),
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Text(
                    _error!,
                    style: TextStyle(fontSize: 12, color: b.del),
                  ),
                ),
            ],
          ),
        ),
        VerticalDivider(width: 1, color: b.line),
        Expanded(
          flex: 3,
          child: selected == null
              ? const SizedBox.shrink()
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (selected.oldFile != null)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(32, 16, 32, 0),
                        child: Text(
                          translate(
                            'file_history_renamed',
                          ).replaceAll('{path}', selected.oldFile!),
                          style: TextStyle(fontSize: 12, color: b.mod),
                        ),
                      ),
                    Expanded(
                      child: CommitDetail(
                        commits: [selected.commit],
                        diffFiles: _diff,
                        isLoading: _isDiffLoading,
                        error: _diffError,
                        selectedFilePath: null,
                        filesAsTree: false,
                        onSelectFile: (_) {},
                        onOpenFile: (_) => Navigator.of(
                          context,
                        ).pop<VoidCallback>(widget.onOpenFile),
                      ),
                    ),
                  ],
                ),
        ),
      ],
    );
  }
}
