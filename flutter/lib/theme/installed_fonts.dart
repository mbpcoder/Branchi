import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:flutter/painting.dart';
import 'package:path/path.dart' as p;

/// Names of the monospaced fonts installed on this computer, sorted. Empty
/// when none are found. Flutter can't list fonts, so this reads the files in
/// the folders where each system keeps them.
Future<List<String>> findMonospacedFonts() async {
  final folders = _fontFolders();
  final families = await Isolate.run(() => monospacedFontsIn(folders));
  // Drawing them tells whether Flutter finds them by that name. It can't when
  // even an unknown font, which gets the system's default, is monospaced.
  if (isMonospaced('Branchi has no such font')) return families;
  return [
    for (final family in families)
      if (isMonospaced(family)) family,
  ];
}

/// Whether narrow and wide letters are drawn equally wide in [family]. When it
/// isn't installed, this tells about [fallback] or the system's default font.
bool isMonospaced(String family, {List<String>? fallback}) {
  final painter = TextPainter(textDirection: TextDirection.ltr);
  double widthOf(String text) {
    painter
      ..text = TextSpan(
        text: text,
        style: TextStyle(
          fontFamily: family,
          fontFamilyFallback: fallback,
          fontSize: 100,
        ),
      )
      ..layout();
    return painter.width;
  }

  final width = widthOf('M');
  final result = ['i', 'W', '.', '0'].every(
    (char) => (widthOf(char) - width).abs() < 0.5,
  );
  painter.dispose();
  return result;
}

List<String> _fontFolders() {
  final env = Platform.environment;
  final home = env['HOME'];
  if (Platform.isWindows) {
    final local = env['LOCALAPPDATA'];
    return [
      p.join(env['WINDIR'] ?? r'C:\Windows', 'Fonts'),
      if (local != null) p.join(local, 'Microsoft', 'Windows', 'Fonts'),
    ];
  }
  if (Platform.isMacOS) {
    return [
      '/System/Library/Fonts',
      '/Library/Fonts',
      if (home != null) p.join(home, 'Library', 'Fonts'),
    ];
  }
  final dataHome =
      env['XDG_DATA_HOME'] ?? (home == null ? null : '$home/.local/share');
  return {
    '/usr/share/fonts',
    '/usr/local/share/fonts',
    for (final dir in (env['XDG_DATA_DIRS'] ?? '').split(':'))
      if (dir.startsWith('/')) p.join(dir, 'fonts'),
    if (dataHome != null) p.join(dataHome, 'fonts'),
    if (home != null) p.join(home, '.fonts'),
  }.toList();
}

/// Names of the fonts in [folders] and below that say they are monospaced.
List<String> monospacedFontsIn(List<String> folders) {
  final families = <String>{};
  for (final folder in folders) {
    final waiting = [Directory(folder)];
    final seen = <String>{};
    while (waiting.isNotEmpty) {
      final List<FileSystemEntity> entries;
      try {
        final dir = waiting.removeLast();
        // Links may lead in a circle.
        if (!seen.add(dir.resolveSymbolicLinksSync())) continue;
        entries = dir.listSync();
      } on FileSystemException {
        continue; // Missing, or not ours to read.
      }
      for (final entry in entries) {
        if (entry is Directory) {
          waiting.add(entry);
        } else if (entry is File &&
            const {'.ttf', '.otf', '.ttc', '.otc'}
                .contains(p.extension(entry.path).toLowerCase())) {
          try {
            families.addAll(monospacedFamilies(entry));
          } on Exception {
            continue; // Not a font we can read.
          } on RangeError {
            continue; // Cut off or damaged.
          }
        }
      }
    }
  }
  return families.toList()
    ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
}

/// Names of the monospaced fonts in a TrueType or OpenType [file], which may
/// hold several.
Set<String> monospacedFamilies(File file) {
  final reader = _FontFile(file.openSync());
  try {
    final header = reader.read(0, 12);
    if (header.getUint32(0) != 0x74746366 /* ttcf */) {
      return {?reader.monospacedFamily(0)};
    }
    final count = header.getUint32(8).clamp(0, 64);
    final offsets = reader.read(12, count * 4);
    return {
      for (var i = 0; i < count; i++)
        ?reader.monospacedFamily(offsets.getUint32(i * 4)),
    };
  } finally {
    reader.file.closeSync();
  }
}

class _FontFile {
  _FontFile(this.file);

  final RandomAccessFile file;

  ByteData read(int offset, int length) {
    file.setPositionSync(offset);
    return ByteData.sublistView(file.readSync(length));
  }

  /// The family of the font at [offset]; null when it isn't monospaced or
  /// has no name.
  String? monospacedFamily(int offset) {
    final tables = <int, (int, int)>{};
    final count = read(offset, 12).getUint16(4);
    final directory = read(offset + 12, count * 16);
    for (var i = 0; i < count; i++) {
      tables[directory.getUint32(i * 16)] = (
        directory.getUint32(i * 16 + 8),
        directory.getUint32(i * 16 + 12),
      );
    }
    if (!_isFixedPitch(tables)) return null;
    final name = tables[0x6e616d65 /* name */];
    if (name == null || name.$2 > 1 << 20) return null;
    final family = _family(read(name.$1, name.$2));
    // Fonts starting with a dot are for the system itself.
    return family == null || family.isEmpty || family.startsWith('.')
        ? null
        : family;
  }

  bool _isFixedPitch(Map<int, (int, int)> tables) {
    final post = tables[0x706f7374 /* post */];
    if (post != null && read(post.$1, 16).getUint32(12) != 0) return true;
    // Some only say so in their PANOSE numbers.
    final os2 = tables[0x4f532f32 /* OS/2 */];
    if (os2 == null) return false;
    final panose = read(os2.$1 + 32, 10);
    return panose.getUint8(0) == 2 && panose.getUint8(3) == 9;
  }

  /// The name shared by all weights (16) when there is one, or else the plain
  /// family name (1); English if possible.
  static String? _family(ByteData table) {
    final count = table.getUint16(2);
    final strings = table.getUint16(4);
    String? best;
    var bestScore = 0;
    for (var i = 0; i < count; i++) {
      final record = 6 + i * 12;
      final platform = table.getUint16(record);
      final language = table.getUint16(record + 4);
      final id = table.getUint16(record + 6);
      if (id != 1 && id != 16) continue;
      // Windows or Unicode names, or old Mac ones.
      final isWide = platform == 3 || platform == 0;
      if (!isWide && (platform != 1 || language != 0)) continue;
      final score = (id == 16 ? 8 : 0) +
          (platform == 3 && language == 0x409 ? 4 : 0) +
          (isWide ? 2 : 1);
      if (score <= bestScore) continue;
      final length = table.getUint16(record + 8);
      final start = strings + table.getUint16(record + 10);
      best = String.fromCharCodes([
        if (isWide)
          for (var j = 0; j + 1 < length; j += 2) table.getUint16(start + j)
        else
          for (var j = 0; j < length; j++) table.getUint8(start + j),
      ]).trim();
      bestScore = score;
    }
    return best;
  }
}
