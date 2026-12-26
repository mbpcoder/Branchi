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
/// theme's letter spacing and the system's text size.
double codeCharWidth(BuildContext context, TextStyle style) {
  final painter = TextPainter(
    text: TextSpan(
      text: 'M',
      style: DefaultTextStyle.of(context).style.merge(style),
    ),
    textDirection: TextDirection.ltr,
    textScaler: MediaQuery.textScalerOf(context),
  )..layout();
  final width = painter.width;
  painter.dispose();
  return width;
}
