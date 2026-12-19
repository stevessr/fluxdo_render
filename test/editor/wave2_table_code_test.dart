/// 波次 2 回归测试：E11（表格语义结构/对齐/快捷键/序列化）与 E12（代码块原位编辑/
/// 主动落盘/语言选项保留/快捷键/窄屏顶栏防溢出）。
library;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/editor.dart';
import 'package:fluxdo_render/fluxdo_render.dart';
import 'package:fluxdo_render/src/editor/model/island_inline_serializer.dart';
import 'package:fluxdo_render/src/editor/semantic_editor/semantic_editor.dart';
import 'package:fluxdo_render/src/editor/widget/editor_pending_edit_target.dart';
import 'package:fluxdo_render/src/editor/widget/editor_table_grid.dart';
import 'package:material_ui/material_ui.dart';

SemanticNode _sectionedTableDoc() => SemanticNode(
  'doc',
  content: [
    SemanticNode(
      'table',
      attrs: {'data-table': 't1'},
      content: [
        SemanticNode(
          'table_head',
          attrs: {'data-head': 'h1'},
          content: [
            SemanticNode(
              'table_row',
              attrs: {'data-row': 'head-0'},
              content: [
                SemanticNode(
                  'table_cell',
                  attrs: {
                    'header': true,
                    'style': 'text-align:left',
                    'data-cell': 'h0',
                  },
                  content: [SemanticNode('text', text: '列一')],
                ),
                SemanticNode(
                  'table_cell',
                  attrs: {
                    'header': true,
                    'style': 'text-align:right',
                    'data-cell': 'h1',
                  },
                  content: [SemanticNode('text', text: '列二')],
                ),
              ],
            ),
          ],
        ),
        SemanticNode(
          'table_body',
          attrs: {'data-body': 'b1'},
          content: [
            SemanticNode(
              'table_row',
              attrs: {'data-row': 'body-0'},
              content: [
                SemanticNode(
                  'table_cell',
                  attrs: {
                    'header': false,
                    'style': 'text-align:left',
                    'data-cell': 'r1c0',
                  },
                  content: [SemanticNode('text', text: 'A1')],
                ),
                SemanticNode(
                  'table_cell',
                  attrs: {
                    'header': false,
                    'style': 'text-align:right',
                    'data-cell': 'r1c1',
                  },
                  content: [SemanticNode('text', text: 'B1')],
                ),
              ],
            ),
            SemanticNode(
              'table_row',
              attrs: {'data-row': 'body-1'},
              content: [
                SemanticNode(
                  'table_cell',
                  attrs: {
                    'header': false,
                    'style': 'text-align:left',
                    'data-cell': 'r2c0',
                  },
                  content: [SemanticNode('text', text: 'A2')],
                ),
                SemanticNode(
                  'table_cell',
                  attrs: {
                    'header': false,
                    'style': 'text-align:right',
                    'data-cell': 'r2c1',
                  },
                  content: [SemanticNode('text', text: 'B2')],
                ),
              ],
            ),
          ],
        ),
      ],
    ),
  ],
);

TableNode _simpleTableNode({
  bool hasHeader = true,
  List<TextAlign?> alignments = const [TextAlign.left, TextAlign.right],
  List<List<String>> rows = const [
    ['H1', 'H2'],
    ['C1', 'C2'],
  ],
}) {
  return TableNode(
    id: 'tbl',
    columnCount: rows.isEmpty ? 0 : rows.first.length,
    hasHeader: hasHeader,
    rowSourceIds: [for (var r = 0; r < rows.length; r++) 'row-$r'],
    rows: [
      for (var r = 0; r < rows.length; r++)
        [
          for (var c = 0; c < rows[r].length; c++)
            TableCellData(
              sourceId: 'cell-$r-$c',
              isHeader: hasHeader && r == 0,
              alignment: c < alignments.length ? alignments[c] : null,
              children: [
                ParagraphNode(
                  id: 'p-$r-$c',
                  inlines: [TextRun(rows[r][c])],
                ),
              ],
            ),
        ],
    ],
  );
}

/// 模拟宿主 `RichComposerEditor.deactivate()`（自顶向下卸载、widget 树锁定期间）
/// 主动调用 `commitPendingInlineEdit()` / `FluxdoEditorContentActions.commitPendingInlineEdits()`（修补 #9a）。
class _DeactivateCommitHost extends StatefulWidget {
  const _DeactivateCommitHost({
    required this.onDeactivate,
    required this.child,
  });

  final VoidCallback onDeactivate;
  final Widget child;

  @override
  State<_DeactivateCommitHost> createState() => _DeactivateCommitHostState();
}

class _DeactivateCommitHostState extends State<_DeactivateCommitHost> {
  @override
  void deactivate() {
    widget.onDeactivate();
    super.deactivate();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // =========================================================================
  // 1. E11 序列化（P1-27 / #9c / #C3 / #C5）
  // =========================================================================
  group('E11 序列化：图片 alt / 岛内行内递归透传 / 表格单次管道转义', () {
    test('#C5: escapeImageAlt 与 token_serializer 保持双射，不破坏 ![\\_test\\_]', () {
      expect(
        escapeImageAlt('line1\r\nline2\n[a]|`b` \\_test\\_ *bar* ~baz~'),
        r'line1 line2 \[a\]\|\`b\` \_test\_ *bar* ~baz~',
      );
      // 受管字符前的反斜杠按 2n+1 转义、末尾反斜杠翻倍，构成无损双射
      expect(escapeImageAlt(r'a\|b\'), r'a\\\|b\\');
      expect(escapeImageAlt(r'\_test\_'), r'\_test\_');
      final img = const ImageRun(
        src: 'upload://abc.png',
        origSrc: 'upload://abc.png',
        alt: '图_1 [v1]|*ok*\nline2',
        origWidth: 120,
        origHeight: 80,
        scale: 75,
      );
      expect(
        serializeImageRun(img),
        r'![图_1 \[v1\]\|*ok* line2|120x80, 75%](upload://abc.png)',
      );
    });

    test('#C3 / P1-27: serializeIslandInlines 双参数全递归透传与动态反引号', () {
      final inlines = <InlineNode>[
        StrongRun(
          children: [
            const TextRun('a*b'),
            const LineBreakRun(soft: true),
            EmRun(children: const [TextRun('foo_bar _edge_')]),
          ],
        ),
        const TextRun(' '),
        ColoredRun(
          colorRaw: '#f00',
          children: [
            const TextRun('~~del~~ ~single~'),
            const LineBreakRun(soft: false),
            SizedRun(
              scale: 1.2,
              pctRaw: '120',
              children: [
                StyledRun(
                  kind: InlineStyleKind.mark,
                  children: const [
                    TextRun('[x]<y>'),
                    LineBreakRun(soft: true),
                  ],
                ),
              ],
            ),
          ],
        ),
        const TextRun(' '),
        const SpoilerRun(
          children: [TextRun(r'a\b'), LineBreakRun(soft: true)],
        ),
        const TextRun(' '),
        const LinkRun(
          href: 'https://example.com',
          children: [TextRun('link*1'), LineBreakRun(soft: true)],
        ),
      ];

      final out = serializeIslandInlines(
        inlines,
        escapeText: true,
        preserveLineBreaksAsBr: true,
      );
      expect(
        out,
        r'**a\*b<br>*foo_bar \_edge\_*** '
        r'[color=#f00]\~\~del\~\~ ~single~<br>[size=120]<mark>\[x\]\<y><br></mark>[/size][/color] '
        r'[spoiler]a\\b<br>[/spoiler] '
        r'[link\*1<br>](https://example.com)',
      );

      // CommonMark 6.1 行内代码动态最短未冲突反引号与首尾空白/反引号补空格
      expect(
        serializeIslandInlines(const [InlineCodeRun('a`b')]),
        '``a`b``',
      );
      expect(
        serializeIslandInlines(const [InlineCodeRun('``code``')]),
        '` ``code`` `',
      );
      expect(
        serializeIslandInlines(const [InlineCodeRun(' a ')]),
        '`  a  `',
      );
      expect(
        serializeIslandInlines(const [InlineCodeRun('   ')]),
        '`   `',
      );
      expect(
        serializeIslandInlines(const [InlineCodeRun('`a` ``b``')]),
        '``` `a` ``b`` ```',
      );
    });

    test('#9c / P1-27: 表格管道单次转义防双重转义、保留 <br> 且保护带尺寸图片', () {
      final cell = TableCellData(
        children: [
          ParagraphNode(
            id: 'p1',
            inlines: [
              const TextRun('a | b'),
              const LineBreakRun(soft: true),
              const TextRun(r'c\|d'),
            ],
          ),
        ],
      );
      // tableCellToMarkdown 保留 <br> 且不预转 |（已转义反斜杠本身被转成 \\）
      final cellMd = tableCellToMarkdown(cell);
      expect(cellMd, r'a | b<br>c\\|d');

      // tableGridToMarkdown 仅对偶数前导反斜杠后的未转义 | 单次转义
      final gridMd = tableGridToMarkdown(
        [
          ['列1', '列2'],
          [cellMd, r'already \| escaped'],
        ],
        hasHeader: true,
        alignments: const [TextAlign.left, TextAlign.center],
      );
      expect(
        gridMd,
        '| 列1 | 列2 |\n'
        '| :--- | :---: |\n'
        r'| a \| b<br>c\\\|d | already \| escaped |',
      );

      // 再次经 tableGridToMarkdown 序列化时，已有 \| 保持幂等不变成 \\|
      final gridMd2 = tableGridToMarkdown([
        ['H'],
        [r'a \| b'],
      ]);
      expect(gridMd2, '| H |\n| --- |\n' r'| a \| b |');

      // 含带尺寸图片且 alt 内有 |：alt 内的 \| 不被双重转义，尺寸分隔符 | 单次转义
      final imgCell = TableCellData(
        children: [
          ParagraphNode(
            id: 'p_img',
            inlines: const [
              ImageRun(
                src: 'upload://pic.png',
                origSrc: 'upload://pic.png',
                alt: 'x|y',
                origWidth: 100,
                origHeight: 200,
              ),
            ],
          ),
        ],
      );
      final tableMd = serializeIslandNode(
        TableNode(
          id: 't_img',
          columnCount: 1,
          hasHeader: true,
          rows: [
            [
              TableCellData(
                isHeader: true,
                children: [
                  ParagraphNode(id: 'h', inlines: const [TextRun('图')]),
                ],
              ),
            ],
            [imgCell],
          ],
        ),
      );
      expect(
        tableMd,
        '| 图 |\n'
        '| --- |\n'
        r'| ![x\|y\|100x200](upload://pic.png) |',
      );
    });
  });

  // =========================================================================
  // 2. E11 表格结构语义、对齐、菜单、空表与快捷键
  // =========================================================================
  group('E11 表格语义结构与交互（P0-04 / P0-05 / P1-28 / P1-29 / Discourse）', () {
    testWidgets('table_head/table_body 精确分流：表头上方插行、下方插行、删表头行晋升与列对齐继承', (
      tester,
    ) async {
      final session = SemanticEditorSession(_sectionedTableDoc());
      addTearDown(session.dispose);
      EditorTableContext? currentCtx;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListenableBuilder(
              listenable: session.editor,
              builder: (context, _) {
                final block = session.editor.blocks
                    .whereType<IslandBlock>()
                    .single;
                return EditorTableGrid(
                  node: block.node as TableNode,
                  onChanged: (_) => fail('结构操作不应走 Markdown 回写'),
                  onNodeChanged: (node) =>
                      session.editor.updateIslandNode(block.id, node),
                  commitEditing: (_) async => true,
                  onEditingContextChanged: (ctx) => currentCtx = ctx,
                );
              },
            ),
          ),
        ),
      );

      Future<EditorTableActionResult> runAction(
        EditorTableContext ctx,
        EditorTableAction action,
      ) async {
        final future = ctx.execute(action);
        await tester.pump();
        await tester.pump();
        final res = await future;
        await tester.pumpAndSettle();
        return res;
      }

      // 1) 点表头首格进入编辑，触发 rowBefore（表头上方插行）
      await tester.tap(find.text('列一'));
      await tester.pumpAndSettle();
      expect(currentCtx, isNotNull);
      expect(currentCtx!.columnAlignment, TextAlign.left);

      var result = await runAction(currentCtx!, EditorTableAction.rowBefore);
      expect(result, EditorTableActionResult.success);

      var table = session.tree.content.single;
      var head = table.content.firstWhere((n) => n.type == 'table_head');
      var body = table.content.firstWhere((n) => n.type == 'table_body');
      expect(head.attrs['data-head'], 'h1');
      expect(body.attrs['data-body'], 'b1');
      expect(head.content.length, 1, reason: '表头仍仅含 1 行（新插入的首行）');
      expect(body.content.length, 3, reason: '原表头降级进 table_body 首行');
      expect(head.content.first.content[0].attrs['header'], true);
      expect(
        head.content.first.content[0].attrs['style'],
        'text-align:left',
        reason: '新表头行继承第 0 列左对齐',
      );
      expect(
        head.content.first.content[1].attrs['style'],
        'text-align:right',
        reason: '新表头行继承第 1 列右对齐',
      );
      expect(body.content.first.attrs['data-row'], 'head-0');
      expect(body.content.first.content[0].attrs['header'], false);
      expect(body.content.first.content[0].attrs['data-cell'], 'h0');

      // 2) 在新表头行下方插行（rowAfter）：新行进入 table_body，不污染 table_head
      result = await runAction(currentCtx!, EditorTableAction.rowAfter);
      expect(result, EditorTableActionResult.success);

      table = session.tree.content.single;
      head = table.content.firstWhere((n) => n.type == 'table_head');
      body = table.content.firstWhere((n) => n.type == 'table_body');
      expect(head.content.length, 1);
      expect(body.content.length, 4);
      expect(body.content.first.content[0].attrs['header'], false);
      expect(body.content.first.content[1].attrs['style'], 'text-align:right');

      // 3) 删去当前表头行（deleteRow at r=0）：次行自动晋升为新表头并留在 table_head
      final session2 = SemanticEditorSession(_sectionedTableDoc());
      addTearDown(session2.dispose);
      EditorTableContext? ctx2;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListenableBuilder(
              listenable: session2.editor,
              builder: (context, _) {
                final block = session2.editor.blocks
                    .whereType<IslandBlock>()
                    .single;
                return EditorTableGrid(
                  node: block.node as TableNode,
                  onChanged: (_) => fail('结构操作不应走 Markdown 回写'),
                  onNodeChanged: (node) =>
                      session2.editor.updateIslandNode(block.id, node),
                  commitEditing: (_) async => true,
                  onEditingContextChanged: (ctx) => ctx2 = ctx,
                );
              },
            ),
          ),
        ),
      );
      await tester.tap(find.text('列一'));
      await tester.pumpAndSettle();
      final delRes = await runAction(ctx2!, EditorTableAction.deleteRow);
      expect(delRes, EditorTableActionResult.success);

      final t2 = session2.tree.content.single;
      final head2 = t2.content.firstWhere((n) => n.type == 'table_head');
      final body2 = t2.content.firstWhere((n) => n.type == 'table_body');
      expect(head2.content.length, 1);
      expect(
        head2.content.single.attrs['data-row'],
        'body-0',
        reason: '原首数据行自动晋升为表头行且保留行未知属性',
      );
      expect(head2.content.single.content[0].attrs['header'], true);
      expect(head2.content.single.content[0].attrs['data-cell'], 'r1c0');
      expect(head2.content.single.content[0].attrs['style'], 'text-align:left');
      expect(body2.content.length, 1);
      expect(body2.content.single.attrs['data-row'], 'body-1');
    });

    testWidgets('列对齐：EditorTableContext 切换与二次点击清除 + 桌面列柄菜单对齐项', (
      tester,
    ) async {
      final session = SemanticEditorSession(_sectionedTableDoc());
      addTearDown(session.dispose);
      EditorTableContext? currentCtx;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListenableBuilder(
              listenable: session.editor,
              builder: (context, _) {
                final block = session.editor.blocks
                    .whereType<IslandBlock>()
                    .single;
                return EditorTableGrid(
                  node: block.node as TableNode,
                  onChanged: (_) => fail('结构操作不应走 Markdown'),
                  onNodeChanged: (node) =>
                      session.editor.updateIslandNode(block.id, node),
                  commitEditing: (_) async => true,
                  onEditingContextChanged: (ctx) => currentCtx = ctx,
                );
              },
            ),
          ),
        ),
      );

      await tester.tap(find.text('列一'));
      await tester.pumpAndSettle();
      expect(currentCtx!.columnAlignment, TextAlign.left);
      expect(currentCtx!.enabled(EditorTableAction.alignCenter), isTrue);
      expect(
        currentCtx!.needsConfirmation(EditorTableAction.alignCenter),
        isFalse,
      );

      Future<EditorTableActionResult> runAlign(
        EditorTableContext ctx,
        EditorTableAction action,
      ) async {
        final future = ctx.execute(action);
        await tester.pump();
        await tester.pump();
        final res = await future;
        await tester.pumpAndSettle();
        return res;
      }

      // 切换第 0 列为居中
      expect(
        await runAlign(currentCtx!, EditorTableAction.alignCenter),
        EditorTableActionResult.success,
      );
      expect(currentCtx!.columnAlignment, TextAlign.center);
      for (final section in session.tree.content.single.content) {
        for (final row in section.content) {
          expect(row.content[0].attrs['style'], 'text-align:center');
        }
      }

      // 再次点击居中：清除为默认 null（语义层移除 style 键，不留 null 键）
      expect(
        await runAlign(currentCtx!, EditorTableAction.alignCenter),
        EditorTableActionResult.success,
      );
      expect(currentCtx!.columnAlignment, isNull);
      for (final section in session.tree.content.single.content) {
        for (final row in section.content) {
          expect(row.content[0].attrs.containsKey('style'), isFalse);
        }
      }

      // 桌面鼠标 hover 后点击顶部列柄，打开列柄菜单并切换右对齐
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);
      await mouse.moveTo(tester.getCenter(find.text('列一')));
      await tester.pumpAndSettle();

      // 顶部列柄位于首格上方约 10px 处
      final cellTopLeft = tester.getTopLeft(find.text('列一'));
      await tester.tapAt(Offset(cellTopLeft.dx + 20, cellTopLeft.dy - 14));
      await tester.pumpAndSettle();
      expect(find.text('左对齐'), findsOneWidget);
      expect(find.text('居中'), findsOneWidget);
      expect(find.text('右对齐'), findsOneWidget);

      await tester.tap(find.text('右对齐'));
      await tester.pumpAndSettle();
      for (final section in session.tree.content.single.content) {
        for (final row in section.content) {
          expect(row.content[0].attrs['style'], 'text-align:right');
        }
      }
    });

    testWidgets('P1-29: 行柄菜单弹窗期间卸载或缩表越界不抛异常', (tester) async {
      final tableNotifier = ValueNotifier<TableNode>(_simpleTableNode());
      addTearDown(tableNotifier.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ValueListenableBuilder<TableNode>(
              valueListenable: tableNotifier,
              builder: (context, node, _) => EditorTableGrid(
                node: node,
                selected: true,
                onChanged: (_) {},
                onNodeChanged: (next) => tableNotifier.value = next,
              ),
            ),
          ),
        ),
      );

      // 打开第 1 行（索引 1）的行柄菜单（点击 C1 左侧行柄区域）
      final row1Left = tester.getTopLeft(find.text('C1'));
      await tester.tapAt(Offset(row1Left.dx - 16, row1Left.dy + 10));
      await tester.pumpAndSettle();
      expect(find.text('删除此行'), findsOneWidget);

      // 弹窗打开期间外部把表格缩为仅 1 行（原 r=1 已越界），随后点击菜单项不抛 RangeError
      tableNotifier.value = _simpleTableNode(
        rows: const [
          ['H1', 'H2'],
        ],
      );
      await tester.pump();
      await tester.tap(find.text('删除此行'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(tableNotifier.value.rows.length, 1);

      // 再次打开菜单后直接卸载表格组件，不抛 unmounted 异常
      final row0Left = tester.getTopLeft(find.text('H1'));
      await tester.tapAt(Offset(row0Left.dx - 16, row0Left.dy + 10));
      await tester.pumpAndSettle();
      expect(find.text('下方插入行'), findsOneWidget);

      await tester.pumpWidget(const MaterialApp(home: Scaffold()));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('P1-28: 空表格（rows=[] / columnCount=0）可正常渲染并增行增列', (
      tester,
    ) async {
      TableNode current = const TableNode(
        id: 'empty_tbl',
        rows: [],
        columnCount: 0,
        hasHeader: true,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => EditorTableGrid(
                node: current,
                selected: true,
                onChanged: (_) {},
                onNodeChanged: (next) => setState(() => current = next),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      await tester.tap(find.byTooltip('添加行'));
      await tester.pumpAndSettle();
      expect(current.rows.length, 1);
      expect(current.columnCount, 1);

      await tester.tap(find.byTooltip('添加列'));
      await tester.pumpAndSettle();
      expect(current.rows.length, 1);
      expect(current.columnCount, 2);
    });

    testWidgets('P0-04: commitEditing 返回 false 或抛异常时清理待回声队列不死锁', (
      tester,
    ) async {
      var mode = 'reject';
      TableNode current = _simpleTableNode();
      var nodeChangeCount = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => EditorTableGrid(
                node: current,
                selected: true,
                onChanged: (_) {},
                onNodeChanged: (next) {
                  nodeChangeCount++;
                  setState(() => current = next);
                },
                commitEditing: (md) async {
                  if (mode == 'reject') return false;
                  if (mode == 'throw') throw StateError('cook failed');
                  return true;
                },
              ),
            ),
          ),
        ),
      );

      // 1) 编辑单元格后提交被拒（返回 false）
      await tester.tap(find.text('C1'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(EditableText), '未落盘');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      // 应回滚为原值 C1，且队列已清空，后续加行结构操作立刻执行不死锁
      expect(find.text('C1'), findsOneWidget);

      await tester.tap(find.byTooltip('添加行'));
      await tester.pumpAndSettle();
      expect(nodeChangeCount, 1);
      expect(current.rows.length, 3);

      // 2) 编辑单元格后提交抛异常，同样不死锁
      mode = 'throw';
      await tester.tap(find.text('C2'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(EditableText), '异常值');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.text('C2'), findsOneWidget);

      await tester.tap(find.byTooltip('添加行'));
      await tester.pumpAndSettle();
      expect(nodeChangeCount, 2);
      expect(current.rows.length, 4);
    });

    testWidgets(
      '表格快捷键：Tab 切格/末格自动增行继承对齐、Shift+Tab 反向/首格退出、Esc 取消、Enter 提交、Shift+Enter 插入 <br>',
      (tester) async {
        TableNode current = _simpleTableNode();
        final committedMds = <String>[];
        var exitedCount = 0;

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: StatefulBuilder(
                builder: (context, setState) => EditorTableGrid(
                  node: current,
                  onChanged: (md) => committedMds.add(md),
                  onNodeChanged: (next) => setState(() => current = next),
                  commitEditing: (md) async {
                    committedMds.add(md);
                    return true;
                  },
                  onExitTable: () => exitedCount++,
                ),
              ),
            ),
          ),
        );

        // 1) 点 (0,0) -> Tab 到 (0,1) -> Tab 到 (1,0) -> Tab 到 (1,1) -> Tab 自动增行并聚焦 (2,0)
        await tester.tap(find.text('H1'));
        await tester.pumpAndSettle();
        expect(tester.widget<EditableText>(find.byType(EditableText)).controller.text, 'H1');

        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
        expect(tester.widget<EditableText>(find.byType(EditableText)).controller.text, 'H2');

        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
        expect(tester.widget<EditableText>(find.byType(EditableText)).controller.text, 'C1');

        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
        expect(tester.widget<EditableText>(find.byType(EditableText)).controller.text, 'C2');

        // 末行末列按 Tab：自动增行继承列对齐，并聚焦新行首列 (2, 0)
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
        expect(current.rows.length, 3);
        expect(current.rows[2][0].alignment, TextAlign.left);
        expect(current.rows[2][1].alignment, TextAlign.right);
        expect(find.byType(EditableText), findsOneWidget);
        expect(tester.widget<EditableText>(find.byType(EditableText)).controller.text, '');

        // 2) Shift+Enter 插入 <br> 不提交
        await tester.enterText(find.byType(EditableText), '第一行');
        final ctrl = tester.widget<EditableText>(find.byType(EditableText)).controller;
        ctrl.selection = TextSelection.collapsed(offset: ctrl.text.length);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.pump();
        expect(ctrl.text, '第一行<br>');
        expect(find.byType(EditableText), findsOneWidget);

        // 3) Esc 取消编辑，不提交本次修改
        final countBeforeEsc = committedMds.length;
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(committedMds.length, countBeforeEsc);
        expect(find.byType(EditableText), findsNothing);

        // 4) Enter 提交并退出编辑态
        await tester.tap(find.text('C1'));
        await tester.pumpAndSettle();
        await tester.enterText(find.byType(EditableText), 'C1-new');
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pumpAndSettle();
        expect(find.byType(EditableText), findsNothing);
        expect(committedMds.last, contains('C1-new'));

        // 5) composing 态下 Enter / Tab（含 KeyRepeatEvent 长按） / Esc 均不退出编辑态
        await tester.tap(find.text('H2'));
        await tester.pumpAndSettle();
        final composingCtrl = tester
            .widget<EditableText>(find.byType(EditableText))
            .controller;
        composingCtrl.value = const TextEditingValue(
          text: 'pinyin',
          selection: TextSelection.collapsed(offset: 6),
          composing: TextRange(start: 0, end: 6),
        );
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.tab);
        await tester.sendKeyRepeatEvent(LogicalKeyboardKey.tab);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        expect(find.byType(EditableText), findsOneWidget);

        // 退出 composing 后，长按 KeyRepeatEvent Tab 在表格内切换而不跳出表格，
        // 随后 Shift+Tab 回到 (0,0)，再按 Shift+Tab 退出表格触发 onExitTable
        composingCtrl.value = const TextEditingValue(
          text: 'H2',
          selection: TextSelection.collapsed(offset: 2),
        );
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.tab);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.tab);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.pumpAndSettle();
        expect(
          tester.widget<EditableText>(find.byType(EditableText)).controller.text,
          'H1',
        );

        // (0,0) 长按 Tab（Down -> (0,1), Repeat -> (1,0)）在表格内连续切格而不跳出表格
        await tester.sendKeyDownEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        await tester.sendKeyRepeatEvent(LogicalKeyboardKey.tab);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
        expect(
          tester.widget<EditableText>(find.byType(EditableText)).controller.text,
          'C1-new',
        );
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        await tester.sendKeyRepeatEvent(LogicalKeyboardKey.tab);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.tab);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.pumpAndSettle();
        expect(
          tester.widget<EditableText>(find.byType(EditableText)).controller.text,
          'H1',
        );

        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.tab);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.tab);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.pumpAndSettle();
        expect(exitedCount, 1);
        expect(find.byType(EditableText), findsNothing);
      },
    );

    testWidgets('P0-05 / #9a: 表格 EditorPendingEditTarget 主动落盘、dispose 不调 onChanged 及锁定态提交安全', (
      tester,
    ) async {
      final gridKey = GlobalKey();
      final committed = <String>[];

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: EditorTableGrid(
              key: gridKey,
              node: _simpleTableNode(),
              onChanged: (md) => committed.add(md),
              commitEditing: (md) async {
                committed.add(md);
                return true;
              },
            ),
          ),
        ),
      );

      final target = gridKey.currentState as EditorPendingEditTarget;
      expect(target.isEditingPendingInline, isFalse);

      await tester.tap(find.text('C1'));
      await tester.pumpAndSettle();
      expect(target.isEditingPendingInline, isTrue);
      await tester.enterText(find.byType(EditableText), '异步落盘');

      final asyncOk = await target.commitPendingInlineEditAsync();
      await tester.pumpAndSettle();
      expect(asyncOk, isTrue);
      expect(target.isEditingPendingInline, isFalse);
      expect(committed.last, contains('异步落盘'));

      // 未主动落盘直接卸载（dispose）：严禁触发 onChanged
      await tester.tap(find.text('C2'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(EditableText), '不应在dispose提交');
      final countBeforeDispose = committed.length;
      await tester.pumpWidget(const MaterialApp(home: Scaffold()));
      await tester.pumpAndSettle();
      expect(committed.length, countBeforeDispose);
      expect(tester.takeException(), isNull);

      // 真实宿主 deactivate() 锁定态调用 commitPendingInlineEdit 安全不抛 setState 异常
      final lockedKey = GlobalKey();
      EditorPendingEditTarget? lockedTarget;
      bool? disposeCommitResult;
      final lockedCommits = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: _DeactivateCommitHost(
              onDeactivate: () =>
                  disposeCommitResult = lockedTarget?.commitPendingInlineEdit(),
              child: EditorTableGrid(
                key: lockedKey,
                node: _simpleTableNode(),
                onChanged: (md) => lockedCommits.add(md),
              ),
            ),
          ),
        ),
      );
      lockedTarget = lockedKey.currentState as EditorPendingEditTarget;
      await tester.tap(find.text('C1'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(EditableText), '卸载前同步落盘');

      await tester.pumpWidget(const MaterialApp(home: Scaffold()));
      await tester.pumpAndSettle();
      expect(disposeCommitResult, isTrue);
      expect(lockedCommits.single, contains('卸载前同步落盘'));
      expect(tester.takeException(), isNull);
    });
  });

  // =========================================================================
  // 3. E12 代码块原位编辑（P0-05 / P1-30 / P2-08 / #9a / Discourse）
  // =========================================================================
  group('E12 代码块原位编辑（P0-05 / P1-30 / P2-08 / #9a / Discourse）', () {
    testWidgets('P0-05 / #9a: 代码块主动落盘、dispose 不调 onChanged 及锁定态安全提交', (
      tester,
    ) async {
      final codeKey = GlobalKey();
      final commits = <(String, String?)>[];

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: EditorCodeBlock(
              key: codeKey,
              node: const CodeBlockNode(
                id: 'c1',
                code: 'print(1)',
                language: 'dart',
              ),
              onChanged: (code, lang) => commits.add((code, lang)),
            ),
          ),
        ),
      );

      final target = codeKey.currentState as EditorPendingEditTarget;
      expect(target.isEditingPendingInline, isFalse);

      await tester.tap(find.text('print(1)'));
      await tester.pumpAndSettle();
      expect(target.isEditingPendingInline, isTrue);

      final codeField = find.byWidgetPredicate(
        (w) => w is TextField && w.controller?.text == 'print(1)',
      );
      await tester.enterText(codeField, 'print(2)');

      expect(target.commitPendingInlineEdit(), isTrue);
      await tester.pumpAndSettle();
      expect(target.isEditingPendingInline, isFalse);
      expect(commits.single, ('print(2)', 'dart'));

      // 未落盘直接 dispose：严禁调用 onChanged
      await tester.tap(find.text('print(1)'));
      await tester.pumpAndSettle();
      await tester.enterText(codeField, 'discard_on_dispose');
      await tester.pumpWidget(const MaterialApp(home: Scaffold()));
      await tester.pumpAndSettle();
      expect(commits.length, 1);
      expect(tester.takeException(), isNull);

      // 父组件 deactivate() 锁定态主动调 commitPendingInlineEdit：同步落盘且 0 setState 异常
      final lockedKey = GlobalKey();
      EditorPendingEditTarget? lockedTarget;
      final lockedCommits = <(String, String?)>[];
      bool? lockedRes;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: _DeactivateCommitHost(
              onDeactivate: () =>
                  lockedRes = lockedTarget?.commitPendingInlineEdit(),
              child: EditorCodeBlock(
                key: lockedKey,
                node: const CodeBlockNode(
                  id: 'c2',
                  code: 'old()',
                  language: 'dart',
                ),
                onChanged: (code, lang) => lockedCommits.add((code, lang)),
              ),
            ),
          ),
        ),
      );
      lockedTarget = lockedKey.currentState as EditorPendingEditTarget;

      await tester.tap(find.text('old()'));
      await tester.pumpAndSettle();
      final lockedField = find.byWidgetPredicate(
        (w) => w is TextField && w.controller?.text == 'old()',
      );
      await tester.enterText(lockedField, 'flushed_on_host_dispose()');

      await tester.pumpWidget(const MaterialApp(home: Scaffold()));
      await tester.pumpAndSettle();
      expect(lockedRes, isTrue);
      expect(lockedCommits.single, ('flushed_on_host_dispose()', 'dart'));
      expect(tester.takeException(), isNull);

      // 端到端联调：FluxdoEditor + FluxdoEditorContentActions 卸载期（deactivate 锁定态）同步落盘
      final editorState = EditorState(
        blocks: [
          IslandBlock(
            id: 'isl_code',
            node: const CodeBlockNode(
              id: 'c_e2e',
              code: 'before()',
              language: 'dart',
            ),
          ),
        ],
      );
      addTearDown(editorState.dispose);
      final actions = FluxdoEditorContentActions();
      bool? e2eCommitRes;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: _DeactivateCommitHost(
              onDeactivate: () =>
                  e2eCommitRes = actions.commitPendingInlineEdits(),
              child: FluxdoEditor(
                state: editorState,
                contentActions: actions,
                onCodeBlockEdited: (block, code, lang) {
                  editorState.updateIslandNode(
                    block.id,
                    CodeBlockNode(id: block.node.id, code: code, language: lang),
                  );
                },
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('before()'));
      await tester.pumpAndSettle();
      final e2eField = find.byWidgetPredicate(
        (w) => w is TextField && w.controller?.text == 'before()',
      );
      await tester.enterText(e2eField, 'after()');
      expect(actions.hasActivePendingInlineEdit, isTrue);

      await tester.pumpWidget(const MaterialApp(home: Scaffold()));
      await tester.pumpAndSettle();
      expect(e2eCommitRes, isTrue);
      expect(
        ((editorState.blocks.whereType<IslandBlock>().single).node
                as CodeBlockNode)
            .code,
        'after()',
      );
      expect(tester.takeException(), isNull);
    });

    testWidgets('P0-05: didUpdateWidget 外部变更（Undo）强制退出编辑态，失焦不覆写旧值', (
      tester,
    ) async {
      final nodeNotifier = ValueNotifier(
        const CodeBlockNode(id: 'c1', code: 'v2', language: 'dart'),
      );
      addTearDown(nodeNotifier.dispose);
      final commits = <(String, String?)>[];

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                const Text('外部区域'),
                ValueListenableBuilder<CodeBlockNode>(
                  valueListenable: nodeNotifier,
                  builder: (context, node, _) => EditorCodeBlock(
                    node: node,
                    onChanged: (code, lang) => commits.add((code, lang)),
                  ),
                ),
              ],
            ),
          ),
        ),
      );

      await tester.tap(find.text('v2'));
      await tester.pumpAndSettle();
      final codeField = find.byWidgetPredicate(
        (w) => w is TextField && w.controller?.text == 'v2',
      );
      await tester.enterText(codeField, '脏草稿');

      // 模拟外部 Undo 把 node 回退到 v1
      nodeNotifier.value = const CodeBlockNode(
        id: 'c1',
        code: 'v1',
        language: 'python',
      );
      await tester.pumpAndSettle();

      expect(find.byType(TextField), findsNothing);
      expect(find.text('v1'), findsOneWidget);
      expect(find.text('PYTHON'), findsOneWidget);

      // 点外部绝不会把刚才的“脏草稿”回写覆盖 Undo
      await tester.tap(find.text('外部区域'));
      await tester.pumpAndSettle();
      expect(commits, isEmpty);
    });

    testWidgets('P1-30 & Discourse: 语言输入防注入与非 ai fence options 保留（组件层 + 语义层）', (
      tester,
    ) async {
      // 1) 组件层：拦截反引号/换行，保留 linenums，清空语言写 auto linenums；保留 ai 写 ' ai'
      final commits = <(String, String?)>[];
      final nodeNotifier = ValueNotifier(
        const CodeBlockNode(
          id: 'c1',
          code: 'x = 1',
          language: 'dart linenums',
        ),
      );
      addTearDown(nodeNotifier.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                const Text('外部'),
                ValueListenableBuilder<CodeBlockNode>(
                  valueListenable: nodeNotifier,
                  builder: (context, node, _) => EditorCodeBlock(
                    node: node,
                    onChanged: (code, lang) {
                      commits.add((code, lang));
                      nodeNotifier.value = CodeBlockNode(
                        id: node.id,
                        code: code,
                        language: lang,
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        ),
      );

      // 进入编辑：语言框只显示首段语言 dart（隐藏 options）
      await tester.tap(find.text('x = 1'));
      await tester.pumpAndSettle();
      final langField = find.byWidgetPredicate(
        (w) => w is TextField && w.controller?.text == 'dart',
      );
      expect(langField, findsOneWidget);

      // 注入反引号与换行，应被 FilteringTextInputFormatter 与二次净化剔除，且保留 linenums
      await tester.enterText(langField, 'Py`thon\n```');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(commits.last.$2, 'python linenums');

      // 再次编辑并清空语言：因存在非 ai 选项 linenums，应写 auto linenums
      await tester.tap(find.text('x = 1'));
      await tester.pumpAndSettle();
      final langField2 = find.byWidgetPredicate(
        (w) => w is TextField && w.controller?.text == 'python',
      );
      await tester.enterText(langField2, '');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(commits.last.$2, 'auto linenums');

      // 原带 ai 选项的节点清空语言，应保留 ' ai' 而不写 auto
      nodeNotifier.value = const CodeBlockNode(
        id: 'c1',
        code: 'x = 1',
        language: 'dart ai',
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('x = 1'));
      await tester.pumpAndSettle();
      final langField3 = find.byWidgetPredicate(
        (w) => w is TextField && w.controller?.text == 'dart',
      );
      await tester.enterText(langField3, '');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(commits.last.$2, ' ai');

      // 2) 语义层（block_projection.dart）：非 ai options 与 ai options 完整保真
      final semDoc = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'code_block',
            attrs: {'params': 'dart linenums highlight=1'},
            content: [SemanticNode('text', text: 'void main() {}')],
          ),
          SemanticNode(
            'code_block',
            attrs: {'params': 'dart ai', 'aiFenceOptions': 'ai'},
            content: [SemanticNode('text', text: 'ai code')],
          ),
        ],
      );
      final session = SemanticEditorSession(semDoc);
      addTearDown(session.dispose);

      final islands = session.editor.blocks.whereType<IslandBlock>().toList();
      final code0 = islands[0].node as CodeBlockNode;
      expect(code0.language, 'dart');

      // 切换语言：保留 linenums highlight=1
      session.editor.updateIslandNode(
        islands[0].id,
        CodeBlockNode(id: code0.id, code: code0.code, language: 'rust'),
      );
      expect(session.tree.content[0].attrs['params'], 'rust linenums highlight=1');

      // 清空语言：写入 auto linenums highlight=1
      session.editor.updateIslandNode(
        islands[0].id,
        CodeBlockNode(id: code0.id, code: code0.code, language: null),
      );
      expect(session.tree.content[0].attrs['params'], 'auto linenums highlight=1');

      // ai 选项代码块清空语言：写入 ' ai'
      final code1 = islands[1].node as CodeBlockNode;
      expect(code1.aiGenerated, isTrue);
      session.editor.updateIslandNode(
        islands[1].id,
        CodeBlockNode(
          id: code1.id,
          code: code1.code,
          language: null,
          aiGenerated: true,
        ),
      );
      expect(session.tree.content[1].attrs['params'], ' ai');
    });

    testWidgets('P1-30 & Discourse: Esc 覆盖语言/正文框并阻断冒泡、Tab/Shift+Tab 缩进与 Shift+Enter 退出', (
      tester,
    ) async {
      var outerEscCount = 0;
      var exitedCount = 0;
      final commits = <(String, String?)>[];

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Focus(
              onKeyEvent: (node, event) {
                if (event is KeyDownEvent &&
                    event.logicalKey == LogicalKeyboardKey.escape) {
                  outerEscCount++;
                }
                return KeyEventResult.ignored;
              },
              child: EditorCodeBlock(
                node: const CodeBlockNode(
                  id: 'c1',
                  code: 'line1\nline2',
                  language: 'dart',
                ),
                onChanged: (code, lang) => commits.add((code, lang)),
                onExitCodeBlock: () => exitedCount++,
              ),
            ),
          ),
        ),
      );

      // 1) 在语言框按 Esc 放弃修改且不冒泡到外层
      await tester.tap(find.text('line1\nline2'));
      await tester.pumpAndSettle();
      final langFieldFinder = find.byWidgetPredicate(
        (w) => w is TextField && w.controller?.text == 'dart',
      );
      await tester.tap(langFieldFinder);
      await tester.pump();
      await tester.enterText(langFieldFinder, 'rust');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsNothing);
      expect(outerEscCount, 0, reason: 'Esc 必须被代码块吞掉不冒泡到外层');
      expect(commits, isEmpty);

      // 2) 进入编辑态测试单光标 Tab、多行选区 Tab 与 Shift+Tab
      await tester.tap(find.text('line1\nline2'));
      await tester.pumpAndSettle();
      final codeField = tester.widget<TextField>(
        find.byWidgetPredicate(
          (w) => w is TextField && w.controller?.text == 'line1\nline2',
        ),
      );
      final ctrl = codeField.controller!;

      // 单光标在偏移 0 按 Tab：插入 2 空格
      ctrl.selection = const TextSelection.collapsed(offset: 0);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(ctrl.text, '  line1\nline2');
      expect(ctrl.selection, const TextSelection.collapsed(offset: 2));

      // 全选两行按 Tab：每行前加 2 空格
      ctrl.selection = TextSelection(baseOffset: 0, extentOffset: ctrl.text.length);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(ctrl.text, '    line1\n  line2');

      // 按 Shift+Tab 反缩进两行（各删 2 空格）
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pump();
      expect(ctrl.text, '  line1\nline2');

      // 3) composing 态下按 Tab / Shift+Enter 不生效
      ctrl.value = const TextEditingValue(
        text: '  line1\nline2',
        selection: TextSelection.collapsed(offset: 2),
        composing: TextRange(start: 0, end: 2),
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(ctrl.text, '  line1\nline2');

      // 解除 composing 后，按 Shift+Enter 提交并触发 onExitCodeBlock
      ctrl.value = const TextEditingValue(
        text: '  line1\nline2',
        selection: TextSelection.collapsed(offset: 2),
      );
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pumpAndSettle();

      expect(commits.single, ('  line1\nline2', 'dart'));
      expect(exitedCount, 1);
      expect(find.byType(TextField), findsNothing);
    });

    testWidgets('P2-08: 窄屏 + AI 徽章 + 菜单编辑态 0 溢出；仅桌面宽屏显示 Esc 提示', (
      tester,
    ) async {
      final errors = <FlutterErrorDetails>[];
      final oldOnError = FlutterError.onError;
      FlutterError.onError = (details) => errors.add(details);
      addTearDown(() => FlutterError.onError = oldOnError);

      Future<void> pumpWithWidth(double width) async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Center(
                child: SizedBox(
                  width: width,
                  child: EditorCodeBlock(
                    node: const CodeBlockNode(
                      id: 'c_narrow',
                      code: 'print(1)',
                      language: 'javascript',
                      aiGenerated: true,
                    ),
                    autoEdit: true,
                    onChanged: (_, _) {},
                    onContextMenu: () {},
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      // 1) 窄屏 240px（桌面平台）：0 RenderFlex 溢出且隐藏 Esc 提示
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      try {
        await pumpWithWidth(240);
        expect(errors, isEmpty, reason: '240px 窄屏顶栏不应产生任何溢出报错');
        expect(find.text('Esc 取消 · 点击外部保存'), findsNothing);

        // 2) 窄屏 320px（桌面平台）：同样 0 溢出且隐藏 Esc 提示
        await pumpWithWidth(320);
        expect(errors, isEmpty);
        expect(find.text('Esc 取消 · 点击外部保存'), findsNothing);

        // 3) 桌面宽屏 600px：显示 Esc 提示且 0 溢出
        await pumpWithWidth(600);
        expect(errors, isEmpty);
        expect(find.text('Esc 取消 · 点击外部保存'), findsOneWidget);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }

      // 4) 移动端（Android）即使 600px 宽屏编辑态也隐藏 Esc 提示
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      try {
        await pumpWithWidth(600);
        expect(errors, isEmpty);
        expect(find.text('Esc 取消 · 点击外部保存'), findsNothing);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  });
}
