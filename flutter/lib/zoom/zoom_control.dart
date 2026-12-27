import 'package:flutter/material.dart';

import '../l10n/app_locale.dart';
import '../shortcuts/app_shortcuts.dart';
import '../theme/app_theme.dart';
import 'interface_zoom.dart';

/// `[-] 125% [+]`: steps through the zoom levels; the percentage resets it.
/// In the settings and, [compact], in the footer.
class ZoomControl extends StatelessWidget {
  const ZoomControl({super.key, this.compact = false});

  final bool compact;

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    String tooltip(String key, AppShortcut shortcut) =>
        AppShortcuts.hint(
          translate(key),
          AppShortcuts.labelOf(context, shortcut),
        );
    final size = compact ? 24.0 : 32.0;
    final style = IconButton.styleFrom(
      minimumSize: Size.square(size),
      maximumSize: Size.square(size),
      iconSize: compact ? 14 : 16,
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      visualDensity: VisualDensity.standard,
    );
    return ValueListenableBuilder<int>(
      valueListenable: InterfaceZoom.percent,
      builder: (context, percent, _) => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          IconButton(
            style: style,
            tooltip: tooltip('zoom_out', AppShortcut.zoomOut),
            onPressed: InterfaceZoom.canZoomOut ? InterfaceZoom.zoomOut : null,
            icon: const Icon(Icons.remove),
          ),
          Tooltip(
            message: tooltip('zoom_reset', AppShortcut.zoomReset),
            child: InkWell(
              onTap: InterfaceZoom.reset,
              borderRadius: BorderRadius.circular(4),
              // As wide at every level, so the buttons stay in place.
              child: Container(
                width: compact ? 42 : 48,
                padding: const EdgeInsets.symmetric(vertical: 3),
                alignment: Alignment.center,
                child: Text(
                  '$percent%',
                  style: compact
                      ? TextStyle(fontSize: 12, color: b.muted)
                      : TextStyle(color: b.fg),
                ),
              ),
            ),
          ),
          IconButton(
            style: style,
            tooltip: tooltip('zoom_in', AppShortcut.zoomIn),
            onPressed: InterfaceZoom.canZoomIn ? InterfaceZoom.zoomIn : null,
            icon: const Icon(Icons.add),
          ),
        ],
      ),
    );
  }
}
