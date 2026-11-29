import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/fluxdo_render.dart';

void main() {
  testWidgets('宽屏中的窄内容区使用两列，拉宽后切换三列', (tester) async {
    final node = ImageGridNode(
      id: 'grid',
      images: [
        for (var i = 0; i < 12; i++)
          ImageRun(src: '$i', width: 300, height: 400),
      ],
    );
    final factory = NodeFactory(
      imageContentBuilder: (_, image, _) =>
          SizedBox.expand(key: ValueKey(image.src)),
    );
    Future<void> show(double width) => tester.pumpWidget(
      MaterialApp(
        home: Align(
          alignment: Alignment.topLeft,
          child: SizedBox(
            width: width,
            child: SingleChildScrollView(
              child: Builder(
                builder: (context) => factory.buildImageGrid(context, node),
              ),
            ),
          ),
        ),
      ),
    );
    await show(390);
    expect(
      tester.getTopLeft(find.byKey(const ValueKey('0'))).dy,
      tester.getTopLeft(find.byKey(const ValueKey('1'))).dy,
    );
    expect(
      tester.getTopLeft(find.byKey(const ValueKey('2'))).dy,
      greaterThan(tester.getTopLeft(find.byKey(const ValueKey('0'))).dy),
    );
    await show(720);
    expect(
      tester.getTopLeft(find.byKey(const ValueKey('2'))).dy,
      tester.getTopLeft(find.byKey(const ValueKey('0'))).dy,
    );
    expect(tester.takeException(), isNull);
  });
}
