import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/src/node/inline_node.dart';
import 'package:fluxdo_render/src/render/inline_span_text.dart';
import 'package:fluxdo_render/src/selection/material_selection_toolbar.dart';
import 'package:fluxdo_render/src/selection/selection_registry.dart';
import 'package:fluxdo_render/src/selection/selection_scope.dart';
import 'package:fluxdo_render/src/widget/selection_content_layer.dart';
import 'package:material_ui/material_ui.dart';

import '../test_text_finders.dart';

void main() {
  testWidgets('鼠标划词、滚轮与 Esc，触摸重新选词按触屏尺寸展开', (tester) async {
    tester.view.physicalSize = const Size(170, 620);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final controller = SelectionController(SelectionRegistry());
    final body = ScrollController();
    var pageEscapes = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Focus(
            onKeyEvent: (_, event) {
              if (event is KeyDownEvent &&
                  event.logicalKey == LogicalKeyboardKey.escape) {
                pageEscapes++;
                return KeyEventResult.handled;
              }
              return KeyEventResult.ignored;
            },
            child: SingleChildScrollView(
              controller: body,
              child: SelectionScope(
                controller: controller,
                child: SelectionContentLayer(
                  controller: controller,
                  onQuoteRequest: (_) {},
                  onCopyQuoteRequest: (_) {},
                  onCopyToast: null,
                  onDecryptRequest: (_) {},
                  decryptTextDetector: (_, {codeLanguage}) => true,
                  resolveTableFullscreenAction: (_) => () {},
                  child: const Padding(
                    padding: EdgeInsets.only(top: 108, bottom: 680),
                    child: InlineSpanText(
                      inlines: [TextRun('alpha beta gamma delta')],
                      baseStyle: TextStyle(fontSize: 20),
                      documentOrder: 0,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );

    final toolbar = find.byType(MaterialSelectionToolbar);
    final surface = find.descendant(
      of: toolbar,
      matching: find.byWidgetPredicate(
        (w) => w is Material && w.type == MaterialType.card,
      ),
    );
    final more = find.byKey(StandardComponentType.moreButton.key);
    final back = find.byKey(StandardComponentType.backButton.key);
    final list = find.descendant(of: toolbar, matching: find.byType(ListView));
    final text = findRenderedText('alpha beta gamma delta');
    final start = tester.getTopLeft(text) + const Offset(5, 10);
    final mouse = await tester.startGesture(
      start,
      kind: PointerDeviceKind.mouse,
    );
    await tester.pump();
    await mouse.moveBy(const Offset(96, 0));
    await tester.pump();
    await mouse.up();
    await tester.pumpAndSettle();
    final selection = controller.selection;
    expect(selection, isNotNull);
    expect(tester.getSize(surface).height, 40);
    final closed = tester.getRect(surface);
    expect(closed.top, greaterThan(start.dy + 10));

    await mouse.moveTo(tester.getCenter(more));
    await mouse.down(tester.getCenter(more));
    await mouse.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 90));
    expect(tester.getSize(surface).height, inExclusiveRange(40, 220));
    await tester.pump(const Duration(milliseconds: 90));
    final expanded = tester.getRect(surface);
    expect(expanded.height, 220);
    expect(expanded.topRight, closed.topRight);
    expect(back.hitTestable(), findsOneWidget);

    final scroll = tester.widget<ListView>(list).controller!;
    // 模拟指针移到列表上再滚轮，避免停在「更多」按钮上触发系统提示。
    await mouse.moveTo(tester.getCenter(list));
    await tester.sendEventToBinding(
      PointerScrollEvent(
        kind: PointerDeviceKind.mouse,
        position: tester.getCenter(list),
        scrollDelta: const Offset(0, 80),
      ),
    );
    await tester.pumpAndSettle();
    final offset = scroll.offset;
    expect(offset, greaterThan(0));
    expect(body.offset, 0);
    body.jumpTo(6);
    await tester.pumpAndSettle();
    expect(tester.getRect(surface), expanded.shift(const Offset(0, -6)));
    expect(scroll.offset, offset);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(pageEscapes, 0);
    expect(controller.selection, selection);
    expect(more.hitTestable(), findsOneWidget);
    expect(list, findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    expect(pageEscapes, 1);

    await mouse.removePointer();
    controller.clear();
    await tester.pumpAndSettle();
    await tester.longPressAt(start - const Offset(0, 6));
    await tester.pumpAndSettle();
    expect(tester.getSize(surface).height, 48);
    await tester.tap(more);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 180));
    expect(tester.getSize(surface).height, inExclusiveRange(48, 264));
    await tester.pump(const Duration(milliseconds: 70));
    expect(tester.getSize(surface).height, 264);

    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    controller.dispose();
    body.dispose();
  }, variant: TargetPlatformVariant.desktop());
}
