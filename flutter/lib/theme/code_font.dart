import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

const String _familyKey = 'branchi_code_font';
const String _sizeKey = 'branchi_code_font_size';

/// The font that the user chose for code, hashes, paths and other fixed-width
/// text, and its size in diffs and the code editor. Mirrors `AppTheme`, which
/// hands it to the widgets through `context.branchi`.
class CodeFont {
  CodeFont._();

  static const double defaultSize = 12;
  static const int minSize = 10;
  static const int maxSize = 24;

  /// Null for the default font.
  static final ValueNotifier<String?> family = ValueNotifier(null);

  /// Font size of diffs; the editor's is one larger, as it always was. The
  /// interface zoom enlarges both like everything else.
  static final ValueNotifier<int> size = ValueNotifier(defaultSize.toInt());

  static final Listenable changes = Listenable.merge([family, size]);

  static bool get isDefault =>
      family.value == null && size.value == defaultSize;

  static Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    // Not getString and getInt, which throw when something else is stored.
    final savedFamily = prefs.get(_familyKey);
    final savedSize = prefs.get(_sizeKey);
    family.value = savedFamily is String && savedFamily.trim().isNotEmpty
        ? savedFamily.trim()
        : null;
    size.value =
        savedSize is int && savedSize >= minSize && savedSize <= maxSize
            ? savedSize
            : defaultSize.toInt();
  }

  static Future<void> setFamily(String? value) async {
    final name = value?.trim() ?? '';
    family.value = name.isEmpty ? null : name;
    final prefs = await SharedPreferences.getInstance();
    if (name.isEmpty) {
      await prefs.remove(_familyKey);
    } else {
      await prefs.setString(_familyKey, name);
    }
  }

  static Future<void> setSize(int value) async {
    size.value = value.clamp(minSize, maxSize);
    final prefs = await SharedPreferences.getInstance();
    if (size.value == defaultSize) {
      await prefs.remove(_sizeKey);
    } else {
      await prefs.setInt(_sizeKey, size.value);
    }
  }

  static Future<void> reset() async {
    await setFamily(null);
    await setSize(defaultSize.toInt());
  }
}
