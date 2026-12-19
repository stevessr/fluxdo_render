/// Phase 3（WP3-2）表格与代码块高阶交互回归测试：
/// 1. `parseTabularPaste` / `applyTabularPasteToCells` 纯函数；
/// 2. `EditorTableGrid` 边缘 `+` 单击与拖拽批量增删行列（含 Ghost 预览、徽标与空行列保护）；
/// 3. `EditorTableGrid` 单元格内 `Cmd/Ctrl+V` 贴表 / TSV 自动扩表与普通文本降级；
/// 4. `EditorTableGrid` 与 `EditorCodeBlock` 内部撤销耗尽贯通 `onUndoExhausted`。
library;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/fluxdo_render.dart';
import 'package:fluxdo_render/src/editor/model/editor_block.dart';
import 'package:fluxdo_render/src/editor/model/markdown_serializer.dart';
import 'package:fluxdo_render/src/editor/semantic_editor/semantic_editor.dart';
import 'package:fluxdo_render/src/editor/widget/editor_code_block.dart';
import 'package:fluxdo_render/src/editor/widget/editor_table_grid.dart';
import 'package:fluxdo_render/src/editor/widget/editor_table_paste.dart';
import 'package:material_ui/material_ui.dart';

TableNode _buildTableNode({
  bool hasHeader = true,
  List<TextAlign?> alignments = const [],
  required List<List<String>> rows,
}) {
  final colCount = rows.isEmpty ? 0 : rows.first.length;
  return TableNode(
    id: 'tbl_p3',
    columnCount: colCount,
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
                  inlines: rows[r][c].isEmpty ? const [] : [TextRun(rows[r][c])],
                ),
              ],
            ),
        ],
    ],
  );
}

Future<void> _sendPrimaryCombo(
  WidgetTester tester,
  LogicalKeyboardKey key, {
  bool mac = false,
  bool shift = false,
  bool alt = false,
}) async {
  final mod = mac
      ? LogicalKeyboardKey.metaLeft
      : LogicalKeyboardKey.controlLeft;
  await tester.sendKeyDownEvent(mod);
  if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
  if (alt) await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
  await tester.sendKeyDownEvent(key);
  await tester.sendKeyUpEvent(key);
  if (alt) await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
  if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
  await tester.sendKeyUpEvent(mod);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // =========================================================================
  // 1. parseTabularPaste 纯函数测试
  // =========================================================================
  group('parseTabularPaste', () {
    test('解析标准 Markdown 管道表格并跳过对齐分隔行、还原转义管道', () {
      const md =
          '| 名称 | 表达式 | 说明 |\n'
          '| :--- | :---: | ---: |\n'
          r'| 甲 | a \| b | 正常 |'
          '\n'
          r'| 乙 | c \\\| d | e \\| f |';
      final matrix = parseTabularPaste(md);
      expect(matrix, isNotNull);
      expect(matrix, [
        ['名称', '表达式', '说明', ''],
        ['甲', 'a | b', '正常', ''],
        ['乙', r'c \\| d', r'e \\', 'f'],
      ]);
    });

    test('支持无外侧竖线的标准 Markdown 表格与单列多行表格', () {
      const noOuter = '列1 | 列2\n--- | ---:\n值1 | 值2';
      expect(parseTabularPaste(noOuter), [
        ['列1', '列2'],
        ['值1', '值2'],
      ]);

      const singleCol = '| 标题 |\n| --- |\n| 行1 |\n| 行2 |';
      expect(parseTabularPaste(singleCol), [
        ['标题'],
        ['行1'],
        ['行2'],
      ]);
    });

    test('支持无分隔行的多行/多列外框管道表格', () {
      expect(parseTabularPaste('| A | B |\n| 1 | 2 |'), [
        ['A', 'B'],
        ['1', '2'],
      ]);
      expect(parseTabularPaste('| A | B |'), [
        ['A', 'B'],
      ]);
    });

    test('解析 TSV 矩阵与双引号包裹单元格（含内部制表符、换行与双引号转义）', () {
      const tsv = '姓名\t分数\r\n张三\t98\r\n李四\t85\r\n';
      expect(parseTabularPaste(tsv), [
        ['姓名', '分数'],
        ['张三', '98'],
        ['李四', '85'],
      ]);

      const quotedTsv = '"a\tb"\t"说""你好"""\n"第一行\n第二行"\t普通';
      expect(parseTabularPaste(quotedTsv), [
        ['a\tb', '说"你好"'],
        ['第一行\n第二行', '普通'],
      ]);

      // 单行两列 TSV
      expect(parseTabularPaste('左\t右'), [
        ['左', '右'],
      ]);
    });

    test('普通单行、多行段落、单格或纯分隔行返回 null，绝不误拦截普通文本', () {
      expect(parseTabularPaste(''), isNull);
      expect(parseTabularPaste('   \n  '), isNull);
      expect(parseTabularPaste('普通单行文本'), isNull);
      expect(parseTabularPaste('首页 | Linux.do'), isNull);
      expect(parseTabularPaste('第一行\n第二行'), isNull);
      expect(parseTabularPaste('| 仅一格 |'), isNull);
      expect(parseTabularPaste('| --- | --- |'), isNull);
      expect(parseTabularPaste('"引号内\t单格"'), isNull);
      expect(
        parseTabularPaste('| A | B |\n| --- | --- |\n| 1 | 2 |\n普通段落'),
        isNull,
      );
    });
  });

  // =========================================================================
  // 2. applyTabularPasteToCells 纯函数测试
  // =========================================================================
  group('applyTabularPasteToCells', () {
    test('原点在首格覆写且保持既有维度与对齐', () {
      final result = applyTabularPasteToCells(
        cells: [
          ['H1', 'H2'],
          ['C1', 'C2'],
        ],
        alignments: const [TextAlign.left, TextAlign.right],
        anchorRow: 0,
        anchorCol: 0,
        matrix: const [
          ['新H1', '新H2'],
          ['新C1', '新C2'],
        ],
      );
      expect(result.cells, [
        ['新H1', '新H2'],
        ['新C1', '新C2'],
      ]);
      expect(result.alignments, [TextAlign.left, TextAlign.right]);
      expect(result.targetCell, (1, 1));
      expect(result.addedRows, 0);
      expect(result.addedCols, 0);
    });

    test('原点在右下角粘贴多行多列自动扩行扩列、补空并保留旧列对齐', () {
      final result = applyTabularPasteToCells(
        cells: [
          ['H1', 'H2'],
          ['C1', 'C2'],
        ],
        alignments: const [TextAlign.left, TextAlign.center],
        anchorRow: 1,
        anchorCol: 1,
        matrix: const [
          ['P11', 'P12', 'P13'],
          ['P21', 'P22', 'P23'],
        ],
      );
      expect(result.cells, [
        ['H1', 'H2', '', ''],
        ['C1', 'P11', 'P12', 'P13'],
        ['', 'P21', 'P22', 'P23'],
      ]);
      expect(result.alignments, [TextAlign.left, TextAlign.center, null, null]);
      expect(result.targetCell, (2, 3));
      expect(result.addedRows, 1);
      expect(result.addedCols, 2);
    });

    test('空矩阵输入不改变表格与对齐', () {
      final result = applyTabularPasteToCells(
        cells: [
          ['A', 'B'],
        ],
        alignments: const [TextAlign.right, null],
        anchorRow: 0,
        anchorCol: 1,
        matrix: const [],
      );
      expect(result.cells, [
        ['A', 'B'],
      ]);
      expect(result.alignments, [TextAlign.right, null]);
      expect(result.targetCell, (0, 1));
      expect(result.addedRows, 0);
      expect(result.addedCols, 0);
    });
  });

  // =========================================================================
  // 3. EditorTableGrid 边缘 `+` 单击与拖拽批量增删行列
  // =========================================================================
  group('EditorTableGrid 边缘 + 拖拽批量增删行列', () {
    testWidgets('单击边缘 + 保持 +1 行 / +1 列，拖拽正向批量增列/增行显示 Ghost 与徽标且原子单次提交', (
      tester,
    ) async {
      var node = _buildTableNode(
        alignments: const [TextAlign.left, TextAlign.right],
        rows: const [
          ['H1', 'H2'],
          ['C1', 'C2'],
        ],
      );
      var nodeChangeCalls = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: StatefulBuilder(
                builder: (context, setState) => EditorTableGrid(
                  node: node,
                  selected: true,
                  onChanged: (_) => fail('结构操作不应走 Markdown 回调'),
                  onNodeChanged: (next) {
                    nodeChangeCalls++;
                    setState(() => node = next);
                  },
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1) 单击加列 / 加行保持 +1
      await tester.tap(find.byTooltip('添加列'));
      await tester.pumpAndSettle();
      expect(node.columnCount, 3);
      expect(nodeChangeCalls, 1);

      await tester.tap(find.byTooltip('添加行'));
      await tester.pumpAndSettle();
      expect(node.rows.length, 3);
      expect(nodeChangeCalls, 2);

      // 2) 按住右缘 `+` 向右分步拖拽 2 列宽度：中途展示 Ghost 与 +2 徽标，松手原子新增 2 列
      final addColCenter = tester.getCenter(find.byTooltip('添加列'));
      final colDrag = await tester.startGesture(addColCenter);
      await colDrag.moveBy(const Offset(132, 0));
      await tester.pump();
      expect(find.byKey(const ValueKey('table-ghost-preview')), findsOneWidget);
      expect(find.byKey(const ValueKey('table-resize-badge')), findsOneWidget);
      expect(find.text('+1'), findsOneWidget);

      await colDrag.moveBy(const Offset(132, 0));
      await tester.pump();
      expect(find.text('+2'), findsOneWidget);

      await colDrag.up();
      await tester.pumpAndSettle();
      expect(node.columnCount, 5);
      expect(nodeChangeCalls, 3, reason: '批量增 2 列只产生 1 次原子结构变更');
      expect(find.byKey(const ValueKey('table-ghost-preview')), findsNothing);
      expect(find.byKey(const ValueKey('table-resize-badge')), findsNothing);

      // 3) 按住底缘 `+` 向下拖拽超长距离：正向增行上限封顶 +12，继承列对齐且单次提交
      final addRowCenter = tester.getCenter(find.byTooltip('添加行'));
      final rowDrag = await tester.startGesture(addRowCenter);
      await rowDrag.moveBy(const Offset(0, 800));
      await tester.pump();
      expect(find.byKey(const ValueKey('table-ghost-preview')), findsOneWidget);
      expect(find.text('+12'), findsOneWidget);

      await rowDrag.up();
      await tester.pumpAndSettle();
      expect(node.rows.length, 15);
      expect(node.rows.last[0].alignment, TextAlign.left);
      expect(node.rows.last[1].alignment, TextAlign.right);
      expect(nodeChangeCalls, 4, reason: '批量增 12 行只产生 1 次原子结构变更');

      // 4) 正向拖列超长距离封顶 +8 列
      final addColCenter2 = tester.getCenter(find.byTooltip('添加列'));
      final maxColDrag = await tester.startGesture(addColCenter2);
      await maxColDrag.moveBy(const Offset(2000, 0));
      await tester.pump();
      expect(find.text('+8'), findsOneWidget);
      await maxColDrag.cancel();
      await tester.pumpAndSettle();
      expect(node.columnCount, 5, reason: '拖拽取消不得产生任何副作用');
      expect(nodeChangeCalls, 4);
    });

    testWidgets('反向回拉严格仅删除末尾连续全空行列，绝不误删表头或含非空数据的行列', (tester) async {
      // 4 行 4 列：
      // 列 0/1 含数据（列 1 仅表头有字、数据全空），列 2/3 全空；
      // 行 0 表头、行 1 含数据，行 2/3 全空。
      var node = _buildTableNode(
        hasHeader: true,
        rows: const [
          ['H1', 'H2', '', ''],
          ['C1', '', '', ''],
          ['', '', '', ''],
          ['', '', '', ''],
        ],
      );
      var nodeChangeCalls = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => EditorTableGrid(
                node: node,
                selected: true,
                onChanged: (_) => fail('结构操作不应走 Markdown 回调'),
                onNodeChanged: (next) {
                  nodeChangeCalls++;
                  setState(() => node = next);
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1) 向左回拉超过 4 列宽度：列 1 表头有字不可删，最多显示 -2 并仅删列 2/3
      final colBar = tester.getCenter(find.byTooltip('添加列'));
      final shrinkCol = await tester.startGesture(colBar);
      await shrinkCol.moveBy(const Offset(-560, 0));
      await tester.pump();
      expect(find.byKey(const ValueKey('table-ghost-preview')), findsOneWidget);
      expect(find.text('-2'), findsOneWidget);

      await shrinkCol.up();
      await tester.pumpAndSettle();
      expect(node.columnCount, 2);
      expect(node.rows[0].length, 2);
      expect(tableCellToMarkdown(node.rows[0][1]), 'H2');
      expect(nodeChangeCalls, 1);

      // 2) 再次向左回拉：尾部无全空列，不显示删除徽标且松手无变化
      final colBar2 = tester.getCenter(find.byTooltip('添加列'));
      final noShrinkCol = await tester.startGesture(colBar2);
      await noShrinkCol.moveBy(const Offset(-300, 0));
      await tester.pump();
      expect(find.byKey(const ValueKey('table-resize-badge')), findsNothing);
      await noShrinkCol.up();
      await tester.pumpAndSettle();
      expect(node.columnCount, 2);
      expect(nodeChangeCalls, 1);

      // 3) 向上回拉超过 4 行高度：行 0 表头与行 1 非空不可删，最多显示 -2 并仅删行 2/3
      final rowBar = tester.getCenter(find.byTooltip('添加行'));
      final shrinkRow = await tester.startGesture(rowBar);
      await shrinkRow.moveBy(const Offset(0, -300));
      await tester.pump();
      expect(find.byKey(const ValueKey('table-ghost-preview')), findsOneWidget);
      expect(find.text('-2'), findsOneWidget);

      await shrinkRow.up();
      await tester.pumpAndSettle();
      expect(node.rows.length, 2);
      expect(tableCellToMarkdown(node.rows[1][0]), 'C1');
      expect(nodeChangeCalls, 2);

      // 4) 仅剩表头行 + 全空数据行时回拉只删空数据行，绝不删表头行
      node = _buildTableNode(
        hasHeader: true,
        rows: const [
          ['', ''],
          ['', ''],
        ],
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => EditorTableGrid(
                node: node,
                selected: true,
                onChanged: (_) {},
                onNodeChanged: (next) {
                  nodeChangeCalls++;
                  setState(() => node = next);
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final rowBar3 = tester.getCenter(find.byTooltip('添加行'));
      final shrinkToHeader = await tester.startGesture(rowBar3);
      await shrinkToHeader.moveBy(const Offset(0, -200));
      await tester.pump();
      expect(find.text('-1'), findsOneWidget);
      await shrinkToHeader.up();
      await tester.pumpAndSettle();
      expect(node.rows.length, 1, reason: '表头行绝不允许被回拉删除');
      expect(node.hasHeader, isTrue);
    });

    testWidgets('拖拽批量增行接入语义会话后单步 undo 完整回退', (tester) async {
      final doc = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'table',
            content: [
              SemanticNode(
                'table_head',
                content: [
                  SemanticNode(
                    'table_row',
                    content: [
                      SemanticNode(
                        'table_cell',
                        attrs: {'header': true},
                        content: [SemanticNode('text', text: 'A')],
                      ),
                    ],
                  ),
                ],
              ),
              SemanticNode(
                'table_body',
                content: [
                  SemanticNode(
                    'table_row',
                    content: [
                      SemanticNode(
                        'table_cell',
                        attrs: {'header': false},
                        content: [SemanticNode('text', text: '1')],
                      ),
                    ],
                  ),
                ],
              ),
            ],
          ),
        ],
      );
      final session = SemanticEditorSession(doc);
      addTearDown(session.dispose);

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
                  selected: true,
                  onChanged: (_) {},
                  onNodeChanged: (next) =>
                      session.editor.updateIslandNode(block.id, next),
                );
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final rowBar = tester.getCenter(find.byTooltip('添加行'));
      final drag = await tester.startGesture(rowBar);
      await drag.moveBy(const Offset(0, 120));
      await tester.pump();
      await drag.up();
      await tester.pumpAndSettle();

      final afterAdd =
          (session.editor.blocks.whereType<IslandBlock>().single.node
                  as TableNode)
              .rows
              .length;
      expect(afterAdd, greaterThan(2));

      // 一次 undo 即可回退全部批量新增行
      session.editor.undo();
      await tester.pumpAndSettle();
      final afterUndo =
          (session.editor.blocks.whereType<IslandBlock>().single.node
                  as TableNode)
              .rows
              .length;
      expect(afterUndo, 2);
    });
  });

  // =========================================================================
  // 4. EditorTableGrid 单元格 Cmd/Ctrl+V 贴表扩表与普通文本降级
  // =========================================================================
  group('EditorTableGrid 单元格贴表 / TSV 自动扩表', () {
    testWidgets('单元格内 Ctrl+V 粘贴 Markdown 表格自动扩表提交，粘贴普通文本仅插入当前格', (
      tester,
    ) async {
      var clipboardText = '';
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.getData') {
            return {'text': clipboardText};
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );

      final committed = <String>[];
      final node = _buildTableNode(
        alignments: const [TextAlign.left, TextAlign.right],
        rows: const [
          ['H1', 'H2'],
          ['C1', 'C2'],
        ],
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: EditorTableGrid(
              node: node,
              onChanged: committed.add,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1) 普通单行文本粘贴：仅插入当前格光标处，不扩表、不触发提交
      clipboardText = '追加文本';
      await tester.tap(find.text('C1'));
      await tester.pumpAndSettle();
      final ctrl = tester.widget<EditableText>(find.byType(EditableText)).controller;
      ctrl.selection = TextSelection.collapsed(offset: ctrl.text.length);
      await _sendPrimaryCombo(tester, LogicalKeyboardKey.keyV);
      await tester.pumpAndSettle();
      expect(ctrl.text, 'C1追加文本');
      expect(committed, isEmpty);

      // Esc 放弃刚才的普通文本草稿
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();

      // 2) 在右下角格 (1, 1) 粘贴 2x2 Markdown 表格：自动扩至 3 行 3 列并一次性提交
      clipboardText = '| X | Y |\n| --- | --- |\n| 1 | 2 |';
      await tester.tap(find.text('C2'));
      await tester.pumpAndSettle();
      await _sendPrimaryCombo(tester, LogicalKeyboardKey.keyV);
      await tester.pumpAndSettle();

      expect(committed.length, 1);
      expect(
        committed.single,
        '| H1 | H2 |  |\n'
        '| :--- | ---: | --- |\n'
        '| C1 | X | Y |\n'
        '|  | 1 | 2 |',
      );
      // 落点格位于粘贴区右下角 (2, 2)，其编辑框内容为 '2'
      expect(
        tester.widget<EditableText>(find.byType(EditableText)).controller.text,
        '2',
      );
    });

    testWidgets('macOS Cmd+V 粘贴含引号换行的 TSV 自动扩表并规整为 <br>', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.getData') {
            return {'text': '"行一\n行二"\t第二列\n甲\t乙'};
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );

      final committed = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: EditorTableGrid(
              node: _buildTableNode(
                rows: const [
                  ['原1', '原2'],
                ],
              ),
              onChanged: committed.add,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('原1'));
      await tester.pumpAndSettle();
      await _sendPrimaryCombo(tester, LogicalKeyboardKey.keyV, mac: true);
      await tester.pumpAndSettle();

      expect(committed.length, 1);
      expect(
        committed.single,
        '| 行一<br>行二 | 第二列 |\n'
        '| --- | --- |\n'
        '| 甲 | 乙 |',
      );
    });
  });

  // =========================================================================
  // 5. EditorTableGrid 与 EditorCodeBlock 内部撤销耗尽贯通 onUndoExhausted
  // =========================================================================
  group('撤销栈贯通 onUndoExhausted', () {
    testWidgets('EditorTableGrid: 有未撤修改时不触发，回到初始快照后 Cmd/Ctrl+Z 退出并回调', (
      tester,
    ) async {
      final committed = <String>[];
      var undoExhaustedCount = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: EditorTableGrid(
              node: _buildTableNode(
                rows: const [
                  ['H1', 'H2'],
                  ['C1', 'C2'],
                ],
              ),
              onChanged: committed.add,
              onUndoExhausted: () => undoExhaustedCount++,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1) 刚进入编辑态无修改直接按 Ctrl+Z：退出编辑态、不产生空提交、回调 onUndoExhausted
      await tester.tap(find.text('C1'));
      await tester.pumpAndSettle();
      expect(find.byType(EditableText), findsOneWidget);

      await _sendPrimaryCombo(tester, LogicalKeyboardKey.keyZ);
      await tester.pumpAndSettle();
      expect(undoExhaustedCount, 1);
      expect(committed, isEmpty);
      expect(find.byType(EditableText), findsNothing);

      // 2) 进入编辑态修改文字后按 Ctrl+Z：仍有未撤修改时不误触发 onUndoExhausted
      await tester.tap(find.text('C2'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(EditableText), '已修改');
      await tester.pump();
      await _sendPrimaryCombo(tester, LogicalKeyboardKey.keyZ);
      await tester.pump();
      expect(undoExhaustedCount, 1);
      expect(find.byType(EditableText), findsOneWidget);

      // 3) Ctrl+Shift+Z 与 composing 态按 Ctrl+Z 均不触发
      final ctrl = tester.widget<EditableText>(find.byType(EditableText)).controller;
      ctrl.value = const TextEditingValue(
        text: 'C2',
        selection: TextSelection.collapsed(offset: 2),
        composing: TextRange(start: 0, end: 2),
      );
      await _sendPrimaryCombo(tester, LogicalKeyboardKey.keyZ);
      await tester.pump();
      expect(undoExhaustedCount, 1, reason: 'composing 态不得触发撤销耗尽');

      ctrl.value = const TextEditingValue(
        text: 'C2',
        selection: TextSelection.collapsed(offset: 2),
      );
      await _sendPrimaryCombo(tester, LogicalKeyboardKey.keyZ, shift: true);
      await tester.pump();
      expect(undoExhaustedCount, 1, reason: 'Ctrl+Shift+Z 不得触发撤销耗尽');

      // 4) 内容已回到初始快照且无 composing：按 Ctrl+Z 退出并触发 onUndoExhausted
      await _sendPrimaryCombo(tester, LogicalKeyboardKey.keyZ);
      await tester.pumpAndSettle();
      expect(undoExhaustedCount, 2);
      expect(committed, isEmpty);
      expect(find.byType(EditableText), findsNothing);
    });

    testWidgets('EditorCodeBlock: 代码与语言回初始态后 Cmd/Ctrl+Z 贯通主撤销，有修改时不误触发', (
      tester,
    ) async {
      final committed = <(String, String?)>[];
      var undoExhaustedCount = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: EditorCodeBlock(
              node: const CodeBlockNode(
                id: 'code_p3',
                code: 'print(1);',
                language: 'dart linenums',
              ),
              onChanged: (code, lang) => committed.add((code, lang)),
              onUndoExhausted: () => undoExhaustedCount++,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1) 带非 ai fence options 进入编辑态无修改按 Ctrl+Z：应识别为未修改并立即贯通主撤销
      await tester.tap(find.text('print(1);'));
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsNWidgets(2));

      await _sendPrimaryCombo(tester, LogicalKeyboardKey.keyZ);
      await tester.pumpAndSettle();
      expect(undoExhaustedCount, 1);
      expect(committed, isEmpty);
      expect(find.byType(TextField), findsNothing);

      // 2) 修改代码正文后按 Ctrl+Z：不触发 onUndoExhausted，保留在编辑态
      await tester.tap(find.text('print(1);'));
      await tester.pumpAndSettle();
      final codeField = find.byWidgetPredicate(
        (w) => w is TextField && w.controller?.text == 'print(1);',
      );
      await tester.enterText(codeField, 'print(2);');
      await tester.pump();
      await _sendPrimaryCombo(tester, LogicalKeyboardKey.keyZ);
      await tester.pump();
      expect(undoExhaustedCount, 1);
      expect(find.byType(TextField), findsNWidgets(2));

      // 将代码恢复为初始值，仅修改语言输入框：仍视为有未撤修改，不误触发
      final codeCtrl = tester.widget<TextField>(
        find.byWidgetPredicate(
          (w) => w is TextField && w.maxLines == null,
        ),
      ).controller!;
      codeCtrl.text = 'print(1);';
      final langField = find.byWidgetPredicate(
        (w) => w is TextField && w.controller?.text == 'dart',
      );
      await tester.tap(langField);
      await tester.pump();
      await tester.enterText(langField, 'rust');
      await tester.pump();
      await _sendPrimaryCombo(tester, LogicalKeyboardKey.keyZ);
      await tester.pump();
      expect(undoExhaustedCount, 1);

      // 将语言也恢复为初始值，且测试 composing 保护与 Shift+Ctrl+Z 保护
      final langCtrl = tester.widget<TextField>(
        find.byWidgetPredicate(
          (w) => w is TextField && w.maxLines != null,
        ),
      ).controller!;
      langCtrl.value = const TextEditingValue(
        text: 'dart',
        selection: TextSelection.collapsed(offset: 4),
        composing: TextRange(start: 0, end: 4),
      );
      await _sendPrimaryCombo(tester, LogicalKeyboardKey.keyZ);
      await tester.pump();
      expect(undoExhaustedCount, 1, reason: 'composing 态不得触发');

      langCtrl.value = const TextEditingValue(
        text: 'dart',
        selection: TextSelection.collapsed(offset: 4),
      );
      await _sendPrimaryCombo(tester, LogicalKeyboardKey.keyZ, shift: true);
      await tester.pump();
      expect(undoExhaustedCount, 1, reason: 'Ctrl+Shift+Z 不得触发');

      // 3) 代码与语言均回到初始快照：在语言框按 Ctrl+Z 同样退出并回调 onUndoExhausted
      await _sendPrimaryCombo(tester, LogicalKeyboardKey.keyZ);
      await tester.pumpAndSettle();
      expect(undoExhaustedCount, 2);
      expect(committed, isEmpty);
      expect(find.byType(TextField), findsNothing);
    });

    testWidgets('macOS Cmd+Z 在代码块与表格中同样触发 onUndoExhausted', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      var codeExhausted = 0;
      var tableExhausted = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                EditorCodeBlock(
                  node: const CodeBlockNode(
                    id: 'c_mac',
                    code: 'hello',
                    language: 'dart',
                  ),
                  onChanged: (_, _) {},
                  onUndoExhausted: () => codeExhausted++,
                ),
                EditorTableGrid(
                  node: _buildTableNode(
                    rows: const [
                      ['M1'],
                    ],
                  ),
                  onChanged: (_) {},
                  onUndoExhausted: () => tableExhausted++,
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('hello'));
      await tester.pumpAndSettle();
      await _sendPrimaryCombo(tester, LogicalKeyboardKey.keyZ, mac: true);
      await tester.pumpAndSettle();
      expect(codeExhausted, 1);

      await tester.tap(find.text('M1'));
      await tester.pumpAndSettle();
      await _sendPrimaryCombo(tester, LogicalKeyboardKey.keyZ, mac: true);
      await tester.pumpAndSettle();
      expect(tableExhausted, 1);
    });
  });
}
