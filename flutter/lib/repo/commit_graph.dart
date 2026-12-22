import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'models.dart';

/// Lane colors, readable on both the light and the dark background.
const List<Color> _laneColors = [
  Color(0xFFD4922A), // amber
  Color(0xFF4F7BE8), // blue
  Color(0xFF2FA39A), // teal
  Color(0xFF9B5DE5), // purple
  Color(0xFF6FA32E), // green
  Color(0xFFE0633A), // orange
  Color(0xFFD9508F), // pink
  Color(0xFF3B9FD1), // sky
];

/// A line through half a row, from lane [from] at its top to lane [to] at
/// its bottom.
typedef GraphLine = ({int from, int to, int color});

/// What the commit graph shows next to one commit.
class GraphRow {
  const GraphRow({
    required this.lane,
    required this.color,
    required this.above,
    required this.below,
  });

  /// Where the commit's dot is; 0 is the first lane.
  final int lane;
  final int color;

  /// Lines from the row's top to the height of the dot.
  final List<GraphLine> above;

  /// Lines from the height of the dot to the row's bottom.
  final List<GraphLine> below;
}

/// The graph of a commit log: a row per commit, and the lanes they need.
class CommitGraph {
  const CommitGraph._(this.rows, this.laneCount);

  /// Lays out [commits], newest first. Each lane runs down to the commit it
  /// waits for, a parent of one above; lanes with the same parent join there.
  factory CommitGraph.of(List<CommitEntry> commits) {
    final rows = <GraphRow>[];
    final lanes = <({String id, int color})?>[];
    final shown = <String>{};
    var laneCount = 0;
    var nextColor = 0;

    int freeLane() {
      final free = lanes.indexOf(null);
      if (free != -1) return free;
      lanes.add(null);
      return lanes.length - 1;
    }

    for (final commit in commits) {
      var lane = lanes.indexWhere((l) => l?.id == commit.id);
      final int color;
      if (lane == -1) {
        // Nothing above leads here, e.g. the newest commit.
        lane = freeLane();
        color = nextColor++;
      } else {
        color = lanes[lane]!.color;
      }

      final above = <GraphLine>[];
      final below = <GraphLine>[];
      for (var i = 0; i < lanes.length; i++) {
        final waiting = lanes[i];
        if (waiting == null) continue;
        if (waiting.id == commit.id) {
          above.add((from: i, to: lane, color: waiting.color));
          lanes[i] = null;
        } else {
          above.add((from: i, to: i, color: waiting.color));
          below.add((from: i, to: i, color: waiting.color));
        }
      }
      shown.add(commit.id);

      for (final (index, parent) in commit.parentIds.indexed) {
        // With wrong clocks a parent can be listed before its child; a lane
        // waiting for it would never end.
        if (shown.contains(parent)) continue;
        if (index == 0) {
          lanes[lane] = (id: parent, color: color);
          below.add((from: lane, to: lane, color: color));
          continue;
        }
        var target = lanes.indexWhere((l) => l?.id == parent);
        if (target == -1) {
          target = freeLane();
          lanes[target] = (id: parent, color: nextColor++);
        }
        below.add((from: lane, to: target, color: lanes[target]!.color));
      }

      laneCount = math.max(laneCount, lanes.length);
      while (lanes.isNotEmpty && lanes.last == null) {
        lanes.removeLast();
      }
      rows.add(GraphRow(lane: lane, color: color, above: above, below: below));
    }
    return CommitGraph._(rows, laneCount);
  }

  final List<GraphRow> rows;

  /// Lanes of the widest row.
  final int laneCount;
}

/// Paints a [GraphRow] over the full height of a commit's row, so the lines
/// meet those of its neighbours.
class CommitGraphPainter extends CustomPainter {
  const CommitGraphPainter({
    required this.row,
    required this.isMerge,
    required this.laneCount,
    required this.start,
    required this.dotY,
    required this.textDirection,
  });

  static const double laneWidth = 12;
  static const double _dotRadius = 4;

  final GraphRow row;

  /// Merges have a hollow dot.
  final bool isMerge;

  /// How many lanes fit; those beyond share the last one.
  final int laneCount;

  /// The first lane's distance from the start edge.
  final double start;
  final double dotY;
  final TextDirection textDirection;

  @override
  void paint(Canvas canvas, Size size) {
    double x(int lane) {
      final offset = start + math.min(lane, laneCount - 1) * laneWidth;
      return textDirection == TextDirection.rtl ? size.width - offset : offset;
    }

    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5;
    final dot = Offset(x(row.lane), dotY);

    canvas.save();
    if (isMerge) {
      // Keeps the lines out of the hollow dot.
      canvas.clipPath(
        Path()
          ..fillType = PathFillType.evenOdd
          ..addRect(Offset.zero & size)
          ..addOval(Rect.fromCircle(center: dot, radius: _dotRadius - 0.5)),
      );
    }
    void draw(GraphLine line, double top, double bottom) {
      final from = x(line.from);
      final to = x(line.to);
      final middle = (top + bottom) / 2;
      canvas.drawPath(
        Path()
          ..moveTo(from, top)
          ..cubicTo(from, middle, to, middle, to, bottom),
        paint..color = _colorOf(line.color),
      );
    }

    for (final line in row.above) {
      draw(line, 0, dotY);
    }
    for (final line in row.below) {
      draw(line, dotY, size.height);
    }
    canvas.restore();

    paint.color = _colorOf(row.color);
    if (isMerge) {
      canvas.drawCircle(dot, _dotRadius - 0.75, paint);
    } else {
      canvas.drawCircle(dot, _dotRadius, paint..style = PaintingStyle.fill);
    }
  }

  static Color _colorOf(int index) => _laneColors[index % _laneColors.length];

  @override
  bool shouldRepaint(CommitGraphPainter old) =>
      old.row != row ||
      old.isMerge != isMerge ||
      old.laneCount != laneCount ||
      old.start != start ||
      old.dotY != dotY ||
      old.textDirection != textDirection;
}
