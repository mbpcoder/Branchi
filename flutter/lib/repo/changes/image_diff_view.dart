import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../../code/file_preview.dart'
    show formatFileSize, isImagePath, isSvgPath;
import '../../l10n/app_locale.dart';
import '../../theme/app_theme.dart';
import '../image_diff.dart';

/// The diff of one file: both pictures if it's an image, otherwise [text].
/// An SVG is both, so it gets a switch and starts as text, which can be
/// staged by line.
class FileDiffView extends StatefulWidget {
  const FileDiffView({
    super.key,
    required this.path,
    required this.loadImages,
    required this.text,
    this.revision = 0,
    this.padding = EdgeInsets.zero,
  });

  final String path;

  /// Null shows every file as [text].
  final Future<ImageDiff> Function()? loadImages;
  final Widget text;

  /// The pictures are loaded again when this changes.
  final int revision;

  /// Around the pictures; [text] brings its own.
  final EdgeInsets padding;

  @override
  State<FileDiffView> createState() => _FileDiffViewState();
}

class _FileDiffViewState extends State<FileDiffView> {
  /// Kept while going through the files.
  static bool _svgAsImage = false;

  @override
  Widget build(BuildContext context) {
    final load = widget.loadImages;
    final isSvg = isSvgPath(widget.path);
    if (load == null || !(isSvg || isImagePath(widget.path))) {
      return widget.text;
    }
    final images = Padding(
      padding: widget.padding,
      child: ImageDiffView(
        load: load,
        isSvg: isSvg,
        revision: widget.revision,
      ),
    );
    if (!isSvg) return images;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: EdgeInsetsDirectional.only(
            start: widget.padding.left,
            top: widget.padding.top / 2,
            bottom: 8,
          ),
          child: _Segments<bool>(
            values: {
              false: translate('image_diff_as_text'),
              true: translate('image_diff_as_image'),
            },
            selected: _svgAsImage,
            onChanged: (value) => setState(() => _svgAsImage = value),
          ),
        ),
        Expanded(child: _svgAsImage ? images : widget.text),
      ],
    );
  }
}

enum ImageDiffMode { sideBySide, swipe, onionSkin }

/// One side with what is needed to lay it out.
class _Picture {
  const _Picture(this.side, this.size);

  final ImageSide side;

  /// In pixels; null when there is no picture to show.
  final Size? size;

  bool get exists => side.kind != ImageSideKind.absent;
}

/// The old and new version of an image, to compare in several ways.
class ImageDiffView extends StatefulWidget {
  const ImageDiffView({
    super.key,
    required this.load,
    this.isSvg = false,
    this.revision = 0,
  });

  final Future<ImageDiff> Function() load;
  final bool isSvg;

  /// Loads again when this changes.
  final int revision;

  @override
  State<ImageDiffView> createState() => _ImageDiffViewState();
}

class _ImageDiffViewState extends State<ImageDiffView> {
  /// Kept while going through the files.
  static ImageDiffMode _mode = ImageDiffMode.sideBySide;

  /// Narrower than this, the two pictures are stacked.
  static const double _stackBelow = 560;
  static const double _minPictureHeight = 220;

  /// Large images are decoded at most this wide/tall, so a huge photo
  /// doesn't hold hundreds of MB of pixels.
  static const _maxDecodeSize = 4096;

  int _request = 0;
  (_Picture, _Picture)? _pictures;
  String? _error;

  /// How much of the width the old picture has.
  double _swipe = 0.5;

  /// How much of the new picture is seen.
  double _opacity = 0.5;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(covariant ImageDiffView oldWidget) {
    super.didUpdateWidget(oldWidget);
    // What is shown stays until then.
    if (oldWidget.revision != widget.revision) _load();
  }

  Future<void> _load() async {
    final request = ++_request;
    try {
      final diff = await widget.load();
      final before = await _measure(diff.before, _pictures?.$1);
      final after = await _measure(diff.after, _pictures?.$2);
      if (!mounted || request != _request) return;
      setState(() {
        _pictures = (before, after);
        _error = null;
      });
    } catch (error) {
      if (!mounted || request != _request) return;
      setState(() => _error = error.toString());
    }
  }

  /// [shown] stays if it's the same file, so it isn't decoded again.
  Future<_Picture> _measure(ImageSide side, _Picture? shown) async {
    final bytes = side.bytes;
    if (bytes == null) return _Picture(side, null);
    if (shown != null && listEquals(shown.side.bytes, bytes)) return shown;
    try {
      final Size size;
      if (widget.isSvg) {
        final info = await vg.loadPicture(SvgBytesLoader(bytes), null);
        size = info.size;
        info.picture.dispose();
      } else {
        // Reads only the header, without decoding the pixels.
        final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
        try {
          final descriptor = await ui.ImageDescriptor.encoded(buffer);
          size = Size(
            descriptor.width.toDouble(),
            descriptor.height.toDouble(),
          );
          descriptor.dispose();
        } finally {
          buffer.dispose();
        }
      }
      return _Picture(side, size.isFinite && !size.isEmpty ? size : null);
    } catch (_) {
      // Damaged, or not an image; the pane says so.
      return _Picture(side, null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    if (_error != null) {
      return Center(
        child: Text(
          translate('image_diff_failed').replaceAll('{error}', _error!),
          style: TextStyle(color: b.del),
        ),
      );
    }
    final pictures = _pictures;
    if (pictures == null) {
      return const Center(
        child: SizedBox(
          width: 20,
          height: 20,
          child: CircularProgressIndicator(strokeWidth: 2),
        ),
      );
    }
    final (before, after) = pictures;
    if (!before.exists && !after.exists) {
      return Center(
        child: Text(
          translate('changes_no_diff'),
          style: TextStyle(color: b.muted),
        ),
      );
    }
    final canCompare = before.size != null && after.size != null;
    final mode = canCompare ? _mode : ImageDiffMode.sideBySide;
    return LayoutBuilder(
      builder: (context, constraints) {
        final stacked = mode == ImageDiffMode.sideBySide &&
            before.exists &&
            after.exists &&
            constraints.maxWidth < _stackBelow;
        final content = Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (canCompare) ...[
              _Segments<ImageDiffMode>(
                values: {
                  ImageDiffMode.sideBySide:
                      translate('image_diff_side_by_side'),
                  ImageDiffMode.swipe: translate('image_diff_swipe'),
                  ImageDiffMode.onionSkin: translate('image_diff_onion_skin'),
                },
                selected: mode,
                onChanged: (value) => setState(() => _mode = value),
              ),
              const SizedBox(height: 12),
            ],
            Expanded(
              child: switch (mode) {
                ImageDiffMode.sideBySide => _sideBySide(before, after, stacked),
                ImageDiffMode.swipe => _overlay(before, after, _swipeView),
                ImageDiffMode.onionSkin => _overlay(before, after, _onionView),
              },
            ),
          ],
        );
        // Scrolls where it's low, as with a panel open at a high zoom.
        final minHeight = _minPictureHeight * (stacked ? 2 : 1);
        if (constraints.maxHeight >= minHeight) return content;
        return SingleChildScrollView(
          child: SizedBox(height: minHeight, child: content),
        );
      },
    );
  }

  Widget _sideBySide(_Picture before, _Picture after, bool stacked) {
    Widget pane(_Picture picture, String label, {_Picture? comparedWith}) =>
        Column(
          children: [
            _caption(picture, label, comparedWith: comparedWith),
            const SizedBox(height: 8),
            Expanded(child: _single(picture)),
          ],
        );
    if (!before.exists) return pane(after, translate('image_diff_added'));
    if (!after.exists) return pane(before, translate('image_diff_deleted'));
    return Flex(
      direction: stacked ? Axis.vertical : Axis.horizontal,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(child: pane(before, translate('image_diff_before'))),
        const SizedBox.square(dimension: 16),
        Expanded(
          child: pane(
            after,
            translate('image_diff_after'),
            comparedWith: before,
          ),
        ),
      ],
    );
  }

  /// "After  800 × 600 · 12.0 KB  (+160 × +120 · +2.0 KB, +20%)"
  Widget _caption(_Picture picture, String label, {_Picture? comparedWith}) {
    final b = context.branchi;
    final style = TextStyle(fontSize: 12, color: b.muted);
    final size = picture.size;
    final bytes = picture.side.size;
    final change = comparedWith == null ? '' : _change(comparedWith, picture);
    return Wrap(
      alignment: WrapAlignment.center,
      spacing: 8,
      runSpacing: 2,
      children: [
        Text(
          label,
          style: style.copyWith(color: b.fg, fontWeight: FontWeight.w600),
        ),
        // Numbers read the same way in every language.
        Text(
          [
            if (size != null) '${size.width.round()} × ${size.height.round()}',
            if (bytes != null) formatFileSize(bytes),
          ].join(' · '),
          textDirection: TextDirection.ltr,
          style: style,
        ),
        if (change.isNotEmpty)
          Text('($change)', textDirection: TextDirection.ltr, style: style),
      ],
    );
  }

  static String _change(_Picture before, _Picture after) {
    String signed(num value, String text) =>
        '${value < 0 ? '−' : '+'}$text';
    String pixels(double value) => signed(value, '${value.abs().round()}');
    final parts = <String>[];
    final (oldSize, newSize) = (before.size, after.size);
    if (oldSize != null && newSize != null && oldSize != newSize) {
      parts.add(
        '${pixels(newSize.width - oldSize.width)} × '
        '${pixels(newSize.height - oldSize.height)}',
      );
    }
    final (oldBytes, newBytes) = (before.side.size, after.side.size);
    if (oldBytes != null && newBytes != null && oldBytes != newBytes) {
      final change = newBytes - oldBytes;
      var text = signed(change, formatFileSize(change.abs()));
      if (oldBytes > 0) {
        final percent = change.abs() * 100 / oldBytes;
        text += ', ${signed(change, percent < 1 ? '<1' : '${percent.round()}')}%';
      }
      parts.add(text);
    }
    return parts.join(' · ');
  }

  /// A picture on its own, or why there is none.
  Widget _single(_Picture picture) {
    final size = picture.size;
    if (size == null) {
      return _Note(
        translate(switch (picture.side.kind) {
          ImageSideKind.tooLarge => 'image_diff_too_large',
          ImageSideKind.lfs => 'image_diff_lfs',
          _ => 'image_diff_unreadable',
        }),
      );
    }
    return _Fitted(
      size: size,
      builder: (context, _) => _checkered(_image(picture)),
    );
  }

  Widget _image(_Picture picture) {
    final bytes = picture.side.bytes!;
    Widget unreadable(BuildContext context, Object _, StackTrace? _) =>
        _Note(translate('image_diff_unreadable'));
    if (widget.isSvg) {
      return SvgPicture.memory(
        bytes,
        fit: BoxFit.fill,
        errorBuilder: unreadable,
      );
    }
    return Image(
      image: ResizeImage(
        MemoryImage(bytes),
        width: _maxDecodeSize,
        height: _maxDecodeSize,
        policy: ResizeImagePolicy.fit,
      ),
      fit: BoxFit.fill,
      filterQuality: FilterQuality.medium,
      gaplessPlayback: true,
      errorBuilder: unreadable,
    );
  }

  /// [child] over a checkerboard that shows where it is transparent.
  Widget _checkered(Widget child) {
    final b = context.branchi;
    return DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(border: Border.fromBorderSide(b.hairline)),
      child: Stack(
        fit: StackFit.expand,
        children: [
          RepaintBoundary(
            child: CustomPaint(painter: _Checkerboard(b.bg, b.line)),
          ),
          child,
        ],
      ),
    );
  }

  /// Both pictures on top of each other, at the same scale and from the same
  /// corner, so what didn't change lines up.
  Widget _overlay(
    _Picture before,
    _Picture after,
    Widget Function(Size area, Widget before, Widget after) view,
  ) {
    final size = Size(
      math.max(before.size!.width, after.size!.width),
      math.max(before.size!.height, after.size!.height),
    );
    Widget placed(_Picture picture, double scale) => Align(
          alignment: Alignment.topLeft,
          child: SizedBox.fromSize(
            size: picture.size! * scale,
            child: _image(picture),
          ),
        );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Align(
                alignment: AlignmentDirectional.topStart,
                child: _caption(before, translate('image_diff_before')),
              ),
            ),
            const SizedBox(width: 16),
            Expanded(
              child: Align(
                alignment: AlignmentDirectional.topEnd,
                child: _caption(
                  after,
                  translate('image_diff_after'),
                  comparedWith: before,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        Expanded(
          child: _Fitted(
            size: size,
            builder: (context, scale) => view(
              size * scale,
              placed(before, scale),
              placed(after, scale),
            ),
          ),
        ),
        if (_mode == ImageDiffMode.onionSkin)
          Center(
            child: SizedBox(
              width: 280,
              child: Slider(
                value: _opacity,
                onChanged: (value) => setState(() => _opacity = value),
                semanticFormatterCallback: (value) =>
                    '${(value * 100).round()}%',
              ),
            ),
          ),
      ],
    );
  }

  /// The old picture at the start of a line that can be dragged, the new one
  /// after it.
  Widget _swipeView(Size area, Widget before, Widget after) {
    final accent = context.branchi.accent;
    final rtl = Directionality.of(context) == TextDirection.rtl;
    // From the left.
    final line = area.width * (rtl ? 1 - _swipe : _swipe);
    final left = Rect.fromLTRB(0, 0, line, area.height);
    final right = Rect.fromLTRB(line, 0, area.width, area.height);
    void moveTo(Offset position) {
      final at = (position.dx / area.width).clamp(0.0, 1.0);
      setState(() => _swipe = rtl ? 1 - at : at);
    }

    return MouseRegion(
      cursor: SystemMouseCursors.resizeLeftRight,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: (details) => moveTo(details.localPosition),
        onHorizontalDragUpdate: (details) => moveTo(details.localPosition),
        child: Stack(
          clipBehavior: Clip.none,
          children: [
            Positioned.fill(
              child: _checkered(
                Stack(
                  fit: StackFit.expand,
                  children: [
                    ClipRect(clipper: _Part(rtl ? right : left), child: before),
                    ClipRect(clipper: _Part(rtl ? left : right), child: after),
                  ],
                ),
              ),
            ),
            Positioned(
              left: line - 1,
              top: 0,
              bottom: 0,
              width: 2,
              child: ColoredBox(color: accent),
            ),
            Positioned(
              left: line - 10,
              top: area.height / 2 - 10,
              width: 20,
              height: 20,
              child: DecoratedBox(
                decoration: BoxDecoration(color: accent, shape: BoxShape.circle),
                child: RotatedBox(
                  quarterTurns: 1,
                  child: Icon(
                    Icons.unfold_more,
                    size: 14,
                    color: context.branchi.bg,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// The new picture over the old one.
  Widget _onionView(Size area, Widget before, Widget after) => _checkered(
        Stack(
          fit: StackFit.expand,
          children: [
            // At the end only the new one, also through its transparent parts.
            if (_opacity < 1) before,
            Opacity(opacity: _opacity, child: after),
          ],
        ),
      );
}

/// A few exclusive choices in one box.
class _Segments<T> extends StatelessWidget {
  const _Segments({
    required this.values,
    required this.selected,
    required this.onChanged,
  });

  /// Each choice with its label.
  final Map<T, String> values;
  final T selected;
  final ValueChanged<T> onChanged;

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    return Align(
      alignment: AlignmentDirectional.centerStart,
      child: Material(
        color: b.hover,
        borderRadius: BorderRadius.circular(8),
        child: Padding(
          padding: const EdgeInsets.all(2),
          child: Wrap(
            children: [
              for (final MapEntry(key: value, value: label) in values.entries)
                InkWell(
                  onTap: () => onChanged(value),
                  borderRadius: BorderRadius.circular(6),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: value == selected ? b.bg : Colors.transparent,
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Text(
                      label,
                      style: TextStyle(
                        fontSize: 12,
                        color: value == selected ? b.fg : b.muted,
                      ),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// A box for something of [size] pixels: as large as fits, but never larger
/// than it is.
class _Fitted extends StatelessWidget {
  const _Fitted({required this.size, required this.builder});

  final Size size;
  final Widget Function(BuildContext context, double scale) builder;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
        builder: (context, constraints) {
          final scale = [
            1.0,
            constraints.maxWidth / size.width,
            constraints.maxHeight / size.height,
          ].reduce(math.min);
          return Center(
            child: SizedBox.fromSize(
              size: size * scale,
              child: builder(context, scale),
            ),
          );
        },
      );
}

class _Note extends StatelessWidget {
  const _Note(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Center(
        child: Text(
          text,
          textAlign: TextAlign.center,
          style: TextStyle(color: context.branchi.muted),
        ),
      );
}

class _Part extends CustomClipper<Rect> {
  const _Part(this.rect);

  final Rect rect;

  @override
  Rect getClip(Size size) => rect;

  @override
  bool shouldReclip(_Part oldClipper) => oldClipper.rect != rect;
}

class _Checkerboard extends CustomPainter {
  const _Checkerboard(this.light, this.dark);

  static const double _cell = 8;

  final Color light;
  final Color dark;

  @override
  void paint(Canvas canvas, Size size) {
    canvas
      ..clipRect(Offset.zero & size)
      ..drawRect(Offset.zero & size, Paint()..color = light);
    canvas.drawPoints(
      ui.PointMode.points,
      [
        for (var y = 0; y * _cell < size.height; y++)
          for (var x = y % 2; x * _cell < size.width; x += 2)
            Offset((x + 0.5) * _cell, (y + 0.5) * _cell),
      ],
      Paint()
        ..color = dark
        ..strokeWidth = _cell
        ..strokeCap = StrokeCap.square,
    );
  }

  @override
  bool shouldRepaint(_Checkerboard oldDelegate) =>
      oldDelegate.light != light || oldDelegate.dark != dark;
}
