import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../l10n/app_locale.dart';
import '../../theme/app_theme.dart';
import 'code_width.dart';
import 'diff_view_options.dart';
import 'parsed_diff.dart';

export 'parsed_diff.dart';

/// Renders a [ParsedDiff] as a stack of bordered, 8px-radius hunk boxes with
/// a muted header row, a line-number gutter and tinted +/− rows. As chosen in
/// [DiffViewOptions], old and new lines are in one column or side by side.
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
    this.framed = true,
    this.padding = const EdgeInsets.symmetric(horizontal: 32, vertical: 20),
  });

  final ParsedDiff diff;

  /// Changed lines picked by clicking their numbers; see [onPick].
  final Set<DiffLine> selected;
  final ValueChanged<DiffLine>? onPick;

  /// A button in each hunk's header, e.g. "Stage hunk".
  final String? hunkAction;
  final ValueChanged<DiffHunk>? onHunk;

  /// Whether each hunk has a box of its own; otherwise they follow each other
  /// without a gap.
  final bool framed;
  final EdgeInsets padding;

  @override
  State<UnifiedDiffView> createState() => _UnifiedDiffViewState();
}

/// A hunk's header, or one of its lines: [line] in one column, [pair] side by
/// side.
typedef _Row = ({DiffHunk hunk, DiffLine? line, DiffPair? pair, bool isLast});

/// The sizes that a build of the view goes by.
class _Metrics {
  const _Metrics({
    required this.style,
    required this.lineHeight,
    required this.gutter,
    required this.sign,
    required this.half,
    required this.code,
    required this.text,
    required this.wrap,
  });

  final TextStyle style;
  final double lineHeight;

  /// Width of the line numbers.
  final double gutter;

  /// Width of the + or − before a line.
  final double sign;

  /// Width of the old side; null in one column.
  final double? half;

  /// Room for the code of a line, and the width its text is laid out in,
  /// which is more when long lines are scrolled.
  final double code;
  final double text;
  final bool wrap;
}

class _UnifiedDiffViewState extends State<UnifiedDiffView> {
  /// "Select all" only reaches rows that are built, so diffs up to this
  /// long are built whole.
  static const int _maxBuiltRows = 300;

  /// Line height as a multiple of the font size.
  static const double _lineHeight = 22 / 12;
  static const double _minGutterWidth = 44;
  static const double _minSignWidth = 16;
  static const double _padding = 12;
  static const double _gap = 16;
  static const Radius _radius = Radius.circular(8);

  /// Room for code that each of two sides needs, in characters.
  static const int _minSideColumns = 30;

  final ScrollController _vertical = ScrollController();
  final ScrollController _horizontal = ScrollController();

  List<_Row> _rows = const [];
  (ParsedDiff, bool)? _rowsOf;

  /// Heights of the rows with wrapped lines, measured when first needed, and
  /// what they were measured for.
  List<double?> _heights = const [];
  Object? _heightsOf;

  /// Height of all rows; estimated where they aren't measured yet.
  double _rowsHeight = 0;
  late TextStyle _measureStyle;
  late double _charWidth;
  final TextPainter _painter = TextPainter(textDirection: TextDirection.ltr);

  /// The side that was last pressed. Only its text can be selected, so a
  /// copy doesn't mix old and new lines.
  bool _isOldActive = false;

  void _layOutRows({required bool sideBySide}) {
    if (_rowsOf case (final diff, final wasSideBySide)
        when identical(diff, widget.diff) && wasSideBySide == sideBySide) {
      return;
    }
    _rowsOf = (widget.diff, sideBySide);
    _rows = [
      for (final hunk in widget.diff.hunks) ...[
        if (hunk.header.isNotEmpty)
          (hunk: hunk, line: null, pair: null, isLast: hunk.lines.isEmpty),
        if (sideBySide)
          for (final (i, pair) in hunk.pairs.indexed)
            (
              hunk: hunk,
              line: null,
              pair: pair,
              isLast: i == hunk.pairs.length - 1,
            )
        else
          for (final (i, line) in hunk.lines.indexed)
            (
              hunk: hunk,
              line: line,
              pair: null,
              isLast: i == hunk.lines.length - 1,
            ),
      ],
    ];
    _heightsOf = null;
  }

  /// Gets [_heightOf] ready for the rows laid out with [m].
  void _layOutHeights(BuildContext context, _Metrics m) {
    final base = DefaultTextStyle.of(context).style.merge(m.style);
    final scaler = MediaQuery.textScalerOf(context);
    final locale = Localizations.maybeLocaleOf(context);
    final bold = MediaQuery.boldTextOf(context);
    final key = (_rows, base, scaler, locale, bold, m.text, m.wrap);
    if (_heightsOf == key) return;
    _heightsOf = key;
    _painter
      ..textScaler = scaler
      ..locale = locale;
    _measureStyle =
        bold ? base.copyWith(fontWeight: FontWeight.bold) : base;
    _heights = m.wrap ? List.filled(_rows.length, null) : const [];
    _rowsHeight = 0;
    for (var i = 0; i < _rows.length; i++) {
      _rowsHeight += _estimateOf(i, m);
    }
    if (m.wrap && _rows.length <= _maxBuiltRows) {
      for (var i = 0; i < _rows.length; i++) {
        _heightOf(i, m);
      }
    }
  }

  /// What a row has in height besides its text.
  double _frameHeight(int index) {
    if (!widget.framed) return 0;
    final row = _rows[index];
    final isHeader = row.line == null && row.pair == null;
    return (isHeader ? 9 + (index == 0 ? 0 : _gap) : 0) + (row.isLast ? 1 : 0);
  }

  /// A row's height by its number of characters, which is quick to tell.
  double _estimateOf(int index, _Metrics m) {
    var lines = 1;
    if (m.wrap) {
      final row = _rows[index];
      final length = math.max(
        row.line?.text.length ?? 0,
        math.max(row.pair?.old?.text.length ?? 0, row.pair?.now?.text.length ?? 0),
      );
      lines = math.max(1, (length * _charWidth / m.text).ceil());
    }
    return _frameHeight(index) + lines * m.lineHeight;
  }

  double _heightOf(int index, _Metrics m) {
    if (!m.wrap) return _frameHeight(index) + m.lineHeight;
    final known = _heights[index];
    if (known != null) return known;
    final row = _rows[index];
    var text = m.lineHeight;
    for (final line in {row.line, row.pair?.old, row.pair?.now}) {
      if (line != null) text = math.max(text, _textHeight(line.text, m));
    }
    final height = _frameHeight(index) + text;
    _rowsHeight += height - _estimateOf(index, m);
    return _heights[index] = height;
  }

  double _textHeight(String text, _Metrics m) {
    // Most lines are short, which needs no measuring. Others may use a wider
    // font than expected, see [codeColumns].
    final columns = codeColumns(text);
    if (columns == text.length && columns * _charWidth <= m.text) return 0;
    _painter
      ..text = TextSpan(text: text, style: _measureStyle)
      ..layout(maxWidth: m.text);
    return _painter.height.ceilToDouble();
  }

  @override
  void dispose() {
    _painter.dispose();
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
              padding: EdgeInsets.only(
                left: widget.padding.left,
                right: widget.padding.right,
              ),
              child: Directionality(
                // Code is always laid out left-to-right, even in RTL locales.
                textDirection: TextDirection.ltr,
                child: ListenableBuilder(
                  listenable: DiffViewOptions.changes,
                  builder: (context, _) => LayoutBuilder(
                    builder: (context, constraints) =>
                        _rowList(context, b, constraints.maxWidth),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _rowList(BuildContext context, BranchiColors b, double viewWidth) {
    final diff = widget.diff;
    final wrap = DiffViewOptions.wrapLines.value;
    final style = b.mono(fontSize: b.codeFontSize, height: _lineHeight);
    _charWidth = codeCharWidth(context, style);
    final gutter = math.max(
      _minGutterWidth,
      '${diff.lastNumber}'.length * _charWidth + _padding + 6,
    );
    final sign = math.max(_minSignWidth, _charWidth + 4);
    final margins = gutter + sign + _padding;
    final border = widget.framed ? 2.0 : 0.0;

    double? half = ((viewWidth - border - 1) / 2).floorToDouble();
    if (!DiffViewOptions.sideBySide.value ||
        half - margins < _minSideColumns * _charWidth) {
      half = null;
    }

    // In one column everything scrolls sideways. Two sides stay where they
    // are, and only their code moves.
    final longest = diff.lineColumns * _charWidth + 1;
    var listWidth = viewWidth;
    var overflow = 0.0;
    double code;
    if (half != null) {
      code = half - margins;
      if (!wrap) overflow = math.max(0, longest - code);
    } else {
      if (!wrap) {
        final columns = math.max(diff.lineColumns, diff.headerColumns);
        listWidth = math.max(
          viewWidth,
          margins + _padding + columns * _charWidth,
        );
      }
      code = math.max(1, listWidth - border - margins);
    }
    final m = _Metrics(
      style: style,
      lineHeight: (MediaQuery.textScalerOf(context).scale(b.codeFontSize) *
              22 /
              12)
          .ceilToDouble(),
      gutter: gutter,
      sign: sign,
      half: half,
      code: code,
      text: code + overflow,
      wrap: wrap,
    );
    _layOutRows(sideBySide: half != null);
    _layOutHeights(context, m);

    // Laying out the list may correct the scroll offset without a
    // notification, hence the clamp.
    double shift() => _horizontal.hasClients
        ? _horizontal.offset.clamp(0, overflow).toDouble()
        : 0;

    return SingleChildScrollView(
      controller: _horizontal,
      scrollDirection: Axis.horizontal,
      child: SizedBox(
        width: listWidth + overflow,
        child: AnimatedBuilder(
          animation: _horizontal,
          builder: (context, child) =>
              Transform.translate(offset: Offset(shift(), 0), child: child),
          child: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: listWidth,
              child: ListView.custom(
                controller: _vertical,
                padding: EdgeInsets.only(
                  top: widget.padding.top,
                  bottom: widget.padding.bottom,
                ),
                // ignore: deprecated_member_use
                cacheExtent: _rows.length <= _maxBuiltRows ? _rowsHeight : null,
                itemExtentBuilder: (index, _) =>
                    index < _rows.length ? _heightOf(index, m) : null,
                childrenDelegate: _RowsDelegate(
                  (context, index) => _row(b, m, index, shift),
                  childCount: _rows.length,
                  height: () => _rowsHeight,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _row(BranchiColors b, _Metrics m, int index, double Function() shift) {
    final row = _rows[index];
    if (row.line case final line?) {
      return _box(
        b,
        color: _background(b, line),
        isBottom: row.isLast,
        child: _line(b, m, row.hunk, line, number: line.number),
      );
    }
    if (row.pair case (:final old, :final now)) {
      return _box(
        b,
        color: Colors.transparent,
        isBottom: row.isLast,
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SizedBox(
              width: m.half,
              child: _side(b, m, row.hunk, old, isOld: true, shift: shift),
            ),
            VerticalDivider(width: 1, thickness: 1, color: b.line),
            Expanded(
              child: _side(b, m, row.hunk, now, isOld: false, shift: shift),
            ),
          ],
        ),
      );
    }
    return _header(b, m, row, isFirst: index == 0);
  }

  /// A row's part of the box around its hunk.
  Widget _box(
    BranchiColors b, {
    required Color color,
    required Widget child,
    bool isTop = false,
    bool isBottom = false,
  }) {
    if (!widget.framed) return ColoredBox(color: color, child: child);
    return Container(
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
  }

  Widget _header(
    BranchiColors b,
    _Metrics m,
    _Row row, {
    required bool isFirst,
  }) {
    final action = widget.hunkAction;
    final onHunk = widget.onHunk;
    return Padding(
      padding: EdgeInsets.only(top: isFirst || !widget.framed ? 0 : _gap),
      child: _box(
        b,
        color: b.hover,
        isTop: true,
        isBottom: row.isLast,
        child: Padding(
          padding: EdgeInsets.only(
            left: widget.framed ? _padding : m.gutter + m.sign,
            right: _padding,
          ),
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
                  style: m.style.copyWith(color: b.muted),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Color _background(BranchiColors b, DiffLine line) => switch (line.kind) {
        DiffLineKind.add => b.addBg,
        DiffLineKind.del => b.delBg,
        DiffLineKind.context || DiffLineKind.note => Colors.transparent,
      };

  /// The old or new half of a row; empty where that side has no such line.
  Widget _side(
    BranchiColors b,
    _Metrics m,
    DiffHunk hunk,
    DiffLine? line, {
    required bool isOld,
    required double Function() shift,
  }) {
    if (line == null) return ColoredBox(color: b.hover);
    return Listener(
      onPointerDown: (_) {
        if (_isOldActive != isOld) setState(() => _isOldActive = isOld);
      },
      child: ColoredBox(
        color: _background(b, line),
        child: _line(
          b,
          m,
          hunk,
          line,
          number: isOld ? line.oldNumber ?? line.number : line.number,
          shift: shift,
          selectable: _isOldActive == isOld,
        ),
      ),
    );
  }

  Widget _line(
    BranchiColors b,
    _Metrics m,
    DiffHunk hunk,
    DiffLine line, {
    required int? number,
    double Function()? shift,
    bool selectable = true,
  }) {
    final style = m.style;
    final onPick = widget.onPick;
    final (sign, color) = switch (line.kind) {
      DiffLineKind.add => ('+', b.add),
      DiffLineKind.del => ('−', b.del),
      DiffLineKind.context => ('', b.fg),
      DiffLineKind.note => ('', b.muted),
    };
    final picked = widget.selected.contains(line);
    Widget gutter = Container(
      width: m.gutter,
      padding: const EdgeInsets.only(right: _padding),
      color: picked ? b.accent : null,
      child: Text(
        number?.toString() ?? '',
        textAlign: TextAlign.right,
        maxLines: 1,
        softWrap: false,
        style: style.copyWith(color: picked ? b.bg : b.muted),
      ),
    );
    if (onPick != null && line.isChange) {
      gutter = MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => onPick(line),
          child: gutter,
        ),
      );
    }
    final signText = Text(sign, style: style.copyWith(color: color));
    var code = _code(b, m, hunk, line, style.copyWith(color: color));
    // Only around the code: a click on the number has to outlast this change.
    if (!selectable) code = SelectionContainer.disabled(child: code);
    if (shift != null && !m.wrap) {
      code = ClipRect(
        child: AnimatedBuilder(
          animation: _horizontal,
          builder: (context, child) =>
              Transform.translate(offset: Offset(-shift(), 0), child: child),
          child: OverflowBox(
            alignment: Alignment.topLeft,
            minWidth: m.text,
            maxWidth: m.text,
            child: code,
          ),
        ),
      );
    }
    return Row(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // Copying the diff leaves the numbers out.
        SelectionContainer.disabled(child: gutter),
        SizedBox(
          width: m.sign,
          child: widget.framed && shift == null
              ? signText
              : SelectionContainer.disabled(child: signText),
        ),
        SizedBox(width: m.code, child: code),
      ],
    );
  }

  /// The text of a line, with the words that changed in it marked.
  Widget _code(
    BranchiColors b,
    _Metrics m,
    DiffHunk hunk,
    DiffLine line,
    TextStyle style,
  ) {
    final text = line.text;
    final changed = hunk.changedWords(line);
    final maxLines = m.wrap ? null : 1;
    if (changed.isEmpty) {
      return Text(text, maxLines: maxLines, softWrap: m.wrap, style: style);
    }
    final mark = TextStyle(
      backgroundColor:
          line.kind == DiffLineKind.add ? b.addWordBg : b.delWordBg,
    );
    final spans = <TextSpan>[];
    var end = 0;
    for (final range in changed) {
      spans
        ..add(TextSpan(text: text.substring(end, range.start)))
        ..add(TextSpan(text: range.textInside(text), style: mark));
      end = range.end;
    }
    spans.add(TextSpan(text: text.substring(end)));
    return Text.rich(
      TextSpan(children: spans),
      maxLines: maxLines,
      softWrap: m.wrap,
      style: style,
    );
  }
}

/// Knows the height of all rows together, which the list would otherwise
/// guess from those on screen, missing the end when jumping there.
class _RowsDelegate extends SliverChildBuilderDelegate {
  const _RowsDelegate(super.builder, {super.childCount, required this.height});

  final double Function() height;

  @override
  double? estimateMaxScrollOffset(
    int firstIndex,
    int lastIndex,
    double leadingScrollOffset,
    double trailingScrollOffset,
  ) =>
      height();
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
