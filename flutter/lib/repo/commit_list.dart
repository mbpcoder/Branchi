import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../l10n/app_locale.dart';
import '../theme/app_theme.dart';
import 'commit_graph.dart';
import 'models.dart';

/// Middle pane: the commit log for the open repo, newest first.
///
/// Click selects one commit; Ctrl/Cmd+click adds or removes a commit and
/// Shift+click selects the range from the last clicked commit.
class CommitList extends StatefulWidget {
  const CommitList({
    super.key,
    required this.commits,
    required this.selectedIds,
    required this.onSelect,
    this.search = '',
    this.onSearch,
    this.isLoading = false,
    this.hasMore = false,
    this.onLoadMore,
    this.tags = const {},
    this.onMenu,
    this.showGraph = true,
    this.emptyText,
  });

  /// Said when there are no commits, in place of the usual text.
  final String? emptyText;

  /// Whether branches are drawn; needs all commits, without gaps.
  final bool showGraph;

  /// What is loaded so far; [onLoadMore] is called at its end while there
  /// is more history ([hasMore]).
  final List<CommitEntry> commits;
  final bool hasMore;
  final VoidCallback? onLoadMore;

  /// The search [commits] are the result of. A new one is reported to
  /// [onSearch] once typing pauses. Without that, there is no search.
  final String search;
  final ValueChanged<String>? onSearch;

  /// Whether the results of a search are on their way.
  final bool isLoading;

  /// Tag names by commit id.
  final Map<String, List<String>> tags;

  /// Right-click on a commit.
  final void Function(CommitEntry commit, Offset position)? onMenu;

  final Set<String> selectedIds;

  /// The new selection, in [commits] order (newest first); never empty.
  final ValueChanged<List<CommitEntry>> onSelect;

  @override
  State<CommitList> createState() => _CommitListState();
}

class _CommitListState extends State<CommitList> {
  late final TextEditingController _searchController =
      TextEditingController(text: widget.search);
  final ScrollController _scroll = ScrollController();
  Timer? _searchTimer;

  /// Null for search results: the commits between them are missing.
  CommitGraph? _graph;

  void _layOutGraph() => _graph =
      widget.showGraph && widget.search.isEmpty ? CommitGraph.of(widget.commits) : null;

  void _onSearchChanged(String text) {
    // Shows or hides the clear button.
    setState(() {});
    _searchTimer?.cancel();
    _searchTimer = Timer(
      const Duration(milliseconds: 250),
      () => widget.onSearch?.call(text.trim()),
    );
  }

  void _clearSearch() {
    _searchTimer?.cancel();
    _searchController.clear();
    setState(() {});
    widget.onSearch?.call('');
  }

  /// Where a Shift+click range starts: the last commit clicked without
  /// Shift.
  String? _anchorId;

  @override
  void initState() {
    super.initState();
    _layOutGraph();
    // E.g. History opened from line blame with a commit already selected.
    if (widget.selectedIds.length == 1) {
      _anchorId = widget.selectedIds.single;
      WidgetsBinding.instance.addPostFrameCallback((_) => _revealSelected());
    }
  }

  @override
  void didUpdateWidget(covariant CommitList oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.commits, oldWidget.commits) ||
        widget.search != oldWidget.search) {
      _layOutGraph();
    }
    // Only a single selection made elsewhere (e.g. from line blame) is
    // scrolled to; a multi-selection is made here, where it's visible.
    if (widget.selectedIds.length == 1 &&
        !setEquals(widget.selectedIds, oldWidget.selectedIds)) {
      _anchorId = widget.selectedIds.single;
      // After layout, so the list knows its size.
      WidgetsBinding.instance.addPostFrameCallback((_) => _revealSelected());
    }
  }

  @override
  void dispose() {
    _searchTimer?.cancel();
    _searchController.dispose();
    _scroll.dispose();
    super.dispose();
  }

  /// Scrolls the selected commit into the middle of the list if it's off
  /// screen, e.g. when it was selected from line blame in the editor.
  void _revealSelected() {
    if (!mounted || !_scroll.hasClients) return;
    final commits = widget.commits;
    if (widget.selectedIds.length != 1) return;
    final selectedId = widget.selectedIds.single;
    final index = commits.indexWhere((c) => c.id == selectedId);
    if (index == -1) return;
    final position = _scroll.position;
    final viewport = position.viewportDimension;
    // Every row has the same height (see prototypeItem below).
    final rowExtent = (position.maxScrollExtent + viewport) /
        (commits.length + (widget.hasMore ? 1 : 0));
    if (rowExtent <= 0) return;
    final top = index * rowExtent;
    final visible = top >= position.pixels &&
        top + rowExtent <= position.pixels + viewport;
    if (visible) return;
    final target = (top - (viewport - rowExtent) / 2)
        .clamp(0.0, position.maxScrollExtent);
    unawaited(
      _scroll.animateTo(
        target,
        duration: const Duration(milliseconds: 250),
        curve: Curves.easeOutCubic,
      ),
    );
  }

  /// Applies a click on [commit] to the selection.
  void _handleTap(CommitEntry commit) {
    final visible = widget.commits;
    final keys = HardwareKeyboard.instance;
    final toggle = keys.isControlPressed || keys.isMetaPressed;
    final anchorIndex = _anchorId == null
        ? -1
        : visible.indexWhere((c) => c.id == _anchorId);

    final Set<String> ids;
    if (keys.isShiftPressed && anchorIndex != -1) {
      final index = visible.indexOf(commit);
      ids = {
        if (toggle) ...widget.selectedIds,
        for (var i = math.min(anchorIndex, index);
            i <= math.max(anchorIndex, index);
            i++)
          visible[i].id,
      };
    } else if (toggle) {
      ids = {...widget.selectedIds};
      if (!ids.remove(commit.id)) ids.add(commit.id);
      // The last selected commit can't be deselected.
      if (ids.isEmpty) return;
      _anchorId = commit.id;
    } else {
      ids = {commit.id};
      _anchorId = commit.id;
    }

    final selection = [
      for (final c in widget.commits)
        if (ids.contains(c.id)) c,
    ];
    if (selection.isNotEmpty) widget.onSelect(selection);
  }

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    final commits = widget.commits;
    final now = DateTime.now();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (widget.onSearch != null) Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          child: _SearchField(
            controller: _searchController,
            hasQuery: _searchController.text.isNotEmpty,
            onChanged: _onSearchChanged,
            onClear: _clearSearch,
          ),
        ),
        Expanded(
          child: commits.isEmpty
              ? Center(
                  child: widget.isLoading
                      ? _spinner(b)
                      : Text(
                          widget.emptyText ??
                              translate(widget.search.isEmpty
                                  ? 'history_empty'
                                  : 'history_no_matches'),
                          style: TextStyle(color: b.muted),
                        ),
                )
              : LayoutBuilder(
                  builder: (context, constraints) {
                    final graph = _graph;
                    // At most a quarter of the width, to leave room for
                    // the messages.
                    final room = constraints.maxWidth ~/
                        (4 * CommitGraphPainter.laneWidth);
                    final laneCount =
                        math.max(1, math.min(graph?.laneCount ?? 1, room));
                    return ListView.builder(
                      controller: _scroll,
                      itemCount: commits.length + (widget.hasMore ? 1 : 0),
                      // All rows are one line of summary + one of metadata, so
                      // they share a height; this also makes scrolling to a
                      // commit exact.
                      prototypeItem: _CommitTile(
                        commit: commits.first,
                        now: now,
                        selected: false,
                        laneCount: laneCount,
                        onTap: () {},
                      ),
                      itemBuilder: (context, index) {
                        if (index == commits.length) {
                          // Built just before it scrolls into view.
                          WidgetsBinding.instance.addPostFrameCallback((_) {
                            if (mounted) widget.onLoadMore?.call();
                          });
                          return Center(child: _spinner(b));
                        }
                        final commit = commits[index];
                        return _CommitTile(
                          commit: commit,
                          graphRow: graph?.rows[index],
                          laneCount: laneCount,
                          now: now,
                          selected: widget.selectedIds.contains(commit.id),
                          tags: widget.tags[commit.id] ?? const [],
                          onTap: () => _handleTap(commit),
                          onMenu: widget.onMenu == null
                              ? null
                              : (position) => widget.onMenu!(commit, position),
                        );
                      },
                    );
                  },
                ),
        ),
      ],
    );
  }
}

Widget _spinner(BranchiColors b) => SizedBox.square(
      dimension: 16,
      child: CircularProgressIndicator(strokeWidth: 2, color: b.muted),
    );

class _SearchField extends StatelessWidget {
  const _SearchField({
    required this.controller,
    required this.hasQuery,
    required this.onChanged,
    required this.onClear,
  });

  final TextEditingController controller;
  final bool hasQuery;
  final ValueChanged<String> onChanged;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    return Container(
      height: 34,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        color: b.hover,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        children: [
          Icon(Icons.search, size: 14, color: b.muted),
          const SizedBox(width: 8),
          Expanded(
            child: TextField(
              controller: controller,
              onChanged: onChanged,
              style: TextStyle(fontSize: 13, color: b.fg),
              cursorColor: b.fg,
              cursorHeight: 14,
              decoration: InputDecoration(
                hintText: translate('history_search'),
                hintStyle: TextStyle(fontSize: 13, color: b.muted),
                isDense: true,
                filled: false,
                border: InputBorder.none,
                enabledBorder: InputBorder.none,
                focusedBorder: InputBorder.none,
                contentPadding: EdgeInsets.zero,
              ),
            ),
          ),
          if (hasQuery)
            InkWell(
              onTap: onClear,
              borderRadius: BorderRadius.circular(4),
              child: Padding(
                padding: const EdgeInsets.all(2),
                child: Icon(Icons.close, size: 14, color: b.muted),
              ),
            ),
        ],
      ),
    );
  }
}

class _CommitTile extends StatelessWidget {
  const _CommitTile({
    required this.commit,
    required this.now,
    required this.selected,
    required this.onTap,
    required this.laneCount,
    this.graphRow,
    this.tags = const [],
    this.onMenu,
  });

  /// Null shows just a dot.
  final GraphRow? graphRow;

  /// Lanes there is room for, the same in all rows so the text lines up.
  final int laneCount;

  final List<String> tags;
  final ValueChanged<Offset>? onMenu;
  final CommitEntry commit;
  final DateTime now;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    final dotColor = selected ? b.accent : b.muted;
    final graphRow = this.graphRow;
    return Material(
      color: selected ? b.hover : Colors.transparent,
      child: InkWell(
        onTap: onTap,
        onSecondaryTapUp: onMenu == null
            ? null
            : (details) => onMenu!(details.globalPosition),
        hoverColor: b.hover,
        splashFactory: NoSplash.splashFactory,
        child: CustomPaint(
          painter: graphRow == null
              ? null
              : CommitGraphPainter(
                  row: graphRow,
                  isMerge: commit.isMergeCommit,
                  laneCount: laneCount,
                  // The center of the first lane in the space left for it
                  // below: edge, padding and half a dot's width.
                  start: 2 + 14 + 5,
                  // Level with the summary.
                  dotY: 12 + 5 + 4,
                  textDirection: Directionality.of(context),
                ),
          child: Container(
            decoration: BoxDecoration(
              border: Border(
                left: BorderSide(
                  width: 2,
                  color: selected ? b.accent : Colors.transparent,
                ),
              ),
            ),
            padding: const EdgeInsets.fromLTRB(14, 12, 16, 12),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  width: 10 + (laneCount - 1) * CommitGraphPainter.laneWidth,
                  child: graphRow != null
                      ? null
                      : Padding(
                          padding: const EdgeInsets.only(top: 5),
                          child: Center(
                            child: Container(
                              width: 8,
                              height: 8,
                              decoration: BoxDecoration(
                                shape: BoxShape.circle,
                                color: commit.isMergeCommit ? null : dotColor,
                                border: Border.all(color: dotColor, width: 1.5),
                              ),
                            ),
                          ),
                        ),
                ),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        commit.summary,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontWeight: FontWeight.w500,
                          color: b.fg,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Tooltip(
                        message: formatCommitDate(commit.time),
                        waitDuration: const Duration(milliseconds: 600),
                        child: Text(
                          '${commit.author} · ${formatRelativeTime(commit.time, now)}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12, color: b.muted),
                        ),
                      ),
                    ],
                  ),
                ),
                if (tags.isNotEmpty) ...[
                  const SizedBox(width: 12),
                  _TagChip(tags: tags),
                ],
                const SizedBox(width: 12),
                if (commit.signed) const _SignedIcon(),
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Text(
                    commit.shortId,
                    style: b.mono(fontSize: 11, color: b.muted),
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

/// On a commit with a signature, which hasn't been checked: anybody can make
/// one. The commit's details tell more.
class _SignedIcon extends StatelessWidget {
  const _SignedIcon();

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsetsDirectional.only(top: 3, end: 6),
        child: Tooltip(
          message: translate('signature_signed'),
          child: Icon(
            Icons.draw_outlined,
            size: 12,
            color: context.branchi.muted,
          ),
        ),
      );
}

/// "v1.2" on a tagged commit, or "v1.2 +1" with several tags.
class _TagChip extends StatelessWidget {
  const _TagChip({required this.tags});

  final List<String> tags;

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    return Tooltip(
      message: tags.join('\n'),
      child: Container(
        constraints: const BoxConstraints(maxWidth: 110),
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
        decoration: BoxDecoration(
          border: Border.all(color: b.line),
          borderRadius: BorderRadius.circular(999),
        ),
        child: Text(
          tags.length == 1
              ? tags.single
              : '${tags.first} +${tags.length - 1}',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: 11, color: b.accent),
        ),
      ),
    );
  }
}

const List<String> _monthNames = [
  'Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun',
  'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec',
];

/// Compact relative time for commit rows: "just now", "5m ago", "3h ago",
/// "2d ago", then "Sep 25" (or "Sep 25, 2023" for other years).
String formatRelativeTime(DateTime time, DateTime now) {
  final local = time.toLocal();
  final diff = now.difference(local);
  if (diff.isNegative || diff.inMinutes < 1) return 'just now';
  if (diff.inMinutes < 60) return '${diff.inMinutes}m ago';
  if (diff.inHours < 24) return '${diff.inHours}h ago';
  if (diff.inDays < 7) return '${diff.inDays}d ago';
  final date = '${_monthNames[local.month - 1]} ${local.day}';
  return local.year == now.year ? date : '$date, ${local.year}';
}

/// Absolute commit date, e.g. "Sep 26, 2025, 12:26".
String formatCommitDate(DateTime time) {
  final local = time.toLocal();
  String two(int n) => n.toString().padLeft(2, '0');
  return '${_monthNames[local.month - 1]} ${local.day}, ${local.year}, '
      '${two(local.hour)}:${two(local.minute)}';
}
