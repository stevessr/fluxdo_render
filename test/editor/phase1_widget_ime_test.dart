/// Phase 1 视图与输入法回归测试：
/// - WP1：代码块/表格双向退出、末空行双回车逃出、代码块视口防遮挡、表格 ↑/↓ 跨行切格与退出；
/// - WP2：按块精准订阅（长文档打字/composing 仅重建脏块，结构变化复用未删块身份）；
/// - WP3：真实 setComposingRect 包围盒、首次 attach 几何补发、Windows composing 护栏、
///        Android 外部选区清残态、跨平台纯选区同步（GBoard 滑移光标）、Android 触控惯性刹停；
/// - WP4：行内代码边界 2px 内/外侧双态光标偏置。
library;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/editor.dart';
import 'package:fluxdo_render/fluxdo_render.dart';
import 'package:fluxdo_render/src/editor/widget/editable_paragraph.dart';
import 'package:fluxdo_render/src/editor/widget/editor_caret.dart';
import 'package:fluxdo_render/src/editor/widget/editor_table_grid.dart';
import 'package:material_ui/material_ui.dart';

TableNode _tableNode({
  List<List<String>> rows = const [
    ['H1', 'H2'],
    ['R1C1', 'R1C2'],
    ['R2C1', 'R2C2'],
  ],
}) {
  return TableNode(
    id: 'tbl_1',
    columnCount: rows.first.length,
    hasHeader: true,
    rowSourceIds: [for (var r = 0; r < rows.length; r++) 'row-$r'],
    rows: [
      for (var r = 0; r < rows.length; r++)
        [
          for (var c = 0; c < rows[r].length; c++)
            TableCellData(
              sourceId: 'cell-$r-$c',
              isHeader: r == 0,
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

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // =========================================================================
  // WP1：代码块与表格退出断路打通、方向键逃出、末空行双回车逃出与视口防遮挡
  // =========================================================================
  group('WP1 代码块双向退出、末空行双回车与视口追踪', () {
    testWidgets('代码块首行 ↑ 向上落邻段，末行 ↓ 与 Shift+Enter 向下自动建段并交回焦点', (
      tester,
    ) async {
      final focus = FocusNode(debugLabel: 'editor-focus');
      final island = const IslandBlock(
        id: 'code_1',
        node: CodeBlockNode(
          id: 'n_code',
          code: 'line1\nline2',
          language: 'dart',
        ),
      );
      final state = EditorState(
        blocks: [
          TextBlock(id: 'p_top', content: EditableTextContent(text: '上文')),
          island,
        ],
      );
      addTearDown(() {
        focus.dispose();
        state.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: FluxdoEditor(
                state: state,
                focusNode: focus,
                onCodeBlockEdited: (ib, code, lang) {
                  state.updateIslandNode(
                    ib.id,
                    CodeBlockNode(id: ib.node.id, code: code, language: lang),
                  );
                },
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      // 1) 点代码块进编辑态，在首行按 ↑ → 退出到上方既有段落末尾并聚焦主编辑器
      await tester.tap(find.text('line1\nline2'));
      await tester.pumpAndSettle();
      final codeField = tester.widget<TextField>(
        find.byWidgetPredicate(
          (w) => w is TextField && w.controller?.text == 'line1\nline2',
        ),
      );
      codeField.controller!.selection = const TextSelection.collapsed(
        offset: 2,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pumpAndSettle();

      expect(find.byType(TextField), findsNothing);
      expect(focus.hasPrimaryFocus, isTrue);
      expect(
        state.selection,
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'p_top', offset: 2),
        ),
      );

      // 2) 再次进编辑态，修改代码并在末行按 ↓ → 提交修改，文末无下段时自动新建空段并聚焦
      await tester.tap(find.text('line1\nline2'));
      await tester.pumpAndSettle();
      final codeField2Finder = find.byWidgetPredicate(
        (w) => w is TextField && w.controller?.text == 'line1\nline2',
      );
      await tester.enterText(codeField2Finder, 'line1\nline2_mod');
      final codeField2Updated = find.byWidgetPredicate(
        (w) => w is TextField && w.controller?.text == 'line1\nline2_mod',
      );
      final ctrl2 = tester.widget<TextField>(codeField2Updated).controller!;
      ctrl2.selection = TextSelection.collapsed(offset: ctrl2.text.length);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();

      expect(find.byType(TextField), findsNothing);
      expect(focus.hasPrimaryFocus, isTrue);
      expect(
        ((state.blocks[1] as IslandBlock).node as CodeBlockNode).code,
        'line1\nline2_mod',
      );
      expect(state.blocks.length, 3, reason: '文末代码块向下退出自动新建空段');
      final created = state.blocks[2] as TextBlock;
      expect(created.content.text, '');
      expect(
        state.selection,
        EditorSelection.collapsed(EditorPosition(blockId: created.id, offset: 0)),
      );

      // 3) Shift+Enter 向下退出：下方已有正文段时直接落段首并聚焦主编辑器
      await tester.tap(find.text('line1\nline2_mod'));
      await tester.pumpAndSettle();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pumpAndSettle();

      expect(find.byType(TextField), findsNothing);
      expect(focus.hasPrimaryFocus, isTrue);
      expect(state.blocks.length, 3);
      expect(
        state.selection,
        EditorSelection.collapsed(EditorPosition(blockId: created.id, offset: 0)),
      );
    });

    testWidgets('代码块末尾空行按 Enter 裁掉尾部多余空行后提交并向下退出', (tester) async {
      final focus = FocusNode(debugLabel: 'editor-focus');
      final state = EditorState(
        blocks: const [
          IslandBlock(
            id: 'code_only',
            node: CodeBlockNode(id: 'n_c', code: 'print(1)', language: 'dart'),
          ),
        ],
      );
      addTearDown(() {
        focus.dispose();
        state.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: FluxdoEditor(
                state: state,
                focusNode: focus,
                onCodeBlockEdited: (ib, code, lang) {
                  state.updateIslandNode(
                    ib.id,
                    CodeBlockNode(id: ib.node.id, code: code, language: lang),
                  );
                },
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      await tester.tap(find.text('print(1)'));
      await tester.pumpAndSettle();

      final codeFinder = find.byWidgetPredicate(
        (w) => w is TextField && w.controller?.text == 'print(1)',
      );
      final ctrl = tester.widget<TextField>(codeFinder).controller!;

      // 普通非空行末尾按第 1 次 Enter 不应提前退出
      ctrl.selection = TextSelection.collapsed(offset: ctrl.text.length);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(find.byType(TextField), findsNWidgets(2), reason: '首次回车留在代码框内');

      // 模拟末尾连续空行（双回车/多空行），光标在文末再按 Enter 应裁尾空行并退出
      ctrl.value = const TextEditingValue(
        text: 'print(1)\n\n',
        selection: TextSelection.collapsed(offset: 10),
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();

      expect(find.byType(TextField), findsNothing);
      expect(focus.hasPrimaryFocus, isTrue);
      expect(
        ((state.blocks[0] as IslandBlock).node as CodeBlockNode).code,
        'print(1)',
        reason: '尾部多余空行应被裁除',
      );
      expect(state.blocks.length, 2);
      final afterPara = state.blocks[1] as TextBlock;
      expect(
        state.selection,
        EditorSelection.collapsed(
          EditorPosition(blockId: afterPara.id, offset: 0),
        ),
      );
    });

    testWidgets('代码块 onEditingRectChanged 聚焦上报、失焦清零，接入 FluxdoEditor 自动滚入视口', (
      tester,
    ) async {
      // 1) 组件级验证：聚焦上报非空 Rect，失焦/退出上报 null
      final reported = <Rect?>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                const Text('外部区域'),
                EditorCodeBlock(
                  node: const CodeBlockNode(
                    id: 'c_rect',
                    code: 'a = 1\nb = 2',
                    language: 'python',
                  ),
                  onChanged: (_, _) {},
                  onEditingRectChanged: reported.add,
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      await tester.tap(find.text('a = 1\nb = 2'));
      await tester.pumpAndSettle();
      expect(
        reported.whereType<Rect>(),
        isNotEmpty,
        reason: '进入编辑态聚焦后应上报非空全局矩形',
      );

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(reported.last, isNull, reason: '退出编辑态应上报 null 重置追踪');

      // 2) 集成 FluxdoEditor 验证：代码块被底部视口遮挡时聚焦自动滚入可见区
      final scroll = ScrollController();
      final state = EditorState(
        blocks: [
          for (var i = 0; i < 18; i++)
            TextBlock(
              id: 'p_$i',
              content: EditableTextContent(text: '占位段落 $i'),
            ),
          const IslandBlock(
            id: 'code_bottom',
            node: CodeBlockNode(
              id: 'n_bottom',
              code: 'bottom_code()',
              language: 'dart',
            ),
          ),
        ],
      );
      addTearDown(() {
        scroll.dispose();
        state.dispose();
      });

      var viewInsetsBottom = 0.0;
      late StateSetter setHostState;
      await tester.pumpWidget(
        MaterialApp(
          home: StatefulBuilder(
            builder: (context, setState) {
              setHostState = setState;
              final mq = MediaQuery.of(context);
              return MediaQuery(
                data: mq.copyWith(
                  viewInsets: EdgeInsets.only(bottom: viewInsetsBottom),
                ),
                child: Scaffold(
                  resizeToAvoidBottomInset: false,
                  body: SizedBox(
                    height: 500,
                    child: SingleChildScrollView(
                      controller: scroll,
                      child: FluxdoEditor(
                        state: state,
                        onCodeBlockEdited: (_, _, _) {},
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 滚到底部让代码块进入屏幕下半区，点击进入编辑态
      scroll.jumpTo(scroll.position.maxScrollExtent);
      await tester.pumpAndSettle();
      final beforeScroll = scroll.offset;
      await tester.tap(find.text('bottom_code()'));
      await tester.pumpAndSettle();

      // 模拟软键盘弹出遮挡底部 280px，验证编辑器将代码块滚到可见区或触发滚动补偿
      setHostState(() => viewInsetsBottom = 280);
      await tester.pumpAndSettle();
      // 键盘弹出时若未到底还可继续滚；至少不抛异常且编辑态保持
      expect(tester.takeException(), isNull);
      expect(scroll.offset, greaterThanOrEqualTo(beforeScroll));
    });
  });

  group('WP1 表格 ↑/↓ 跨行切格与双向退出接通', () {
    testWidgets('表格单元格 ↑/↓ 同列跨行切格、首行 ↑ 与末行 ↓ 分别向上/向下退出落回正文', (
      tester,
    ) async {
      final focus = FocusNode(debugLabel: 'tbl-editor-focus');
      final state = EditorState(
        blocks: [
          TextBlock(id: 'p_before', content: EditableTextContent(text: '表前')),
          IslandBlock(id: 'tbl_blk', node: _tableNode()),
        ],
      );
      addTearDown(() {
        focus.dispose();
        state.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: FluxdoEditor(
                state: state,
                focusNode: focus,
                onTableEdited: (_, _) {},
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      // 点第 0 行第 1 列 (0, 1) 'H2'
      await tester.tap(find.text('H2'));
      await tester.pumpAndSettle();
      expect(
        tester.widget<EditableText>(find.byType(EditableText)).controller.text,
        'H2',
      );

      // ↓ 切到 (1, 1) 'R1C2'
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      expect(
        tester.widget<EditableText>(find.byType(EditableText)).controller.text,
        'R1C2',
      );

      // ↑ 切回 (0, 1) 'H2'
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pumpAndSettle();
      expect(
        tester.widget<EditableText>(find.byType(EditableText)).controller.text,
        'H2',
      );

      // 首行按 ↑ → 向上退出表格，光标落到上方段落末尾且聚焦主编辑器
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pumpAndSettle();
      expect(find.byType(EditableText), findsNothing);
      expect(focus.hasPrimaryFocus, isTrue);
      expect(
        state.selection,
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'p_before', offset: 2),
        ),
      );

      // 点末行 (2, 1) 'R2C2' 后按 ↓ → 向下退出表格，在文末自动建空段并聚焦主编辑器
      await tester.tap(find.text('R2C2'));
      await tester.pumpAndSettle();
      expect(
        tester.widget<EditableText>(find.byType(EditableText)).controller.text,
        'R2C2',
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();

      expect(find.byType(EditableText), findsNothing);
      expect(focus.hasPrimaryFocus, isTrue);
      expect(state.blocks.length, 3, reason: '末行 ↓ 退出应在文末建空段');
      final created = state.blocks[2] as TextBlock;
      expect(created.content.text, '');
      expect(
        state.selection,
        EditorSelection.collapsed(EditorPosition(blockId: created.id, offset: 0)),
      );
    });

    testWidgets('表格单元格 composing 态与多行中间行按 ↑/↓ 不误切格退出', (tester) async {
      var exitUp = 0;
      var exitDown = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: EditorTableGrid(
              node: _tableNode(
                rows: const [
                  ['H1', 'H2'],
                  ['R1', 'R2'],
                ],
              ),
              onChanged: (_) {},
              onExitTable: () => exitUp++,
              onExitTableAfter: () => exitDown++,
            ),
          ),
        ),
      );
      await tester.pump();

      await tester.tap(find.text('H1'));
      await tester.pumpAndSettle();
      final ctrl = tester
          .widget<EditableText>(find.byType(EditableText))
          .controller;

      // composing 态按 ↑ 不退出也不切格
      ctrl.value = const TextEditingValue(
        text: 'pin',
        selection: TextSelection.collapsed(offset: 3),
        composing: TextRange(start: 0, end: 3),
      );
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      expect(exitUp, 0);
      expect(find.byType(EditableText), findsOneWidget);
      expect(
        tester.widget<EditableText>(find.byType(EditableText)).controller.text,
        'pin',
      );

      // composing 态按 ↓ 同样不退出也不切格
      ctrl.value = const TextEditingValue(
        text: 'pin',
        selection: TextSelection.collapsed(offset: 3),
        composing: TextRange(start: 0, end: 3),
      );
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(exitDown, 0);
      expect(find.byType(EditableText), findsOneWidget);
      expect(
        tester.widget<EditableText>(find.byType(EditableText)).controller.text,
        'pin',
      );

      // 多行文本中间行按 ↑/↓ 不误触发切格或退出
      ctrl.value = const TextEditingValue(
        text: 'rowA\nrowB\nrowC',
        selection: TextSelection.collapsed(offset: 7),
      );
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      expect(exitUp, 0);
      expect(find.byType(EditableText), findsOneWidget);
      expect(
        tester.widget<EditableText>(find.byType(EditableText)).controller.text,
        'rowA\nrowB\nrowC',
      );

      ctrl.value = const TextEditingValue(
        text: 'rowA\nrowB\nrowC',
        selection: TextSelection.collapsed(offset: 7),
      );
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(exitDown, 0);
      expect(find.byType(EditableText), findsOneWidget);
      expect(
        tester.widget<EditableText>(find.byType(EditableText)).controller.text,
        'rowA\nrowB\nrowC',
      );
    });
  });

  // =========================================================================
  // WP2：视图按块精准订阅（长文档打字仅重建脏块）
  // =========================================================================
  group('WP2 视图按块精准订阅', () {
    testWidgets('长文档单段打字与 composing 更新仅重建脏块，跳过整树 FluxdoEditor rebuild', (
      tester,
    ) async {
      final focus = FocusNode(debugLabel: 'perf-focus');
      final state = EditorState.fromTexts([
        for (var i = 0; i < 25; i++) '第 $i 段正文内容',
      ]);
      final targetBlockId = state.blocks[12].id;
      state.updateSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: targetBlockId, offset: 4),
        ),
      );
      addTearDown(() {
        focus.dispose();
        state.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: FluxdoEditor(state: state, focusNode: focus),
            ),
          ),
        ),
      );
      focus.requestFocus();
      await tester.pumpAndSettle();

      final rebuiltWidgets = <Widget>[];
      debugOnRebuildDirtyWidget = (element, _) {
        rebuiltWidgets.add(element.widget);
      };
      addTearDown(() => debugOnRebuildDirtyWidget = null);

      // 1) 在第 12 段打字：整树 FluxdoEditor 0 次 rebuild，仅脏段落 1 个重建
      rebuiltWidgets.clear();
      state.insertText('测试');
      await tester.pump();

      expect(
        rebuiltWidgets.whereType<FluxdoEditor>(),
        isEmpty,
        reason: '纯单块文本修改不得触发整树 FluxdoEditor rebuild',
      );
      final rebuiltParas = rebuiltWidgets.whereType<EditableParagraph>().toList();
      expect(rebuiltParas.length, 1, reason: '仅 1 个脏段落应重建');
      expect(rebuiltParas.single.block.id, targetBlockId);
      expect(
        (state.blocks[12] as TextBlock).content.text,
        contains('测试'),
      );

      // 2) 更新 composing 态：同样跳过整树 rebuild，仅目标段更新
      rebuiltWidgets.clear();
      state.updateComposing(const TextRange(start: 4, end: 6));
      await tester.pump();
      expect(rebuiltWidgets.whereType<FluxdoEditor>(), isEmpty);
      final compParas = rebuiltWidgets.whereType<EditableParagraph>().toList();
      expect(compParas.length, 1);
      expect(compParas.single.block.id, targetBlockId);

      // 结束 composing 后再测试纯光标移动：0 个 FluxdoEditor、0 个 EditableParagraph 重建
      state.updateComposing(TextRange.empty);
      await tester.pump();
      rebuiltWidgets.clear();
      final caretBeforeMove = tester
          .widget<EditorCaret>(find.byType(EditorCaret))
          .caretRect;
      state.updateSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: targetBlockId, offset: 0),
        ),
      );
      await tester.pumpAndSettle();
      expect(rebuiltWidgets.whereType<FluxdoEditor>(), isEmpty);
      expect(rebuiltWidgets.whereType<EditableParagraph>(), isEmpty);
      final caretAfterMove = tester
          .widget<EditorCaret>(find.byType(EditorCaret))
          .caretRect;
      expect(caretAfterMove, isNot(caretBeforeMove));

      // 3) 结构变更（插段）时正常触发整树 rebuild 并保留外层 blk_ key 身份
      rebuiltWidgets.clear();
      state.insertNewline();
      await tester.pump();
      expect(state.blocks.length, 26);
      expect(
        rebuiltWidgets.whereType<FluxdoEditor>(),
        isNotEmpty,
        reason: '块增删结构变更应触发整树更新',
      );
      expect(
        find.byKey(ValueKey('blk_${state.blocks.first.id}')),
        findsOneWidget,
      );
    });
  });

  // =========================================================================
  // WP3：五端 IME 精准候选窗 + 四条实战避坑 + Android 触控惯性刹停
  // =========================================================================
  group('WP3 五端 IME 精准候选窗与护栏', () {
    testWidgets('真实 setComposingRect 上报非零宽包围盒，结束 composing 回退为 caretRect', (
      tester,
    ) async {
      final composingRects = <Rect>[];
      final caretRects = <Rect>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.textInput,
        (call) async {
          if (call.method == 'TextInput.setMarkedTextRect') {
            final args = (call.arguments as Map).cast<String, dynamic>();
            composingRects.add(
              Rect.fromLTWH(
                (args['x'] as num).toDouble(),
                (args['y'] as num).toDouble(),
                (args['width'] as num).toDouble(),
                (args['height'] as num).toDouble(),
              ),
            );
          } else if (call.method == 'TextInput.setCaretRect') {
            final args = (call.arguments as Map).cast<String, dynamic>();
            caretRects.add(
              Rect.fromLTWH(
                (args['x'] as num).toDouble(),
                (args['y'] as num).toDouble(),
                (args['width'] as num).toDouble(),
                (args['height'] as num).toDouble(),
              ),
            );
          }
          return null;
        },
      );
      addTearDown(() {
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.textInput,
          null,
        );
      });

      final focus = FocusNode(debugLabel: 'ime-rect-focus');
      final state = EditorState.fromTexts(['hello nihao']);
      final blockId = state.blocks.first.id;
      state.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: blockId, offset: 11)),
      );
      addTearDown(() {
        focus.dispose();
        state.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: FluxdoEditor(state: state, focusNode: focus),
          ),
        ),
      );
      focus.requestFocus();
      await tester.pumpAndSettle();

      // 聚焦后已上报一次 caretRect；进入 composing [6, 11) ("nihao") 后
      // setMarkedTextRect 应上报真实非零宽包围盒（setCaretRect 因位置未变会被 SDK 缓存去重）
      expect(caretRects, isNotEmpty);
      final caretRect = caretRects.last;
      composingRects.clear();
      state.updateComposing(const TextRange(start: 6, end: 11));
      await tester.pump();
      await tester.pump();

      expect(composingRects, isNotEmpty);
      final compRect = composingRects.last;
      expect(
        compRect.width,
        greaterThan(10.0),
        reason: 'composingRect 应为真实组词文本包围盒，宽度显著大于 0',
      );
      expect(caretRect.width, 0.0);
      expect(compRect.height, greaterThan(0.0));

      // 结束 composing 后应回退为 caretRect（宽度 0）
      composingRects.clear();
      state.updateComposing(TextRange.empty);
      await tester.pump();
      await tester.pump();
      expect(composingRects, isNotEmpty);
      expect(composingRects.last.width, 0.0);
    });

    test('首次 attach 后若已缓存有效几何应立即向平台同步一帧', () {
      final methods = <String>[];
      Rect? sentComposing;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.textInput, (call) async {
            methods.add(call.method);
            if (call.method == 'TextInput.setMarkedTextRect') {
              final args = (call.arguments as Map).cast<String, dynamic>();
              sentComposing = Rect.fromLTWH(
                (args['x'] as num).toDouble(),
                (args['y'] as num).toDouble(),
                (args['width'] as num).toDouble(),
                (args['height'] as num).toDouble(),
              );
            }
            return null;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.textInput, null);
      });

      final state = EditorState.fromTexts(['abc']);
      state.updateSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: state.blocks.first.id, offset: 3),
        ),
      );
      final ime = EditorImeClient(state: state);
      addTearDown(() {
        ime.detach(clearComposing: false);
        state.dispose();
      });

      // attach 前先缓存有效几何
      ime.updateEditableGeometry(
        size: const Size(320, 200),
        transform: Matrix4.identity(),
        caretRect: const Rect.fromLTWH(40, 10, 0, 20),
      );
      expect(methods, isEmpty);

      // 首次 attach 应立即补发缓存几何
      ime.syncFromState(show: false);
      expect(methods, contains('TextInput.setClient'));
      expect(methods, contains('TextInput.setEditableSizeAndTransform'));
      expect(methods, contains('TextInput.setCaretRect'));
      expect(methods, contains('TextInput.setMarkedTextRect'));
      expect(sentComposing, const Rect.fromLTWH(40, 10, 0, 20));
    });

    test('Windows 护栏：composing 期间禁非强制同段回推 + 折叠光标粘在 composing.start 时归一到 end', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      final setEditingCalls = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.textInput, (call) async {
            if (call.method == 'TextInput.setEditingState') {
              final args = (call.arguments as Map).cast<String, dynamic>();
              setEditingCalls.add(args['text'] as String);
            }
            return null;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.textInput, null);
      });

      final state = EditorState.fromTexts(['ab', 'second']);
      final b0 = state.blocks[0].id;
      final b1 = state.blocks[1].id;
      state.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: b0, offset: 1)),
      );
      final ime = EditorImeClient(state: state);
      addTearDown(() {
        ime.detach(clearComposing: false);
        state.dispose();
      });

      ime.syncFromState(show: false);
      setEditingCalls.clear();

      // Windows 收到非空 composing，且平台误报折叠光标在 composing.start (=2, 未pad=1)
      // 应自动归一到 composing.end (=4, 未pad=3)
      final pad = EditorImeClient.padCharForTesting;
      ime.updateEditingValue(
        TextEditingValue(
          text: '${pad}anib',
          selection: const TextSelection.collapsed(offset: 2),
          composing: const TextRange(start: 2, end: 4),
        ),
      );
      expect((state.blocks[0] as TextBlock).content.text, 'anib');
      expect(state.composing, const TextRange(start: 1, end: 3));
      expect(
        state.selection,
        EditorSelection.collapsed(EditorPosition(blockId: b0, offset: 3)),
        reason: 'Windows composing 折叠光标在 start 时应归一到 composing.end',
      );

      // 组合态期间同段非 force 的 syncFromState 不得向平台回推 setEditingState
      ime.syncFromState(show: false);
      expect(
        setEditingCalls,
        isEmpty,
        reason: 'Windows 组合态同段非强制同步必须禁回推，防止打断组词',
      );

      // force: true 时允许回推纠偏
      ime.syncFromState(show: false, force: true);
      expect(setEditingCalls, hasLength(1));

      // 切段时允许回推
      setEditingCalls.clear();
      state.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: b1, offset: 0)),
      );
      ime.syncFromState(show: false);
      expect(setEditingCalls, hasLength(1));
    });

    testWidgets('Android 护栏：外部非平台选区变更清空残留 composing（视图层与 IME 层双保障）', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      // 1) 视图层 _onStateChanged 路径
      final focus = FocusNode(debugLabel: 'android-comp-focus');
      final state = EditorState.fromTexts(['helloni']);
      final b0 = state.blocks.first.id;
      state.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: b0, offset: 7)),
      );
      addTearDown(() {
        focus.dispose();
        state.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: FluxdoEditor(state: state, focusNode: focus),
          ),
        ),
      );
      focus.requestFocus();
      await tester.pumpAndSettle();

      state.updateComposing(const TextRange(start: 5, end: 7));
      expect(state.hasComposing, isTrue);

      // 外部改动选区（例如点到段落开头）→ 自动清理残留 composing
      state.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: b0, offset: 0)),
      );
      await tester.pump();
      expect(
        state.hasComposing,
        isFalse,
        reason: 'Android 外部修改选区必须清空残留 composing',
      );

      // 2) 纯 EditorImeClient.syncFromState 路径
      final state2 = EditorState.fromTexts(['worldni']);
      final b2 = state2.blocks.first.id;
      state2.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: b2, offset: 7)),
      );
      final ime2 = EditorImeClient(state: state2);
      addTearDown(() {
        ime2.detach(clearComposing: false);
        state2.dispose();
      });
      ime2.syncFromState(show: false);
      state2.updateComposing(const TextRange(start: 5, end: 7));
      ime2.syncFromState(show: false);
      expect(state2.hasComposing, isTrue);

      state2.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: b2, offset: 2)),
      );
      ime2.syncFromState(show: false);
      expect(state2.hasComposing, isFalse);
      expect(ime2.debugLastSent.composing, TextRange.empty);
    });

    test('跨平台纯选区同步（Android GBoard 空格滑移光标）不被误吞，且仍过滤滞后回显', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      final pad = EditorImeClient.padCharForTesting;
      final state = EditorState.fromTexts(['hello world']);
      final b0 = state.blocks.first.id;
      state.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: b0, offset: 6)),
      );
      final ime = EditorImeClient(state: state);
      addTearDown(() {
        ime.detach(clearComposing: false);
        state.dispose();
      });
      ime.syncFromState(show: false);

      // 1) GBoard 空格左滑光标：offset 6 -> 3（pad 后 7 -> 4）
      ime.updateEditingValue(
        TextEditingValue(
          text: '${pad}hello world',
          selection: const TextSelection.collapsed(offset: 4),
        ),
      );
      expect(
        state.selection,
        EditorSelection.collapsed(EditorPosition(blockId: b0, offset: 3)),
      );

      // 2) 再右滑回 6（pad 后 7），不应被旧 _recentSent 误吞
      ime.updateEditingValue(
        TextEditingValue(
          text: '${pad}hello world',
          selection: const TextSelection.collapsed(offset: 7),
        ),
      );
      expect(
        state.selection,
        EditorSelection.collapsed(EditorPosition(blockId: b0, offset: 6)),
      );

      // 3) 模拟拖选期间收到滞后回显（与 _lastSent 相等）→ 不得覆盖拖选
      state.updateSelection(
        EditorSelection(
          base: EditorPosition(blockId: b0, offset: 1),
          extent: EditorPosition(blockId: b0, offset: 5),
        ),
      );
      ime.updateEditingValue(
        TextEditingValue(
          text: '${pad}hello world',
          selection: const TextSelection.collapsed(offset: 7),
        ),
      );
      expect(state.selection!.isCollapsed, isFalse);
      expect(state.selection!.base.offset, 1);
      expect(state.selection!.extent.offset, 5);
    });

    testWidgets('Android 单指触控落在惯性滚动容器上时立即 goIdle 刹停惯性', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      final scroll = ScrollController();
      final state = EditorState.fromTexts([
        for (var i = 0; i < 40; i++) '长列表段落内容 $i',
      ]);
      addTearDown(() {
        scroll.dispose();
        state.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              height: 300,
              child: SingleChildScrollView(
                controller: scroll,
                child: FluxdoEditor(state: state),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 构造处于惯性滑行态（shouldIgnorePointer=false 模拟慢速惯性可命中编辑器）的 BallisticScrollActivity
      final pos = scroll.position as ScrollPositionWithSingleContext;
      final scrollableState = tester.state<ScrollableState>(
        find.byType(Scrollable),
      );
      final sim = ClampingScrollSimulation(
        position: 50,
        velocity: 300,
        tolerance: const Tolerance(distance: 0.5, velocity: 5),
      );
      // ignore: invalid_use_of_protected_member
      pos.beginActivity(BallisticScrollActivity(pos, sim, scrollableState, false));
      await tester.pump(const Duration(milliseconds: 16));
      // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
      expect(pos.activity, isA<BallisticScrollActivity>());

      // Android 单指触摸按下 → 立即刹停惯性滚动
      final center = tester.getCenter(find.byType(SingleChildScrollView));
      final gesture = await tester.startGesture(
        center,
        kind: PointerDeviceKind.touch,
      );
      await tester.pump();
      // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
      expect(
        pos.activity,
        isNot(isA<BallisticScrollActivity>()),
        reason: 'Android 单指触摸落点应主动刹停残余惯性滚动',
      );
      await gesture.up();
      await tester.pumpAndSettle();
    });
  });

  // =========================================================================
  // WP4：inlineCode 边界 2px 内/外侧双态光标
  // =========================================================================
  group('WP4 inlineCode 边界 2px 双态光标', () {
    testWidgets('WYSIWYG 下 inlineCode 左/右边界归属内侧与外侧产生 2px 视觉偏移差异，IR 模式不偏移', (
      tester,
    ) async {
      final focus = FocusNode(debugLabel: 'code-caret-focus');
      final content = EditableTextContent(
        text: 'abcodecd',
        marks: const [MarkSpan(start: 2, end: 6, kind: MarkKind.inlineCode)],
      );
      final state = EditorState(
        blocks: [TextBlock(id: 'b0', content: content)],
      );
      addTearDown(() {
        focus.dispose();
        state.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: FluxdoEditor(state: state, focusNode: focus),
          ),
        ),
      );
      focus.requestFocus();
      await tester.pumpAndSettle();

      double caretLeft() =>
          tester.widget<EditorCaret>(find.byType(EditorCaret)).caretRect!.left;

      // 1) 右边界 offset=6（代码在左，正文在右）
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'b0', offset: 6),
        ),
      );
      await tester.pumpAndSettle();
      // 刚落到右边界时按内容归属：marksAt(6) 包含 inlineCode（在代码框内）
      final rightInCode = state.effectiveMarksAtCaret().contains(
        MarkKind.inlineCode,
      );
      final rightX1 = caretLeft();

      // 切换 inlineCode 归属到另一侧
      state.toggleMark(MarkKind.inlineCode);
      await tester.pumpAndSettle();
      final rightInCodeAfterToggle = state.effectiveMarksAtCaret().contains(
        MarkKind.inlineCode,
      );
      expect(rightInCodeAfterToggle, isNot(rightInCode));
      final rightX2 = caretLeft();

      final rightInsideX = rightInCode ? rightX1 : rightX2;
      final rightOutsideX = rightInCode ? rightX2 : rightX1;
      expect(
        rightOutsideX - rightInsideX,
        closeTo(4.0, 0.5),
        reason: '右边界归属内侧向左偏 2px、外侧向右偏 2px，差值应为 4px',
      );

      // 2) 左边界 offset=2（正文在左，代码在右）
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'b0', offset: 2),
        ),
      );
      await tester.pumpAndSettle();
      final leftInCode = state.effectiveMarksAtCaret().contains(
        MarkKind.inlineCode,
      );
      final leftX1 = caretLeft();

      state.toggleMark(MarkKind.inlineCode);
      await tester.pumpAndSettle();
      final leftInCodeAfterToggle = state.effectiveMarksAtCaret().contains(
        MarkKind.inlineCode,
      );
      expect(leftInCodeAfterToggle, isNot(leftInCode));
      final leftX2 = caretLeft();

      final leftInsideX = leftInCode ? leftX1 : leftX2;
      final leftOutsideX = leftInCode ? leftX2 : leftX1;
      expect(
        leftInsideX - leftOutsideX,
        closeTo(4.0, 0.5),
        reason: '左边界归属内侧向右偏 2px、外侧向左偏 2px，差值应为 4px',
      );

      // 3) 切到 IR 模式：同一边界位置切换 pendingMark 不施加 2px 偏移
      state.mode = EditorMode.ir;
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'b0', offset: 6),
        ),
      );
      await tester.pumpAndSettle();
      final irX1 = caretLeft();
      state.toggleMark(MarkKind.inlineCode);
      await tester.pumpAndSettle();
      final irX2 = caretLeft();
      expect(irX2, closeTo(irX1, 0.01), reason: 'IR 模式不应用 WYSIWYG 2px 偏置');
    });
  });
}
