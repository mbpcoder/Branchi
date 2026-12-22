import 'package:branchi/report/report_controller.dart';
import 'package:branchi/report/report_data.dart';
import 'package:branchi/report/report_view.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('clicking a changed file opens it', (tester) async {
    tester.view.physicalSize = const Size(1400, 3000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    final controller = ReportController('/repo');
    addTearDown(controller.dispose);
    final time = DateTime.now();
    controller.data = ReportData(
      period: controller.period,
      commits: [
        ReportCommit(
          id: 'a' * 40,
          summary: 'Change main',
          author: 'Alice',
          email: 'alice@example.com',
          time: time,
          isMerge: false,
          additions: 2,
          deletions: 1,
          files: const [FileChange('lib/main.dart', 2, 1)],
        ),
      ],
      previousCount: 0,
      authors: const {},
      baseBranch: null,
      branches: const [],
    );

    final opened = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ReportView(
            controller: controller,
            onOpenCommit: (_) {},
            onOpenFile: opened.add,
          ),
        ),
      ),
    );
    await tester.tap(find.text('lib/main.dart'));

    controller.selectAuthor('alice@example.com');
    await tester.pump();
    await tester.tap(find.text('main.dart'));
    expect(opened, ['lib/main.dart', 'lib/main.dart']);
  });
}
