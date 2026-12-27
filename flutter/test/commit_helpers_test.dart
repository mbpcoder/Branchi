import 'package:branchi/l10n/app_locale.dart';
import 'package:branchi/repo/changes/commit_helpers.dart';
import 'package:branchi/repo/changes/commit_message.dart';
import 'package:branchi/repo/changes/commit_selection.dart';
import 'package:branchi/repo/commit_actions.dart';
import 'package:branchi/repo/merge.dart';
import 'package:branchi/repo/models.dart';
import 'package:branchi/repo/working_changes_panel.dart';
import 'package:branchi/theme/app_theme.dart';
import 'package:branchi/zoom/interface_zoom.dart';
import 'package:branchi/zoom/zoom_binding.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

/// The app's [ZoomBinding] on the test binding.
class _TestBinding extends AutomatedTestWidgetsFlutterBinding
    with ZoomBinding {}

const _status = [
  StatusEntry(
    path: 'a.txt',
    staged: FileChangeStatus.modified,
    unstaged: null,
  ),
];
const _saraLine = 'Co-authored-by: Sara Lind <sara@example.com>';
const _aliLine = 'Co-authored-by: Ali <ali@example.com>';

Future<CommitSuggestions> _suggestions() async => CommitSuggestions(
      people: [
        CoAuthor('Sara Lind', 'sara@example.com'),
        CoAuthor('Ali', 'ali@example.com'),
        for (var i = 0; i < 3000; i++) CoAuthor('P $i', 'p$i@example.com'),
      ],
      scopes: const ['core', 'ui', 'a-very-long-scope-name-of-a-package'],
    );

LastCommit _last(String message) =>
    LastCommit(id: '1', message: message, pushed: false, canUndo: true);

/// The messages committed or amended with.
late List<String> _messages;

Future<void> _show(
  WidgetTester tester, {
  Size size = const Size(1200, 900),
  LastCommit? last,
  CommitDraft? draft,
  MergeState? merge,
  LoadCommitSuggestions load = _suggestions,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  _messages = [];
  Future<bool> commit(String message) async {
    _messages.add(message);
    return true;
  }

  await tester.pumpWidget(
    MaterialApp(
      theme: AppTheme.light(kDefaultAccent),
      builder: (context, child) => Directionality(
        textDirection: AppLocale.isRtl ? TextDirection.rtl : TextDirection.ltr,
        // The test font is about twice as wide as a real one.
        child: MediaQuery.withClampedTextScaling(
          maxScaleFactor: 0.6,
          child: child!,
        ),
      ),
      home: Scaffold(
        body: WorkingChangesDetail(
          status: _status,
          isLoading: false,
          error: null,
          canPush: true,
          branchName: 'main',
          onStage: (_) {},
          onUnstage: (_) {},
          onRevert: (_) {},
          onDiscard: (_) async {},
          onCommit: (message, _) => commit(message),
          onCommitAndPush: (message, _) => commit(message),
          onAmend: (_, message, _) => commit(message),
          onOpenFile: (_) {},
          onRefresh: () {},
          selection: CommitSelection(),
          asTree: false,
          onAsTreeChanged: (_) {},
          showIgnored: false,
          onShowIgnoredChanged: (_) {},
          ignored: const [],
          loadIgnoredFolder: (_) async => const [],
          lastCommit: last,
          draft: draft,
          mergeState: merge,
          loadCommitSuggestions: load,
        ),
      ),
    ),
  );
}

TextEditingController _field(WidgetTester tester, int index) => tester
    .widgetList<TextField>(find.descendant(
      of: find.byType(WorkingChangesDetail),
      matching: find.byType(TextField),
    ))
    .elementAt(index)
    .controller!;

String _summary(WidgetTester tester) => _field(tester, 0).text;
String _description(WidgetTester tester) => _field(tester, 1).text;

Future<void> _open(WidgetTester tester, Type button) async {
  await tester.tap(find.byType(button));
  await tester.pumpAndSettle();
}

Future<void> _escape(WidgetTester tester) async {
  await tester.sendKeyEvent(LogicalKeyboardKey.escape);
  await tester.pumpAndSettle();
}

Future<void> _commit(WidgetTester tester, String label) async {
  // "Amend last commit" is on the tick box above the button too.
  await tester.ensureVisible(find.text(label).last);
  await tester.tap(find.text(label).last);
  await tester.pumpAndSettle();
}

void main() {
  _TestBinding();
  tearDown(() {
    InterfaceZoom.percent.value = 100;
    AppLocale.languageCode.value = 'en';
  });

  testWidgets('the type picker edits the summary and gives the cursor back',
      (tester) async {
    await _show(tester);
    await tester.enterText(find.byType(TextField).first, 'Add it');
    _field(tester, 0).selection = const TextSelection.collapsed(offset: 3);
    await _open(tester, CommitTypeButton);
    // A scope alone is no prefix yet.
    await tester.tap(find.text('ui'));
    await tester.pump();
    expect(_summary(tester), 'Add it');
    await tester.tap(find.text('feat'));
    await tester.pump();
    expect(_summary(tester), 'feat(ui): Add it');
    await tester.ensureVisible(find.text('Breaking change (!)'));
    await tester.tap(find.text('Breaking change (!)'));
    await tester.pump();
    expect(_summary(tester), 'feat(ui)!: Add it');
    await _escape(tester);

    // Nothing is selected that the next key would replace.
    expect(tester.testTextInput.isVisible, isTrue);
    expect(_field(tester, 0).selection,
        const TextSelection.collapsed(offset: 14));
    await _commit(tester, 'Commit 1 file to main');
    expect(_messages, ['feat(ui)!: Add it']);
    expect(find.text('Type'), findsOneWidget);
  }, variant: const TargetPlatformVariant(
      {TargetPlatform.linux, TargetPlatform.macOS, TargetPlatform.windows}));

  testWidgets('the type picker knows a prefix typed by hand', (tester) async {
    await _show(tester);
    await tester.enterText(find.byType(TextField).first, 'Fix(api)!: x');
    await tester.pump();
    expect(find.text('fix(api)!'), findsOneWidget);
    await _open(tester, CommitTypeButton);
    // Only looking changes nothing.
    await _escape(tester);
    expect(_summary(tester), 'Fix(api)!: x');

    await _open(tester, CommitTypeButton);
    expect(tester.widget<Checkbox>(find.byType(Checkbox).last).value, isTrue);
    await tester.enterText(find.byType(TextField).last, 'c(o)re');
    await tester.pump();
    expect(_summary(tester), 'fix(core)!: x');
    await tester.ensureVisible(find.text('Remove type'));
    await tester.tap(find.text('Remove type'));
    await tester.pumpAndSettle();
    expect(_summary(tester), 'x');
    expect(find.text('Remove type'), findsNothing);
  });

  testWidgets('co-authors are searched, typed and taken out', (tester) async {
    await _show(tester);
    await tester.enterText(find.byType(TextField).first, 'S');
    await tester.enterText(
      find.byType(TextField).last,
      'Why.\n\nSigned-off-by: Me <me@example.com>',
    );
    await _open(tester, CoAuthorsButton);
    await tester.tap(find.text('Sara Lind'));
    await tester.enterText(find.byType(TextField).last, 'ALI@');
    await tester.pump();
    expect(find.text('Sara Lind'), findsNothing);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    await tester.enterText(find.byType(TextField).last, 'Eve <eve@x.org>');
    await tester.pump();
    await tester.tap(find.text('eve@x.org'));
    await tester.pump();
    await tester.tap(find.text('Ali'));
    await _escape(tester);
    expect(find.text('Co-authors (2)'), findsOneWidget);
    await _commit(tester, 'Commit 1 file to main');
    expect(_messages.single,
        'S\n\nWhy.\n\nSigned-off-by: Me <me@example.com>\n$_saraLine\n'
        'Co-authored-by: Eve <eve@x.org>');
    expect(find.text('Co-authors'), findsOneWidget);
  });

  testWidgets('someone can be typed when loading fails', (tester) async {
    await _show(tester, load: () async => throw StateError('broken'));
    await _open(tester, CoAuthorsButton);
    expect(find.textContaining('broken'), findsOneWidget);
    await tester.enterText(find.byType(TextField).last, 'Eve <eve@x.org>');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pump();
    expect(_description(tester).trim(), 'Co-authored-by: Eve <eve@x.org>');
  });

  group('amending', () {
    testWidgets('shows the co-authors and keeps them', (tester) async {
      await _show(tester, last: _last('Old\n\nWhy.\n\n$_saraLine'));
      await tester.tap(find.text('Amend last commit'));
      await tester.pump();
      expect(find.text('Co-authors (1)'), findsOneWidget);
      await _open(tester, CoAuthorsButton);
      await tester.tap(find.text('Ali'));
      await _escape(tester);
      await _commit(tester, 'Amend last commit');
      expect(_messages.single, 'Old\n\nWhy.\n\n$_saraLine\n$_aliLine');
    });

    testWidgets('keeps them under a message written before', (tester) async {
      await _show(tester, last: _last('Old\n\n$_saraLine'));
      await tester.enterText(find.byType(TextField).first, 'New');
      await tester.enterText(find.byType(TextField).last, 'Mine');
      await tester.tap(find.text('Amend last commit'));
      await tester.pump();
      expect(_summary(tester), 'New');
      expect(_description(tester), 'Mine\n\n$_saraLine');
      await tester.tap(find.text('Amend last commit').first);
      await tester.pump();
      expect(_description(tester), 'Mine');
    });

    testWidgets('adds the ones picked before to the commit', (tester) async {
      await _show(tester, last: _last('Old\n\nWhy.\n\n$_saraLine'));
      await _open(tester, CoAuthorsButton);
      await tester.tap(find.text('Ali'));
      await _escape(tester);
      await tester.tap(find.text('Amend last commit'));
      await tester.pump();
      expect(_summary(tester), 'Old');
      expect(_description(tester), 'Why.\n\n$_saraLine\n$_aliLine');
    });
  });

  testWidgets('drafts and merge messages show theirs', (tester) async {
    await _show(tester,
        draft: CommitDraft()..message = 'fix: Undone\n\n$_saraLine');
    await tester.pump();
    expect(find.text('fix'), findsOneWidget);
    expect(find.text('Co-authors (1)'), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await _show(tester,
        merge: MergeState.fromJson(const {
          'kind': 'rebase',
          'message': 'S\n\n$_saraLine\n$_aliLine',
          'conflicts': <String>[],
        }));
    await tester.pump();
    expect(find.text('Co-authors (2)'), findsOneWidget);
  });

  testWidgets('fits at 200 % and right to left', (tester) async {
    for (final language in ['en', 'fa', 'ru']) {
      for (final size in const [Size(1600, 1200), Size(1600, 700)]) {
        await tester.pumpWidget(const SizedBox());
        AppLocale.languageCode.value = language;
        InterfaceZoom.percent.value = 200;
        await _show(tester, size: size);
        await tester.enterText(find.byType(TextField).first,
            'refactor(a-very-long-scope-name-of-a-package-that-has-no-end)!: x');
        await tester.pumpAndSettle();
        final window = Offset.zero & (size / 2);
        for (final button in [CommitTypeButton, CoAuthorsButton]) {
          await tester.ensureVisible(find.byType(button));
          await tester.pumpAndSettle();
          await _open(tester, button);
          final popover = tester.getRect(find
              .ancestor(
                of: find.byType(TextField).last,
                matching: find.byType(Material),
              )
              .first);
          expect(window.contains(popover.topLeft), isTrue, reason: '$popover');
          expect(window.contains(popover.bottomRight), isTrue);
          await _escape(tester);
        }
      }
    }
  });
}
