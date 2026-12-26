import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

const String _prefsKey = 'branchi_interface_zoom';

/// How large the whole interface is drawn, in percent. Mirrors [AppTheme]:
/// a [ValueNotifier] saved via [SharedPreferences]. `ZoomBinding` applies it.
class InterfaceZoom {
  InterfaceZoom._();

  static const List<int> levels = [75, 80, 90, 100, 110, 125, 150, 175, 200];
  static const int defaultLevel = 100;

  static final ValueNotifier<int> percent = ValueNotifier<int>(defaultLevel);

  /// [percent] as a factor: 1.5 at 150 %.
  static double get factor => percent.value / 100;

  static bool get canZoomIn => percent.value < levels.last;
  static bool get canZoomOut => percent.value > levels.first;

  static Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    // Not getInt, which throws when something else is stored.
    final saved = prefs.get(_prefsKey);
    percent.value =
        saved is int && levels.contains(saved) ? saved : defaultLevel;
  }

  static Future<void> zoomIn() => _step(1);
  static Future<void> zoomOut() => _step(-1);
  static Future<void> reset() => _set(defaultLevel);

  static Future<void> _step(int by) {
    final index = levels.indexOf(percent.value) + by;
    return _set(levels[index.clamp(0, levels.length - 1)]);
  }

  static Future<void> _set(int value) async {
    if (value == percent.value) return;
    percent.value = value;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_prefsKey, value);
  }
}
