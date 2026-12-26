import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:branchi/repo/changes/image_diff_view.dart';
import 'package:branchi/repo/commit_list.dart';
import 'package:branchi/repo/image_diff.dart';
import 'package:branchi/repo/repo_controller.dart';
import 'package:branchi/repo/repository_view.dart';
import 'package:branchi/theme/app_theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Lets decoding and native calls (run in isolates) finish, then rebuilds.
Future<void> settle(WidgetTester tester) async {
  for (var i = 0; i < 5; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump(const Duration(milliseconds: 100));
  }
}

Future<Uint8List> _png(WidgetTester tester, int width, int height) async {
  final bytes = await tester.runAsync(() async {
    final recorder = ui.PictureRecorder();
    Canvas(recorder).drawCircle(
      Offset(width / 2, height / 2),
      height / 2,
      Paint()..color = Colors.red,
    );
    final image = await recorder.endRecording().toImage(width, height);
    return image.toByteData(format: ui.ImageByteFormat.png);
  });
  return bytes!.buffer.asUint8List();
}

ImageSide _side(List<int> bytes) => ImageSide(
      ImageSideKind.content,
      size: bytes.length,
      bytes: Uint8List.fromList(bytes),
    );

const _svg = '<svg xmlns="http://www.w3.org/2000/svg" width="24" height="16">'
    '<rect width="24" height="16" fill="red"/></svg>';

void main() {
  Future<void> pump(
    WidgetTester tester,
    ImageDiff diff, {
    String path = 'a.png',
    Size size = const Size(1000, 700),
    TextDirection direction = TextDirection.ltr,
    int revision = 0,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.dark(kDefaultAccent),
        home: Directionality(
          textDirection: direction,
          child: Scaffold(
            body: FileDiffView(
              key: ValueKey(path),
              path: path,
              revision: revision,
              loadImages: () async => diff,
              text: const Text('the text diff'),
            ),
          ),
        ),
      ),
    );
    await settle(tester);
  }

  Finder pictures() => find.byType(Image);

  testWidgets('shows both pictures with their sizes', (tester) async {
    final before = await _png(tester, 200, 100);
    final after = await _png(tester, 240, 90);
    await pump(tester, ImageDiff(before: _side(before), after: _side(after)));

    expect(find.text('the text diff'), findsNothing);
    expect(find.text('Before'), findsOneWidget);
    expect(find.text('After'), findsOneWidget);
    expect(find.textContaining('200 × 100 · '), findsOneWidget);
    expect(find.textContaining('240 × 90 · '), findsOneWidget);
    expect(find.textContaining('(+40 × −10'), findsOneWidget);
    // Small pictures aren't enlarged.
    expect(tester.getSize(pictures().first), const Size(200, 100));
    expect(tester.getCenter(pictures().first).dx,
        lessThan(tester.getCenter(pictures().last).dx));

    // Stacked where it's narrow, and shrunk to fit.
    await pump(
      tester,
      ImageDiff(before: _side(before), after: _side(after)),
      size: const Size(150, 300),
    );
    expect(tester.takeException(), isNull);
    expect(tester.getSize(pictures().first).width, lessThanOrEqualTo(150));
    expect(tester.getTopLeft(pictures().first).dy,
        lessThan(tester.getTopLeft(pictures().last).dy));
  });

  for (final direction in TextDirection.values) {
    testWidgets('swipe, ${direction.name}', (tester) async {
      final rtl = direction == TextDirection.rtl;
      final diff = ImageDiff(
        before: _side(await _png(tester, 400, 200)),
        after: _side(await _png(tester, 400, 200)),
      );
      await pump(tester, diff, direction: direction);
      expect(
        tester.getCenter(pictures().first).dx <
            tester.getCenter(pictures().last).dx,
        !rtl,
      );
      await tester.tap(find.text('Swipe'));
      await settle(tester);

      final area = tester.getRect(pictures().first);
      expect(area.size, const Size(400, 200));
      Rect clip(int index) {
        final clips = find.ancestor(
          of: pictures().at(index),
          matching: find.byWidgetPredicate(
            (w) => w is ClipRect && w.clipper != null,
          ),
        );
        return tester.widget<ClipRect>(clips.first).clipper!.getClip(area.size);
      }

      expect(clip(0).left, rtl ? 200 : 0);
      expect(clip(1).left, rtl ? 0 : 200);
      await tester.tapAt(area.topLeft + const Offset(100, 50));
      await tester.pump(const Duration(seconds: 1));
      expect(clip(0).width, rtl ? 300 : 100);
      // Not past the edge.
      await tester.dragFrom(
          area.topLeft + const Offset(100, 50), const Offset(-300, 0));
      await tester.pump(const Duration(seconds: 1));
      expect(clip(0).width, rtl ? 400 : 0);
      expect(tester.takeException(), isNull);

      await tester.tap(find.text('Side by side'));
      await tester.pump();
    });
  }

  testWidgets('onion skin fades to the new picture', (tester) async {
    final diff = ImageDiff(
      before: _side(await _png(tester, 40, 40)),
      after: _side(await _png(tester, 40, 40)),
    );
    await pump(tester, diff);
    await tester.tap(find.text('Onion skin'));
    await settle(tester);
    double opacity() => tester
        .widget<Opacity>(
          find.ancestor(of: pictures().last, matching: find.byType(Opacity)),
        )
        .opacity;
    expect(opacity(), 0.5);
    expect(pictures(), findsNWidgets(2));
    await tester.drag(find.byType(Slider), const Offset(300, 0));
    await tester.pump();
    expect(opacity(), 1);
    expect(pictures(), findsOneWidget);

    // Also for the next file.
    await pump(tester, diff, path: 'b.png');
    expect(find.byType(Slider), findsOneWidget);
    await tester.tap(find.text('Side by side'));
    await tester.pump();
  });

  testWidgets('an added or deleted image is shown alone', (tester) async {
    final side = _side(await _png(tester, 40, 40));
    await pump(tester, ImageDiff(before: ImageSide.absent, after: side));
    expect(find.text('Added'), findsOneWidget);
    expect(pictures(), findsOneWidget);
    expect(find.text('Swipe'), findsNothing);

    await pump(
      tester,
      ImageDiff(before: side, after: ImageSide.absent),
      revision: 1,
    );
    expect(find.text('Deleted'), findsOneWidget);
    expect(find.text('Added'), findsNothing);
  });

  testWidgets('says why a picture is missing', (tester) async {
    await pump(
      tester,
      ImageDiff(
        before: const ImageSide(ImageSideKind.lfs, size: 2048),
        after: _side(utf8.encode('not an image')),
      ),
    );
    expect(find.textContaining('Git LFS'), findsOneWidget);
    expect(find.text('This image can’t be shown'), findsOneWidget);
    expect(find.text('Swipe'), findsNothing);

    // A good header with nothing behind it.
    final png = await _png(tester, 40, 40);
    await pump(
      tester,
      ImageDiff(
        before: const ImageSide(ImageSideKind.tooLarge, size: 30 << 20),
        after: _side(png.sublist(0, 45)),
      ),
      revision: 1,
    );
    expect(find.text('Too large to show'), findsOneWidget);
    expect(find.text('30.0 MB'), findsOneWidget);
    expect(find.text('This image can’t be shown'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('an svg starts as text', (tester) async {
    final side = _side(utf8.encode(_svg));
    await pump(tester, ImageDiff(before: side, after: side), path: 'a.svg');
    expect(find.text('the text diff'), findsOneWidget);
    await tester.tap(find.text('Image'));
    await settle(tester);
    expect(find.text('the text diff'), findsNothing);
    expect(find.textContaining('24 × 16 · '), findsNWidgets(2));
    await tester.tap(find.text('Text'));
    await tester.pump();
    expect(find.text('the text diff'), findsOneWidget);
  });

  testWidgets('other files keep their text diff', (tester) async {
    const none = ImageDiff(before: ImageSide.absent, after: ImageSide.absent);
    await pump(tester, none, path: 'a.txt');
    expect(find.text('the text diff'), findsOneWidget);
    expect(find.text('Image'), findsNothing);
  });

  testWidgets('in changes, commits, file history and stashes', (tester) async {
    final small = await _png(tester, 20, 10);
    final large = await _png(tester, 40, 30);
    final dir = Directory.systemTemp.createTempSync('branchi_image_diff');
    addTearDown(() => dir.deleteSync(recursive: true));
    void git(List<String> args) {
      final result = Process.runSync('git', [
        ...['-C', dir.path, '-c', 'user.name=Sara'],
        ...['-c', 'user.email=sara@example.com', ...args],
      ]);
      expect(result.exitCode, 0, reason: '${result.stderr}');
    }

    void write(String file, List<int> bytes) =>
        File('${dir.path}/$file').writeAsBytesSync(bytes);

    git(['init']);
    write('old.png', small);
    git(['add', '-A']);
    git(['commit', '-m', 'Add it']);
    git(['mv', 'old.png', 'new.png']);
    git(['commit', '-m', 'Rename it']);
    write('new.png', large);
    git(['stash']);
    write('new.png', large);

    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(1500, 900);
    // The test font is wider than a real one.
    tester.platformDispatcher.textScaleFactorTestValue = 0.7;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final controller = RepoController(dir.path);
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      controller.dispose();
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(Colors.blue),
        home: Scaffold(
          body: RepositoryView(path: dir.path, controller: controller),
        ),
      ),
    );
    await settle(tester);

    controller.section = RepoSection.changes;
    await settle(tester);
    expect(find.textContaining('20 × 10 · '), findsOneWidget);
    expect(find.textContaining('40 × 30 · '), findsOneWidget);

    // Follows the file.
    write('new.png', small);
    git(['add', '-A']);
    write('new.png', large.sublist(0, 20));
    controller.refresh();
    await settle(tester);
    expect(find.text('This image can’t be shown'), findsOneWidget);

    await tester.tap(find.textContaining('Stashes'));
    await settle(tester);
    expect(find.textContaining('20 × 10 · '), findsOneWidget);
    expect(find.textContaining('40 × 30 · '), findsOneWidget);

    controller.section = RepoSection.history;
    await settle(tester);
    // Here a rename is a new file and a deleted one.
    await tester.tap(find.text('new.png'));
    await settle(tester);
    expect(find.text('Added'), findsOneWidget);
    await tester.tap(find.byTooltip('Show history').first);
    await settle(tester);
    await tester.tap(
      find.descendant(
        of: find.byType(CommitList),
        matching: find.text('Rename it'),
      ),
    );
    await settle(tester);
    expect(find.text('Renamed from old.png'), findsOneWidget);
    expect(find.textContaining('20 × 10 · '), findsNWidgets(2));
  });
}
