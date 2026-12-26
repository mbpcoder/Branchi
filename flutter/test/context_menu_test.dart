import 'package:branchi/widgets/context_menu.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('a context menu opens and closes within one frame',
      (tester) async {
    String? picked;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => GestureDetector(
              behavior: HitTestBehavior.opaque,
              onSecondaryTapUp: (details) async {
                picked = await showContextMenu<String>(
                  context,
                  details.globalPosition,
                  items: const [
                    PopupMenuItem(value: 'first', child: Text('First')),
                    PopupMenuItem(value: 'last', child: Text('Last')),
                  ],
                );
              },
              child: const SizedBox.expand(),
            ),
          ),
        ),
      ),
    );

    Future<void> rightClick() async {
      await tester.tapAt(const Offset(100, 100), buttons: kSecondaryButton);
      await tester.pump();
    }

    await rightClick();
    final last = find.text('Last');
    final fades = tester.widgetList<FadeTransition>(
      find.ancestor(of: last, matching: find.byType(FadeTransition)),
    );
    expect(fades, isNotEmpty);
    expect(fades.map((fade) => fade.opacity.value), everyElement(1));
    final menu = find.ancestor(of: last, matching: find.byType(Material)).first;
    final size = tester.getSize(menu);
    expect(tester.getTopLeft(menu), const Offset(100, 100));
    await tester.pumpAndSettle();
    expect(tester.getSize(menu), size);

    await tester.tap(last);
    await tester.pump();
    expect(last, findsNothing);
    expect(picked, 'last');

    await rightClick();
    expect(last, findsOneWidget);
    await tester.tapAt(const Offset(600, 500));
    await tester.pump();
    expect(last, findsNothing);
    expect(picked, isNull);
  });
}
