import 'package:branchi/l10n/app_calendar.dart';
import 'package:branchi/l10n/translations.dart';
import 'package:flutter_test/flutter_test.dart';

Set<String> _placeholders(String text) =>
    RegExp(r'\{\w+\}').allMatches(text).map((m) => m[0]!).toSet();

void main() {
  final english = translations['en']!;

  test('every supported language has a table', () {
    expect(
      supportedLanguages.map((l) => l.code).toSet(),
      translations.keys.toSet(),
    );
  });

  for (final lang in supportedLanguages) {
    test('${lang.code} has every string with its placeholders', () {
      final table = translations[lang.code]!;
      expect(table.keys.toSet(), english.keys.toSet());
      for (final key in english.keys) {
        expect(
          _placeholders(table[key]!),
          _placeholders(english[key]!),
          reason: key,
        );
      }
    });
  }

  test('dates follow each language', () {
    final date = DateTime(2026, 9, 8);
    String format(String code) =>
        AppCalendar(CalendarKind.gregorian, code).formatDate(date);
    expect(format('zh'), '2026年9月8日');
    expect(format('ja'), '2026年9月8日');
    expect(format('pt'), '8 set 2026');
    expect(format('es'), '8 sep 2026');
    expect(format('ru'), '8 сен 2026');

    const zh = AppCalendar(CalendarKind.gregorian, 'zh');
    expect(zh.formatDay(date), '9月8日');
    expect(zh.formatMonthYear(2026, 9), '2026年9月');
    expect(zh.formatMonth(date, withYear: true), '2026年9月');
    const jalali = AppCalendar(CalendarKind.jalali, 'es');
    expect(jalali.formatDate(date), '17 Shahrivar 1405');
  });
}
