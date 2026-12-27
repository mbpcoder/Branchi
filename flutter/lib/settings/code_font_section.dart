import 'dart:async';

import 'package:flutter/material.dart';

import '../l10n/app_locale.dart';
import '../logs/file_logger.dart';
import '../theme/app_theme.dart';
import '../theme/code_font.dart';
import '../theme/installed_fonts.dart';
import 'settings_widgets.dart';

/// Font and size of code ([CodeFont]), with a preview.
class CodeFontSection extends StatefulWidget {
  const CodeFontSection({super.key, this.findFonts = findMonospacedFonts});

  /// Lists the fonts to choose from; replaced in tests.
  final Future<List<String>> Function() findFonts;

  @override
  State<CodeFontSection> createState() => _CodeFontSectionState();
}

class _CodeFontSectionState extends State<CodeFontSection> {
  /// Null until they are found; empty when that isn't possible here.
  List<String>? _fonts;
  final _name = TextEditingController(text: CodeFont.family.value);

  @override
  void initState() {
    super.initState();
    unawaited(_findFonts());
  }

  Future<void> _findFonts() async {
    var fonts = const <String>[];
    try {
      fonts = await widget.findFonts();
    } catch (e, stack) {
      FileLogger.log('Listing fonts failed: $e', stackTrace: stack);
    }
    if (mounted) setState(() => _fonts = fonts);
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  void _reset() {
    _name.clear();
    unawaited(CodeFont.reset());
  }

  @override
  Widget build(BuildContext context) {
    final b = context.branchi;
    Widget row(String title, String hint, Widget child) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 12),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(title),
                    const SizedBox(height: 2),
                    Text(hint, style: TextStyle(fontSize: 12, color: b.muted)),
                  ],
                ),
              ),
              const SizedBox(width: 16),
              child,
            ],
          ),
        );
    return ListenableBuilder(
      listenable: CodeFont.changes,
      builder: (context, _) => SettingsGroup(
        label: translate('code_font'),
        trailing: CodeFont.isDefault
            ? null
            : TextButton(
                onPressed: _reset,
                child: Text(translate('zoom_reset_button')),
              ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            HairlineList(
              children: [
                row(
                  translate('code_font_family'),
                  translate('code_font_family_hint'),
                  _fonts?.isEmpty ?? false ? _nameField() : _dropdown(b),
                ),
                row(
                  translate('code_font_size'),
                  translate('code_font_size_hint'),
                  _sizeStepper(),
                ),
              ],
            ),
            const SizedBox(height: 16),
            _preview(context),
          ],
        ),
      ),
    );
  }

  Widget _dropdown(BranchiColors b) {
    final fonts = _fonts;
    final chosen = CodeFont.family.value;
    final isMissing =
        chosen != null && fonts != null && !fonts.contains(chosen);
    return Container(
      height: 32,
      constraints: const BoxConstraints(maxWidth: 240),
      padding: const EdgeInsets.symmetric(horizontal: 10),
      decoration: BoxDecoration(
        border: Border.fromBorderSide(b.hairline),
        borderRadius: BorderRadius.circular(6),
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<String?>(
          value: chosen,
          isDense: true,
          isExpanded: true,
          focusColor: Colors.transparent,
          dropdownColor: b.bg,
          borderRadius: BorderRadius.circular(8),
          icon: Icon(Icons.keyboard_arrow_down, size: 14, color: b.muted),
          style: TextStyle(fontSize: 13, color: b.fg),
          items: [
            DropdownMenuItem(child: Text(translate('code_font_default'))),
            for (final font in {?chosen, ...?fonts})
              DropdownMenuItem(
                value: font,
                child: Text(
                  isMissing && font == chosen
                      ? translate('code_font_missing')
                          .replaceAll('{font}', font)
                      : font,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontFamily: font,
                    fontFamilyFallback: kUiFontFallback,
                  ),
                ),
              ),
          ],
          onChanged: (font) => unawaited(CodeFont.setFamily(font)),
        ),
      ),
    );
  }

  /// Where the fonts can't be listed. The preview shows whether it's right.
  Widget _nameField() => SizedBox(
        width: 240,
        child: TextField(
          controller: _name,
          decoration: InputDecoration(hintText: translate('code_font_name')),
          onChanged: (name) => unawaited(CodeFont.setFamily(name)),
        ),
      );

  Widget _sizeStepper() {
    final size = CodeFont.size.value;
    Widget button(String tooltip, IconData icon, int to) => IconButton(
          tooltip: translate(tooltip),
          onPressed: to < CodeFont.minSize || to > CodeFont.maxSize
              ? null
              : () => unawaited(CodeFont.setSize(to)),
          icon: Icon(icon, size: 16),
        );
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        button('code_font_smaller', Icons.text_decrease, size - 1),
        SizedBox(width: 32, child: Text('$size', textAlign: TextAlign.center)),
        button('code_font_larger', Icons.text_increase, size + 1),
      ],
    );
  }

  static const _previewLines = [
    (' ', 'fn main() {'),
    ('−', '    let total = 0O1lI;'),
    ('+', '    let total: u32 = sum(&[1, 2]);'),
    ('+', '    assert!(total != 0 && total >= 3);'),
    (' ', '}'),
  ];

  /// Some lines of a diff in the chosen font.
  Widget _preview(BuildContext context) {
    // Not from the theme, which may be about to change.
    final b = context.branchi.withCodeFont();
    final style = b.mono(fontSize: b.codeFontSize, height: 22 / 12);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          clipBehavior: Clip.antiAlias,
          decoration: BoxDecoration(
            border: Border.fromBorderSide(b.hairline),
            borderRadius: BorderRadius.circular(8),
          ),
          child: Directionality(
            textDirection: TextDirection.ltr,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final (sign, code) in _previewLines)
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    color: switch (sign) {
                      '+' => b.addBg,
                      '−' => b.delBg,
                      _ => null,
                    },
                    child: Text(
                      '$sign $code',
                      maxLines: 1,
                      softWrap: false,
                      style: style.copyWith(
                        color: switch (sign) {
                          '+' => b.add,
                          '−' => b.del,
                          _ => b.fg,
                        },
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
        if (b.codeFont != null &&
            !isMonospaced(b.monoFontFamily, fallback: b.monoFontFallback)) ...[
          const SizedBox(height: 8),
          Text(
            translate('code_font_not_monospaced'),
            style: TextStyle(fontSize: 12, color: b.muted),
          ),
        ],
      ],
    );
  }
}
