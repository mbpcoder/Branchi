import 'package:flutter/material.dart';

/// Opens a menu at [position] (global), such as where the user right-clicked.
///
/// It opens and closes at once, like a native desktop menu, instead of
/// growing and fading in as Material's do.
Future<T?> showContextMenu<T>(
  BuildContext context,
  Offset position, {
  required List<PopupMenuEntry<T>> items,
  T? initialValue,
  BoxConstraints? constraints,
}) {
  final overlay = Overlay.of(context).context.findRenderObject()! as RenderBox;
  return showMenu<T>(
    context: context,
    position: RelativeRect.fromRect(
      position & const Size(1, 1),
      Offset.zero & overlay.size,
    ),
    items: items,
    initialValue: initialValue,
    constraints: constraints,
    popUpAnimationStyle: AnimationStyle.noAnimation,
  );
}
