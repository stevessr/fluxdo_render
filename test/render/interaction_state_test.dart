import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/fluxdo_render.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  late RenderInteractionState document;
  setUp(() => document = RenderInteractionState());

  Widget render(
    String html, {
    int chunk = 0,
    bool screenshot = false,
    RenderInteractionState? state,
  }) => MaterialApp(
    home: Scaffold(
      body: MediaQuery(
        data: const MediaQueryData(
          size: Size(800, 600),
          disableAnimations: true,
        ),
        child: SingleChildScrollView(
          child: FluxdoRender(
            cookedHtml: html,
            interactionState: state ?? document,
            chunkIndex: chunk,
            screenshotMode: screenshot,
            selectionEnabled: false,
          ),
        ),
      ),
    ),
  );

  testWidgets('同名折叠和嵌套折叠各自恢复，手动收起覆盖默认展开', (tester) async {
    const html =
        '<details><summary>相同标题</summary>'
        '<details open><summary>内层</summary><p>内容</p></details></details>'
        '<details><summary>相同标题</summary><p>内容</p></details>';
    await tester.pumpWidget(render(html));
    final first = find.text('相同标题').first;
    final inner = find.text('内层');
    await tester.tap(first);
    await tester.pumpAndSettle();
    final opened = tester.getTopLeft(find.text('相同标题').last).dy;
    await tester.tap(inner);
    await tester.pumpAndSettle();
    final closed = tester.getTopLeft(find.text('相同标题').last).dy;
    expect(closed, lessThan(opened));
    await tester.tap(first);
    await tester.pumpAndSettle();
    expect(inner, findsNothing);
    await tester.tap(first);
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(find.text('相同标题').last).dy, closed);
    final height = tester.getSize(find.byType(FluxdoRender)).height;
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(render(html));
    expect(inner, findsOneWidget);
    expect(tester.getSize(find.byType(FluxdoRender)).height, height);
  });

  testWidgets('分段、正文版本和截图相互隔离，动画途中卸载仍按用户目标恢复', (tester) async {
    const html =
        '<details><summary>标题</summary>'
        '<details><summary>正文</summary><p>内容</p></details></details>';
    await tester.pumpWidget(render(html));
    await tester.tap(find.text('标题'));
    await tester.pump();
    await tester.pumpWidget(render(html, chunk: 1));
    expect(find.text('正文'), findsNothing);
    await tester.pumpWidget(render(html, state: RenderInteractionState()));
    expect(find.text('正文'), findsNothing);
    await tester.pumpWidget(render(html, screenshot: true));
    expect(find.text('正文'), findsNothing);
    await tester.pumpWidget(render(html));
    expect(find.text('正文'), findsOneWidget);
    final height = tester.getSize(find.byType(FluxdoRender)).height;
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byType(FluxdoRender)).height, height);
  });

  testWidgets('内嵌的独立预览不读写外层同编号节点的状态', (tester) async {
    const html =
        '<details><summary>标题</summary>'
        '<details><summary>内层</summary></details></details>';
    await tester.pumpWidget(render(html));
    await tester.tap(find.text('标题'));
    await tester.pumpAndSettle();
    expect(find.text('内层'), findsOneWidget);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: RenderInteractionScope(
            state: document,
            child: const FluxdoRender(
              cookedHtml: html,
              selectionEnabled: false,
            ),
          ),
        ),
      ),
    );
    expect(find.text('内层'), findsNothing);
    await tester.tap(find.text('标题'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('标题'));
    await tester.pumpAndSettle();
    await tester.pumpWidget(render(html));
    expect(find.text('内层'), findsOneWidget);
  });

  testWidgets('提示框复挂直接恢复用户选择的高度', (tester) async {
    const html = '<blockquote><p>[!note]- 说明<br>正文</p></blockquote>';
    await tester.pumpWidget(render(html));
    double height() => tester.getSize(find.byType(FluxdoRender)).height;
    final closed = height();
    await tester.tap(find.byIcon(Icons.expand_more_rounded));
    await tester.pumpAndSettle();
    final opened = height();
    expect(opened, greaterThan(closed));
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(render(html));
    expect(height(), opened);
    await tester.tap(find.byIcon(Icons.expand_more_rounded));
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(render(html));
    expect(height(), closed);
  });

  testWidgets('单表内的横向和纵向滚动分别恢复', (tester) async {
    final row = '<tr>${'<td>unbreakable</td>' * 12}</tr>';
    final html = '<table><tbody>${row * 42}</tbody></table>';
    await tester.pumpWidget(render(html));
    ScrollPosition position(Axis axis) => tester
        .stateList<ScrollableState>(
          find.descendant(
            of: find.byType(FluxdoRender),
            matching: find.byType(Scrollable),
          ),
        )
        .map((s) => s.position)
        .singleWhere((p) => p.axis == axis);
    expect(position(Axis.horizontal).maxScrollExtent, greaterThan(50));
    position(Axis.horizontal).jumpTo(50);
    position(Axis.vertical).jumpTo(200);
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(render(html));
    expect(position(Axis.horizontal).pixels, 50);
    expect(position(Axis.vertical).pixels, 200);
  });

  testWidgets('块级和同段、跨段的重复行内剧透只恢复已点过的部分', (tester) async {
    const inline = '<span class="spoiler">重复</span>';
    const html =
        '<p>甲 $inline 乙 $inline</p><p>丙 $inline</p>'
        '<div class="spoiler"><p>丁</p></div>';
    await tester.pumpWidget(render(html));
    final masks = find.byType(ContentTapTarget);
    expect(masks, findsNWidgets(4));
    final untouched = [
      tester.getCenter(masks.first),
      tester.getCenter(masks.at(2)),
    ];
    await tester.tap(masks.at(1));
    await tester.pump();
    await tester.tap(masks.last);
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(render(html));
    expect(masks, findsNWidgets(2));
    expect([
      tester.getCenter(masks.first),
      tester.getCenter(masks.last),
    ], untouched);
  });

  testWidgets('代码内部横纵滚动互不覆盖，复挂时行号跟随正文', (tester) async {
    final html =
        '<pre><code>${'0123456789' * 20}\n${'line\n' * 50}</code></pre>';
    await tester.pumpWidget(render(html));
    List<ScrollPosition> positions() => tester
        .stateList<ScrollableState>(
          find.descendant(
            of: find.byType(FluxdoRender),
            matching: find.byType(Scrollable),
          ),
        )
        .map((s) => s.position)
        .toList();
    final original = positions();
    expect(original, hasLength(3));
    original.lastWhere((p) => p.axis == Axis.vertical).jumpTo(175);
    original.singleWhere((p) => p.axis == Axis.horizontal).jumpTo(83);
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(render(html));
    for (final position in positions()) {
      expect(position.pixels, position.axis == Axis.vertical ? 175 : 83);
    }
  });
}
