import 'dart:math' as math;

import 'package:flutter/widgets.dart';

/// Room for [text] in characters of a monospaced font. Characters outside of
/// ASCII may come from a wider font, so they count twice.
int codeColumns(String text) {
  var columns = text.length;
  for (var i = 0; i < text.length; i++) {
    if (text.codeUnitAt(i) > 0x7e) columns++;
  }
  return columns;
}

/// The width of a character in a [Text] of the monospaced [style], with the
/// theme's letter spacing and the system's text size. The user may have
/// chosen a font that isn't monospaced; then it's that of the widest ones, so
/// that no line gets less room than it needs.
double codeCharWidth(BuildContext context, TextStyle style) {
  final painter = TextPainter(
    textDirection: TextDirection.ltr,
    textScaler: MediaQuery.textScalerOf(context),
  );
  final merged = DefaultTextStyle.of(context).style.merge(style);
  var width = 0.0;
  for (final char in const ['M', 'W', '@', '%']) {
    painter
      ..text = TextSpan(text: char, style: merged)
      ..layout();
    width = math.max(width, painter.width);
  }
  painter.dispose();
  return width;
}
