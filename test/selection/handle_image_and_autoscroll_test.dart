/// 选区手柄图片跨拖与边缘自动滚动回归测试：
/// 1. 选到独立高图片段/图文混排段/块级图片网格末尾后，拖右手柄向下能顺畅滑出图片
///    选中后文，且图片边缘 caretRect 高度受限、不向下溢出占位盒；
/// 2. 拖手柄靠近视口顶部(含 AppBar)与底部(含 SelectionViewportInsetsScope 底栏
///    遮挡)时，可靠触发向上/向下连续自动滚动并实时扩选；
/// 3. 长帖多 chunk 拖手柄自动滚出起选 chunk 的 cacheExtent 时拖拽不断流，
///    松手后手柄与工具栏无缝交接给可见 chunk 保留。
library;

import 'dart:ui' show GestureSettings;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/fluxdo_render.dart';
import 'package:fluxdo_render/src/selection/hit_tester.dart';
import 'package:fluxdo_render/src/selection/selection_geometry.dart';
import 'package:fluxdo_render/src/selection/selection_range.dart';
import 'package:fluxdo_render/src/selection/selection_registry.dart';
import 'package:material_ui/material_ui.dart';

import '../test_text_finders.dart';

const _style = TextStyle(fontSize: 16, height: 1.5);

Finder _findHandles(SelectionController controller) => find.byWidgetPredicate(
  (w) =>
      w is TapRegion &&
      w.groupId == controller &&
      w.behavior == HitTestBehavior.translucent,
);

String _selectedText(SelectionController controller) {
  final sel = controller.selection;
  if (sel == null || sel.isCollapsed) return '';
  return expandSelection(
    controller.registry,
    sel,
  ).map((r) => r.projection.project(r.start, r.end)).join('\n');
}

Future<void> _dragSmooth(
  WidgetTester tester,
  TestGesture gesture,
  Offset from,
  Offset to, {
  int steps = 16,
}) async {
  for (var i = 1; i <= steps; i++) {
    await gesture.moveTo(Offset.lerp(from, to, i / steps)!);
    await tester.pump(const Duration(milliseconds: 16));
  }
}

void main() {
  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    testWidgets('$platform: 选中独立大图后拖右手柄可顺畅向下滑过图片选中后文', (tester) async {
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.physicalSize = const Size(390 * 3, 844 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      tester.view.gestureSettings = GestureSettings(
        physicalTouchSlop: 8 * tester.view.devicePixelRatio,
      );
      addTearDown(tester.view.resetGestureSettings);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: FluxdoRender(
                cookedHtml:
                    '<p>First paragraph above image</p>'
                    '<p><img src="https://example.com/a.png" width="358" height="360"></p>'
                    '<p>Second paragraph below image with target words</p>',
                baseTextStyle: _style,
                imageContentBuilder: (_, _, _) => const SizedBox(
                  width: 358,
                  height: 360,
                  child: ColoredBox(color: Colors.grey),
                ),
                onQuoteRequest: (_) {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final p1 = findRenderedText('First paragraph above image');
      final p2 = findRenderedText(
        'Second paragraph below image with target words',
      );
      final controller = SelectionScope.maybeOfNoDepend(tester.element(p1))!;
      final order = controller.registry.orderedBlocks();
      expect(order, hasLength(3));

      final imgId = order[1].id;
      final imgRect = controller.registry.byId(imgId)!.globalRect()!;
      final hit = SelectionHitTester(controller.registry);
      final caret0 = hit.caretRectAt(
        DocumentPosition(blockId: imgId, renderOffset: 0),
      )!;
      final caret1 = hit.caretRectAt(
        DocumentPosition(blockId: imgId, renderOffset: 1),
      )!;
      expect(
        caret0.height,
        lessThanOrEqualTo(SelectionHitTester.maxObjectCaretHeight),
      );
      expect(
        caret1.height,
        lessThanOrEqualTo(SelectionHitTester.maxObjectCaretHeight),
      );
      expect(
        caret1.bottom,
        lessThanOrEqualTo(imgRect.bottom + 2.0),
        reason: '图片末尾 caret 不得向下悬空溢出图片底边',
      );

      // 长按首段显示双手柄，再将选区终点设到图片末尾。
      final p1Rect = tester.getRect(p1);
      final lp = await tester.startGesture(
        Offset(p1Rect.left + 20, p1Rect.center.dy),
        kind: PointerDeviceKind.touch,
      );
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
      await lp.up();
      await tester.pumpAndSettle();

      controller.selection = DocumentSelection(
        base: DocumentPosition(blockId: order[0].id, renderOffset: 0),
        extent: DocumentPosition(blockId: imgId, renderOffset: 1),
      );
      await tester.pumpAndSettle();

      final handles = _findHandles(controller);
      expect(handles, findsNWidgets(2));
      final startPt = tester.getCenter(handles.last);
      final p2Rect = tester.getRect(p2);

      // 按住右手柄向下平滑拖入下一段文字。
      final drag = await tester.startGesture(
        startPt,
        kind: PointerDeviceKind.touch,
      );
      await tester.pump(const Duration(milliseconds: 16));
      await _dragSmooth(
        tester,
        drag,
        startPt,
        Offset(p2Rect.left + 160, p2Rect.bottom - 4),
        steps: 12,
      );
      await drag.up();
      await tester.pumpAndSettle();

      expect(
        controller.selection?.extent.blockId,
        order[2].id,
        reason: '拖右手柄应顺利滑过图片进入第二段，不再死锁在图片末尾',
      );
      expect(_selectedText(controller), contains('Second'));

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 400));
    });

    testWidgets('$platform: 图文混排段与图片网格选到末尾后拖右手柄均可向下滑过', (tester) async {
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.physicalSize = const Size(390 * 3, 844 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      tester.view.gestureSettings = GestureSettings(
        physicalTouchSlop: 8 * tester.view.devicePixelRatio,
      );
      addTearDown(tester.view.resetGestureSettings);

      const photo = ImageRun(
        src: 'https://example.com/b.png',
        width: 300,
        height: 220,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: FluxdoRender(
                cookedHtml: '',
                parsedNodes: const [
                  ParagraphNode(
                    id: 'mixed',
                    inlines: [
                      TextRun('Intro line'),
                      LineBreakRun(),
                      photo,
                      LineBreakRun(),
                      TextRun('Same paragraph tail after image'),
                    ],
                  ),
                  ImageGridNode(id: 'grid', images: [photo, photo]),
                  ParagraphNode(
                    id: 'after_grid',
                    inlines: [TextRun('Paragraph after image grid')],
                  ),
                ],
                baseTextStyle: _style,
                imageContentBuilder: (_, _, _) => const SizedBox(
                  width: 300,
                  height: 220,
                  child: ColoredBox(color: Colors.grey),
                ),
                imageGridBuilder: (_, _) => const SizedBox(
                  width: 358,
                  height: 200,
                  child: ColoredBox(color: Colors.blueGrey),
                ),
                onQuoteRequest: (_) {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final afterGrid = findRenderedText('Paragraph after image grid');
      final controller = SelectionScope.maybeOfNoDepend(
        tester.element(afterGrid),
      )!;
      final order = controller.registry.orderedBlocks();
      expect(order, hasLength(3));

      final mixedId = order[0].id;
      final mixedHandle = controller.registry.byId(mixedId)!;
      final imgIdx = mixedHandle.geometry!.plainText.indexOf('\uFFFC');
      expect(imgIdx, greaterThan(0));

      // 先在首段长按激活手柄。
      final mixedRect = mixedHandle.globalRect()!;
      final lp = await tester.startGesture(
        Offset(mixedRect.left + 20, mixedRect.top + 12),
        kind: PointerDeviceKind.touch,
      );
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
      await lp.up();
      await tester.pumpAndSettle();

      // 1) 图文混排段：终点停在行内图后沿，拖右手柄滑到同段后文。
      controller.selection = DocumentSelection(
        base: DocumentPosition(blockId: mixedId, renderOffset: 0),
        extent: DocumentPosition(blockId: mixedId, renderOffset: imgIdx + 1),
      );
      await tester.pumpAndSettle();

      final handles = _findHandles(controller);
      final mixedEnd = tester.getCenter(handles.last);
      final drag1 = await tester.startGesture(
        mixedEnd,
        kind: PointerDeviceKind.touch,
      );
      await tester.pump(const Duration(milliseconds: 16));
      await _dragSmooth(
        tester,
        drag1,
        mixedEnd,
        Offset(mixedRect.left + 140, mixedRect.bottom + 12),
        steps: 10,
      );
      await drag1.up();
      await tester.pumpAndSettle();

      expect(_selectedText(controller), contains('Same'));

      // 2) 图片网格块(SelectableObjectBlock)：终点在网格末尾，拖右手柄滑到网格后段落。
      controller.selection = DocumentSelection(
        base: DocumentPosition(blockId: mixedId, renderOffset: 0),
        extent: DocumentPosition(blockId: order[1].id, renderOffset: 1),
      );
      await tester.pumpAndSettle();

      final gridEnd = tester.getCenter(_findHandles(controller).last);
      final afterRect = tester.getRect(afterGrid);
      final drag2 = await tester.startGesture(
        gridEnd,
        kind: PointerDeviceKind.touch,
      );
      await tester.pump(const Duration(milliseconds: 16));
      await _dragSmooth(
        tester,
        drag2,
        gridEnd,
        Offset(afterRect.left + 140, afterRect.bottom + 12),
        steps: 10,
      );
      await drag2.up();
      await tester.pumpAndSettle();

      expect(controller.selection?.extent.blockId, order[2].id);
      expect(_selectedText(controller), contains('Paragraph'));

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 400));
    });

    testWidgets('$platform: 拖手柄贴近顶栏与悬浮底栏边缘均可触发上下自动滚动并扩选', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.physicalSize = const Size(390 * 3, 844 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      tester.view.gestureSettings = GestureSettings(
        physicalTouchSlop: 8 * tester.view.devicePixelRatio,
      );
      addTearDown(tester.view.resetGestureSettings);

      final scroll = ScrollController();
      addTearDown(scroll.dispose);

      final html = List.generate(
        50,
        (i) => '<p>Line $i alpha beta gamma delta epsilon zeta</p>',
      ).join();

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            appBar: AppBar(title: const Text('Topic')),
            body: Stack(
              children: [
                SelectionViewportInsetsScope(
                  insetsBuilder: () => const EdgeInsets.only(bottom: 92),
                  child: ListView(
                    controller: scroll,
                    padding: const EdgeInsets.all(16),
                    children: [
                      FluxdoRender(
                        cookedHtml: html,
                        baseTextStyle: _style,
                        onQuoteRequest: (_) {},
                      ),
                      const SizedBox(height: 120),
                    ],
                  ),
                ),
                // 模拟 TopicBottomBar 高度 92px 浮层盖在底部
                const Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  height: 92,
                  child: ColoredBox(color: Color(0x88000000)),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      scroll.jumpTo(400);
      await tester.pumpAndSettle();

      final targetLine = findRenderedText(
        'Line 10 alpha beta gamma delta epsilon zeta',
      );
      final controller = SelectionScope.maybeOfNoDepend(
        tester.element(targetLine),
      )!;
      final lineRect = tester.getRect(targetLine);

      final lp = await tester.startGesture(
        Offset(lineRect.left + 80, lineRect.center.dy),
        kind: PointerDeviceKind.touch,
      );
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
      await lp.up();
      await tester.pumpAndSettle();

      final handles = _findHandles(controller);
      expect(handles, findsNWidgets(2));

      // 1) 向下自动滚：拖右手柄停在底栏上沿上方 y=732（距屏底 112px，距底栏顶边 20px）。
      final endCenter = tester.getCenter(handles.last);
      final downDrag = await tester.startGesture(
        endCenter,
        kind: PointerDeviceKind.touch,
      );
      await tester.pump(const Duration(milliseconds: 16));
      await _dragSmooth(
        tester,
        downDrag,
        endCenter,
        Offset(endCenter.dx, 732),
      );
      final extentBeforeDown = controller.selection!.extent.blockId.docOrder;
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 40));
      }
      final offsetAfterDown = scroll.offset;
      final extentAfterDown = controller.selection!.extent.blockId.docOrder;
      await downDrag.up();
      await tester.pumpAndSettle();

      expect(
        offsetAfterDown,
        greaterThan(550),
        reason: '拖右手柄贴近底栏上沿应持续向下自动滚动(实际 $offsetAfterDown)',
      );
      expect(
        extentAfterDown,
        greaterThan(extentBeforeDown),
        reason: '向下自动滚动期间选区终点应持续向下扩选',
      );

      // 2) 向上自动滚：回到中部，拖左手柄停在 AppBar(y=56) 下方 y=86（距顶栏 30px）。
      scroll.jumpTo(450);
      await tester.pumpAndSettle();
      final startCenter = tester.getCenter(_findHandles(controller).first);
      final upDrag = await tester.startGesture(
        startCenter,
        kind: PointerDeviceKind.touch,
      );
      await tester.pump(const Duration(milliseconds: 16));
      await _dragSmooth(
        tester,
        upDrag,
        startCenter,
        Offset(startCenter.dx, 86),
      );
      final startBeforeUp = controller.selection!.extent.blockId.docOrder;
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 40));
      }
      final offsetAfterUp = scroll.offset;
      final startAfterUp = controller.selection!.extent.blockId.docOrder;
      await upDrag.up();
      await tester.pumpAndSettle();

      expect(
        offsetAfterUp,
        lessThan(300),
        reason: '拖左手柄贴近顶栏下沿应持续向上自动滚动(实际 $offsetAfterUp)',
      );
      expect(
        startAfterUp,
        lessThan(startBeforeUp),
        reason: '向上自动滚动期间选区起点应持续向上扩选',
      );

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 400));
    });

    testWidgets('$platform: 长帖多 chunk 拖手柄滚出 cacheExtent 不断流，松手无缝交接浮层', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.physicalSize = const Size(390 * 3, 844 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      tester.view.gestureSettings = GestureSettings(
        physicalTouchSlop: 8 * tester.view.devicePixelRatio,
      );
      addTearDown(tester.view.resetGestureSettings);

      final scroll = ScrollController();
      addTearDown(scroll.dispose);
      const scopeId = 'long-post-handle-autoscroll-keepalive';

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListView.builder(
              controller: scroll,
              scrollCacheExtent: const ScrollCacheExtent.pixels(150),
              itemCount: 18,
              itemBuilder: (ctx, i) => Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 12,
                ),
                child: SizedBox(
                  height: 180,
                  child: FluxdoRender(
                    cookedHtml:
                        '<p>Chunk $i line one selectable text alpha beta</p>'
                        '<p>Chunk $i line two selectable text gamma delta</p>',
                    baseTextStyle: _style,
                    selectionScopeId: scopeId,
                    chunkIndex: i,
                    chunkCount: 18,
                    onQuoteRequest: (_) {},
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final chunk0Text = findRenderedText(
        'Chunk 0 line one selectable text alpha beta',
      );
      final controller = SelectionScope.maybeOfNoDepend(
        tester.element(chunk0Text),
      )!;
      final rect0 = tester.getRect(chunk0Text);

      // 在 chunk 0 长按选词并显手柄。
      final lp = await tester.startGesture(
        Offset(rect0.left + 60, rect0.center.dy),
        kind: PointerDeviceKind.touch,
      );
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
      await lp.up();
      await tester.pumpAndSettle();

      final handles = _findHandles(controller);
      expect(handles, findsNWidgets(2));

      // 拖右手柄到屏幕底边边缘区，持续滚超过 900px（远超 chunk 0 高 204 + cacheExtent 150）。
      final endCenter = tester.getCenter(handles.last);
      final drag = await tester.startGesture(
        endCenter,
        kind: PointerDeviceKind.touch,
      );
      await tester.pump(const Duration(milliseconds: 16));
      await _dragSmooth(
        tester,
        drag,
        endCenter,
        Offset(endCenter.dx, 820),
      );
      for (var i = 0; i < 45; i++) {
        await tester.pump(const Duration(milliseconds: 40));
      }

      expect(
        scroll.offset,
        greaterThan(700),
        reason: '拖手柄滚出原 chunk cacheExtent 期间保活应维持自动滚动不中断',
      );
      expect(
        controller.selection!.extent.blockId.chunkIndex,
        greaterThanOrEqualTo(4),
        reason: '跨 chunk 自动滚动应持续把选区终点推进到后续 chunk',
      );

      // 松手并等待下一帧回收 chunk 0：选区、手柄与工具栏应交接给可见 chunk 保留。
      await drag.up();
      await tester.pumpAndSettle();

      expect(controller.selection, isNotNull);
      expect(controller.selection!.isCollapsed, isFalse);
      expect(
        _findHandles(controller),
        findsNWidgets(2),
        reason: '松手回收旧 chunk 后，双手柄应交接给当前可见 chunk 保留',
      );
      expect(
        find.text('引用'),
        findsOneWidget,
        reason: '松手回收旧 chunk 后，工具栏应交接给当前可见 chunk 保留',
      );

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 400));
    });

    testWidgets('$platform: 多楼层列表中拖手柄到本帖底边/顶边精准刹车，不越界滚进相邻楼层', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.physicalSize = const Size(390 * 3, 844 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      tester.view.gestureSettings = GestureSettings(
        physicalTouchSlop: 8 * tester.view.devicePixelRatio,
      );
      addTearDown(tester.view.resetGestureSettings);

      final scroll = ScrollController();
      addTearDown(scroll.dispose);

      final postHtml = List.generate(
        18,
        (i) => '<p>CurrentPost line $i alpha beta gamma delta</p>',
      ).join();

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            appBar: AppBar(title: const Text('Topic')),
            body: Stack(
              children: [
                SelectionViewportInsetsScope(
                  insetsBuilder: () => const EdgeInsets.only(bottom: 92),
                  child: ListView(
                    controller: scroll,
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    children: [
                      const SizedBox(
                        height: 900,
                        child: Align(
                          alignment: Alignment.bottomLeft,
                          child: Text('Previous floor content'),
                        ),
                      ),
                      FluxdoRender(
                        cookedHtml: postHtml,
                        baseTextStyle: _style,
                        onQuoteRequest: (_) {},
                      ),
                      const SizedBox(
                        height: 1500,
                        child: Align(
                          alignment: Alignment.topLeft,
                          child: Text('Next floor content'),
                        ),
                      ),
                    ],
                  ),
                ),
                const Positioned(
                  left: 0,
                  right: 0,
                  bottom: 0,
                  height: 92,
                  child: ColoredBox(color: Color(0x88000000)),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 滚到本帖中部：上方仍有本帖前几行，下方仍有本帖后几行，再外侧都是相邻楼层。
      scroll.jumpTo(1150);
      await tester.pumpAndSettle();

      final midLine = findRenderedText(
        'CurrentPost line 7 alpha beta gamma delta',
      );
      final controller = SelectionScope.maybeOfNoDepend(
        tester.element(midLine),
      )!;
      final midRect = tester.getRect(midLine);

      final lp = await tester.startGesture(
        Offset(midRect.left + 80, midRect.center.dy),
        kind: PointerDeviceKind.touch,
      );
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
      await lp.up();
      await tester.pumpAndSettle();

      // 1) 持续拖右手柄停在底栏上沿附近：应滚到本帖最后一行露出底栏上方即彻底停住，
      //    绝不继续把本帖滚出屏幕顶或滚进下方楼层。
      final endCenter = tester.getCenter(_findHandles(controller).last);
      final downDrag = await tester.startGesture(
        endCenter,
        kind: PointerDeviceKind.touch,
      );
      await tester.pump(const Duration(milliseconds: 16));
      await _dragSmooth(
        tester,
        downDrag,
        endCenter,
        Offset(endCenter.dx, 740),
      );
      for (var i = 0; i < 45; i++) {
        await tester.pump(const Duration(milliseconds: 40));
      }
      final settledDownOffset = scroll.offset;
      // 再继续按住 15 帧，确认已完全刹车不再往下滚。
      for (var i = 0; i < 15; i++) {
        await tester.pump(const Duration(milliseconds: 40));
      }
      final afterHoldDownOffset = scroll.offset;
      await downDrag.up();
      await tester.pumpAndSettle();

      final lastBlock = controller.registry.orderedBlocks().last.id;
      final lastBlockRect = controller.registry.byId(lastBlock)!.globalRect()!;
      expect(
        afterHoldDownOffset,
        closeTo(settledDownOffset, 0.5),
        reason: '滚到本帖最底部后继续按住边缘不得继续向下滚动',
      );
      expect(
        scroll.offset,
        lessThan(scroll.position.maxScrollExtent - 500),
        reason: '不得越过本帖滚进下方其他楼层(offset=${scroll.offset}, max=${scroll.position.maxScrollExtent})',
      );
      // 有效底边 = 844 - 92 = 752，末行底边应停在底栏上方附近（约 740 左右），不会飞到屏幕顶部。
      expect(lastBlockRect.bottom, inInclusiveRange(700.0, 756.0));

      // 2) 重新在可见的末段附近选词，再持续拖左手柄停在顶栏下沿附近：
      //    应滚到本帖第一行露出顶栏下方即彻底停住，绝不继续向上滚进上一楼。
      final lowerLine = findRenderedText(
        'CurrentPost line 14 alpha beta gamma delta',
      );
      final lowerRect = tester.getRect(lowerLine);
      final lp2 = await tester.startGesture(
        Offset(lowerRect.left + 80, lowerRect.center.dy),
        kind: PointerDeviceKind.touch,
      );
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
      await lp2.up();
      await tester.pumpAndSettle();

      final startCenter = tester.getCenter(_findHandles(controller).first);
      expect(startCenter.dy, greaterThan(120));
      final upDrag = await tester.startGesture(
        startCenter,
        kind: PointerDeviceKind.touch,
      );
      await tester.pump(const Duration(milliseconds: 16));
      await _dragSmooth(
        tester,
        upDrag,
        startCenter,
        Offset(startCenter.dx, 70),
      );
      for (var i = 0; i < 45; i++) {
        await tester.pump(const Duration(milliseconds: 40));
      }
      final settledUpOffset = scroll.offset;
      for (var i = 0; i < 15; i++) {
        await tester.pump(const Duration(milliseconds: 40));
      }
      final afterHoldUpOffset = scroll.offset;
      await upDrag.up();
      await tester.pumpAndSettle();

      final firstBlock = controller.registry.orderedBlocks().first.id;
      final firstBlockRect = controller.registry
          .byId(firstBlock)!
          .globalRect()!;
      expect(
        afterHoldUpOffset,
        closeTo(settledUpOffset, 0.5),
        reason: '滚到本帖最顶部后继续按住边缘不得继续向上滚动',
      );
      expect(
        scroll.offset,
        greaterThan(500),
        reason: '不得越过本帖向上滚进上一楼(offset=${scroll.offset})',
      );
      // 有效顶边 = AppBar(56)，首行顶边应停在顶栏下方附近（约 68 左右），不会跌出屏幕底部。
      expect(firstBlockRect.top, inInclusiveRange(52.0, 110.0));

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 400));
    });

    testWidgets('$platform: 长帖多 chunk 滚到末 chunk 停住不滚进下一楼，且不松手可向上回滚到首 chunk', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.view.physicalSize = const Size(390 * 3, 844 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      tester.view.gestureSettings = GestureSettings(
        physicalTouchSlop: 8 * tester.view.devicePixelRatio,
      );
      addTearDown(tester.view.resetGestureSettings);

      final scroll = ScrollController();
      addTearDown(scroll.dispose);
      const scopeId = 'long-post-scope-bounds-roundtrip';
      const chunkCount = 6;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListView.builder(
              controller: scroll,
              scrollCacheExtent: const ScrollCacheExtent.pixels(150),
              itemCount: chunkCount + 2,
              itemBuilder: (ctx, index) {
                if (index == 0) {
                  return const SizedBox(
                    height: 800,
                    child: Text('Floor before long post'),
                  );
                }
                if (index == chunkCount + 1) {
                  return const SizedBox(
                    height: 1400,
                    child: Text('Floor after long post'),
                  );
                }
                final ci = index - 1;
                return Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 12,
                  ),
                  child: SizedBox(
                    height: 220,
                    child: FluxdoRender(
                      cookedHtml:
                          '<p>LongChunk $ci first line alpha beta</p>'
                          '<p>LongChunk $ci second line gamma delta</p>',
                      baseTextStyle: _style,
                      selectionScopeId: scopeId,
                      chunkIndex: ci,
                      chunkCount: chunkCount,
                      onQuoteRequest: (_) {},
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 定位到长帖 chunk 0 顶部附近。
      scroll.jumpTo(800);
      await tester.pumpAndSettle();

      final chunk0Text = findRenderedText(
        'LongChunk 0 first line alpha beta',
      );
      final controller = SelectionScope.maybeOfNoDepend(
        tester.element(chunk0Text),
      )!;
      final rect0 = tester.getRect(chunk0Text);

      final lp = await tester.startGesture(
        Offset(rect0.left + 60, rect0.center.dy),
        kind: PointerDeviceKind.touch,
      );
      await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
      await lp.up();
      await tester.pumpAndSettle();

      // 1) 从 chunk 0 拖右手柄一路向下滚到底，应穿越全部 6 个 chunk 并在末 chunk 停住。
      final endCenter = tester.getCenter(_findHandles(controller).last);
      final drag = await tester.startGesture(
        endCenter,
        kind: PointerDeviceKind.touch,
      );
      await tester.pump(const Duration(milliseconds: 16));
      await _dragSmooth(tester, drag, endCenter, Offset(endCenter.dx, 825));
      for (var i = 0; i < 65; i++) {
        await tester.pump(const Duration(milliseconds: 40));
      }
      final offsetAtTail = scroll.offset;
      for (var i = 0; i < 15; i++) {
        await tester.pump(const Duration(milliseconds: 40));
      }
      expect(
        scroll.offset,
        closeTo(offsetAtTail, 0.5),
        reason: '到达长帖最后一个 chunk 后应自动刹车',
      );
      expect(controller.selection!.extent.blockId.chunkIndex, chunkCount - 1);
      expect(
        scroll.offset,
        lessThan(scroll.position.maxScrollExtent - 500),
        reason: '到达长帖末尾后不得继续滚进下方其他楼层',
      );

      // 2) 不松手直接拉到屏幕顶边回滚：chunk 0 此前处于 keepAlive 离屏态，
      //    零矩阵过滤后应能顺利回滚回 chunk 0 并在其顶边精准刹车，不滚进上一楼。
      await _dragSmooth(
        tester,
        drag,
        Offset(endCenter.dx, 825),
        Offset(endCenter.dx, 18),
      );
      for (var i = 0; i < 65; i++) {
        await tester.pump(const Duration(milliseconds: 40));
      }
      final offsetAtHead = scroll.offset;
      for (var i = 0; i < 15; i++) {
        await tester.pump(const Duration(milliseconds: 40));
      }
      await drag.up();
      await tester.pumpAndSettle();

      expect(
        scroll.offset,
        closeTo(offsetAtHead, 0.5),
        reason: '回滚到长帖 chunk 0 顶部后应自动刹车',
      );
      expect(
        scroll.offset,
        greaterThan(500),
        reason: '回滚到长帖顶部后不得越界滚进上一楼(offset=${scroll.offset})',
      );
      expect(
        scroll.offset,
        lessThan(850),
        reason: '应已成功回滚回 chunk 0 所在位置(offset=${scroll.offset})',
      );

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 400));
    });
  }
}
