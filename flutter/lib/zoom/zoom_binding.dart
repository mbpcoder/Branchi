import 'dart:collection';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import 'interface_zoom.dart';

/// Applies [InterfaceZoom] by treating the window as if its display had a
/// higher or lower pixel ratio, the way a system display scale does.
///
/// Scaling the widget tree instead would leave global positions and the
/// positions inside the overlay in different units, which misplaces menus,
/// drags and text handles. Here everything in the framework shares one unit;
/// only what crosses to the engine is converted: the window's size
/// ([createViewConfigurationFor] and [MediaQuery]), pointer events, and the
/// text field's place for input methods ([ZoomedTextInputMessenger]).
mixin ZoomBinding on WidgetsBinding {
  final Queue<PointerEvent> _pendingPointerEvents = Queue<PointerEvent>();

  @override
  void initInstances() {
    super.initInstances();
    platformDispatcher.onPointerDataPacket = _onPointerDataPacket;
    InterfaceZoom.percent.addListener(handleMetricsChanged);
  }

  @override
  ViewConfiguration createViewConfigurationFor(RenderView renderView) {
    final base = super.createViewConfigurationFor(renderView);
    final zoom = InterfaceZoom.factor;
    if (zoom == 1) return base;
    return ViewConfiguration(
      physicalConstraints: base.physicalConstraints,
      logicalConstraints: base.logicalConstraints / zoom,
      devicePixelRatio: base.devicePixelRatio * zoom,
    );
  }

  @override
  Widget wrapWithDefaultView(Widget rootWidget) =>
      super.wrapWithDefaultView(_ZoomedMediaQuery(child: rootWidget));

  /// [GestureBinding]'s own handler, which can't be given another pixel
  /// ratio: the same conversion and queue, with the zoom added.
  void _onPointerDataPacket(ui.PointerDataPacket packet) {
    try {
      _pendingPointerEvents.addAll(
        PointerEventConverter.expand(packet.data, (viewId) {
          final ratio = platformDispatcher.view(id: viewId)?.devicePixelRatio;
          return ratio == null ? null : ratio * InterfaceZoom.factor;
        }),
      );
      if (!locked) _flushPointerEvents();
    } catch (error, stack) {
      FlutterError.reportError(
        FlutterErrorDetails(
          exception: error,
          stack: stack,
          library: 'interface zoom',
          context: ErrorDescription('while handling a pointer data packet'),
        ),
      );
    }
  }

  @override
  void unlocked() {
    super.unlocked();
    _flushPointerEvents();
  }

  void _flushPointerEvents() {
    while (_pendingPointerEvents.isNotEmpty) {
      handlePointerEvent(_pendingPointerEvents.removeFirst());
    }
  }
}

/// The app's binding: Flutter's own, with [ZoomBinding].
class BranchiBinding extends WidgetsFlutterBinding with ZoomBinding {
  BranchiBinding._();

  static BranchiBinding? _instance;

  static WidgetsBinding ensureInitialized() => _instance ??= BranchiBinding._();

  @override
  BinaryMessenger createBinaryMessenger() {
    final messenger = ZoomedTextInputMessenger(super.createBinaryMessenger());
    InterfaceZoom.percent.addListener(messenger.resend);
    return messenger;
  }
}

/// Converts [View]'s window metrics to zoomed logical pixels.
class _ZoomedMediaQuery extends StatelessWidget {
  const _ZoomedMediaQuery({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final data = MediaQuery.of(context);
    return ValueListenableBuilder<int>(
      valueListenable: InterfaceZoom.percent,
      child: child,
      builder: (context, _, child) {
        final zoom = InterfaceZoom.factor;
        return MediaQuery(
          data: data.copyWith(
            size: data.size / zoom,
            devicePixelRatio: data.devicePixelRatio * zoom,
            padding: data.padding / zoom,
            viewPadding: data.viewPadding / zoom,
            viewInsets: data.viewInsets / zoom,
          ),
          child: child!,
        );
      },
    );
  }
}

/// Tells the engine where the focused text field is in its own logical
/// pixels, so that input method windows open next to the text.
class ZoomedTextInputMessenger implements BinaryMessenger {
  ZoomedTextInputMessenger(this._inner);

  static const _codec = JSONMethodCodec();
  static const _method = 'TextInput.setEditableSizeAndTransform';

  final BinaryMessenger _inner;

  /// The last place sent, unzoomed.
  MethodCall? _place;

  @override
  Future<ByteData?>? send(String channel, ByteData? message) {
    if (channel != SystemChannels.textInput.name || message == null) {
      return _inner.send(channel, message);
    }
    final call = _codec.decodeMethodCall(message);
    if (call.method == 'TextInput.clearClient') _place = null;
    if (call.method != _method) return _inner.send(channel, message);
    _place = call;
    return _inner.send(channel, _zoomed(call));
  }

  /// Sends the place again after a zoom change. The framework only sends it
  /// when it changed in its own units, which a corner field's may not.
  void resend() {
    final place = _place;
    if (place != null) {
      _inner.send(SystemChannels.textInput.name, _zoomed(place));
    }
  }

  ByteData _zoomed(MethodCall call) {
    final args = call.arguments as Map<String, dynamic>;
    final transform = [
      for (final value in args['transform'] as List) (value as num).toDouble(),
    ];
    // Column-major: the first two of every four are the x and y rows.
    for (var i = 0; i < transform.length; i += 4) {
      transform[i] *= InterfaceZoom.factor;
      transform[i + 1] *= InterfaceZoom.factor;
    }
    return _codec.encodeMethodCall(
      MethodCall(_method, {...args, 'transform': transform}),
    );
  }

  @override
  void setMessageHandler(String channel, MessageHandler? handler) =>
      _inner.setMessageHandler(channel, handler);

  @override
  Future<void> handlePlatformMessage(
    String channel,
    ByteData? data,
    ui.PlatformMessageResponseCallback? callback,
  ) =>
      // ignore: deprecated_member_use
      _inner.handlePlatformMessage(channel, data, callback);
}
