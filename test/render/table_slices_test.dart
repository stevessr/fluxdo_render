import 'package:fluxdo_render/fluxdo_render.dart';
import 'package:fluxdo_render/src/render/table_column_layout.dart';
import 'package:fluxdo_render/src/render/table_content_row.dart';
import 'package:fluxdo_render/src/selection/selection_exporter.dart';
import 'package:fluxdo_render/src/selection/selection_geometry.dart';
import 'package:flutter/rendering.dart' show ShaderMaskLayer;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _PaintCounter extends CustomPainter {
  _PaintCounter(Listenable signal) : super(repaint: signal);
  int count = 0;

  @override
  void paint(Canvas canvas, Size size) => count++;

  @override
  bool shouldRepaint(_PaintCounter oldDelegate) => false;
}

TableNode _table({bool mixed = true}) {
  final body = StringBuffer();
  for (var i = 1; i < 9; i++) {
    body.write(
      '<tr><td><a href="https://example.com/$i">link$i</a></td>'
      '<td><strong>bold$i</strong> <em>text</em></td>'
      '<td style="text-align:right">${i == 8 ? "verylongidentifier" : i}</td>',
    );
    if (mixed && i == 4) {
      body.write(
        '<td><p>top</p><blockquote><p>quote</p></blockquote>'
        '<ul><li>one</li><li>two</li></ul><p><code>end</code></p></td>',
      );
    } else if (i != 5) {
      body.write('<td>last$i</td>');
    }
    body.write('</tr>');
  }
  return ParagraphParser()
          .parse(
            '<table><thead><tr><th>A</th><th>B</th>'
            '<th>C</th><th>D</th></tr></thead><tbody>$body</tbody></table>',
          )
          .single
      as TableNode;
}

List<TableSliceNode> _slices(TableNode table) => [
  for (int i = 0; i < 9; i += 3) TableSliceNode(table, i, i + 3),
];

Widget _page(
  List<TableNode> nodes, {
  RenderInteractionState? interactionState,
  FluxdoTableStyle style = FluxdoTableStyle.minimal,
  FluxdoTableWidthMode widthMode = FluxdoTableWidthMode.auto,
  double width = 320,
  TableFullscreenHandler? open,
  LinkActionHandler? link,
  ImageContentBuilder? imageBuilder,
  bool rtl = false,
  TargetPlatform? platform,
}) => MaterialApp(
  theme: ThemeData(
    platform: platform,
    extensions: [
      FluxdoRenderStyle(tableStyle: style, tableWidthMode: widthMode),
    ],
  ),
  home: Scaffold(
    body: Directionality(
      textDirection: rtl ? TextDirection.rtl : TextDirection.ltr,
      child: SizedBox(
        width: width,
        child: SingleChildScrollView(
          child: RepaintBoundary(
            key: const ValueKey('table'),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final (i, node) in nodes.indexed)
                  FluxdoRender(
                    key: ObjectKey(node),
                    cookedHtml: '',
                    interactionState: interactionState,
                    parsedNodes: [node],
                    selectionScopeId: 'table-slices',
                    chunkIndex: i,
                    chunkCount: nodes.length,
                    trimTopMargin: !node.isFirstSlice,
                    trimBottomMargin: !node.isLastSlice,
                    onOpenTableFullscreen: open,
                    linkHandler: link,
                    imageContentBuilder: imageBuilder,
                  ),
              ],
            ),
          ),
        ),
      ),
    ),
  ),
);

void main() {
  setUp(() {
    ParagraphWarmupProbe.reset();
    FlattenCache.evictAll();
    ParagraphLayoutCache.evictAll();
  });
  for (final style in FluxdoTableStyle.values) {
    for (final rtl in [false, true]) {
      testWidgets('分组与整表的富文本、缺列、动态行高一致 $style rtl=$rtl', (tester) async {
        await tester.binding.setSurfaceSize(const Size(400, 1500));
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final table = _table();
        List<Rect> rects() => find.byType(InlineSpanText).evaluate().map((e) {
          final box = e.renderObject! as RenderBox;
          return box.localToGlobal(Offset.zero) & box.size;
        }).toList();
        await tester.pumpWidget(_page([table], style: style, rtl: rtl));
        await tester.pumpAndSettle();
        final expected = rects();
        final target = find.byKey(const ValueKey('table'));
        final image = await captureImage(tester.element(target));
        addTearDown(image.dispose);
        final height = tester.getSize(find.byType(FluxdoRender)).height;
        expect(expected.length, greaterThan(9 * 4));
        await tester.pumpWidget(_page(_slices(table), style: style, rtl: rtl));
        await tester.pumpAndSettle();
        expect(rects(), orderedEquals(expected));
        final total = find
            .byType(FluxdoRender)
            .evaluate()
            .fold<double>(
              0,
              (h, e) => h + (e.renderObject! as RenderBox).size.height,
            );
        expect(total, closeTo(height, 0.01));
        expect(find.byType(TableContentRow), findsNWidgets(9));
        final grouped = await captureImage(tester.element(target));
        addTearDown(grouped.dispose);
        expect(grouped.width, image.width);
        expect(grouped.height, image.height);

        // 横移激活内容层后回到原列，首行文字和分隔线应与原图相同。
        final position = tester
            .stateList<ScrollableState>(find.byType(Scrollable))
            .firstWhere((s) => s.position.axis == Axis.horizontal)
            .position;
        position.jumpTo(24);
        await tester.pumpAndSettle();
        position.jumpTo(0);
        await tester.pumpAndSettle();
        final restored = await captureImage(tester.element(target));
        addTearDown(restored.dispose);
        // 整体色差很小时仍可能把每个行组首行的字形顶端切掉一排像素。
        // 只看正文区域，排除圆角、竖线和两侧渐隐。
        final bounds = tester.getRect(target);
        final textBands = <Rect>[];
        if (style == FluxdoTableStyle.minimal) {
          for (final group in find.byType(FluxdoRender).evaluate().skip(1)) {
            final row = find
                .descendant(
                  of: find.byWidget(group.widget),
                  matching: find.byType(TableContentRow),
                )
                .first;
            textBands.add(
              tester
                  .getRect(row)
                  .deflate(4)
                  .intersect(bounds.deflate(16))
                  .shift(-bounds.topLeft),
            );
          }
        }
        // 几何位置必须完全一致。分层后文字和圆角边缘会有抗锯齿差异，
        // 允许全图累计色差小于四分之一行全宽像素，能检出接缝缺失的分隔线。
        final diff = await tester.runAsync(() async {
          final a = (await image.toByteData())!.buffer.asUint8List();
          final b = (await grouped.toByteData())!.buffer.asUint8List();
          final c = (await restored.toByteData())!.buffer.asUint8List();
          final missingRows = <int>{};
          for (final band in textBands) {
            for (var y = band.top.ceil(); y < band.bottom.floor(); y++) {
              final start = (y * image.width + band.left.ceil()) * 4;
              final end = (y * image.width + band.right.floor()) * 4;
              for (var i = start + 3; i < end; i += 4) {
                if (a[i] > 8 && (b[i] == 0 || c[i] == 0)) missingRows.add(y);
              }
            }
          }
          var sum = 0;
          var restoredSum = 0;
          for (var i = 0; i < a.length; i++) {
            sum += (a[i] - b[i]).abs();
            restoredSum += (b[i] - c[i]).abs();
          }
          return (
            delta: sum / (255 * 4),
            restored: restoredSum / (255 * 4),
            missingRows: missingRows,
          );
        });
        expect(diff!.missingRows, isEmpty, reason: '行组首行的文字被裁切');
        expect(diff.delta, lessThan(image.width / 4));
        expect(diff.restored, lessThan(image.width / 4));
      });
    }
  }

  testWidgets('只有指定表格使用不透明底色，切换底色保留横滑位置和双侧渐隐', (tester) async {
    final parts = _slices(_table());
    final page = _page(
      parts,
      style: FluxdoTableStyle.card,
      widthMode: FluxdoTableWidthMode.fixed,
      width: 321.4,
    );
    const key = ValueKey('painted-page');
    Future<void> show(TableNode node, Color color) async {
      await tester.pumpWidget(
        TableBackgroundScope(
          table: node,
          color: color,
          child: RepaintBoundary(key: key, child: page),
        ),
      );
      await tester.pumpAndSettle();
    }

    Iterable<ShaderMaskLayer> masks() =>
        tester.layers.whereType<ShaderMaskLayer>();
    await show(parts.first, Colors.transparent);
    final background = Theme.of(
      tester.element(find.byType(Scaffold)),
    ).scaffoldBackgroundColor;
    final position = tester
        .stateList<ScrollableState>(find.byType(Scrollable))
        .firstWhere((s) => s.position.axis == Axis.horizontal)
        .position;
    final offset = position.maxScrollExtent / 2;
    expect(offset, greaterThan(2));
    position.jumpTo(offset);
    await tester.pumpAndSettle();
    expect(masks(), hasLength(parts.length));
    final masked = await captureImage(tester.element(find.byKey(key)));
    addTearDown(masked.dispose);

    await show(parts.first, background);
    expect(masks(), hasLength(parts.length - 1));
    expect(position.pixels, offset);
    final direct = await captureImage(tester.element(find.byKey(key)));
    addTearDown(direct.dispose);
    final difference = await tester.runAsync(() async {
      final a = (await masked.toByteData())!.buffer.asUint8List();
      final b = (await direct.toByteData())!.buffer.asUint8List();
      var delta = 0;
      for (var i = 0; i < a.length; i++) {
        delta += (a[i] - b[i]).abs();
      }
      return delta / (255 * 4);
    });
    // 允许离屏混色和边框抗锯齿取整，漏画任一侧的渐隐都会超出该范围。
    expect(difference, lessThan(40));
    await show(parts.first, background.withValues(alpha: 0.8));
    expect(masks(), hasLength(parts.length));
    await show(parts.first.wholeTable, background);
    expect(masks(), hasLength(parts.length));
    expect(position.pixels, offset);
  });

  testWidgets('独立整表可以直接绘制渐隐，同内容的其他表格不复用底色', (tester) async {
    final table = _table();
    final page = _page([table], widthMode: FluxdoTableWidthMode.fixed);
    for (final node in [table, _table()]) {
      await tester.pumpWidget(
        TableBackgroundScope(
          table: node,
          color: ThemeData().scaffoldBackgroundColor,
          child: page,
        ),
      );
      await tester.pumpAndSettle();
      expect(
        tester.layers.whereType<ShaderMaskLayer>(),
        hasLength(identical(node, table) ? 0 : 1),
      );
    }
  });

  testWidgets('宽表首帧即有渐隐，停稳和横滑无需重建视口，变宽后移除渐隐', (tester) async {
    final parts = _slices(_table());
    await tester.pumpWidget(
      _page(
        parts,
        style: FluxdoTableStyle.card,
        widthMode: FluxdoTableWidthMode.fixed,
      ),
    );
    final views = find.byWidgetPredicate(
      (w) => w is SingleChildScrollView && w.scrollDirection == Axis.horizontal,
    );
    final first = tester.widget(views.first);
    expect(tester.layers.whereType<ShaderMaskLayer>(), hasLength(parts.length));
    await tester.pumpAndSettle();
    expect(tester.widget(views.first), same(first));
    final position = tester
        .stateList<ScrollableState>(find.byType(Scrollable))
        .firstWhere((s) => s.position.axis == Axis.horizontal)
        .position;
    position.jumpTo(position.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(tester.widget(views.first), same(first));
    expect(tester.layers.whereType<ShaderMaskLayer>(), hasLength(parts.length));
    await tester.pumpWidget(
      _page(
        parts,
        style: FluxdoTableStyle.card,
        widthMode: FluxdoTableWidthMode.fixed,
        width: 800,
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.layers.whereType<ShaderMaskLayer>(), isEmpty);
  });

  testWidgets('横滑复用各行组的绘制，单元格内容仍能更新，外层只收到主动位移', (tester) async {
    final signal = ValueNotifier(0);
    addTearDown(signal.dispose);
    final counter = _PaintCounter(signal);
    const row =
        '<tr><td><img src="https://example.com/a.png"></td>'
        '<td><b>12345678</b></td><td>abcdefghij</td><td>abcdefghij</td></tr>';
    final table =
        ParagraphParser().parse('<table>${row * 9}</table>').single
            as TableNode;
    var updates = 0;
    await tester.pumpWidget(
      NotificationListener<ScrollUpdateNotification>(
        onNotification: (event) {
          if (event.metrics.axis == Axis.horizontal) updates++;
          return false;
        },
        child: _page(
          _slices(table),
          width: 220,
          imageBuilder: (_, _, _) =>
              CustomPaint(painter: counter, size: const Size.square(18)),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final drag = await tester.startGesture(const Offset(130, 50));
    await drag.moveBy(const Offset(-32, 0));
    await drag.moveBy(const Offset(-12, 0));
    await tester.pump();
    final initial = counter.count;
    expect(initial, greaterThan(0));
    updates = 0;
    for (var i = 0; i < 5; i++) {
      await drag.moveBy(const Offset(-8, 0));
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect((counter.count - initial, updates), (0, 5));
    signal.value++;
    await tester.pump();
    expect(counter.count, greaterThan(initial));
    await drag.cancel();
    await tester.pumpAndSettle();

    // 跨组选择需要每个视口的位移更新，供托柄在布局前补偿位置。
    final controller = tester
        .widget<SelectionScope>(find.byType(SelectionScope).first)
        .controller;
    final blocks = controller.registry.orderedBlocks();
    controller.selection = DocumentSelection(
      base: DocumentPosition(blockId: blocks.first.id, renderOffset: 0),
      extent: DocumentPosition(blockId: blocks.last.id, renderOffset: 2),
    );
    updates = 0;
    tester
        .stateList<ScrollableState>(find.byType(Scrollable))
        .firstWhere((s) => s.position.axis == Axis.horizontal)
        .position
        .jumpTo(0);
    await tester.pumpAndSettle();
    expect(updates, 3);
    controller.clear();
    await tester.pumpAndSettle();
  });

  testWidgets('Android 横向到达两端时所有行组一起拉伸、回弹', (tester) async {
    await tester.binding.setSurfaceSize(const Size(400, 1200));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    var starts = 0;
    var ends = 0;
    await tester.pumpWidget(
      NotificationListener<ScrollNotification>(
        onNotification: (notification) {
          if (notification.metrics.axis == Axis.horizontal) {
            if (notification is ScrollStartNotification) starts++;
            if (notification is ScrollEndNotification) ends++;
          }
          return false;
        },
        child: _page(
          _slices(_table(mixed: false)),
          platform: TargetPlatform.android,
        ),
      ),
    );
    await tester.pumpAndSettle();
    final positions = tester
        .stateList<ScrollableState>(find.byType(Scrollable))
        .map((s) => s.position)
        .where((p) => p.axis == Axis.horizontal)
        .toList();
    expect(positions, hasLength(3));
    List<double> stretches() => tester
        .widgetList<StretchEffect>(find.byType(StretchEffect))
        .where((effect) => effect.axis == Axis.horizontal)
        .map((effect) => effect.stretchStrength)
        .toList();

    for (final right in [false, true]) {
      final source = right ? 1 : 2;
      final position = positions[source];
      position.jumpTo(
        right ? position.maxScrollExtent : position.minScrollExtent,
      );
      await tester.pumpAndSettle();
      starts = ends = 0;
      final top = tester.getTopLeft(find.byType(FluxdoRender).at(source));
      final drag = await tester.startGesture(top + const Offset(160, 42));
      final delta = Offset(right ? -54 : 54, 0);
      await drag.moveBy(delta);
      await tester.pump(const Duration(milliseconds: 16));
      await drag.moveBy(delta);
      await tester.pump(const Duration(milliseconds: 16));
      final pulled = stretches();
      expect(pulled, hasLength(3));
      expect(pulled[source].abs(), greaterThan(0));
      expect(pulled, everyElement(pulled[source]));
      await drag.up();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 48));
      final settling = stretches();
      expect(settling[source].abs(), greaterThan(0));
      expect(settling, everyElement(settling[source]));
      await tester.pumpAndSettle();
      expect(stretches(), everyElement(0));
      expect(starts, 1);
      expect(ends, 1);
    }
  });

  testWidgets('iOS 用实际越界位移回弹，所有行组逐帧一致', (tester) async {
    await tester.pumpWidget(
      _page(_slices(_table(mixed: false)), platform: TargetPlatform.iOS),
    );
    await tester.pumpAndSettle();
    final positions = tester
        .stateList<ScrollableState>(find.byType(Scrollable))
        .map((s) => s.position)
        .where((p) => p.axis == Axis.horizontal)
        .toList();
    expect(positions, hasLength(3));
    final drag = await tester.startGesture(const Offset(120, 80));
    await drag.moveBy(const Offset(40, 0));
    await tester.pump();
    await drag.moveBy(const Offset(64, 0));
    await tester.pump();
    expect(positions.first.pixels, lessThan(0));
    expect(
      positions.map((p) => p.pixels),
      everyElement(positions.first.pixels),
    );
    await drag.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 48));
    expect(positions.first.pixels, lessThan(0));
    expect(
      positions.map((p) => p.pixels),
      everyElement(positions.first.pixels),
    );
    await tester.pumpAndSettle();
    expect(positions.map((p) => p.pixels), everyElement(0));
  });

  testWidgets('所有行组回收后同帖保留横滑位置，换帖复用同一解析结果时清空', (tester) async {
    final parts = _slices(_table());
    final document = RenderInteractionState();
    List<ScrollPosition> positions() => tester
        .stateList<ScrollableState>(find.byType(Scrollable))
        .map((s) => s.position)
        .where((p) => p.axis == Axis.horizontal)
        .toList();
    await tester.pumpWidget(_page(parts, interactionState: document));
    positions().first.jumpTo(50);
    await tester.pumpAndSettle();
    await tester.pumpWidget(_page([]));
    expect(positions(), isEmpty);

    await tester.pumpWidget(_page(parts, interactionState: document));
    expect(positions(), hasLength(3));
    expect(positions().map((p) => p.pixels), everyElement(50));
    await tester.pumpWidget(
      _page(parts, interactionState: RenderInteractionState()),
    );
    expect(positions(), hasLength(3));
    expect(positions().map((p) => p.pixels), everyElement(0));
  });

  testWidgets('行组同步横滑和重新挂载，链接、跨组复制和全屏仍使用原表', (tester) async {
    final table = _table();
    final parts = _slices(table);
    TableNode? opened;
    String? tapped;
    Widget page(List<TableNode> nodes) => _page(
      nodes,
      link: (_, href) => tapped = href,
      open: (_, node, _) => opened = node,
    );
    await tester.pumpWidget(page(parts));
    await tester.pumpAndSettle();
    final actions = find.text('9×4');
    expect(actions, findsNWidgets(2));
    await tester.tap(actions.first);
    expect(opened, same(table));
    final scope = tester.widget<SelectionScope>(
      find.byType(SelectionScope).first,
    );
    final registry = scope.controller.registry;
    final blocks = registry.orderedBlocks();
    final copied = SelectionExporter(registry).export(
      DocumentSelection(
        base: DocumentPosition(blockId: blocks.first.id, renderOffset: 0),
        extent: DocumentPosition(blockId: blocks.last.id, renderOffset: 5),
      ),
    );
    expect(copied!.plainText, contains('link3'));
    expect(copied.plainText, contains('quote'));
    expect(copied.plainText, endsWith('last8'));
    await tester.tapAt(registry.byId(blocks[4].id)!.globalRect()!.center);
    await tester.pumpAndSettle();
    expect(tapped, 'https://example.com/1');
    List<ScrollPosition> horizontal() => tester
        .stateList<ScrollableState>(find.byType(Scrollable))
        .where((s) => s.position.axis == Axis.horizontal)
        .map((s) => s.position)
        .toList();
    final positions = horizontal();
    expect(positions, hasLength(3));
    positions[1].jumpTo(50);
    await tester.pumpAndSettle();
    expect(positions.map((p) => p.pixels), everyElement(50));
    await tester.pumpWidget(page(parts.take(2).toList()));
    await tester.pumpWidget(page(parts));
    await tester.pumpAndSettle();
    expect(horizontal().map((p) => p.pixels), everyElement(50));
    await tester.drag(find.byType(TableContentRow).at(1), const Offset(-60, 0));
    await tester.pumpAndSettle();
    expect(horizontal().first.pixels, greaterThan(50));
    expect(
      horizontal().map((p) => p.pixels),
      everyElement(horizontal().first.pixels),
    );
  });

  testWidgets('预热以整表宽度登记，按实际列宽和对齐预排富文本', (tester) async {
    final table = _table(mixed: false);
    final parts = _slices(table);
    await tester.pumpWidget(_page([parts.first]));
    await tester.pumpAndSettle();
    final sample = ParagraphWarmupProbe.snapshot()!;
    expect(sample.maxWidth, 320);
    final ctx = tester.element(find.byType(FluxdoRender));
    final cursor = TableWarmupCursor();
    int warm(int budget) => ParagraphWarmup.warmParagraphs(
      nodes: parts,
      ctx: sample,
      context: ctx,
      totalImagesInPost: 0,
      tableCursor: cursor,
      budgetMicros: budget,
    );
    expect(warm(-1), 0);
    expect(warm(1 << 30), -1);
    final misses = ParagraphLayoutCache.misses;
    final hits = ParagraphLayoutCache.hits;
    await tester.pumpWidget(_page(parts));
    await tester.pumpAndSettle();
    expect(ParagraphLayoutCache.hits, greaterThan(hits));
    expect(ParagraphLayoutCache.misses, misses);
  });

  testWidgets('连续表格超过段落预热额度后仍可复用列宽，同表分段不重复计费', (tester) async {
    await tester.pumpWidget(
      _page(
        [_table()],
        style: FluxdoTableStyle.card,
        widthMode: FluxdoTableWidthMode.fixed,
      ),
    );
    final sample = ParagraphWarmupProbe.snapshot()!;
    final tables = List.generate(32, (_) => _table(mixed: false));
    final before = ParagraphWarmup.warmedParagraphs;
    final next = ParagraphWarmup.warmParagraphs(
      nodes: tables.expand(_slices).toList(),
      ctx: sample,
      context: tester.element(find.byType(FluxdoRender)),
      totalImagesInPost: 0,
      tableCursor: TableWarmupCursor(),
      budgetMicros: 1000000,
    );
    expect(next, -1);
    expect(ParagraphWarmup.warmedParagraphs - before, 128);
    bool measured(TableNode table) => TableColumnLayout.measure(
      table,
      sample.baseStyle,
      sample.tableHeaderStyle!,
      sample.env.textScaler,
      isFixedWidth: true,
      shouldYield: () => true,
    ).isComplete;
    expect(measured(tables[11]), isTrue);
    expect(measured(tables.last), isFalse);
  });

  test('固定限宽和自动模式切换时，保持原有列宽和折行依据', () {
    final table = _table();
    const style = TextStyle(fontSize: 14);
    TableColumnLayout measure(bool fixed) => TableColumnLayout.measure(
      table,
      style,
      style,
      TextScaler.noScaling,
      isFixedWidth: fixed,
    );
    for (final card in [false, true]) {
      final auto = measure(false);
      final narrow = auto.widthsFor(170, isCard: card);
      final expected = auto
          .widthsFor(null, isCard: card)
          .map((w) => w.clamp(60.0, 200.0));
      final fixed = measure(true);
      final widths = fixed.widthsFor(320, isCard: card);
      expect(widths, orderedEquals(expected));
      expect(fixed.widthsFor(600, isCard: card), same(widths));
      expect(
        measure(false).widthsFor(170, isCard: card),
        orderedEquals(narrow),
      );
    }
  });

  test('列宽测量可以中断，后续分段复用完整结果，缩放变化重新测量', () {
    final table = _table();
    const style = TextStyle(fontSize: 14);
    var calls = 0;
    final partial = TableColumnLayout.measure(
      table,
      style,
      style,
      TextScaler.noScaling,
      shouldYield: () => ++calls == 5,
    );
    expect(partial.isComplete, isFalse);
    final completed = TableColumnLayout.measure(
      _slices(table).last,
      style,
      style,
      TextScaler.noScaling,
    );
    expect(completed, same(partial));
    expect(completed.isComplete, isTrue);
    List<double> widths(double width) =>
        completed.widthsFor(width, isCard: false);
    final first = widths(320);
    expect(widths(320), same(first));
    expect(widths(480), isNot(same(first)));
    expect(
      TableColumnLayout.measure(
        table,
        style,
        style,
        const TextScaler.linear(2),
      ),
      isNot(same(completed)),
    );
  });
}
