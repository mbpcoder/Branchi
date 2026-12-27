import 'package:flutter/material.dart';

import '../../l10n/app_locale.dart';
import '../../theme/app_theme.dart';
import '../commit_detail.dart';
import '../commit_list.dart' show formatRelativeTime;
import '../image_diff.dart';
import '../models.dart';
import 'stash.dart';

/// `[Files N | Stashes N]` above the lists in Changes.
class ChangesSwitch extends StatelessWidget {
  const ChangesSwitch({
    super.key,
    required this.files,
    required this.stashes,
    required this.showStashes,
    required this.onChanged,
    required this.onStash,
    this.showDiscards = false,
    this.onShowDiscards,
  });

  final int files;
  final int stashes;
  final bool showStashes;
  final ValueChanged<bool> onChanged;

  /// Null when there is nothing to stash.
  final VoidCallback? onStash;

  /// Whether the recent discards are shown instead of either.
  final bool showDiscards;
  final VoidCallback? onShowDiscards;

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    Widget segment(String label, int count, bool stashes) {
      final selected = !showDiscards && stashes == showStashes;
      return InkWell(
        onTap: () => onChanged(stashes),
        borderRadius: BorderRadius.circular(6),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          decoration: BoxDecoration(
            color: selected ? b.bg : Colors.transparent,
            borderRadius: BorderRadius.circular(6),
          ),
          child: Text.rich(
            TextSpan(
              text: label,
              children: [
                if (count > 0)
                  TextSpan(text: '  $count', style: TextStyle(color: b.accent)),
              ],
            ),
            style: TextStyle(
              fontSize: 12,
              color: selected ? b.fg : b.muted,
              fontWeight: selected ? FontWeight.w500 : FontWeight.w400,
            ),
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsetsDirectional.fromSTEB(20, 8, 14, 8),
      decoration: BoxDecoration(border: Border(bottom: b.hairline)),
      child: Row(
        children: [
          Material(
            color: b.hover,
            borderRadius: BorderRadius.circular(8),
            child: Padding(
              padding: const EdgeInsets.all(2),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  segment(translate('stash_files_tab'), files, false),
                  segment(translate('stash_tab'), stashes, true),
                ],
              ),
            ),
          ),
          Expanded(
            child: Row(
              mainAxisAlignment: MainAxisAlignment.end,
              children: [
                if (onShowDiscards != null)
                  IconButton(
                    tooltip: translate('discards_title'),
                    isSelected: showDiscards,
                    icon: Icon(
                      Icons.restore,
                      size: 16,
                      color: showDiscards ? b.accent : b.muted,
                    ),
                    visualDensity: VisualDensity.compact,
                    constraints:
                        const BoxConstraints(minWidth: 28, minHeight: 28),
                    padding: EdgeInsets.zero,
                    onPressed: onShowDiscards,
                  ),
                // Gives way first where the words are long.
                Flexible(
                  child: TextButton.icon(
                    onPressed: onStash,
                    icon: const Icon(Icons.inventory_2_outlined, size: 14),
                    label: Text(
                      translate('stash_button'),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    style: TextButton.styleFrom(
                      textStyle: const TextStyle(fontSize: 12),
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      minimumSize: const Size(0, 28),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// The stashes, and the files of the selected one.
class StashView extends StatefulWidget {
  const StashView({
    super.key,
    required this.header,
    required this.stashes,
    required this.busy,
    required this.loadFiles,
    required this.onApply,
    required this.onDrop,
    required this.onBranch,
    required this.onOpenFile,
    required this.filesAsTree,
    required this.onFilesAsTreeChanged,
    this.loadImages,
  });

  /// The [ChangesSwitch].
  final Widget header;
  final List<StashEntry> stashes;

  /// Something is being applied, dropped...
  final bool busy;
  final Future<List<DiffFileEntry>> Function(StashEntry stash) loadFiles;
  final Future<ImageDiff> Function(StashEntry stash, String file)? loadImages;
  final void Function(StashEntry stash, {required bool pop}) onApply;
  final ValueChanged<StashEntry> onDrop;
  final ValueChanged<StashEntry> onBranch;
  final ValueChanged<String> onOpenFile;
  final bool filesAsTree;
  final ValueChanged<bool> onFilesAsTreeChanged;

  @override
  State<StashView> createState() => _StashViewState();
}

class _StashViewState extends State<StashView> {
  StashEntry? _selected;
  List<DiffFileEntry> _files = const [];
  bool _loading = false;
  String? _error;
  String? _selectedFile;

  @override
  void initState() {
    super.initState();
    _sync();
  }

  @override
  void didUpdateWidget(covariant StashView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.stashes, widget.stashes)) _sync();
  }

  /// Keeps the selection while its stash exists; its index can change.
  void _sync() {
    final same =
        widget.stashes.where((s) => s.id == _selected?.id).firstOrNull;
    if (same != null) {
      _selected = same;
    } else {
      _load(widget.stashes.firstOrNull);
    }
  }

  void _load(StashEntry? stash) {
    _selected = stash;
    _files = const [];
    _error = null;
    _selectedFile = null;
    _loading = stash != null;
    if (stash == null) return;
    widget.loadFiles(stash).then((files) {
      if (!mounted || _selected?.id != stash.id) return;
      setState(() {
        _files = files;
        _loading = false;
      });
    }, onError: (Object error) {
      if (!mounted || _selected?.id != stash.id) return;
      setState(() {
        _error = error.toString();
        _loading = false;
      });
    });
  }

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    final selected = _selected;
    return ColoredBox(
      color: b.bg,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Container(
            width: 380,
            decoration:
                BoxDecoration(border: BorderDirectional(end: b.hairline)),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                widget.header,
                Expanded(
                  child: widget.stashes.isEmpty
                      ? Center(
                          child: Text(translate('stash_empty'),
                              style: TextStyle(color: b.muted)),
                        )
                      : ListView(
                          padding: const EdgeInsets.all(12),
                          children: [
                            for (final stash in widget.stashes)
                              _row(context, stash),
                          ],
                        ),
                ),
              ],
            ),
          ),
          Expanded(
            child: selected == null
                ? const SizedBox()
                : CommitDetail(
                    key: ValueKey(selected.id),
                    commits: const [],
                    header: _header(context, selected),
                    diffFiles: _files,
                    isLoading: _loading,
                    error: _error,
                    selectedFilePath: _selectedFile,
                    filesAsTree: widget.filesAsTree,
                    onSelectFile: (path) =>
                        setState(() => _selectedFile = path),
                    onOpenFile: widget.onOpenFile,
                    loadImages: widget.loadImages == null
                        ? null
                        : (file) => widget.loadImages!(selected, file.path),
                    onFilesAsTreeChanged: widget.onFilesAsTreeChanged,
                  ),
          ),
        ],
      ),
    );
  }

  String _meta(StashEntry stash) => [
        if (stash.branch != null) stash.branch!,
        formatRelativeTime(stash.time, DateTime.now()),
      ].join(' · ');

  Widget _row(BuildContext context, StashEntry stash) {
    final b = context.branchi;
    final selected = stash.id == _selected?.id;
    return Material(
      color: selected ? b.hover : Colors.transparent,
      borderRadius: BorderRadius.circular(6),
      child: InkWell(
        borderRadius: BorderRadius.circular(6),
        onTap: selected ? null : () => setState(() => _load(stash)),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
          child: Row(
            children: [
              Icon(Icons.inventory_2_outlined,
                  size: 14, color: selected ? b.accent : b.muted),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      stash.message,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(color: b.fg, fontSize: 13),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      _meta(stash),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: b.mono(fontSize: 11, color: b.muted),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Tooltip(
                message: translate('changes_files'),
                child: Text('${stash.files}',
                    style: TextStyle(color: b.muted, fontSize: 12)),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _header(BuildContext context, StashEntry stash) {
    final b = context.branchi;
    final busy = widget.busy;
    return Container(
      padding: const EdgeInsets.fromLTRB(32, 24, 32, 20),
      decoration: BoxDecoration(border: Border(bottom: b.hairline)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SelectableText(
            stash.message,
            minLines: 1,
            maxLines: 2,
            style: TextStyle(
              fontSize: 18,
              fontWeight: FontWeight.w600,
              letterSpacing: -0.18,
              color: b.fg,
            ),
          ),
          const SizedBox(height: 8),
          Text('${_meta(stash)} · stash@{${stash.index}}',
              style: TextStyle(fontSize: 12, color: b.muted)),
          const SizedBox(height: 16),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              Tooltip(
                message: translate('stash_apply_tip'),
                child: FilledButton(
                  onPressed:
                      busy ? null : () => widget.onApply(stash, pop: false),
                  child: Text(translate('stash_apply')),
                ),
              ),
              Tooltip(
                message: translate('stash_pop_tip'),
                child: OutlinedButton(
                  onPressed:
                      busy ? null : () => widget.onApply(stash, pop: true),
                  child: Text(translate('stash_pop')),
                ),
              ),
              OutlinedButton(
                onPressed: busy ? null : () => widget.onBranch(stash),
                child: Text(translate('stash_branch')),
              ),
              OutlinedButton(
                style: OutlinedButton.styleFrom(foregroundColor: b.del),
                onPressed: busy ? null : () => widget.onDrop(stash),
                child: Text(translate('stash_drop')),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
