/// 选区松手稳定性回归测试：
/// 1. 长帖多 chunk 共享 selectionScopeId 时，跨 chunk 选字松手不因旧 chunk 失焦互清；
///    切到外部输入框抢焦时仍正常清除选区。
/// 2. 长帖跨 chunk 滚动拖选且起选 chunk 离开 cacheExtent 后松手，工具栏交接给可见 chunk 保留。
/// 3. 移动端外层有 PageView/ListView 时，双击后 <100ms 立刻横向拖选不被翻页抢走，
///    单指横滑仍正常翻页。
/// 4. 选区手柄轻点/微调未超 slop 快松手不清选区，按住手柄 ≥500ms 不被底层长按劫持。
/// 5. 移动端已有选区时手指按住正文停顿 >100ms 再竖滑滚动，不因 onCancel 清选区。
/// 6. 编辑器双选区手柄共享 EditableText TapRegion 分组，点击手柄不触发失焦。
library;

import 'dart:ui' show GestureSettings;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/editor.dart';
import 'package:fluxdo_render/fluxdo_render.dart';
import 'package:fluxdo_render/src/selection/selection_range.dart';
import 'package:fluxdo_render/src/selection/selection_registry.dart';
import 'package:material_ui/material_ui.dart';

import '../test_text_finders.dart';

const _style = TextStyle(fontSize: 16, height: 1.5);

String? _selectedText(SelectionController controller) {
  final selection = controller.selection;
  if (selection == null || selection.isCollapsed) return null;
  return expandSelection(
    controller.registry,
    selection,
  ).map((r) => r.projection.project(r.start, r.end)).join();
}

void main() {
  testWidgets('长帖多 chunk 共享 scope：跨 chunk 选字松手不因旧 chunk 失焦互清，外部抢焦仍清除',
      (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    // 真实前台运行态下 lifecycleState 为 resumed（默认测试环境为 null 会跳过失焦清理）。
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final externalFocus = FocusNode(debugLabel: 'external_input');
    addTearDown(externalFocus.dispose);

    const scopeId = 'long-post-1001';
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              SizedBox(
                height: 48,
                child: TextField(focusNode: externalFocus),
              ),
              const SizedBox(height: 16),
              FluxdoRender(
                cookedHtml: '<p>Chunk zero alpha beta gamma</p>',
                baseTextStyle: _style,
                selectionScopeId: scopeId,
                chunkIndex: 0,
                onQuoteRequest: (_) {},
              ),
              const SizedBox(height: 16),
              FluxdoRender(
                cookedHtml: '<p>Chunk one delta epsilon zeta</p>',
                baseTextStyle: _style,
                selectionScopeId: scopeId,
                chunkIndex: 1,
                onQuoteRequest: (_) {},
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final block0 = findRenderedText('Chunk zero alpha beta gamma');
    final block1 = findRenderedText('Chunk one delta epsilon zeta');
    final controller = SelectionScope.maybeOfNoDepend(tester.element(block0))!;
    expect(
      SelectionScope.maybeOfNoDepend(tester.element(block1)),
      same(controller),
      reason: '同 scopeId 的两个 chunk 应共享同一个 SelectionController',
    );

    // 1. 先在 chunk 0 鼠标拖选并松手（让 chunk 0 获焦）。
    final rect0 = tester.getRect(block0);
    final drag0 = await tester.startGesture(
      Offset(rect0.left + 8, rect0.center.dy),
      kind: PointerDeviceKind.mouse,
    );
    await tester.pump(const Duration(milliseconds: 20));
    await drag0.moveTo(Offset(rect0.left + 120, rect0.center.dy));
    await tester.pump();
    await drag0.up();
    await tester.pumpAndSettle();

    expect(_selectedText(controller), isNotEmpty);
    expect(find.text('引用'), findsOneWidget);

    // 2. 点击 chunk 0 空白处取消选区（此前 chunk 0 仍持焦，成为跨 chunk 互清诱因）。
    await tester.tapAt(
      Offset(rect0.right - 4, rect0.center.dy),
      kind: PointerDeviceKind.mouse,
    );
    await tester.pumpAndSettle();
    expect(controller.selection, isNull);

    // 3. 在 chunk 1 首次鼠标拖选并松手：不得被 chunk 0 失焦清空。
    final rect1 = tester.getRect(block1);
    final drag1 = await tester.startGesture(
      Offset(rect1.left + 8, rect1.center.dy),
      kind: PointerDeviceKind.mouse,
    );
    await tester.pump(const Duration(milliseconds: 20));
    await drag1.moveTo(Offset(rect1.left + 140, rect1.center.dy));
    await tester.pump();
    await drag1.up();
    await tester.pumpAndSettle();

    expect(
      _selectedText(controller),
      isNotEmpty,
      reason: '切到同帖 chunk 1 首次选字松手后，选区不得被 chunk 0 失焦误清',
    );
    expect(
      find.text('引用'),
      findsOneWidget,
      reason: '跨 chunk 选字松手后工具栏应正常显示',
    );

    // 4. 焦点切到外部输入框时，整个帖子的选区仍应正常清空。
    externalFocus.requestFocus();
    await tester.pumpAndSettle();
    expect(controller.selection, isNull, reason: '外部输入框抢焦应清除选区');
    expect(find.text('引用'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 400));
  });

  testWidgets('长帖跨 chunk 滚动拖选：起选 chunk 离开 cacheExtent 后松手，工具栏交接给可见 chunk 保留',
      (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.windows;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final scroll = ScrollController();
    addTearDown(scroll.dispose);

    const scopeId = 'long-post-scroll-handoff';
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ListView.builder(
            controller: scroll,
            scrollCacheExtent: const ScrollCacheExtent.pixels(100),
            itemCount: 12,
            itemBuilder: (ctx, i) => Padding(
              padding: const EdgeInsets.symmetric(vertical: 20),
              child: SizedBox(
                height: 160,
                child: FluxdoRender(
                  cookedHtml: '<p>Segment $i selectable paragraph line text</p>',
                  baseTextStyle: _style,
                  selectionScopeId: scopeId,
                  chunkIndex: i,
                  onQuoteRequest: (_) {},
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final block0 = findRenderedText('Segment 0 selectable paragraph line text');
    final controller = SelectionScope.maybeOfNoDepend(tester.element(block0))!;
    final rect0 = tester.getRect(block0);

    // 在 chunk 0 起拖，随后列表滚远让 chunk 0 远超 cacheExtent(100)。
    final drag = await tester.startGesture(
      Offset(rect0.left + 12, rect0.center.dy),
      kind: PointerDeviceKind.mouse,
    );
    await tester.pump(const Duration(milliseconds: 20));
    await drag.moveTo(Offset(rect0.left + 80, rect0.center.dy));
    await tester.pump();

    scroll.jumpTo(1200);
    await tester.pump();
    await drag.moveTo(const Offset(180, 220));
    await tester.pump();

    // 松手并让下一帧回收离开视口的 chunk 0。
    await drag.up();
    await tester.pumpAndSettle();

    expect(
      _selectedText(controller),
      isNotEmpty,
      reason: '起选 chunk 0 回收后逻辑选区仍应保留',
    );
    expect(
      find.text('引用'),
      findsOneWidget,
      reason: '工具栏应由当前可见 chunk 承载，不随起选 chunk 0 dispose 消失',
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 400));
  });

  testWidgets('移动端 PageView 内双击后 <100ms 立刻横拖扩选不判败，单指横滑仍翻页',
      (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.gestureSettings = GestureSettings(
      physicalTouchSlop: 8 * tester.view.devicePixelRatio,
    );
    addTearDown(tester.view.resetGestureSettings);

    final pageController = PageController();
    addTearDown(pageController.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PageView(
            controller: pageController,
            children: [
              ListView(
                padding: const EdgeInsets.only(top: 120),
                children: [
                  FluxdoRender(
                    cookedHtml:
                        '<p>alpha beta gamma delta epsilon zeta eta</p>',
                    baseTextStyle: _style,
                    onQuoteRequest: (_) {},
                  ),
                  const SizedBox(height: 900),
                ],
              ),
              const Center(child: Text('AI Page')),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final block = findRenderedText('alpha beta gamma delta epsilon zeta eta');
    final controller = SelectionScope.maybeOfNoDepend(tester.element(block))!;
    final rect = tester.getRect(block);
    final start = Offset(rect.left + 12, rect.center.dy);

    // 1. 双击第 2 击仅停顿 30ms（< kPressTimeout 100ms）立刻向右拖动扩选。
    await tester.tapAt(start, kind: PointerDeviceKind.touch);
    await tester.pump(const Duration(milliseconds: 60));
    final g = await tester.startGesture(start, kind: PointerDeviceKind.touch);
    await tester.pump(const Duration(milliseconds: 30));
    await g.moveBy(const Offset(30, 0));
    await tester.pump(const Duration(milliseconds: 16));
    await g.moveBy(const Offset(90, 0));
    await tester.pump(const Duration(milliseconds: 16));
    await g.up();
    await tester.pumpAndSettle();

    final text = _selectedText(controller);
    expect(text, isNotNull, reason: '双击后 <100ms 快速拖选松手后选区不应消失');
    expect(text!.contains('beta'), isTrue, reason: '拖选应扩展到右侧词: "$text"');
    expect(find.text('引用'), findsOneWidget);
    expect(pageController.page, closeTo(0, 0.01), reason: '双击拖选不应触发翻页');

    // 2. 清掉选区并等连击窗口过期后，单指左滑超过半屏（视口宽 800）仍应正常翻到第 2 页。
    await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 50));
    await tester.dragFrom(
      Offset(rect.right - 20, rect.center.dy),
      const Offset(-500, 0),
    );
    await tester.pumpAndSettle();
    expect(pageController.page, closeTo(1, 0.01), reason: '单指横滑应照常翻页');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 400));
  });

  testWidgets('移动端手柄轻触微调不清选区、按住手柄 ≥500ms 不被长按劫持、停顿 >100ms 滚屏不清选区',
      (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    tester.view.gestureSettings = GestureSettings(
      physicalTouchSlop: 8 * tester.view.devicePixelRatio,
    );
    addTearDown(tester.view.resetGestureSettings);

    final scroll = ScrollController();
    addTearDown(scroll.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ListView(
            controller: scroll,
            padding: const EdgeInsets.only(top: 120),
            children: [
              FluxdoRender(
                cookedHtml:
                    '<p>first second third fourth fifth</p><p>another line below for scrolling</p>',
                baseTextStyle: _style,
                onQuoteRequest: (_) {},
              ),
              const SizedBox(height: 1200),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final block = findRenderedText('first second third fourth fifth');
    final controller = SelectionScope.maybeOfNoDepend(tester.element(block))!;
    final rect = tester.getRect(block);

    // 1. 长按选出一个词，松手出现工具栏与双手柄。
    final lp = await tester.startGesture(
      Offset(rect.left + 75, rect.center.dy),
      kind: PointerDeviceKind.touch,
    );
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 40));
    await lp.up();
    await tester.pumpAndSettle();

    final initialSelection = controller.selection;
    expect(initialSelection, isNotNull);
    final handles = find.byWidgetPredicate(
      (w) =>
          w is TapRegion &&
          w.groupId == controller &&
          w.behavior == HitTestBehavior.translucent,
    );
    expect(handles, findsNWidgets(2));

    // 2. 按住右手柄只轻微晃动 3dp（<= 8dp touchSlop）即松手：不得穿透触发单击清选区。
    await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 50));
    final handleCenter = tester.getCenter(handles.last);
    final nudge = await tester.startGesture(
      handleCenter,
      kind: PointerDeviceKind.touch,
    );
    await tester.pump(const Duration(milliseconds: 30));
    await nudge.moveBy(const Offset(3, 0));
    await nudge.up();
    await tester.pumpAndSettle();

    expect(
      controller.selection,
      initialSelection,
      reason: '手柄上未超 slop 的微调松手不得清空选区',
    );

    // 3. 按住右手柄停顿 >500ms（kLongPressTimeout）后松手：不得被底层长按劫持或清空。
    await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 50));
    final hold = await tester.startGesture(
      tester.getCenter(handles.last),
      kind: PointerDeviceKind.touch,
    );
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 60));
    await hold.up();
    await tester.pumpAndSettle();

    expect(
      controller.selection,
      initialSelection,
      reason: '按住手柄停顿超过长按阈值不得被底层长按劫持或清除',
    );

    // 4. 已有选区时，在第二段正文按住停顿 >100ms 后竖滑滚动：不因 onCancel 清选区。
    await tester.pump(kDoubleTapTimeout + const Duration(milliseconds: 50));
    final block2 = findRenderedText('another line below for scrolling');
    final rect2 = tester.getRect(block2);
    final scrollDrag = await tester.startGesture(
      Offset(rect2.left + 40, rect2.center.dy),
      kind: PointerDeviceKind.touch,
    );
    await tester.pump(kPressTimeout + const Duration(milliseconds: 40));
    await scrollDrag.moveBy(const Offset(0, -15));
    await tester.pump(const Duration(milliseconds: 16));
    await scrollDrag.moveBy(const Offset(0, -80));
    await tester.pump(const Duration(milliseconds: 16));
    await scrollDrag.up();
    await tester.pumpAndSettle();

    expect(scroll.offset, greaterThan(40), reason: '竖滑滚动应正常生效');
    expect(
      controller.selection,
      initialSelection,
      reason: '按住正文停顿 >100ms 再滑屏滚动，不得触发 onCancel 清空已有选区',
    );

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 400));
  });

  testWidgets('编辑器双选区手柄共享 EditableText TapRegion 分组，点击手柄不失焦',
      (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final state = EditorState.fromTexts(['hello world editor']);
    addTearDown(state.dispose);
    final focusNode = FocusNode(debugLabel: 'editor_handle_group_test');
    addTearDown(focusNode.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Padding(
            padding: const EdgeInsets.all(24),
            child: FluxdoEditor(
              state: state,
              focusNode: focusNode,
              autofocus: true,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final rect = tester.getRect(find.textContaining('hello').first);
    final lp = await tester.startGesture(
      Offset(rect.left + 80, rect.center.dy),
      kind: PointerDeviceKind.touch,
    );
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
    await lp.up();
    await tester.pump();
    await tester.pump();

    expect(state.selection?.isCollapsed, isFalse);
    final editorHandles = find.byWidgetPredicate(
      (w) =>
          w is TapRegion &&
          w.groupId == EditableText &&
          w.behavior == HitTestBehavior.translucent,
    );
    expect(
      editorHandles,
      findsNWidgets(2),
      reason: '编辑器双选区手柄应与 TextFieldTapRegion 共享 EditableText groupId',
    );

    // 即使使用鼠标/非触控指针按下手柄，也不应触发 TextFieldTapRegion.onTapOutside 失焦。
    final mouseOnHandle = await tester.startGesture(
      tester.getCenter(editorHandles.last),
      kind: PointerDeviceKind.mouse,
    );
    await mouseOnHandle.up();
    await tester.pump();
    expect(focusNode.hasPrimaryFocus, isTrue, reason: '按下手柄不得导致编辑器失焦');

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 400));
  });
}
