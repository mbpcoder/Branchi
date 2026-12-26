import 'dart:convert';
import 'dart:io';

import 'package:branchi/l10n/app_locale.dart';
import 'package:branchi/repo/commit_list.dart';
import 'package:branchi/repo/interactive_rebase.dart';
import 'package:branchi/repo/repo_controller.dart';
import 'package:branchi/repo/repository_view.dart';
import 'package:branchi/theme/app_theme.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';

/// A real repository with commits "one" to "four", shown in the real screen.
class _Fixture {
  _Fixture(this.tester)
      : root = Directory.systemTemp.createTempSync('branchi_irebase') {
    Directory(repo).createSync();
    git(['init', '-q', '-b', 'main']);
    git(['config', 'user.name', 'Me']);
    git(['config', 'user.email', 'me@example.com']);
    git(['config', 'commit.gpgsign', 'false']);
    git(['config', 'core.autocrlf', 'false']);
    commit('a.txt', 'one\n', 'one');
    commit('b.txt', 'two\n', 'two');
    commit('c.txt', 'three\n', 'three');
    commit('d.txt', 'four\n', 'four');
  }

  final WidgetTester tester;
  final Directory root;
  late final RepoController controller = RepoController(repo);

  String get repo => p.join(root.path, 'work');

  String git(List<String> args) {
    final result = Process.runSync('git', args, workingDirectory: repo);
    if (result.exitCode != 0) fail('git $args: ${result.stderr}');
    return (result.stdout as String).trimRight();
  }

  List<String> get log =>
      git(['log', '--reverse', '--format=%s']).split('\n');

  void write(String name, String text) =>
      File(p.join(repo, name)).writeAsStringSync(text);

  void commit(String name, String text, String message) {
    write(name, text);
    git(['add', name]);
    git(['commit', '-q', '-m', message]);
  }

  Future<void> open({TextDirection direction = TextDirection.ltr}) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(1500, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      controller.dispose();
      root.deleteSync(recursive: true);
    });
    await tester.pumpWidget(MaterialApp(
      theme: AppTheme.light(Colors.blue),
      builder: (_, child) =>
          Directionality(textDirection: direction, child: child!),
      home: Scaffold(body: RepositoryView(path: repo, controller: controller)),
    ));
    for (var i = 0; i < 200; i++) {
      if (find.byType(CommitList).evaluate().isNotEmpty) break;
      await _step(20);
    }
    await settle();
  }

  Future<void> _step(int pump) async {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 20)),
    );
    await tester.pump(Duration(milliseconds: pump));
  }

  Future<void> settle() async {
    for (var i = 0; i < 25; i++) {
      await _step(50);
    }
  }

  Future<void> tap(Finder finder) async {
    await tester.tap(finder);
    await settle();
  }

  Finder inHistory(String summary) => find.descendant(
        of: find.byType(CommitList),
        matching: find.text(summary),
      );

  Finder inDialog(Finder finder) =>
      find.descendant(of: find.byType(AlertDialog), matching: finder);

  Future<void> menu(String commit, String item) async {
    await tester.tap(inHistory(commit), buttons: kSecondaryButton);
    await settle();
    await tap(find.text(item));
  }

  Finder row(String commit) => find.byWidgetPredicate(
        (w) => w.key is ValueKey && (w.key! as ValueKey).value == id(commit),
      );

  String id(String commit) =>
      git(['log', '--format=%H', '--grep=^$commit\$', '-1']);

  /// Picks [action] for [commit] in the dialog.
  Future<void> choose(String commit, String action) async {
    await tap(find.descendant(
      of: row(commit),
      matching: find.byType(DropdownButton<RebaseAction>),
    ));
    await tap(find.textContaining('$action  '));
  }

  bool get canStart => tester
      .widget<FilledButton>(find.widgetWithText(FilledButton, 'Start rebase'))
      .enabled;
}

RebasePlan _plan(List<String> messages, {List<String> pushed = const []}) =>
    RebasePlan.fromJson({
      'branch': 'main',
      'head': messages.last,
      'dirty': false,
      'commits': [
        for (final message in messages)
          {
            'id': message,
            'summary': message,
            'author': 'A',
            'email': 'a@example.com',
            'time': '2026-01-01T00:00:00Z',
            'parent_ids': <String>[],
            'message': message,
            'pushed': pushed.contains(message),
          },
      ],
    });

void main() {
  test('a plan knows what is wrong with it', () {
    final plan = _plan(['a', 'b', 'c'], pushed: ['a']);
    final [a, b, c] = [...plan.steps];
    expect(plan.rewritesPushed, isTrue);
    expect(plan.problem, 'irebase_no_change');
    a.action = RebaseAction.squash;
    expect(plan.problem, 'irebase_first_squash');
    a.action = RebaseAction.drop;
    expect(plan.problem, isNull);
    b.action = RebaseAction.fixup;
    expect(plan.problem, 'irebase_first_squash');
    b.action = c.action = RebaseAction.drop;
    expect(plan.problem, 'irebase_all_dropped');
    a.action = RebaseAction.reword;
    b.action = c.action = RebaseAction.pick;
    expect(plan.problem, 'irebase_no_change');
    a.newMessage = ' ';
    expect(plan.problem, 'irebase_empty_message');
    a.newMessage = 'A';
    expect(plan.problem, isNull);
    a.action = RebaseAction.pick;
    plan.steps
      ..remove(c)
      ..insert(0, c);
    expect(plan.problem, isNull);
  });

  test('the last squash has the combined message', () {
    final plan = _plan(['a', 'b', 'c', 'd', 'e']);
    final [a, b, c, d, e] = plan.steps;
    a
      ..action = RebaseAction.reword
      ..newMessage = 'A';
    b.action = RebaseAction.squash;
    c.action = RebaseAction.drop;
    d.action = RebaseAction.squash;
    e.action = RebaseAction.fixup;
    expect([for (final s in plan.steps) plan.hasMessage(s)],
        [true, false, false, true, false]);
    expect(plan.messageOf(d), 'A\n\nb\n\nd');
    expect(plan.messageOf(e), 'A\n\nb\n\nd');
    // Typed for the first two; "d" still adds its own.
    b.newMessage = 'both';
    expect(plan.messageOf(d), 'both\n\nd');
    final steps = (jsonDecode(plan.toJson()) as Map)['steps'] as List;
    expect([for (final s in steps) (s as Map)['message']],
        ['A', 'both', null, null, null]);
  });

  testWidgets('rewords, combines, drops and reorders', (tester) async {
    final f = _Fixture(tester);
    await f.open();
    await f.menu('two', 'Interactive rebase from here…');
    expect(find.text('Interactive rebase of main'), findsOneWidget);
    expect(f.inDialog(find.text('one')), findsNothing);
    // Newest on top.
    expect(tester.getTopLeft(f.row('four')).dy,
        lessThan(tester.getTopLeft(f.row('two')).dy));
    expect(find.text('Nothing changes yet.'), findsOneWidget);
    expect(f.canStart, isFalse);

    await f.choose('two', 'Fixup');
    expect(f.canStart, isFalse);
    expect(find.textContaining('nothing below it'), findsOneWidget);

    await f.choose('two', 'Reword');
    await tester.enterText(
        find.widgetWithText(TextField, 'New message'), 'II');
    await f.choose('three', 'Squash');
    final combined =
        find.widgetWithText(TextField, 'Message of the combined commit');
    expect(tester.widget<TextField>(combined).controller!.text, 'II\n\nthree');
    await tester.enterText(combined, 'II and III');
    await tester.pump();
    expect(f.canStart, isTrue);

    // "four" to the bottom, below "two".
    final handle = find.descendant(
        of: f.row('four'), matching: find.byIcon(Icons.drag_indicator));
    final drag = await tester.startGesture(tester.getCenter(handle));
    await tester.pump(const Duration(milliseconds: 100));
    for (var i = 0; i < 20; i++) {
      await drag.moveBy(const Offset(0, 15));
      await tester.pump(const Duration(milliseconds: 20));
    }
    await drag.up();
    await f.settle();
    expect(tester.getTopLeft(f.row('four')).dy,
        greaterThan(tester.getTopLeft(f.row('two')).dy));

    await f.tap(find.text('Start rebase'));
    expect(find.byType(AlertDialog), findsNothing);
    expect(f.log, ['one', 'four', 'II and III']);
    expect(f.inHistory('II and III'), findsOneWidget);
    expect(f.git(['status', '--porcelain']), '');
  });

  testWidgets('squashes selected commits', (tester) async {
    final f = _Fixture(tester);
    f.git(['update-ref', 'refs/remotes/origin/main', 'HEAD']);
    await f.open();
    await f.tap(f.inHistory('three'));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await f.tap(f.inHistory('two'));
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await f.menu('three', 'Squash 2 commits…');
    expect(find.textContaining('already pushed'), findsOneWidget);
    expect(find.widgetWithText(TextField, 'two\n\nthree'), findsOneWidget);
    await f.tap(find.text('Start rebase'));
    expect(f.log, ['one', 'two', 'four']);

    // Not for commits with others between them.
    await f.tap(f.inHistory('four'));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await f.tap(f.inHistory('one'));
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.tap(f.inHistory('one'), buttons: kSecondaryButton);
    await f.settle();
    expect(find.text('Interactive rebase from here…'), findsOneWidget);
    expect(find.textContaining('Squash 2'), findsNothing);
  });

  testWidgets('stops to edit a commit, then continues', (tester) async {
    final f = _Fixture(tester);
    await f.open();
    await f.menu('three', 'Interactive rebase from here…');
    await f.choose('three', 'Edit');
    await f.tap(find.text('Start rebase'));
    expect(find.text('Interactive rebase of main · commit 1 of 2'),
        findsOneWidget);
    expect(find.textContaining('Stopped to edit'), findsOneWidget);
    expect(find.text('Skip commit'), findsNothing);
    final summary = find.widgetWithText(TextField, 'three');
    expect(summary, findsOneWidget);

    f.write('c.txt', 'better\n');
    f.git(['add', 'c.txt']);
    await tester.enterText(summary, 'three, better');
    await tester.pump();
    await f.tap(find.text('Continue rebase'));
    expect(f.log, ['one', 'two', 'three, better', 'four']);
    expect(f.git(['show', 'HEAD~1:c.txt']), 'better');
    expect(find.textContaining('Stopped to edit'), findsNothing);
  });

  testWidgets('asks before aborting loses edits', (tester) async {
    final f = _Fixture(tester);
    final before = f.git(['rev-parse', 'HEAD']);
    await f.open();
    await f.menu('three', 'Interactive rebase from here…');
    await f.choose('three', 'Edit');
    await f.tap(find.text('Start rebase'));
    f.write('c.txt', 'better\n');
    f.controller.section = RepoSection.history;
    await f.settle();
    f.controller.section = RepoSection.changes;
    await f.settle();

    await f.tap(find.text('Abort rebase'));
    expect(find.text('Abort the rebase?'), findsOneWidget);
    await f.tap(find.text('Cancel'));
    expect(f.git(['status', '--porcelain']), ' M c.txt');
    await f.tap(find.text('Abort rebase'));
    await f.tap(f.inDialog(find.text('Abort rebase')));
    expect(f.git(['rev-parse', 'main']), before);
    expect(f.git(['rev-parse', '--abbrev-ref', 'HEAD']), 'main');
    expect(f.git(['status', '--porcelain']), '');
    // The form doesn't keep the commit's message.
    expect(find.widgetWithText(TextField, 'three'), findsNothing);
  });

  testWidgets('conflicts are resolved in Changes', (tester) async {
    final f = _Fixture(tester)
      ..commit('a.txt', 'five\n', 'five')
      ..commit('a.txt', 'six\n', 'six');
    await f.open();
    await f.menu('five', 'Interactive rebase from here…');
    await f.choose('five', 'Drop');
    await f.tap(find.text('Start rebase'));
    expect(find.text('Interactive rebase of main · commit 1 of 1'),
        findsOneWidget);
    expect(find.text('Skip commit'), findsOneWidget);
    await f.tap(find.text('Use mine'));
    await f.tap(find.text('Continue rebase'));
    expect(f.log, ['one', 'two', 'three', 'four', 'six']);
    expect(File(p.join(f.repo, 'a.txt')).readAsStringSync(), 'six\n');
  });

  testWidgets('says why it is refused; works right to left', (tester) async {
    final f = _Fixture(tester);
    f.write('a.txt', 'changed\n');
    f.git(['branch', 'side', 'HEAD~1']);
    await f.open(direction: TextDirection.rtl);
    await f.menu('three', 'Interactive rebase from here…');
    expect(find.text(translate('irebase_dirty')), findsOneWidget);
    await f.choose('four', 'Drop');
    expect(f.canStart, isFalse);
    await f.tap(find.text('Cancel'));

    // The branch moves while the dialog is open.
    f.git(['checkout', '-q', 'a.txt']);
    await f.menu('three', 'Interactive rebase from here…');
    await f.choose('three', 'Fixup');
    await f.choose('three', 'Drop');
    f.commit('e.txt', 'five\n', 'five');
    await f.tap(find.text('Start rebase'));
    expect(find.textContaining('has changed since'), findsOneWidget);
    expect(f.log.last, 'five');
    await f.tap(find.text('Cancel'));
    expect(f.inHistory('five'), findsOneWidget);
  });
}
