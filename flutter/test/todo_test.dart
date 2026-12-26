import 'dart:io';

import 'package:branchi/code/code_view.dart';
import 'package:branchi/code/content_search_panel.dart';
import 'package:branchi/repo/repo_controller.dart';
import 'package:branchi/repo/repository_view.dart';
import 'package:branchi/theme/app_theme.dart';
import 'package:branchi/todo/todo_controller.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  late Directory dir;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    dir = Directory.systemTemp.createTempSync('branchi_todo');
    Process.runSync('git', ['init', '-q', dir.path]);
  });
  tearDown(() => dir.deleteSync(recursive: true));

  void write(String name, String text) => File('${dir.path}/$name')
    ..createSync(recursive: true)
    ..writeAsStringSync(text);

  test('finds notes in comments, not the bare words', () async {
    write('.gitignore', 'vendor/\n');
    write('vendor/x.php', '// TODO: not ours\n');
    write('a.php', '''
<?php
// TODO: Cache this
/** @todo Drop the old column */
\$x = 1; // FIXME(sara) - Rounds wrong
/* HACK until the API is fixed */
# XXX
\$todo = Todo::all();
\$s = 'TODO';
// See docs/TODO.md
''');
    write('b.html', '<div>\n  <!-- TODO: سلام 😀 --></div>\n<!-- TODO: x -->');

    final controller = TodoController(dir.path);
    addTearDown(controller.dispose);
    await controller.load();
    expect(controller.error, isNull);
    expect(controller.isTruncated, isFalse);
    expect(
      [
        for (final i in controller.items)
          (i.path, i.line, i.column, i.tag, i.owner, i.text),
      ],
      [
        ('a.php', 2, 3, 'TODO', null, 'Cache this'),
        ('a.php', 3, 5, 'TODO', null, 'Drop the old column'),
        ('a.php', 4, 11, 'FIXME', 'sara', 'Rounds wrong'),
        ('a.php', 5, 3, 'HACK', null, 'until the API is fixed'),
        ('a.php', 6, 2, 'XXX', null, ''),
        ('b.html', 2, 7, 'TODO', null, 'سلام 😀 --></div>'),
        ('b.html', 3, 5, 'TODO', null, 'x'),
      ],
    );

    controller.query = 'SARA';
    expect(controller.matching.single.line, 4);
  });

  testWidgets('filters notes and opens one in the editor', (tester) async {
    write('a.php', '<?php\n// TODO: First\n// FIXME: Second\n');
    write('lib/b.php', '<?php\n// TODO: Third\n');
    tester.view.physicalSize = const Size(1200, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final controller = RepoController(dir.path)..section = RepoSection.todo;

    Future<void> settle() async {
      for (var i = 0; i < 20; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(Colors.blue),
        home: Scaffold(
          body: RepositoryView(path: dir.path, controller: controller),
        ),
      ),
    );
    await settle();
    expect(find.text('First'), findsOneWidget);
    expect(find.text('Third'), findsOneWidget);
    expect(find.text('All  3', findRichText: true), findsOneWidget);

    await tester.tap(find.text('FIXME  1', findRichText: true));
    await tester.pump();
    expect(find.text('First'), findsNothing);
    expect(find.text('Second'), findsOneWidget);

    await tester.tap(find.text('All  3', findRichText: true));
    await tester.enterText(find.byType(TextField), 'lib/');
    await tester.pump();
    expect(find.text('Second'), findsNothing);
    await tester.tap(find.byType(ContentFileHeader));
    await tester.pump();
    expect(find.text('Third'), findsNothing);
    await tester.tap(find.byType(ContentFileHeader));
    await tester.pump();

    await tester.tap(find.text('Third'));
    await settle();
    // re_editor notifies its listeners while it's built, on any file; only
    // debug builds mind.
    expect('${tester.takeException()}', contains('called during build'));
    expect(controller.section, RepoSection.files);
    expect(find.byType(CodeView), findsOneWidget);
    expect(find.textContaining('b.php'), findsWidgets);

    // The filter is still there on the way back.
    controller.section = RepoSection.todo;
    await settle();
    expect(find.text('Third'), findsOneWidget);
    expect(find.text('First'), findsNothing);

    await tester.pumpWidget(const SizedBox());
    controller.dispose();
  });
}
