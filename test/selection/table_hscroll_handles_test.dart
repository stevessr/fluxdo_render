/// 验证表格（及其他内部滚动容器）横向滚动时的选区托柄与工具栏同步行为:
/// 1. 选中表格内文字后横滑表格，左右托柄实时跟随移动（不偏移滞留）；
/// 2. 横滑使某侧端点滚出表格可视区时该侧托柄自动 Offstage 隐藏，
///    横滑滚回表格内时立即恢复可见且与文字对齐（不消失、不错位）；
/// 3. 跨「表格外段落 + 表格内单元格」选区横滑表格时，表外端点保持静止，
///    不被表格横向补偿误伤；
/// 4. 整个选区滚出表格可视区再滚回时，工具栏随可见性自动隐藏与恢复。
library;

import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/src/node/node.dart';
import 'package:fluxdo_render/src/render/node_factory.dart';
import 'package:fluxdo_render/src/selection/selection_exporter.dart';
import 'package:fluxdo_render/src/selection/selection_geometry.dart';
import 'package:fluxdo_render/src/selection/selection_registry.dart';
import 'package:fluxdo_render/src/selection/selection_scope.dart';
import 'package:fluxdo_render/src/widget/fluxdo_render.dart';
import 'package:fluxdo_render/src/widget/selection_content_layer.dart';

void main() {
  // 含不可断长标识符的宽表（纯浏览器策略下 sum(min-content) > 320px → 稳定触发横向滚动）。
  const wideTableHtmlCols = TableNode(
    id: 'tbl',
    columnCount: 5,
    hasHeader: true,
    rows: [
      [
        TableCellData(
          isHeader: true,
          children: [
            ParagraphNode(
              id: 'h0',
              inlines: [TextRun('column_alpha_wide')],
            ),
          ],
        ),
        TableCellData(
          isHeader: true,
          children: [
            ParagraphNode(
              id: 'h1',
              inlines: [TextRun('column_beta_wide')],
            ),
          ],
        ),
        TableCellData(
          isHeader: true,
          children: [
            ParagraphNode(
              id: 'h2',
              inlines: [TextRun('column_gamma_wide')],
            ),
          ],
        ),
        TableCellData(
          isHeader: true,
          children: [
            ParagraphNode(
              id: 'h3',
              inlines: [TextRun('column_delta_wide')],
            ),
          ],
        ),
        TableCellData(
          isHeader: true,
          children: [
            ParagraphNode(
              id: 'h4',
              inlines: [TextRun('column_epsilon_wide')],
            ),
          ],
        ),
      ],
      [
        TableCellData(
          children: [
            ParagraphNode(
              id: 'c0',
              inlines: [TextRun('帖子被标记为解决方案')],
            ),
          ],
        ),
        TableCellData(
          children: [
            ParagraphNode(
              id: 'c1',
              inlines: [TextRun('+10')],
            ),
          ],
        ),
        TableCellData(
          children: [
            ParagraphNode(
              id: 'c2',
              inlines: [TextRun('解决了快问快答的问题获得10分')],
            ),
          ],
        ),
        TableCellData(
          children: [
            ParagraphNode(
              id: 'c3',
              inlines: [TextRun('仅限快问快答分区生效')],
            ),
          ],
        ),
        TableCellData(
          children: [
            ParagraphNode(
              id: 'c4',
              inlines: [TextRun('全体已注册用户均可参与')],
            ),
          ],
        ),
      ],
    ],
  );

  Future<({SelectionController controller, ScrollableState hScrollable})>
      mountTable(
    WidgetTester tester, {
    bool withOuterParagraph = false,
  }) async {
    final controller = SelectionController(SelectionRegistry());
    final nodes = <BlockNode>[
      if (withOuterParagraph)
        const ParagraphNode(
          id: 'outer_p',
          inlines: [TextRun('表格外面的普通正文段落用于跨块验证')],
        ),
      wideTableHtmlCols,
    ];
    // 为表格内 cell 分配稳定递增文档序（模拟 FluxdoRender 行为）。
    var seq = withOuterParagraph ? 1 : 0;
    final orders = <BlockNode, int>{};
    if (withOuterParagraph) orders[nodes.first] = 0;
    for (final row in wideTableHtmlCols.rows) {
      for (final cell in row) {
        for (final child in cell.children) {
          orders[child] = seq++;
        }
      }
    }
    final orderedFactory = NodeFactory(docOrders: orders);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: SizedBox(
              width: 320,
              child: SelectionScope(
                controller: controller,
                child: SelectionContentLayer(
                  controller: controller,
                  onQuoteRequest: null,
                  onCopyQuoteRequest: null,
                  onCopyToast: null,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      for (final n in nodes)
                        Builder(builder: (c) => orderedFactory.build(c, n)),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final hScrollable = tester
        .stateList<ScrollableState>(find.byType(Scrollable))
        .firstWhere(
          (s) => axisDirectionToAxis(s.axisDirection) == Axis.horizontal,
        );
    expect(hScrollable.position.maxScrollExtent, greaterThan(150));
    return (controller: controller, hScrollable: hScrollable);
  }

  /// 通过触摸长按触发选区与托柄显示。
  Future<void> longPressSelect(WidgetTester tester, Offset pos) async {
    final g = await tester.startGesture(pos, kind: PointerDeviceKind.touch);
    await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
    await g.up();
    await tester.pumpAndSettle();
  }

  /// 读取 Overlay 中 SelectionHandlesController 渲染的 [start, end] 两个手柄。
  ({
    Positioned startPos,
    Offstage startOffstage,
    Positioned endPos,
    Offstage endOffstage,
  }) findHandles(WidgetTester tester) {
    final positioned = tester
        .widgetList<Positioned>(
          find.byWidgetPredicate(
            (w) =>
                w is Positioned &&
                w.child is Offstage &&
                (w.child as Offstage).child is TapRegion,
          ),
        )
        .toList();
    expect(positioned, hasLength(2), reason: '应存在左右两个选区托柄槽位');
    return (
      startPos: positioned[0],
      startOffstage: positioned[0].child as Offstage,
      endPos: positioned[1],
      endOffstage: positioned[1].child as Offstage,
    );
  }

  testWidgets('选中表格文字后横滑表格，左右托柄实时跟随不偏移', (tester) async {
    final (:controller, :hScrollable) = await mountTable(tester);

    // 定位第 1 列数据行「帖子被标记为解决方案」（表头 5 格 → 数据首格索引 5）。
    final cellBlock = controller.registry.orderedBlocks()[5];
    final cellRect = controller.registry.byId(cellBlock.id)!.globalRect()!;
    await longPressSelect(tester, cellRect.center);

    expect(controller.selection, isNotNull);
    final exporter = SelectionExporter(controller.registry);
    final anchorsBefore = exporter.endpointAnchors(controller.selection)!;
    final handlesBefore = findHandles(tester);
    expect(handlesBefore.startOffstage.offstage, isFalse);
    expect(handlesBefore.endOffstage.offstage, isFalse);
    final startDxOffsetBefore =
        handlesBefore.startPos.left! - anchorsBefore.start.dx;
    final endDxOffsetBefore = handlesBefore.endPos.left! - anchorsBefore.end.dx;

    // 横向滚动表格 36px（单帧立刻检查，验证同帧补偿无滞后偏移）。
    hScrollable.position.jumpTo(36);
    await tester.pump();
    final handlesMid = findHandles(tester);
    expect(
      handlesMid.startPos.left!,
      closeTo(handlesBefore.startPos.left! - 36, 1.0),
      reason: '横滑同帧左柄应随表格同步左移 36px',
    );
    expect(
      handlesMid.endPos.left!,
      closeTo(handlesBefore.endPos.left! - 36, 1.0),
      reason: '横滑同帧右柄应随表格同步左移 36px',
    );

    // 帧后稳定态再校验：与文字真实锚点差值保持不变（零漂移、无残留补偿）。
    await tester.pumpAndSettle();
    final anchorsAfter = exporter.endpointAnchors(controller.selection)!;
    final handlesAfter = findHandles(tester);
    expect(
      handlesAfter.startPos.left! - anchorsAfter.start.dx,
      closeTo(startDxOffsetBefore, 0.5),
    );
    expect(
      handlesAfter.endPos.left! - anchorsAfter.end.dx,
      closeTo(endDxOffsetBefore, 0.5),
    );
  });

  testWidgets('跨列选区滚出左边界时左柄隐藏，滚回后左柄立即恢复且双柄对齐',
      (tester) async {
    final (:controller, :hScrollable) = await mountTable(tester);

    // 先长按起选触发触摸托柄，再把选区扩展为第 1 列 → 第 5 列。
    final blocks = controller.registry.orderedBlocks();
    final col0 = blocks[5]; // 帖子被标记为解决方案
    final colLast = blocks[9]; // 全体已注册用户均可参与
    final col0Rect = controller.registry.byId(col0.id)!.globalRect()!;
    await longPressSelect(tester, col0Rect.center);

    controller.selection = DocumentSelection(
      base: DocumentPosition(blockId: col0.id, renderOffset: 2),
      extent: DocumentPosition(blockId: colLast.id, renderOffset: 8),
    );
    await tester.pumpAndSettle();

    // 表格滚到最右：第 1 列起点滚出表格左边界，第 3 列终点在可视区内。
    hScrollable.position.jumpTo(hScrollable.position.maxScrollExtent);
    await tester.pumpAndSettle();

    final atRight = findHandles(tester);
    expect(
      atRight.startOffstage.offstage,
      isTrue,
      reason: '左端点滚出表格左边界时左柄应 Offstage 隐藏',
    );
    expect(
      atRight.endOffstage.offstage,
      isFalse,
      reason: '右端点仍在表格可视区内，右柄应保持可见',
    );

    // 再把表格滚回最左：第 1 列起点重新回到表格可视区内。
    hScrollable.position.jumpTo(0);
    await tester.pumpAndSettle();

    final backLeft = findHandles(tester);
    final exporter = SelectionExporter(controller.registry);
    final anchors = exporter.endpointAnchors(controller.selection)!;
    expect(
      backLeft.startOffstage.offstage,
      isFalse,
      reason: '表格滚回后左柄必须重新显示，不能消失',
    );
    expect(
      backLeft.startPos.left!,
      closeTo(anchors.start.dx - 22, 18),
      reason: '左柄应紧贴第 1 列起点锚点',
    );
  });

  testWidgets('跨表格内外选区横滑表格时，表外手柄不动、表内手柄同步跟随',
      (tester) async {
    final (:controller, :hScrollable) =
        await mountTable(tester, withOuterParagraph: true);

    final blocks = controller.registry.orderedBlocks();
    final outerP = blocks[0];
    final col0 = blocks[6]; // 外段落(0) + 表头 5 格(1..5) → 数据行第 1 列(6)
    final outerRect = controller.registry.byId(outerP.id)!.globalRect()!;
    await longPressSelect(tester, outerRect.center);

    controller.selection = DocumentSelection(
      base: DocumentPosition(blockId: outerP.id, renderOffset: 2),
      extent: DocumentPosition(blockId: col0.id, renderOffset: 6),
    );
    await tester.pumpAndSettle();

    final before = findHandles(tester);
    final outerLeftBefore = before.startPos.left!;
    final innerLeftBefore = before.endPos.left!;

    // 横滑表格 40px（同帧与稳态均检查）。
    hScrollable.position.jumpTo(40);
    await tester.pump();
    final mid = findHandles(tester);
    expect(
      mid.startPos.left!,
      closeTo(outerLeftBefore, 0.5),
      reason: '表外段落的左柄同帧不应被表格横向补偿误移',
    );
    expect(
      mid.endPos.left!,
      closeTo(innerLeftBefore - 40, 1.0),
      reason: '表内右柄同帧应同步左移 40px',
    );

    await tester.pumpAndSettle();
    final after = findHandles(tester);
    expect(after.startPos.left!, closeTo(outerLeftBefore, 0.5));
    expect(after.endPos.left!, closeTo(innerLeftBefore - 40, 1.0));
  });

  testWidgets('整段选区被横滑完全滚出表格后双柄与工具栏隐藏，滚回后自动恢复',
      (tester) async {
    final (:controller, :hScrollable) = await mountTable(tester);

    final col0 = controller.registry.orderedBlocks()[5];
    final col0Rect = controller.registry.byId(col0.id)!.globalRect()!;
    await longPressSelect(tester, col0Rect.center);

    expect(find.text('Copy'), findsOneWidget);

    // 滚到最右，第 1 列整段滚出表格可视区。
    hScrollable.position.jumpTo(hScrollable.position.maxScrollExtent);
    await tester.pumpAndSettle();

    final hidden = findHandles(tester);
    expect(hidden.startOffstage.offstage, isTrue);
    expect(hidden.endOffstage.offstage, isTrue);
    expect(find.text('Copy'), findsNothing, reason: '选区完全滚出表格后工具栏应隐藏');

    // 滚回最左，双柄与工具栏全部自动恢复。
    hScrollable.position.jumpTo(0);
    await tester.pumpAndSettle();

    final restored = findHandles(tester);
    expect(restored.startOffstage.offstage, isFalse);
    expect(restored.endOffstage.offstage, isFalse);
    expect(find.text('Copy'), findsOneWidget, reason: '滚回可视区后工具栏应自动恢复');
  });

  testWidgets('选区落在表格内时悬浮工具栏出现「全屏表格」并可打开，表外段落不出现',
      (tester) async {
    TableNode? openedTable;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: 360,
              child: FluxdoRender(
                cookedHtml:
                    '<p>表外说明段落文本</p>'
                    '<table><thead><tr><th>列一</th><th>列二</th></tr></thead>'
                    '<tbody><tr><td>单元格测试内容</td><td>100</td></tr></tbody></table>',
                onOpenTableFullscreen: (_, node, _) => openedTable = node,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    final scope = tester.widget<SelectionScope>(find.byType(SelectionScope));
    final controller = scope.controller;
    final blocks = controller.registry.orderedBlocks();
    // blocks[0] 是表外段落，blocks[3] 是「单元格测试内容」
    final outerRect = controller.registry.byId(blocks.first.id)!.globalRect()!;
    await longPressSelect(tester, outerRect.center);
    expect(find.text('Copy'), findsOneWidget);
    expect(find.text('全屏表格'), findsNothing);

    // 改选表格内单元格文字：工具栏出现「全屏表格」
    final cellRect = controller.registry.byId(blocks[3].id)!.globalRect()!;
    await longPressSelect(tester, cellRect.center);
    expect(find.text('全屏表格'), findsOneWidget);

    await tester.tap(find.text('全屏表格'));
    await tester.pumpAndSettle();
    expect(openedTable, isNotNull);
    expect(controller.selection, isNull);
  });
}
