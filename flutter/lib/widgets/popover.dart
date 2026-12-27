import 'dart:math' as math;

import 'package:flutter/material.dart';

/// Shows [child] in a small panel above the widget of [context], until the
/// user clicks beside it or presses Escape. For choices that need more than
/// a menu, such as a text field.
Future<void> showPopover(
  BuildContext context, {
  required String label,
  required Widget child,
  double width = 340,
  double maxHeight = 480,
}) {
  final navigator = Navigator.of(context, rootNavigator: true);
  final box = context.findRenderObject()! as RenderBox;
  final anchor = box.localToGlobal(
        Offset.zero,
        ancestor: navigator.context.findRenderObject(),
      ) &
      box.size;
  final direction = Directionality.of(context);
  final theme = Theme.of(context).popupMenuTheme;
  return showGeneralDialog<void>(
    context: context,
    barrierDismissible: true,
    barrierLabel: MaterialLocalizations.of(context).modalBarrierDismissLabel,
    barrierColor: Colors.transparent,
    transitionDuration: Duration.zero,
    pageBuilder: (context, _, _) => Directionality(
      textDirection: direction,
      child: CustomSingleChildLayout(
        delegate: _AboveAnchor(anchor, direction, Size(width, maxHeight)),
        child: Semantics(
          scopesRoute: true,
          namesRoute: true,
          label: label,
          explicitChildNodes: true,
          child: Material(
            color: theme.color,
            surfaceTintColor: theme.surfaceTintColor,
            elevation: theme.elevation ?? 12,
            shadowColor: theme.shadowColor,
            shape: theme.shape,
            clipBehavior: Clip.antiAlias,
            child: child,
          ),
        ),
      ),
    ),
  );
}

class _AboveAnchor extends SingleChildLayoutDelegate {
  const _AboveAnchor(this.anchor, this.direction, this.size);

  static const _margin = 8.0;
  static const _gap = 4.0;

  final Rect anchor;
  final TextDirection direction;
  final Size size;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) {
    final window = constraints.biggest;
    // In a low window it covers the anchor rather than being tiny.
    final above = math.max(anchor.top - _gap - _margin, 260.0);
    return BoxConstraints(
      minWidth: math.min(size.width, window.width - 2 * _margin),
      maxWidth: math.min(size.width, window.width - 2 * _margin),
      maxHeight: [size.height, above, window.height - 2 * _margin]
          .reduce(math.min),
    );
  }

  @override
  Offset getPositionForChild(Size window, Size child) {
    final x = direction == TextDirection.ltr
        ? anchor.left
        : anchor.right - child.width;
    double fit(double at, double child, double window) =>
        math.max(_margin, math.min(at, window - child - _margin));
    return Offset(
      fit(x, child.width, window.width),
      fit(anchor.top - _gap - child.height, child.height, window.height),
    );
  }

  @override
  bool shouldRelayout(_AboveAnchor old) =>
      anchor != old.anchor || direction != old.direction || size != old.size;
}
