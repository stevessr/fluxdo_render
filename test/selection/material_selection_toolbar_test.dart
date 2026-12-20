import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/src/selection/material_selection_toolbar.dart';
import 'package:fluxdo_render/src/selection/selection_data.dart';
import 'package:fluxdo_render/src/selection/selection_toolbar.dart';
import 'package:fluxdo_render/src/selection/selection_viewport_insets.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  final more = find.byKey(StandardComponentType.moreButton.key);
  final back = find.byKey(StandardComponentType.backButton.key);
  final surface = find.descendant(
    of: find.byType(MaterialSelectionToolbar),
    matching: find.byWidgetPredicate(
      (w) => w is Material && w.type == MaterialType.card,
    ),
  );
  final list = find.byType(ListView);

  SelectionData selection(Rect bounds, {String text = '正文'}) {
    return SelectionData(
      plainText: text,
      globalBounds: bounds,
      globalRects: [bounds],
    );
  }

  SelectionData at(double y, {String text = '正文'}) =>
      selection(Rect.fromLTWH(16, y, 330, 104), text: text);

  Future<SelectionToolbar> mount(
    WidgetTester tester, {
    ValueChanged<MethodCall>? onProcess,
    VoidCallback? onBodyTap,
    bool reduceMotion = false,
    bool rtl = false,
    double scale = 1,
    double safeTop = 0,
    double keyboard = 0,
    double bottomBar = 0,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(392, 852);
    addTearDown(tester.view.reset);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.processText,
      (call) async {
        if (call.method == 'ProcessText.queryTextActions') {
          return {for (var i = 1; i <= 14; i++) 'action$i': '工具$i'};
        }
        onProcess?.call(call);
        return null;
      },
    );
    const body = ValueKey('post');
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(
            textScaler: TextScaler.linear(scale),
            reduceMotion: reduceMotion,
            padding: EdgeInsets.only(top: safeTop),
            viewInsets: EdgeInsets.only(bottom: keyboard),
          ),
          child: Directionality(
            textDirection: rtl ? TextDirection.rtl : TextDirection.ltr,
            child: child!,
          ),
        ),
        home: SelectionViewportInsetsScope(
          insetsBuilder: () => EdgeInsets.only(bottom: bottomBar),
          child: Scaffold(
            body: GestureDetector(
              key: body,
              behavior: HitTestBehavior.opaque,
              onTap: onBodyTap,
              child: const SizedBox.expand(),
            ),
          ),
        ),
      ),
    );
    final toolbar = SelectionToolbar(
      context: tester.element(find.byKey(body)),
      fromTouch: true,
      onCopied: null,
      onQuote: (_) {},
      onSelectAll: () {},
      onCopyQuote: (_) {},
    );
    addTearDown(toolbar.hide);
    return toolbar;
  }

  testWidgets('长菜单原位展开、滚动与收起，重定位保留滚动位置并使用最新选中文字', (tester) async {
    MethodCall? processed;
    var taps = 0;
    final toolbar = await mount(
      tester,
      onProcess: (call) => processed = call,
      onBodyTap: () => taps++,
    );
    toolbar.show(at(500));
    await tester.pump();
    final fade = find
        .ancestor(of: surface, matching: find.byType(Opacity))
        .first;
    await tester.pump(const Duration(milliseconds: 80));
    expect(tester.widget<Opacity>(fade).opacity, inExclusiveRange(0, 1));
    await tester.pump(const Duration(milliseconds: 80));
    expect(tester.widget<Opacity>(fade).opacity, 1);
    final closed = tester.getRect(surface);
    expect(closed.height, 48);
    expect(closed.bottom, 492);
    expect(
      tester.getCenter(find.text('引用')).dx,
      lessThan(tester.getCenter(find.text('Select all')).dx),
    );
    // 为展开预留的矩形不得截获正文点击。
    await tester.tapAt(closed.center - const Offset(0, 100));
    expect(taps, 1);
    await tester.tap(more);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 125));
    final middle = tester.getRect(surface);
    expect(middle.bottomRight, closed.bottomRight);
    expect(middle.height, inExclusiveRange(48, 264));
    // 首排末项取决于本地化文案和设备字体，不能按某个固定动作判断。
    final primaryLabels = find.descendant(
      of: find.descendant(of: surface, matching: find.byType(Row)),
      matching: find.byType(Text),
    );
    expect(
      tester.getTopRight(primaryLabels.last).dx,
      lessThanOrEqualTo(tester.getTopLeft(back).dx),
      reason: '形变中箭头应与首排文字同步移动',
    );
    await tester.pump(const Duration(milliseconds: 125));
    final expanded = tester.getRect(surface);
    expect(expanded.bottomRight, closed.bottomRight);
    expect(expanded.width, lessThan(middle.width));
    expect(expanded.height, 48 * 5.5);
    expect(tester.getSize(list).height, 48 * 4.5);
    final button = tester.getCenter(back);
    final scroll = tester.widget<ListView>(list).controller!;
    await tester.drag(list, const Offset(0, -146));
    await tester.pumpAndSettle();
    expect(scroll.offset, greaterThan(0));
    expect(tester.getCenter(back), button);
    final offset = scroll.offset;
    toolbar.reposition(
      const SelectionData(
        plainText: '正文',
        globalBounds: Rect.zero,
        globalRects: [],
      ),
    );
    await tester.pump();
    expect(surface, findsNothing);
    expect(toolbar.collapseOverflow(), isFalse);
    toolbar.reposition(at(494, text: '更新后的正文'));
    await tester.pump();
    expect(tester.widget<Opacity>(fade).opacity, 1);
    expect(tester.getCenter(back), button - const Offset(0, 6));
    expect(scroll.offset, offset);

    await tester.tap(back);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 125));
    expect(tester.getRect(surface).height, closeTo(middle.height, 0.01));
    await tester.pump(const Duration(milliseconds: 125));
    expect(tester.getRect(surface), closed.shift(const Offset(0, -6)));
    expect(list, findsNothing);
    await tester.tap(more);
    await tester.pumpAndSettle();
    expect(scroll.offset, 0);
    await tester.drag(list, const Offset(0, -900));
    await tester.pumpAndSettle();
    await tester.tap(find.text('工具14'));
    await tester.pumpAndSettle();
    expect(processed?.method, 'ProcessText.processTextAction');
    expect(processed?.arguments, ['action14', '更新后的正文', true]);
    expect(surface, findsNothing);
    expect(taps, 1);
  });

  testWidgets('展开途中即可点返回，动作列表和触摸区域随动画一起收回', (tester) async {
    final toolbar = await mount(tester);
    toolbar.show(at(500));
    await tester.pumpAndSettle();
    final closed = tester.getRect(surface);
    await tester.tap(more);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 110));
    expect(tester.getRect(surface).height, greaterThan(closed.height));
    await tester.tap(back);
    await tester.pumpAndSettle();
    expect(tester.getRect(surface), closed);
    expect(list, findsNothing);
    expect(more.hitTestable(), findsOneWidget);
  });

  testWidgets('顶部短选区上方保留首排，更多菜单固定右上角向下展开，再原位收回', (tester) async {
    final toolbar = await mount(tester);
    const bounds = Rect.fromLTWH(24, 118, 80, 20);
    toolbar.show(selection(bounds));
    await tester.pumpAndSettle();
    final closed = tester.getRect(surface);
    expect(closed.bottom, bounds.top - 8);
    await tester.tap(more);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 125));
    expect(tester.getRect(surface).topRight, closed.topRight);
    await tester.pumpAndSettle();
    final expanded = tester.getRect(surface);
    expect(expanded.topRight, closed.topRight);
    expect(expanded.height, 48 * 5.5);
    expect(
      expanded.left,
      greaterThanOrEqualTo(bounds.right + TextSelectionToolbar.kHandleSize),
    );
    expect(tester.getRect(back).top, closed.top);
    expect(tester.getRect(list).top, closed.bottom);
    await tester.tap(back);
    await tester.pumpAndSettle();
    expect(tester.getRect(surface), closed);
  });

  testWidgets('从右到左布局按左端避让，滚动越过上方安全区边界时只翻转列表', (tester) async {
    final toolbar = await mount(tester, rtl: true, safeTop: 36);
    // 顶部安全区 36、屏幕与选区边距各 8、首排和两项半共 168。
    const bounds = Rect.fromLTWH(288, 219, 80, 20);
    toolbar.show(selection(bounds));
    await tester.pumpAndSettle();
    final closed = tester.getRect(surface);
    expect(closed.bottom, bounds.top - 8);
    await tester.tap(more);
    await tester.pumpAndSettle();
    expect(tester.getRect(surface).topLeft, closed.topLeft);
    expect(tester.getRect(surface).right, lessThan(bounds.left));
    expect(tester.getRect(back).top, closed.top);
    toolbar.reposition(selection(bounds.shift(const Offset(0, 1))));
    await tester.pump();
    final expanded = tester.getRect(surface);
    expect(expanded.top, 36 + 8);
    expect(expanded.bottomLeft, closed.bottomLeft + const Offset(0, 1));
    expect(tester.getRect(back).bottom, expanded.bottom);
  });

  testWidgets('顶部连首排都放不下时显示在下方，底部只够首排时改向上展开', (tester) async {
    final toolbar = await mount(tester);
    const short = Rect.fromLTWH(24, 36, 80, 20);
    toolbar.show(selection(short));
    await tester.pumpAndSettle();
    final closed = tester.getRect(surface);
    expect(closed.top, greaterThan(short.bottom));
    await tester.tap(more);
    await tester.pumpAndSettle();
    expect(tester.getRect(surface).topRight, closed.topRight);
    final scroll = tester.widget<ListView>(list).controller!;
    scroll.jumpTo(96);
    await tester.pump();

    const tall = Rect.fromLTRB(24, 36, 104, 730);
    toolbar.reposition(selection(tall));
    await tester.pumpAndSettle();
    final expanded = tester.getRect(surface);
    expect(tester.getRect(back).bottom, expanded.bottom);
    expect(tester.getRect(back).top, greaterThan(tall.bottom));
    expect(expanded.bottom, lessThanOrEqualTo(852 - 8));
    expect(expanded.height, 48 * 5.5);
    expect(scroll.offset, 96);
    await tester.tap(back);
    await tester.pumpAndSettle();
    expect(tester.getRect(surface).bottomRight, expanded.bottomRight);
  });

  testWidgets('宽选区向下展开会挡住文字，首排移至下方并避开键盘和底栏', (tester) async {
    final toolbar = await mount(
      tester,
      reduceMotion: true,
      keyboard: 380,
      bottomBar: 412,
      scale: 1.8,
      rtl: true,
    );
    toolbar.show(at(118));
    await tester.pumpAndSettle();
    final closed = tester.getRect(surface);
    expect(closed.top, greaterThan(222));
    await tester.tap(more);
    await tester.pump();
    final expanded = tester.getRect(surface);
    expect(expanded.topLeft, closed.topLeft);
    expect(expanded.bottom, lessThanOrEqualTo(852 - 412 - 8));
    expect(expanded.height, greaterThan(closed.height));
    expect(tester.getRect(back).top, expanded.top);
    await tester.tap(back);
    await tester.pump();
    expect(tester.getRect(surface), closed);
    expect(list, findsNothing);
  });
}
