import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../l10n/app_locale.dart';
import '../../theme/app_theme.dart';

enum DiffLineKind { context, add, del }

class DiffLine {
  const DiffLine(this.kind, this.number, this.text);

  final DiffLineKind kind;

  /// New-side line number for context/added lines, old-side for deletions.
  final int? number;
  final String text;
}

class DiffHunk {
  DiffHunk(this.header);

  final String header;
  final List<DiffLine> lines = [];

  Iterable<DiffLine> get changedLines =>
      lines.where((line) => line.kind != DiffLineKind.context);
}

/// A unified diff (`git diff` style patch) parsed into hunks.
class ParsedDiff {
  ParsedDiff._(this.hunks, this.additions, this.deletions, this.isBinary)
      : columns = hunks.fold(0, (widest, hunk) {
          for (final line in hunk.lines) {
            widest = math.max(widest, _columnsOf(line.text));
          }
          return math.max(widest, _columnsOf(hunk.header));
        });

  factory ParsedDiff.parse(String patch) {
    final hunks = <DiffHunk>[];
    var additions = 0;
    var deletions = 0;
    var isBinary = false;
    DiffHunk? current;
    var oldN = 0;
    var newN = 0;
    final header = RegExp(r'^@@ -(\d+)(?:,\d+)? \+(\d+)(?:,\d+)? @@');

    for (final raw in patch.split('\n')) {
      final line = raw.endsWith('\r') ? raw.substring(0, raw.length - 1) : raw;
      final match = header.firstMatch(line);
      if (match != null) {
        oldN = int.parse(match.group(1)!);
        newN = int.parse(match.group(2)!);
        current = DiffHunk(line);
        hunks.add(current);
        continue;
      }
      if (current == null) {
        if (line.startsWith('Binary files') || line.startsWith('GIT binary')) {
          isBinary = true;
        }
        continue;
      }
      if (line.startsWith('+')) {
        current.lines.add(DiffLine(DiffLineKind.add, newN++, line.substring(1)));
        additions++;
      } else if (line.startsWith('-')) {
        current.lines.add(DiffLine(DiffLineKind.del, oldN++, line.substring(1)));
        deletions++;
      } else if (line.startsWith(' ')) {
        current.lines
            .add(DiffLine(DiffLineKind.context, newN, line.substring(1)));
        oldN++;
        newN++;
      } else if (line.startsWith('diff --git')) {
        // Start of another file's patch: stop attaching lines to this hunk.
        current = null;
      }
      // "\ No newline at end of file" and trailing blanks are skipped.
    }
    return ParsedDiff._(hunks, additions, deletions, isBinary);
  }

  final List<DiffHunk> hunks;
  final int additions;
  final int deletions;
  final bool isBinary;

  /// Room for the longest line, in characters of a monospaced font.
  final int columns;

  /// Characters outside of ASCII may come from a wider font, so they count
  /// twice.
  static int _columnsOf(String text) {
    var columns = text.length;
    for (var i = 0; i < text.length; i++) {
      if (text.codeUnitAt(i) > 0x7e) columns++;
    }
    return columns;
  }
}

/// Renders a [ParsedDiff] as a stack of bordered, 8px-radius hunk boxes with
/// a muted header row, a line-number gutter and tinted +/− rows.
///
/// Every header and line is a row of one list, so only those on screen are
/// built: a new file is a single hunk, however long it is.
class UnifiedDiffView extends StatefulWidget {
  const UnifiedDiffView({
    super.key,
    required this.diff,
    this.selected = const {},
    this.onPick,
    this.hunkAction,
    this.onHunk,
  });

  final ParsedDiff diff;

  /// Changed lines picked by clicking their numbers; see [onPick].
  final Set<DiffLine> selected;
  final ValueChanged<DiffLine>? onPick;

  /// A button in each hunk's header, e.g. "Stage hunk".
  final String? hunkAction;
  final ValueChanged<DiffHunk>? onHunk;

  @override
  State<UnifiedDiffView> createState() => _UnifiedDiffViewState();
}

/// A hunk's header, or one of its lines.
typedef _Row = ({DiffHunk hunk, DiffLine? line, bool isLast});

class _UnifiedDiffViewState extends State<UnifiedDiffView> {
  /// "Select all" only reaches rows that are built, so diffs up to this
  /// long are built whole.
  static const int _maxBuiltRows = 300;

  static const double _fontSize = 12;
  static const double _gutterWidth = 44;
  static const double _signWidth = 16;
  static const double _padding = 12;
  static const double _gap = 16;
  static const Radius _radius = Radius.circular(8);

  final ScrollController _vertical = ScrollController();
  final ScrollController _horizontal = ScrollController();
  late List<_Row> _rows;

  @override
  void initState() {
    super.initState();
    _layOutRows();
  }

  @override
  void didUpdateWidget(covariant UnifiedDiffView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(widget.diff, oldWidget.diff)) _layOutRows();
  }

  void _layOutRows() => _rows = [
        for (final hunk in widget.diff.hunks) ...[
          (hunk: hunk, line: null, isLast: hunk.lines.isEmpty),
          for (final (i, line) in hunk.lines.indexed)
            (hunk: hunk, line: line, isLast: i == hunk.lines.length - 1),
        ],
      ];

  @override
  void dispose() {
    _vertical.dispose();
    _horizontal.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    final diff = widget.diff;
    if (diff.isBinary || diff.hunks.isEmpty) {
      return Center(
        child: Text(
          translate(diff.isBinary ? 'changes_binary_file' : 'changes_no_diff'),
          style: TextStyle(color: b.muted),
        ),
      );
    }
    final style = b.mono(fontSize: _fontSize, height: 22 / _fontSize);
    final scaler = MediaQuery.textScalerOf(context);
    final lineHeight = (scaler.scale(_fontSize) * 22 / _fontSize).ceilToDouble();
    final painter = TextPainter(
      // As a Text would show it, with the theme's letter spacing.
      text: TextSpan(
        text: 'M',
        style: DefaultTextStyle.of(context).style.merge(style),
      ),
      textDirection: TextDirection.ltr,
      textScaler: scaler,
    )..layout();
    final linesWidth = _gutterWidth +
        _signWidth +
        diff.columns * painter.width +
        2 * _padding;
    painter.dispose();

    double heightOf(int index) {
      final row = _rows[index];
      return (row.line == null
              ? lineHeight + 9 + (index == 0 ? 0 : _gap)
              : lineHeight) +
          (row.isLast ? 1 : 0);
    }

    var rowsHeight = 0.0;
    for (var i = 0; i < _rows.length; i++) {
      rowsHeight += heightOf(i);
    }

    return SelectionArea(
      child: Scrollbar(
        controller: _vertical,
        notificationPredicate: (n) => n.depth == 1,
        child: Scrollbar(
          controller: _horizontal,
          child: ScrollConfiguration(
            // The list's own would be at the end of the longest line.
            behavior:
                ScrollConfiguration.of(context).copyWith(scrollbars: false),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 32),
              child: Directionality(
                // Code is always laid out left-to-right, even in RTL locales.
                textDirection: TextDirection.ltr,
                child: LayoutBuilder(
                  builder: (context, constraints) => SingleChildScrollView(
                    controller: _horizontal,
                    scrollDirection: Axis.horizontal,
                    child: SizedBox(
                      width: math.max(constraints.maxWidth, linesWidth),
                      child: ListView.custom(
                        controller: _vertical,
                        padding: const EdgeInsets.symmetric(vertical: 20),
                        // ignore: deprecated_member_use
                        cacheExtent:
                            _rows.length <= _maxBuiltRows ? rowsHeight : null,
                        itemExtentBuilder: (index, _) =>
                            index < _rows.length ? heightOf(index) : null,
                        childrenDelegate: _RowsDelegate(
                          (context, index) {
                            final row = _rows[index];
                            final line = row.line;
                            return line == null
                                ? _header(b, style, row, isFirst: index == 0)
                                : _line(b, style, line, isLast: row.isLast);
                          },
                          childCount: _rows.length,
                          height: rowsHeight,
                        ),
                      ),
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

  /// A row's part of the box around its hunk.
  Widget _box(
    BranchiColors b, {
    required Color color,
    required Widget child,
    bool isTop = false,
    bool isBottom = false,
  }) =>
      Container(
        decoration: BoxDecoration(
          color: color,
          border: Border(
            left: b.hairline,
            right: b.hairline,
            top: isTop ? b.hairline : BorderSide.none,
            bottom: isBottom ? b.hairline : BorderSide.none,
          ),
          borderRadius: isTop || isBottom
              ? BorderRadius.vertical(
                  top: isTop ? _radius : Radius.zero,
                  bottom: isBottom ? _radius : Radius.zero,
                )
              : null,
        ),
        // Keeps a picked line's number inside the rounded corner.
        clipBehavior: isBottom ? Clip.antiAlias : Clip.none,
        child: child,
      );

  Widget _header(
    BranchiColors b,
    TextStyle style,
    _Row row, {
    required bool isFirst,
  }) {
    final action = widget.hunkAction;
    final onHunk = widget.onHunk;
    return Padding(
      padding: EdgeInsets.only(top: isFirst ? 0 : _gap),
      child: _box(
        b,
        color: b.hover,
        isTop: true,
        isBottom: row.isLast,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: _padding),
          child: Row(
            children: [
              if (action != null) ...[
                _HunkButton(
                  label: action,
                  onTap: onHunk == null ? null : () => onHunk(row.hunk),
                ),
                const SizedBox(width: 12),
              ],
              Expanded(
                child: Text(
                  row.hunk.header,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: style.copyWith(color: b.muted),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _line(
    BranchiColors b,
    TextStyle style,
    DiffLine line, {
    required bool isLast,
  }) {
    final onPick = widget.onPick;
    final (sign, color, bg) = switch (line.kind) {
      DiffLineKind.add => ('+', b.add, b.addBg),
      DiffLineKind.del => ('−', b.del, b.delBg),
      DiffLineKind.context => ('', b.fg, Colors.transparent),
    };
    final picked = widget.selected.contains(line);
    Widget gutter = Container(
      width: _gutterWidth,
      padding: const EdgeInsets.only(right: _padding),
      color: picked ? b.accent : null,
      child: Text(
        line.number?.toString() ?? '',
        textAlign: TextAlign.right,
        style: style.copyWith(color: picked ? b.bg : b.muted),
      ),
    );
    if (onPick != null && line.kind != DiffLineKind.context) {
      gutter = MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => onPick(line),
          child: gutter,
        ),
      );
    }
    return _box(
      b,
      color: bg,
      isBottom: isLast,
      child: Row(
        children: [
          // Copying the diff leaves the numbers out.
          SelectionContainer.disabled(child: gutter),
          SizedBox(
            width: _signWidth,
            child: Text(sign, style: style.copyWith(color: color)),
          ),
          Expanded(
            child: Text(
              line.text,
              maxLines: 1,
              softWrap: false,
              style: style.copyWith(color: color),
            ),
          ),
        ],
      ),
    );
  }
}

/// Knows the height of all rows together, which the list would otherwise
/// guess from those on screen, missing the end when jumping there.
class _RowsDelegate extends SliverChildBuilderDelegate {
  const _RowsDelegate(super.builder, {super.childCount, required this.height});

  final double height;

  @override
  double? estimateMaxScrollOffset(
    int firstIndex,
    int lastIndex,
    double leadingScrollOffset,
    double trailingScrollOffset,
  ) =>
      height;
}

class _HunkButton extends StatelessWidget {
  const _HunkButton({required this.label, required this.onTap});

  final String label;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    return SelectionContainer.disabled(
      child: Tooltip(
        message: translate('pick_lines_hint'),
        waitDuration: const Duration(milliseconds: 400),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(4),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
            child: Text(
              label,
              style: TextStyle(
                fontSize: 12,
                color: onTap == null ? b.off : b.accent,
              ),
            ),
          ),
        ),
      ),
    );
  }
}
