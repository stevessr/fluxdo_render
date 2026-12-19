import 'package:fluxdo_render/src/selection/selection_exporter.dart';
import 'package:fluxdo_render/src/selection/selection_geometry.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/fluxdo_render.dart';
import 'package:material_ui/material_ui.dart';

class _Page {
  final scroll = ScrollController();
  final keys = List.generate(32, (i) => ValueKey(i));
  final links = <String>[];
  late final parts = List.generate(
    32,
    (i) => ParagraphParser().parse(
      '<p><a href="https://example.org/$i">LINK$i</a></p>'
      '<blockquote><p><strong>Bold</strong> and <em>italic</em></p></blockquote>',
    ),
  );

  Widget build({double width = 400}) => MaterialApp(
    home: Scaffold(
      body: SizedBox(
        width: width,
        height: 480,
        child: ScrollReplayScope(
          child: ListView.builder(
            controller: scroll,
            scrollCacheExtent: const ScrollCacheExtent.pixels(0),
            itemExtent: 160,
            itemCount: parts.length,
            itemBuilder: (_, i) => Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                FluxdoRender(
                  key: keys[i],
                  cookedHtml: '',
                  parsedNodes: parts[i],
                  chunkCount: parts.length,
                  chunkIndex: i,
                  selectionScopeId: 'post',
                  linkHandler: (_, url) => links.add(url),
                ),
              ],
            ),
          ),
        ),
      ),
    ),
  );

  List<int> get replaying => [
    for (int i = 0; i < keys.length; i++)
      if (find.byKey(keys[i]).evaluate().isNotEmpty &&
          find
              .descendant(
                of: find.byKey(keys[i]),
                matching: find.byType(InlineSpanText),
              )
              .evaluate()
              .isEmpty)
        i,
  ];

  Future<void> start(
    WidgetTester tester, {
    VoidCallback? ready,
    Widget? host,
  }) async {
    addTearDown(scroll.dispose);
    await tester.pumpWidget(host ?? build());
    await tester.pumpAndSettle();
    ready?.call();
    for (int i = 1; i <= 17; i++) {
      scroll.jumpTo(160.0 * i);
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect(replaying, isEmpty);
    await tester.flingFrom(const Offset(160, 80), const Offset(0, 240), 4800);
    for (int i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 16));
      if (replaying.isNotEmpty) break;
    }
  }
}

void main() {
  testWidgets('表格底色改变时丢弃旧渐隐，恢复实时内容', (tester) async {
    final page = _Page();
    final table =
        ParagraphParser()
                .parse('<table><tr>${'<td>12345</td>' * 10}</tr></table>')
                .single
            as TableNode;
    final slice = TableSliceNode(table, 0, 1);
    for (int i = 0; i < page.parts.length; i++) {
      page.parts[i] = [slice];
    }
    final child = page.build();
    Widget host(Color color) =>
        TableBackgroundScope(table: slice, color: color, child: child);
    await page.start(tester, host: host(ThemeData().scaffoldBackgroundColor));
    expect(page.replaying, isNotEmpty);
    await tester.pumpWidget(host(Colors.transparent));
    expect(page.replaying, isEmpty);
    await tester.pumpAndSettle();
  }, semanticsEnabled: false);

  testWidgets('已经横滑的表格保留真实视口和共享列位置', (tester) async {
    final page = _Page();
    final table =
        ParagraphParser()
                .parse(
                  '<table>${'<tr>${'<td>12345</td>' * 10}</tr>' * 32}</table>',
                )
                .single
            as TableNode;
    for (int i = 0; i < page.parts.length; i++) {
      page.parts[i] = [TableSliceNode(table, i, i + 1)];
    }
    Iterable<ScrollPosition> horizontal() => tester
        .stateList<ScrollableState>(find.byType(Scrollable))
        .map((s) => s.position)
        .where((p) => p.axis == Axis.horizontal);
    await page.start(
      tester,
      ready: () {
        expect(horizontal().first.maxScrollExtent, greaterThan(50));
        horizontal().first.jumpTo(50);
      },
    );
    expect(page.replaying, isEmpty);
    expect(horizontal().map((p) => p.pixels), everyElement(50));
    await tester.pumpAndSettle();
  }, semanticsEnabled: false);

  testWidgets('快速回滑命中缓存，按停后恢复真实链接', (tester) async {
    final page = _Page();
    await page.start(tester);
    expect(page.replaying, isNotEmpty);
    final i = page.replaying.first;
    for (int n = 0; n < 2; n++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(page.replaying, contains(i));
    final gesture = await tester.startGesture(const Offset(140, 180));
    await tester.pump();
    expect(page.replaying, isEmpty);
    await gesture.up();
    await tester.pumpAndSettle();

    final origin = tester.getTopLeft(find.byKey(page.keys[i]));
    await tester.tapAt(origin + const Offset(15, 18));
    await tester.pumpAndSettle();
    expect(page.links, ['https://example.org/$i']);
  }, semanticsEnabled: false);

  testWidgets('读屏开启期间不使用无语义的图层', (tester) async {
    final page = _Page();
    await page.start(tester);
    expect(page.replaying, isEmpty);
    await tester.pumpAndSettle();
  });
  testWidgets('重放时仍能跨分段复制，激活选区立即恢复可选子树', (tester) async {
    final page = _Page();
    await page.start(tester);
    final i = page.replaying.first;
    final selection = tester
        .widget<SelectionScope>(find.byType(SelectionScope).first)
        .controller;
    final registry = selection.registry;
    final blocks = registry.orderedBlocks();
    final first = blocks.firstWhere((b) => b.id.chunkIndex == i);
    final last = blocks.lastWhere((b) => b.id.chunkIndex == i + 1);
    final range = DocumentSelection(
      base: DocumentPosition(blockId: first.id, renderOffset: 0),
      extent: DocumentPosition(
        blockId: last.id,
        renderOffset: last.renderLength,
      ),
    );
    final exporter = SelectionExporter(registry);
    final copy = exporter.export(range)!.plainText;
    expect(copy, contains('LINK$i'));
    expect(copy, contains('LINK${i + 1}'));
    expect(registry.byId(first.id), isNull);
    selection.selection = range;
    await tester.pump();
    expect(page.replaying, isEmpty);
    expect(registry.byId(first.id), isNotNull);
    expect(exporter.export(range)!.plainText, copy);
    selection.clear();
    await tester.pumpAndSettle();
  }, semanticsEnabled: false);

  testWidgets('布局约束变更立即恢复正文，不使用旧宽度的图层', (tester) async {
    final page = _Page();
    await page.start(tester);
    expect(page.replaying, isNotEmpty);
    await tester.pumpWidget(page.build(width: 340));
    expect(page.replaying, isEmpty);
    await tester.pumpAndSettle();
  }, semanticsEnabled: false);

  testWidgets('收到内存压力立即释放重放条目和在途图层', (tester) async {
    final page = _Page();
    await page.start(tester);
    expect(page.replaying, isNotEmpty);
    tester.binding.handleMemoryPressure();
    await tester.pump();
    expect(page.replaying, isEmpty);
    await tester.pumpAndSettle();
  }, semanticsEnabled: false);

  testWidgets('含动态内容的段落在快速回滑期间保持挂载', (tester) async {
    final page = _Page();
    for (int i = 0; i < page.parts.length; i++) {
      page.parts[i] = ParagraphParser().parse(
        '<p><strong>row $i</strong><span class="spoiler">spoiler</span></p>',
      );
      expect(
        (page.parts[i].first as ParagraphNode).inlines.last,
        isA<SpoilerRun>(),
      );
    }
    await page.start(tester);
    expect(page.replaying, isEmpty);
    await tester.pumpAndSettle();
  }, semanticsEnabled: false);
}
