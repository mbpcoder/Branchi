import 'dart:io';
import 'dart:typed_data';

import 'package:branchi/app.dart';
import 'package:branchi/code/code_editor_panel.dart';
import 'package:branchi/repo/changes/unified_diff_view.dart';
import 'package:branchi/settings/code_font_section.dart';
import 'package:branchi/theme/app_theme.dart';
import 'package:branchi/theme/code_font.dart';
import 'package:branchi/theme/installed_fonts.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:re_editor/re_editor.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The parts of a font file that say what it is called and if it's monospaced.
Uint8List _font(String family, {bool fixed = true, String? typographic}) {
  final names = {1: family, 16: ?typographic};
  final strings = <int>[];
  final records = BytesBuilder();
  void u16(BytesBuilder b, int v) => b.add([v >> 8 & 255, v & 255]);
  void u32(BytesBuilder b, int v) {
    u16(b, v >> 16);
    u16(b, v);
  }

  for (final MapEntry(:key, :value) in names.entries) {
    for (final v in [3, 1, 0x409, key, value.length * 2, strings.length]) {
      u16(records, v);
    }
    strings.addAll([
      for (final unit in value.codeUnits) ...[unit >> 8, unit & 255],
    ]);
  }
  final name = BytesBuilder();
  for (final v in [0, names.length, 6 + 12 * names.length]) {
    u16(name, v);
  }
  name
    ..add(records.takeBytes())
    ..add(strings);
  final post = BytesBuilder()..add(List.filled(12, 0));
  u32(post, fixed ? 1 : 0);

  final file = BytesBuilder();
  u32(file, 0x00010000);
  for (final v in [2, 0, 0, 0]) {
    u16(file, v);
  }
  var offset = 12 + 32;
  for (final (tag, table) in [('name', name), ('post', post)]) {
    file.add(tag.codeUnits);
    u32(file, 0);
    u32(file, offset);
    u32(file, table.length);
    offset += table.length;
  }
  file
    ..add(name.takeBytes())
    ..add(post.takeBytes());
  return file.takeBytes();
}

Future<void> _pumpSettings(
  WidgetTester tester, {
  List<String> fonts = const ['Fira Code', 'Hack'],
}) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: CodeFontSection(findFonts: () async => fonts),
        ),
      ),
    ),
  );
  await tester.pump();
}

void main() {
  void useDefault() {
    CodeFont.family.value = null;
    CodeFont.size.value = 12;
  }

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    useDefault();
  });
  tearDown(useDefault);

  test('is saved and loaded', () async {
    await CodeFont.setFamily(' Fira Code ');
    await CodeFont.setSize(99);
    useDefault();
    await CodeFont.load();
    expect((CodeFont.family.value, CodeFont.size.value), ('Fira Code', 24));
    await CodeFont.reset();
    await CodeFont.load();
    expect(CodeFont.isDefault, isTrue);
  });

  test('is the default when something else is stored', () async {
    for (final broken in <(Object, Object)>[(5, 'x'), ('  ', 500), (true, 1.5)]) {
      SharedPreferences.setMockInitialValues({
        'branchi_code_font': broken.$1,
        'branchi_code_font_size': broken.$2,
      });
      await CodeFont.load();
      expect(CodeFont.isDefault, isTrue, reason: '$broken');
    }
  });

  test('falls back to the default font', () {
    final b = BranchiColors.light();
    expect(b.mono().fontFamily, kMonoFontFamily);
    expect(b.mono().fontFamilyFallback, kMonoFontFallback);
    final chosen = b.copyWith(codeFont: 'Gone').mono();
    expect(chosen.fontFamily, 'Gone');
    expect(chosen.fontFamilyFallback, [kMonoFontFamily, ...kMonoFontFallback]);
  });

  test('monospaced fonts are found in folders', () {
    final dir = Directory.systemTemp.createTempSync('branchi_fonts');
    addTearDown(() => dir.deleteSync(recursive: true));
    void write(String path, List<int> bytes) =>
        File(p.join(dir.path, path))
          ..createSync(recursive: true)
          ..writeAsBytesSync(bytes);
    write('hack.ttf', _font('Hack'));
    write('sub/deep/JB-Thin.OTF',
        _font('JetBrains Mono Thin', typographic: 'JetBrains Mono'));
    write('sub/JB.ttf', _font('JetBrains Mono'));
    write('arial.ttf', _font('Arial', fixed: false));
    write('system.ttf', _font('.Hidden Mono'));
    write('cut.ttf', _font('Cut').sublist(0, 60));
    write('empty.ttf', const []);
    write('noise.ttc', List.filled(500, 255));
    write('notes.txt', _font('Text'));
    // Several fonts in one file.
    final menlo = _font('Menlo');
    final collection = ByteData(20)
      ..setUint32(0, 0x74746366)
      ..setUint32(8, 1)
      ..setUint32(12, 20);
    final moved = ByteData.sublistView(Uint8List.fromList(menlo));
    for (final record in [12, 28]) {
      moved.setUint32(record + 8, moved.getUint32(record + 8) + 20);
    }
    write('menlo.ttc', [
      ...collection.buffer.asUint8List(),
      ...moved.buffer.asUint8List(),
    ]);
    if (!Platform.isWindows) Link(p.join(dir.path, 'loop')).createSync('.');

    expect(
      monospacedFontsIn([dir.path, p.join(dir.path, 'missing')]),
      ['Hack', 'JetBrains Mono', 'Menlo'],
    );
  });

  testWidgets('is chosen in Settings, with a preview', (tester) async {
    await _pumpSettings(tester);
    Text preview() => tester.widget<Text>(find.text('  }'));
    expect(preview().style!.fontFamily, kMonoFontFamily);
    expect(find.text('Reset'), findsNothing);

    await tester.tap(find.text('Default'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Hack').last);
    await tester.pumpAndSettle();
    expect(CodeFont.family.value, 'Hack');
    expect(preview().style!.fontFamily, 'Hack');

    await tester.tap(find.byTooltip('Larger'));
    await tester.pumpAndSettle();
    expect(find.text('13'), findsOneWidget);
    expect(preview().style!.fontSize, 13);

    await tester.tap(find.text('Reset'));
    await tester.pumpAndSettle();
    expect(CodeFont.isDefault, isTrue);
    expect(preview().style!.fontSize, 12);
  });

  testWidgets('a chosen font that is gone stays listed', (tester) async {
    CodeFont.family.value = 'Gone';
    await _pumpSettings(tester);
    expect(find.text('Gone (not installed)'), findsOneWidget);
  });

  testWidgets('is typed in where fonts cannot be listed', (tester) async {
    await _pumpSettings(tester, fonts: const []);
    await tester.enterText(find.byType(TextField), 'Hack');
    await tester.pump();
    expect(CodeFont.family.value, 'Hack');
    await tester.tap(find.text('Reset'));
    await tester.pump();
    expect(CodeFont.family.value, isNull);
    expect(find.text('Hack'), findsNothing);
  });

  testWidgets('applies at once in the whole app', (tester) async {
    await tester.pumpWidget(const BranchiApp());
    await tester.pump(const Duration(seconds: 1));
    late BranchiColors b;
    showDialog<void>(
      context: navigatorKey.currentContext!,
      builder: (context) {
        b = context.branchi;
        return const SizedBox();
      },
    );
    await tester.pump(const Duration(seconds: 1));
    expect((b.codeFont, b.codeFontSize), (null, 12));
    await CodeFont.setFamily('Hack');
    await CodeFont.setSize(16);
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    expect((b.codeFont, b.codeFontSize, b.editorFontSize), ('Hack', 16, 17));
  });

  testWidgets('the editor uses it, with room for the line numbers',
      (tester) async {
    final dir = Directory.systemTemp.createTempSync('branchi_editor');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File(p.join(dir.path, 'a.txt'))
      ..writeAsStringSync('line\n' * 12000);
    Future<void> show() => tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.light(Colors.blue),
            home: Scaffold(body: CodeEditorPanel(initialFilePath: file.path)),
          ),
        );
    CodeEditorStyle style() =>
        tester.widget<CodeEditor>(find.byType(CodeEditor)).style!;
    await tester.runAsync(() async {
      await show();
      while (find.byType(CodeEditor).evaluate().isEmpty) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await tester.pump();
      }
    });
    await tester.pump();
    // re_editor notifies its listeners while it is first built, which debug
    // builds complain about; not what this is about.
    tester.takeException();
    expect((style().fontFamily, style().fontSize), (kMonoFontFamily, 13));

    CodeFont.family.value = 'Hack';
    CodeFont.size.value = 24;
    await show();
    await tester.pump(const Duration(seconds: 1));
    expect(tester.takeException(), isNull);
    expect((style().fontFamily, style().fontSize), ('Hack', 25));
    // Every character of the test font is as wide as it is high.
    expect(
      tester.getSize(find.byType(DefaultCodeLineNumber)).width,
      greaterThanOrEqualTo(5 * 25),
    );
    await tester.pumpWidget(const SizedBox());
  });

  group('diffs', () {
    final diff = ParsedDiff.parse([
      '@@ -99990,3 +99990,3 @@ class Shop',
      ' same',
      '-${'old words ' * 12}',
      '+${'WWW @@@ %%% ' * 12}',
      ' end',
    ].join('\n'));

    Future<void> show(WidgetTester tester) => tester.pumpWidget(
          MaterialApp(
            theme: AppTheme.light(Colors.blue),
            home: Scaffold(body: UnifiedDiffView(diff: diff)),
          ),
        );

    for (final size in [10, 12, 24]) {
      testWidgets('fit their rows at $size', (tester) async {
        CodeFont.size.value = size;
        await show(tester);
        expect(tester.takeException(), isNull);
        double top(String text) => tester.getTopLeft(find.text(text)).dy;
        // One line apart: context, removed, added, context.
        expect(top('end') - top('same'), 3 * (size * 22 / 12).ceil());
        // The numbers and signs fit beside the code.
        final number = tester.getRect(find.text('99990').first);
        final code = tester.getRect(find.text('same'));
        expect(number.right, lessThan(code.left));
        final painted = tester
            .renderObject<RenderBox>(find.text('99990').first)
            .getMaxIntrinsicWidth(double.infinity);
        expect(number.width, greaterThanOrEqualTo(painted));
      });
    }
  });
}
