import 'package:branchi/repo/commit_detail.dart';
import 'package:branchi/repo/models.dart';
import 'package:branchi/theme/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

DiffFileEntry _file(String path, String? patch) => DiffFileEntry(
      path: path,
      status: FileChangeStatus.modified,
      additions: 1,
      deletions: 0,
      patch: patch,
    );

Future<void> _show(
  WidgetTester tester,
  List<DiffFileEntry> files, {
  Future<String> Function(DiffFileEntry file)? loadPatch,
}) {
  String? selected;
  return tester.pumpWidget(MaterialApp(
    theme: AppTheme.light(Colors.blue),
    home: Scaffold(
      body: StatefulBuilder(
        builder: (context, setState) => CommitDetail(
          commits: const [],
          header: const SizedBox(),
          diffFiles: files,
          isLoading: false,
          error: null,
          selectedFilePath: selected,
          filesAsTree: false,
          onSelectFile: (path) => setState(() => selected = path),
          onOpenFile: (_) {},
          loadPatch: loadPatch,
        ),
      ),
    ),
  ));
}

void main() {
  testWidgets('loads a patch left out for its size when its file is opened',
      (tester) async {
    final loaded = <String>[];
    await _show(
      tester,
      [
        _file('a.txt', '+small\n'),
        _file('b.txt', null),
        _file('c.txt', null),
      ],
      loadPatch: (file) async {
        loaded.add(file.path);
        if (file.path == 'c.txt') throw StateError('gone');
        return '+from ${file.path}\n';
      },
    );
    expect(find.text('small'), findsOneWidget);
    expect(loaded, isEmpty);

    await tester.tap(find.text('b.txt'));
    await tester.pumpAndSettle();
    expect(find.text('from b.txt'), findsOneWidget);

    await tester.tap(find.text('c.txt'));
    await tester.pumpAndSettle();
    expect(find.textContaining('gone'), findsOneWidget);

    await tester.tap(find.text('a.txt'));
    await tester.pumpAndSettle();
    expect(find.text('small'), findsOneWidget);
    expect(loaded, ['b.txt', 'c.txt']);
  });

  testWidgets('the end of a long line is not cut off', (tester) async {
    for (final text in ['x' * 400, 'سلام ' * 80, '漢字' * 100]) {
      await tester.pumpWidget(const SizedBox());
      await _show(tester, [_file('a.txt', '+$text\n')]);
      final line = tester.renderObject<RenderBox>(find.text(text));
      expect(
        line.size.width,
        greaterThanOrEqualTo(line.getMaxIntrinsicWidth(double.infinity)),
      );
    }
  });
}
