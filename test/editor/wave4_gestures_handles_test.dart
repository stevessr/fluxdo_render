import 'dart:math' as math;
import 'dart:ui' show GestureSettings;

import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/editor.dart';
import 'package:fluxdo_render/src/editor/widget/editor_context_bar.dart';
import 'package:material_ui/material_ui.dart';

/// 模拟项目页面级 `DirectionalHorizontalDragGestureRecognizer`（20dp 水平门槛 +
/// 2.5 倍方向比，纵向先过设备 touchSlop 退出竞争），供子模块独立回归测试。
class _OuterDirectionalHorizontalDragRecognizer
    extends HorizontalDragGestureRecognizer {
  _OuterDirectionalHorizontalDragRecognizer({super.debugOwner}) {
    onlyAcceptDragOnThreshold = true;
  }

  static const double _directionRatio = 2.5;
  static const double _minTouchHorizontalSlop = 20.0;
  static const double _maxTouchHorizontalSlop = 24.0;

  final Map<int, Offset> _origins = {};
  Offset _pending = Offset.zero;
  bool _confirmed = false;

  @override
  void addAllowedPointer(PointerDownEvent event) {
    _origins[event.pointer] = event.position;
    super.addAllowedPointer(event);
  }

  double _horizontalStartSlop(PointerDeviceKind kind) {
    final slop = computeHitSlop(kind, gestureSettings);
    if (kind == PointerDeviceKind.mouse) return slop;
    return math.max(
      slop,
      (slop * 2).clamp(_minTouchHorizontalSlop, _maxTouchHorizontalSlop),
    );
  }

  bool _hasRightIntent(PointerDeviceKind kind) =>
      _pending.dx > _horizontalStartSlop(kind) &&
      _pending.dx.abs() > _pending.dy.abs() * _directionRatio;

  @override
  void handleEvent(PointerEvent event) {
    final origin = _origins[event.pointer];
    if (origin == null) return;
    if (!_confirmed && event is PointerMoveEvent) {
      _pending = event.position - origin;
      final slop = computeHitSlop(event.kind, gestureSettings);
      if (!_hasRightIntent(event.kind) &&
          (_pending.dy.abs() > slop || _pending.dx < -slop)) {
        resolvePointer(event.pointer, GestureDisposition.rejected);
        if (_origins.containsKey(event.pointer)) rejectGesture(event.pointer);
        return;
      }
    }
    super.handleEvent(event);
    if (event is PointerUpEvent || event is PointerCancelEvent) {
      _origins.remove(event.pointer);
    }
  }

  @override
  bool hasSufficientGlobalDistanceToAccept(
    PointerDeviceKind pointerDeviceKind,
    double? deviceTouchSlop,
  ) {
    final ok =
        _hasRightIntent(pointerDeviceKind) &&
        super.hasSufficientGlobalDistanceToAccept(
          pointerDeviceKind,
          deviceTouchSlop,
        );
    if (ok) _confirmed = true;
    return ok;
  }

  @override
  void rejectGesture(int pointer) {
    _origins.remove(pointer);
    super.rejectGesture(pointer);
  }

  @override
  void didStopTrackingLastPointer(int pointer) {
    super.didStopTrackingLastPointer(pointer);
    _origins.clear();
    _pending = Offset.zero;
    _confirmed = false;
  }
}

void main() {
  group('E10 (P2-07② & P3-01⑥): Android 未聚焦单指横滑让路与三指手势设备阈值', () {
    testWidgets(
      'Android 未聚焦单指右滑让路外层侧滑返回，轻点正常聚焦，已聚焦右滑移光标，双击按住拖选正常',
      variant: TargetPlatformVariant.only(TargetPlatform.android),
      (tester) async {
        tester.view.gestureSettings = GestureSettings(
          physicalTouchSlop: 8 * tester.view.devicePixelRatio,
        );
        addTearDown(tester.view.resetGestureSettings);

        final focus = FocusNode(debugLabel: 'android-editor');
        final state = EditorState.fromTexts(['hello world sample text']);
        addTearDown(() {
          focus.dispose();
          state.dispose();
        });

        var outerStarts = 0;
        var outerDx = 0.0;

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (ctx) => RawGestureDetector(
                  behavior: HitTestBehavior.translucent,
                  gestures: {
                    _OuterDirectionalHorizontalDragRecognizer:
                        GestureRecognizerFactoryWithHandlers<
                          _OuterDirectionalHorizontalDragRecognizer
                        >(
                          () => _OuterDirectionalHorizontalDragRecognizer(
                            debugOwner: 'outer',
                          ),
                          (r) => r
                            ..gestureSettings =
                                MediaQuery.maybeGestureSettingsOf(ctx)
                            ..onStart = (_) {
                              outerStarts++;
                            }
                            ..onUpdate = (d) {
                              outerDx += d.delta.dx;
                            },
                        ),
                  },
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: FluxdoEditor(state: state, focusNode: focus),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        expect(focus.hasPrimaryFocus, isFalse);
        expect(state.selection, isNull);

        // 校验 ThreeFingerGestureRecognizer 已注入非空 gestureSettings（P3-01⑥）
        final rawDetector = tester.widget<RawGestureDetector>(
          find
              .descendant(
                of: find.byType(FluxdoEditor),
                matching: find.byType(RawGestureDetector),
              )
              .first,
        );
        final threeFingerFactory =
            rawDetector.gestures[ThreeFingerGestureRecognizer]
                as GestureRecognizerFactoryWithHandlers<
                  ThreeFingerGestureRecognizer
                >;
        final probe = threeFingerFactory.constructor();
        addTearDown(probe.dispose);
        threeFingerFactory.initializer(probe);
        expect(probe.gestureSettings?.touchSlop, 8.0);

        final para = tester.getRect(find.textContaining('hello').first);
        final startPoint = Offset(para.left + 12, para.center.dy);

        // 1. 未聚焦状态下分步右滑（跨过 8dp 内层 slop 与 20dp 外层门槛）→ 外层胜出，不抢焦、不改选区
        final swipe = await tester.startGesture(
          startPoint,
          kind: PointerDeviceKind.touch,
        );
        for (var i = 0; i < 6; i++) {
          await swipe.moveBy(const Offset(6, 0));
          await tester.pump(const Duration(milliseconds: 16));
        }
        await swipe.up();
        await tester.pump();

        expect(outerStarts, 1, reason: '外层侧滑返回识别器必须接管');
        expect(outerDx, greaterThan(0));
        expect(focus.hasPrimaryFocus, isFalse, reason: '让路期间不得抢焦点');
        expect(state.selection, isNull, reason: '让路期间不得改动选区');

        // 2. 轻点文本 → 正常聚焦并落光标
        await tester.tapAt(startPoint, kind: PointerDeviceKind.touch);
        await tester.pump();
        await tester.pump();
        expect(focus.hasPrimaryFocus, isTrue);
        expect(state.selection, isNotNull);
        expect(state.selection!.isCollapsed, isTrue);

        // 等待越过双击时间窗，再测单指已聚焦右滑移光标
        await tester.pump(const Duration(milliseconds: 500));

        // 3. 已聚焦状态下分步右滑 → 内层立即接管移动光标，不触发外层返回
        final beforeOffset = state.selection!.extent.offset;
        outerStarts = 0;
        outerDx = 0;
        final focusedDrag = await tester.startGesture(
          startPoint,
          kind: PointerDeviceKind.touch,
        );
        for (var i = 0; i < 8; i++) {
          await focusedDrag.moveBy(const Offset(10, 0));
          await tester.pump(const Duration(milliseconds: 16));
        }
        await focusedDrag.up();
        await tester.pump();

        expect(outerStarts, 0, reason: '已聚焦横拖由编辑器移光标，不得误触发外层返回');
        expect(state.selection!.isCollapsed, isTrue);
        expect(state.selection!.extent.offset, greaterThan(beforeOffset));

        // 4. 双击按住拖选 → 正常扩选（不触发外层返回）
        outerStarts = 0;
        await tester.tapAt(startPoint, kind: PointerDeviceKind.touch);
        await tester.pump(const Duration(milliseconds: 60));
        final dblDrag = await tester.startGesture(
          startPoint,
          kind: PointerDeviceKind.touch,
        );
        await tester.pump(const Duration(milliseconds: 20));
        for (var i = 0; i < 8; i++) {
          await dblDrag.moveBy(const Offset(12, 0));
          await tester.pump(const Duration(milliseconds: 16));
        }
        await dblDrag.up();
        await tester.pump();

        expect(outerStarts, 0);
        expect(state.selection!.isCollapsed, isFalse, reason: '双击按住拖选必须正常扩选');
      },
    );
  });

  group('E10 (P2-05): iOS 词吸附后二次点击唤出折叠态粘贴动作条', () {
    testWidgets(
      'iOS 点击单词中部吸附到词尾后，再次点击该词内或词尾唤出「粘贴 | 全选」动作条，三次点击隐藏',
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      (tester) async {
        final focus = FocusNode(debugLabel: 'ios-editor');
        final state = EditorState.fromTexts(['hello world']);
        addTearDown(() {
          focus.dispose();
          state.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Padding(
                padding: const EdgeInsets.all(24),
                child: FluxdoEditor(state: state, focusNode: focus),
              ),
            ),
          ),
        );
        await tester.pump();

        final para = tester.getRect(find.textContaining('hello').first);
        // 点在 "hello" 中部偏右，首次点击吸附到词尾 offset=5
        final tapPoint = Offset(para.left + 26, para.center.dy);
        await tester.tapAt(tapPoint, kind: PointerDeviceKind.touch);
        await tester.pump();
        await tester.pump();

        expect(focus.hasPrimaryFocus, isTrue);
        expect(state.selection!.isCollapsed, isTrue);
        expect(state.selection!.extent.offset, 5);
        expect(find.byType(AdaptiveTextSelectionToolbar), findsNothing);

        // 等待超过双击窗口，再次点击同一单词内（仍会吸附到 offset=5）→ 唤出折叠动作条
        await tester.pump(const Duration(milliseconds: 500));
        await tester.tapAt(
          Offset(para.left + 22, para.center.dy),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump();
        await tester.pump();

        expect(find.byType(AdaptiveTextSelectionToolbar), findsOneWidget);

        // 再次点击同位置 → 切回隐藏
        await tester.pump(const Duration(milliseconds: 500));
        await tester.tapAt(
          Offset(para.left + 22, para.center.dy),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump();
        await tester.pump();

        expect(find.byType(AdaptiveTextSelectionToolbar), findsNothing);
      },
    );
  });

  group('E10 (P2-07① 修补#5) & E15 (P1-36): 手柄视口裁剪、不断流与上下文动作条复用/隐藏', () {
    testWidgets(
      'Android 折叠单手柄与双手柄随软键盘 viewInsets.bottom 裁剪，且滚出视口一端时另一端拖拽不断流',
      variant: TargetPlatformVariant.only(TargetPlatform.android),
      (tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(400, 700);
        addTearDown(tester.view.reset);

        final focus = FocusNode(debugLabel: 'handles-clip');
        final scroll = ScrollController();
        final paragraphs = List.generate(
          25,
          (i) => 'paragraph line number $i with selectable words',
        );
        final state = EditorState.fromTexts(paragraphs);
        addTearDown(() {
          focus.dispose();
          scroll.dispose();
          state.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              resizeToAvoidBottomInset: false,
              body: SingleChildScrollView(
                controller: scroll,
                padding: const EdgeInsets.all(16),
                child: FluxdoEditor(state: state, focusNode: focus),
              ),
            ),
          ),
        );
        await tester.pump();

        // 1. 触摸点击位于 y≈300..500 之间的第 6 段 → 折叠单手柄出现；
        //    弹起 450px 软键盘（可视底边降到 y=250）盖住该段 → 单手柄自动隐藏
        final lowerPara = tester.getRect(
          find.textContaining('number 6 ').first,
        );
        expect(lowerPara.bottom, greaterThan(250));
        expect(lowerPara.bottom, lessThan(700));
        await tester.tapAt(
          Offset(lowerPara.left + 30, lowerPara.center.dy),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump();
        await tester.pump();
        expect(find.byKey(kCollapsedHandleKey), findsOneWidget);

        tester.view.viewInsets = const FakeViewPadding(bottom: 450);
        await tester.pump();
        await tester.pump();
        expect(
          find.byKey(kCollapsedHandleKey),
          findsNothing,
          reason: '落入软键盘遮挡区的折叠单手柄必须隐藏',
        );

        // 收起软键盘恢复可见
        tester.view.viewInsets = FakeViewPadding.zero;
        await tester.pump();
        await tester.pump();
        expect(find.byKey(kCollapsedHandleKey), findsOneWidget);

        // 2. 选中跨多段文本（第 1 段到第 6 段，无键盘时两端都在视口内）→ 双手柄均可见
        final p1 = tester.getRect(find.textContaining('number 1 ').first);
        final longPress = await tester.startGesture(
          Offset(p1.left + 30, p1.center.dy),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
        await longPress.up();
        await tester.pump();
        await tester.pump();

        state.updateSelection(
          EditorSelection(
            base: EditorPosition(blockId: state.blocks[1].id, offset: 0),
            extent: EditorPosition(blockId: state.blocks[6].id, offset: 15),
          ),
        );
        await tester.pump();
        await tester.pump();

        // 找到两个手柄的 Offstage 槽位（固定 2 个）
        Finder handleOffstages() => find.descendant(
          of: find.byType(Overlay),
          matching: find.byWidgetPredicate(
            (w) =>
                w is Offstage &&
                w.child is TapRegion &&
                (w.child as TapRegion).groupId == EditableText,
          ),
        );

        expect(handleOffstages(), findsNWidgets(2));
        expect(
          tester
              .widgetList<Offstage>(handleOffstages())
              .every((o) => !o.offstage),
          isTrue,
        );

        // 弹起 450px 软键盘盖住第 6 段（end 手柄滚入键盘下方，start 手柄仍可见）
        tester.view.viewInsets = const FakeViewPadding(bottom: 450);
        await tester.pump();
        await tester.pump();

        // 修补#5：两个手柄槽位仍稳固存在，仅 end 侧 offstage==true，start 侧仍可见
        expect(handleOffstages(), findsNWidgets(2));
        final offstates = tester
            .widgetList<Offstage>(handleOffstages())
            .map((o) => o.offstage)
            .toList();
        expect(offstates, [false, true]);

        // 按住可见的 start 手柄拖动 → 拖动期间选区持续更新不断流
        final startHandlePos = tester.getCenter(handleOffstages().first);
        final beforeBase = state.selection!.base;
        final dragStart = await tester.startGesture(
          startHandlePos,
          kind: PointerDeviceKind.touch,
        );
        await tester.pump(const Duration(milliseconds: 16));
        for (var i = 0; i < 4; i++) {
          await dragStart.moveBy(const Offset(18, 0));
          await tester.pump(const Duration(milliseconds: 16));
        }
        await dragStart.up();
        await tester.pump();

        expect(state.selection!.isCollapsed, isFalse);
        expect(
          state.selection!.base != beforeBase ||
              state.selection!.extent !=
                  EditorPosition(blockId: state.blocks[6].id, offset: 15),
          isTrue,
          reason: '一端隐藏时，另一端手柄拖动必须连续响应不断流',
        );
      },
    );

    testWidgets(
      'E15 (P1-36): EditorContextBar 复用 OverlayEntry 不重建、hide 彻底移除、滚出视口自动隐藏',
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      (tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(400, 600);
        addTearDown(tester.view.reset);

        final focus = FocusNode(debugLabel: 'bar-reuse');
        final scroll = ScrollController();
        final state = EditorState.fromTexts(
          List.generate(30, (i) => 'line $i context bar test content'),
        );
        addTearDown(() {
          focus.dispose();
          scroll.dispose();
          state.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              resizeToAvoidBottomInset: false,
              body: SingleChildScrollView(
                controller: scroll,
                padding: const EdgeInsets.all(16),
                child: FluxdoEditor(state: state, focusNode: focus),
              ),
            ),
          ),
        );
        await tester.pump();

        // iOS 两次点击第 0 段唤出折叠态动作条
        final p0 = tester.getRect(find.textContaining('line 0 ').first);
        final tapPoint = Offset(p0.left + 20, p0.center.dy);
        await tester.tapAt(tapPoint, kind: PointerDeviceKind.touch);
        await tester.pump();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        await tester.tapAt(tapPoint, kind: PointerDeviceKind.touch);
        await tester.pump();
        await tester.pump();

        final barFinder = find.byType(AdaptiveTextSelectionToolbar);
        expect(barFinder, findsOneWidget);
        final firstElement = tester.element(barFinder);

        // 连续滚动微移（仍在视口内）多帧触发 _afterFrame/_syncHandlesAndContextBar：
        // 动作条必须复用同一 OverlayEntry / Element，不拆树重建
        scroll.jumpTo(4);
        await tester.pump();
        await tester.pump();
        scroll.jumpTo(8);
        await tester.pump();
        await tester.pump();

        expect(barFinder, findsOneWidget);
        expect(
          identical(tester.element(barFinder), firstElement),
          isTrue,
          reason: '折叠动作条多帧同步必须复用同一 OverlayEntry，不得先 hide 再重建',
        );

        // 将第 0 段彻底滚出视口上方 → 动作条必须自动隐藏，不再 clamp 钉死遮挡正文
        scroll.jumpTo(300);
        await tester.pump();
        await tester.pump();
        expect(
          barFinder,
          findsNothing,
          reason: '光标滚出可视视口后动作条必须自动隐藏',
        );
      },
    );

    testWidgets(
      'E15 (P1-36): EditorContextBar 底部安全区取 max(viewInsets, viewPadding) 且 hide 销毁 OverlayEntry',
      (tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(400, 800);
        // 模拟软键盘 300px + 系统手势条 34px 同时存在（不得双重扣减成 334px）
        tester.view.viewInsets = const FakeViewPadding(bottom: 300);
        tester.view.viewPadding = const FakeViewPadding(bottom: 34);
        addTearDown(tester.view.reset);

        late BuildContext capturedCtx;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (ctx) {
                  capturedCtx = ctx;
                  return const SizedBox.expand();
                },
              ),
            ),
          ),
        );
        await tester.pump();

        final bar = EditorContextBar(context: capturedCtx);
        addTearDown(bar.hide);

        // 锚点给在 y=480（位于安全底 800-300=500 上方、但若错误双重扣减成 466 会被强夹）
        bar.show(
          selectionBounds: const Rect.fromLTWH(100, 480, 80, 20),
          items: [
            ContextMenuButtonItem(
              type: ContextMenuButtonType.paste,
              onPressed: () {},
            ),
          ],
        );
        await tester.pump();

        final toolbar = tester.widget<AdaptiveTextSelectionToolbar>(
          find.byType(AdaptiveTextSelectionToolbar),
        );
        // safeBottom = 800 - max(300, 34) = 500; maxAnchorY = 500 - 44 = 456
        // 若按旧代码双重扣减会变成 800 - 300 - 34 - 44 = 422
        expect(toolbar.anchors.primaryAnchor.dy, closeTo(456.0, 0.5));

        final elBefore = tester.element(
          find.byType(AdaptiveTextSelectionToolbar),
        );
        bar.show(
          selectionBounds: const Rect.fromLTWH(120, 200, 80, 20),
          items: [
            ContextMenuButtonItem(
              type: ContextMenuButtonType.copy,
              onPressed: () {},
            ),
          ],
        );
        await tester.pump();
        expect(
          identical(
            tester.element(find.byType(AdaptiveTextSelectionToolbar)),
            elBefore,
          ),
          isTrue,
        );

        bar.hide();
        await tester.pump();
        expect(bar.isShowing, isFalse);
        expect(find.byType(AdaptiveTextSelectionToolbar), findsNothing);
      },
    );
  });
}
