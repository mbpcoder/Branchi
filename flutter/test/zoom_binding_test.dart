import 'package:branchi/zoom/interface_zoom.dart';
import 'package:branchi/zoom/zoom_binding.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

/// On its own, since a process has one binding: the others use the test's.
void main() {
  test("the app's own binding starts and zooms a running app", () async {
    final binding = BranchiBinding.ensureInitialized();
    expect(BranchiBinding.ensureInitialized(), same(binding));
    expect(WidgetsBinding.instance, same(binding));

    late Size size;
    runApp(
      Builder(
        builder: (context) {
          size = MediaQuery.sizeOf(context);
          return const SizedBox();
        },
      ),
    );
    await binding.endOfFrame;
    final before = size;
    InterfaceZoom.percent.value = 200;
    await binding.endOfFrame;
    expect(size, before / 2);
    expect(binding.renderViews.single.size, before / 2);
  });
}
