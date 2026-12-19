import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/fluxdo_render.dart';

void main() {
  testWidgets('上方内容折叠后网格进入视口，无需用户再滚动', (tester) async {
    final header = ValueNotifier<double>(1000);
    addTearDown(header.dispose);
    final node = ImageGridNode(
      id: 'below-header',
      images: [
        for (var i = 0; i < 20; i++)
          ImageRun(src: '$i', width: 300, height: 300),
      ],
    );
    final factory = NodeFactory(
      imageContentBuilder: (context, image, _) {
        final scope = context.getInheritedWidgetOfExactType<GridTileScope>()!;
        return scope.deferLoading
            ? const SizedBox.expand()
            : SizedBox.expand(key: ValueKey(image.src));
      },
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: Column(
              children: [
                ValueListenableBuilder(
                  valueListenable: header,
                  builder: (_, height, _) => SizedBox(height: height),
                ),
                RepaintBoundary(
                  child: Builder(
                    builder: (context) => factory.buildImageGrid(context, node),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final first = find.byKey(const ValueKey('0'));
    expect(first, findsNothing);
    header.value = 0;
    await tester.pumpAndSettle();
    expect(first, findsOneWidget);
    header.value = 1000;
    await tester.pumpAndSettle();
    expect(first, findsNothing);
  });

  testWidgets('长网格只更新预加载范围边缘的格子，截图保留全部内容', (tester) async {
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    final node = ImageGridNode(
      id: 'long-grid',
      images: [
        for (var i = 0; i < 60; i++)
          ImageRun(src: '$i', width: 300, height: i.isEven ? 300 : 480),
      ],
    );
    final builds = <String, int>{};
    Future<void> show({bool screenshot = false}) {
      final factory = NodeFactory(
        screenshotMode: screenshot,
        imageContentBuilder: (context, image, _) {
          builds.update(image.src, (v) => v + 1, ifAbsent: () => 1);
          final scope = context.getInheritedWidgetOfExactType<GridTileScope>()!;
          return scope.deferLoading
              ? const SizedBox.expand()
              : SizedBox.expand(key: ValueKey(image.src));
        },
      );
      return tester.pumpWidget(
        MaterialApp(
          home: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 372,
              height: 480,
              child: SingleChildScrollView(
                controller: scroll,
                child: Builder(
                  builder: (context) => factory.buildImageGrid(context, node),
                ),
              ),
            ),
          ),
        ),
      );
    }

    await show();
    await tester.pumpAndSettle();
    final extent = scroll.position.maxScrollExtent;
    final first = find.byKey(const ValueKey('0'));
    final last = find.byKey(const ValueKey('59'));
    expect(first, findsOneWidget);
    expect(last, findsNothing);
    builds.clear();
    scroll.jumpTo(160);
    await tester.pumpAndSettle();
    expect(builds.containsKey('0'), isFalse);
    expect(builds.length, lessThan(6));
    scroll.jumpTo(extent);
    await tester.pumpAndSettle();
    expect(first, findsNothing);
    expect(last, findsOneWidget);
    expect(scroll.position.maxScrollExtent, extent);
    await show(screenshot: true);
    await tester.pumpAndSettle();
    expect(first, findsOneWidget);
    expect(last, findsOneWidget);
    expect(scroll.position.maxScrollExtent, extent);
  });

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
