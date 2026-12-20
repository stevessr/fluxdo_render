import 'package:cupertino_ui/cupertino_ui.dart' as cu;
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/src/selection/selection_data.dart';
import 'package:fluxdo_render/src/selection/selection_toolbar.dart';
import 'package:fluxdo_render/src/selection/selection_viewport_insets.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  final ios = TargetPlatformVariant.only(TargetPlatform.iOS);
  final menu = find.byType(cu.CupertinoTextSelectionToolbar);
  final buttons = find.byWidgetPredicate(
    (w) => w is cu.CupertinoTextSelectionToolbarButton && w.buttonItem != null,
  );
  final arrows = find.byWidgetPredicate(
    (w) => w is cu.CupertinoTextSelectionToolbarButton && w.buttonItem == null,
  );

  SelectionData at(Rect rect, {String text = '正文'}) =>
      SelectionData(plainText: text, globalBounds: rect, globalRects: [rect]);

  Future<SelectionToolbar> mount(
    WidgetTester tester, {
    ValueChanged<String>? onQuote,
    double keyboard = 0,
    double bottomBar = 0,
    double scale = 1,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 620);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            padding: const EdgeInsets.only(top: 44, left: 16),
            viewInsets: EdgeInsets.only(bottom: keyboard),
            textScaler: TextScaler.linear(scale),
          ),
          child: child!,
        ),
        home: SelectionViewportInsetsScope(
          insetsBuilder: () => EdgeInsets.only(bottom: bottomBar),
          child: const Scaffold(body: SizedBox.expand()),
        ),
      ),
    );
    final toolbar = SelectionToolbar(
      context: tester.element(find.byType(Scaffold)),
      fromTouch: true,
      onQuote: onQuote,
      onCopyQuote: (_) {},
      onSelectAll: () {},
      onCopied: null,
    );
    addTearDown(toolbar.hide);
    return toolbar;
  }

  testWidgets('iOS 翻页中和翻页后滚动正文均保持当前页，点击读取新选区', (tester) async {
    String? quoted;
    final toolbar = await mount(tester, onQuote: (text) => quoted = text);
    const rect = Rect.fromLTWH(20, 180, 280, 56);
    toolbar.show(at(rect));
    await tester.pumpAndSettle();
    expect(menu, findsOneWidget);
    expect(find.text('Copy'), findsOneWidget);
    expect(find.text('引用'), findsNothing);

    await tester.tap(arrows.last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 45));
    toolbar.reposition(at(rect), yCompensation: 3);
    await tester.pumpAndSettle();
    expect(find.text('Copy'), findsNothing);
    final page = tester.widget<cu.CupertinoTextSelectionToolbarButton>(
      buttons.first,
    );
    // 越过顶部安全区的临界点后，箭头翻到另一侧，菜单仍在同一页。
    expect(tester.getCenter(buttons.first).dy, lessThan(rect.top));
    const nearTop = Rect.fromLTWH(20, 78, 280, 56);
    toolbar.reposition(at(nearTop));
    await tester.pump();
    expect(tester.widget(buttons.first), same(page));
    final point = tester.getCenter(buttons.first);
    expect(point.dy, greaterThan(nearTop.bottom));
    toolbar.reposition(at(nearTop), yCompensation: 6);
    await tester.pump();
    expect(tester.widget(buttons.first), same(page));
    expect(tester.getCenter(buttons.first), point - const Offset(0, 6));
    expect(buttons.first.hitTestable(), findsOneWidget);

    toolbar.reposition(
      const SelectionData(
        plainText: '正文',
        globalBounds: Rect.zero,
        globalRects: [],
      ),
    );
    await tester.pump();
    expect(menu, findsNothing);
    toolbar.reposition(at(rect));
    await tester.pump();
    expect(tester.widget(buttons.first), same(page));

    // 每页按钮数量随字体度量改变。
    for (var i = 0; i < 3 && find.text('引用').evaluate().isEmpty; i++) {
      await tester.tap(arrows.last);
      await tester.pumpAndSettle();
    }
    toolbar.reposition(at(rect, text: '更新后的正文'), yCompensation: 12);
    await tester.pumpAndSettle();
    await tester.tap(find.text('引用'));
    await tester.pumpAndSettle();
    expect(quoted, '更新后的正文');
    expect(menu, findsNothing);
  }, variant: ios);

  testWidgets('iOS 上方空间不足时翻到下方，长选区避开键盘、底栏和安全区', (tester) async {
    final toolbar = await mount(
      tester,
      keyboard: 210,
      bottomBar: 250,
      scale: 1.8,
    );
    toolbar.show(at(const Rect.fromLTWH(0, 52, 28, 24)));
    await tester.pumpAndSettle();
    final below = tester.getRect(buttons.first);
    expect(below.top, greaterThanOrEqualTo(76));
    expect(below.left, greaterThanOrEqualTo(16));
    toolbar.reposition(at(const Rect.fromLTWH(0, -20, 220, 760)));
    await tester.pumpAndSettle();
    final long = tester.getRect(buttons.first);
    expect(long.top, greaterThanOrEqualTo(44));
    expect(long.bottom, lessThanOrEqualTo(620 - 250));
    expect(buttons.first.hitTestable(), findsOneWidget);
    toolbar.reposition(at(const Rect.fromLTWH(40, 300, 200, 40)));
    await tester.pumpAndSettle();
    expect(tester.getRect(buttons.first).bottom, lessThanOrEqualTo(300));
  }, variant: ios);
}
