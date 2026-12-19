/// Phase 3：长文视口级惰性虚拟化（WP3-3）与孤岛撤销贯通（WP3-2）回归测试。
library;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/editor.dart';
import 'package:fluxdo_render/fluxdo_render.dart';
import 'package:fluxdo_render/src/editor/widget/editable_paragraph.dart';
import 'package:fluxdo_render/src/editor/widget/editor_viewport_lazy_item.dart';
import 'package:material_ui/material_ui.dart';

TableNode _buildTableNode({
  required List<List<String>> rows,
  bool hasHeader = true,
}) {
  final colCount = rows.isEmpty ? 0 : rows.first.length;
  return TableNode(
    id: 'tbl_p3',
    hasHeader: hasHeader,
    columnCount: colCount,
    rows: [
      for (var r = 0; r < rows.length; r++)
        [
          for (var c = 0; c < rows[r].length; c++)
            TableCellData(
              isHeader: hasHeader && r == 0,
              children: [
                ParagraphNode(
                  id: 'cell_${r}_$c',
                  inlines: [TextRun(rows[r][c])],
                ),
              ],
            ),
        ],
    ],
  );
}

Future<void> _sendPrimaryZ(WidgetTester tester) async {
  await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
  await tester.sendKeyDownEvent(LogicalKeyboardKey.keyZ);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.keyZ);
  await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
}

List<String> _makeParagraphTexts(int count) => [
  for (var i = 0; i < count; i++)
    '第 ${i.toString().padLeft(3, '0')} 段 长文虚拟化测试正文内容',
];

void main() {
  group('EditorViewportVirtualizer 单元测试', () {
    test('实测高度缓存、滚动位移节流与强制常驻逻辑正确', () {
      final virtualizer = EditorViewportVirtualizer(
        bufferExtent: 200,
        scrollThrottlePx: 50,
      );
      addTearDown(virtualizer.dispose);

      final blocks = [
        for (var i = 0; i < 60; i++)
          TextBlock(
            id: 'b_$i',
            content: EditableTextContent(text: '段落 $i'),
          ),
      ];
      final entries = buildViewportTopLevelEntries(
        blocks,
        baseStyle: const TextStyle(fontSize: 16, height: 1.5),
        viewportWidth: 400,
      );
      virtualizer.syncEntries(
        entries: entries,
        pinnedBlockIds: const {'b_0'},
        pinnedContainerGroupIds: const {},
        fallbackViewportHeight: 300,
        currentScrollPixels: 0,
        notify: false,
      );
      expect(virtualizer.isActive, isTrue);
      expect(virtualizer.mountedCount, lessThan(30));
      expect(virtualizer.mountListenableFor('blk_b_0').value, isTrue);
      expect(virtualizer.mountListenableFor('blk_b_55').value, isFalse);

      // 小幅滚动未过节流阈值（< 50px）时短路不重算。
      expect(
        virtualizer.updateFromScroll(
          pixels: 20,
          viewportDimension: 300,
          notify: true,
        ),
        isFalse,
      );

      // 强制常驻目标更新立即挂载离屏块。
      expect(
        virtualizer.updatePinned(
          pinnedBlockIds: const {'b_55'},
          pinnedContainerGroupIds: const {},
          notify: true,
        ),
        isTrue,
      );
      expect(virtualizer.mountListenableFor('blk_b_55').value, isTrue);

      // 实测高度写入缓存并优先于估算高度返回。
      virtualizer.recordMeasuredHeight('blk_b_0', 88.5);
      expect(virtualizer.measuredHeightFor('blk_b_0'), 88.5);
      expect(virtualizer.heightFor('blk_b_0'), 88.5);

      virtualizer.deactivate();
      expect(virtualizer.isActive, isFalse);
      expect(virtualizer.measuredHeightFor('blk_b_0'), isNull);
    });
  });

  group('短中文档阈值直通（<= kViewportLazyThreshold）', () {
    testWidgets('40 项顶层块完全直通构建，不包裹任何 EditorViewportLazyItem', (tester) async {
      final state = EditorState.fromTexts(
        _makeParagraphTexts(kViewportLazyThreshold),
      );
      addTearDown(state.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CustomScrollView(
              slivers: [
                SliverToBoxAdapter(child: FluxdoEditor(state: state)),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(EditorViewportLazyItem), findsNothing);
      expect(
        find.byType(EditableParagraph),
        findsNWidgets(kViewportLazyThreshold),
      );
    });

    testWidgets('按顶层渲染项计数：40 个顶层项含多块容器分组仍完全直通', (tester) async {
      // 35 个独立段落 + 5 个各含 3 块的引用容器 = 50 块但仅 40 个顶层渲染项。
      final blocks = <EditorBlock>[
        for (var i = 0; i < 35; i++)
          TextBlock(
            id: 'p_$i',
            content: EditableTextContent(text: '独立段 $i'),
          ),
        for (var g = 0; g < 5; g++)
          for (var j = 0; j < 3; j++)
            TextBlock(
              id: 'q_${g}_$j',
              content: EditableTextContent(text: '引用 $g-$j'),
              containers: [QuoteFrame(groupId: 'grp_$g')],
            ),
      ];
      final state = EditorState(blocks: blocks);
      addTearDown(state.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CustomScrollView(
              slivers: [
                SliverToBoxAdapter(child: FluxdoEditor(state: state)),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byType(EditorViewportLazyItem), findsNothing);
      expect(find.byType(EditableParagraph), findsNWidgets(50));
    });

    testWidgets('超过阈值（41 项）立即启用视口级惰性虚拟化', (tester) async {
      tester.view.physicalSize = const Size(400, 300);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final state = EditorState.fromTexts(
        _makeParagraphTexts(kViewportLazyThreshold + 1),
      );
      addTearDown(state.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CustomScrollView(
              slivers: [
                SliverToBoxAdapter(child: FluxdoEditor(state: state)),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        find.byType(EditorViewportLazyItem),
        findsNWidgets(kViewportLazyThreshold + 1),
      );
    });
  });

  group('200 块长文档视口级惰性虚拟化', () {
    testWidgets('初始仅挂载视口及缓冲区少数块，向下滚动后新块挂载、旧离屏块卸载为实测高度占位', (tester) async {
      tester.view.physicalSize = const Size(420, 600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final state = EditorState.fromTexts(_makeParagraphTexts(200));
      addTearDown(state.dispose);
      final scrollController = ScrollController();
      addTearDown(scrollController.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CustomScrollView(
              controller: scrollController,
              slivers: [
                const SliverToBoxAdapter(child: SizedBox(height: 120)),
                SliverToBoxAdapter(
                  child: FluxdoEditor(
                    state: state,
                    baseTextStyle: const TextStyle(fontSize: 16, height: 1.5),
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final firstBlockId = state.blocks.first.id;
      final farBlockId = state.blocks[180].id;

      // 初始仅挂载视口及 ±600px 缓冲区内的少数块（远小于 200）。
      final initialMounted = find.byType(EditableParagraph).evaluate().length;
      expect(initialMounted, greaterThan(5));
      expect(initialMounted, lessThan(80));
      expect(find.byKey(ValueKey(firstBlockId)), findsOneWidget);
      expect(find.byKey(ValueKey(farBlockId)), findsNothing);
      expect(
        find.byKey(ValueKey('lazy_placeholder_blk_$farBlockId')),
        findsOneWidget,
      );

      // 记录首块在屏时的真实渲染高度，验证离屏后占位精确复用实测高度防坍缩。
      final firstItemHeight = tester
          .getSize(find.byKey(ValueKey('lazy_blk_$firstBlockId')))
          .height;
      expect(firstItemHeight, greaterThan(20));

      // 向下滚至中后段（超过首块 600px 缓冲之外）。
      scrollController.jumpTo(3200);
      await tester.pump();
      await tester.pumpAndSettle();

      final scrolledMounted = find.byType(EditableParagraph).evaluate().length;
      expect(scrolledMounted, greaterThan(5));
      expect(scrolledMounted, lessThan(90));

      // 首块应已自动卸载并保持实测高度占位。
      expect(find.byKey(ValueKey(firstBlockId)), findsNothing);
      final firstPlaceholderFinder = find.byKey(
        ValueKey('lazy_placeholder_blk_$firstBlockId'),
      );
      expect(firstPlaceholderFinder, findsOneWidget);
      final placeholderWidget = tester.widget<SizedBox>(firstPlaceholderFinder);
      expect(
        placeholderWidget.height,
        closeTo(firstItemHeight, 1.0),
        reason: '离屏占位必须复用实测高度避免回滚跳动与总高度坍缩',
      );

      // 新视口附近的中后段块已真实挂载。
      final midMounted = [
        for (var i = 60; i < 140; i++)
          if (find.byKey(ValueKey(state.blocks[i].id)).evaluate().isNotEmpty) i,
      ];
      expect(midMounted, isNotEmpty);

      // 回滚回顶部：首块恢复真实挂载且无异常。
      scrollController.jumpTo(0);
      await tester.pumpAndSettle();
      expect(find.byKey(ValueKey(firstBlockId)), findsOneWidget);
      expect(firstPlaceholderFinder, findsNothing);
    });

    testWidgets('200 块长文档跨离屏块全选、复制与删除 100% 完整无丢字，撤销后完好恢复', (tester) async {
      tester.view.physicalSize = const Size(420, 600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      String? copiedClipboardText;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'Clipboard.setData') {
              copiedClipboardText =
                  (call.arguments as Map<dynamic, dynamic>)['text'] as String?;
            } else if (call.method == 'Clipboard.getData') {
              return <String, dynamic>{'text': copiedClipboardText};
            }
            return null;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null);
      });

      final texts = _makeParagraphTexts(200);
      final state = EditorState.fromTexts(texts);
      addTearDown(state.dispose);
      final actions = FluxdoEditorContentActions();

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CustomScrollView(
              slivers: [
                SliverToBoxAdapter(
                  child: FluxdoEditor(
                    state: state,
                    autofocus: true,
                    contentActions: actions,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 确认中间离屏块处于未挂载占位态。
      expect(find.byKey(ValueKey(state.blocks[100].id)), findsNothing);

      // 全选跨越全部 200 块（包含大量离屏卸载块）并复制。
      actions.selectAll();
      await tester.pumpAndSettle();

      // 首末选区端点块被强制常驻，中间离屏块仍保持虚拟化卸载。
      expect(find.byKey(ValueKey(state.blocks.first.id)), findsOneWidget);
      expect(find.byKey(ValueKey(state.blocks.last.id)), findsOneWidget);
      expect(find.byType(EditableParagraph).evaluate().length, lessThan(90));

      actions.copy();
      await tester.pump();

      final expectedMarkdown = texts.join('\n\n');
      expect(copiedClipboardText, expectedMarkdown);
      expect(state.copySelectionAsMarkdown(), expectedMarkdown);

      // 删除全选内容：文档干净清空为 1 块并退回直通模式。
      state.deleteSelection();
      await tester.pumpAndSettle();
      expect(state.blocks.length, 1);
      expect(docToMarkdown(state.blocks), isEmpty);
      expect(find.byType(EditorViewportLazyItem), findsNothing);

      // 撤销恢复全部 200 块，无丢字并重新进入虚拟化。
      state.undo();
      await tester.pumpAndSettle();
      expect(state.blocks.length, 200);
      expect(docToMarkdown(state.blocks), expectedMarkdown);
      expect(find.byType(EditorViewportLazyItem), findsNWidgets(200));
    });

    testWidgets('光标程序化跳至第 180 块（离屏块）自动强制挂载、定位光标并滚入视口', (tester) async {
      tester.view.physicalSize = const Size(420, 600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final state = EditorState.fromTexts(_makeParagraphTexts(200));
      addTearDown(state.dispose);
      // 初始将光标置于首块，避免 autofocus 自动落至文末导致滚动到底部。
      state.updateSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: state.blocks.first.id, offset: 0),
        ),
      );
      final scrollController = ScrollController();
      addTearDown(scrollController.dispose);
      final focusNode = FocusNode();
      addTearDown(focusNode.dispose);
      Rect? latestCaretRect;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CustomScrollView(
              controller: scrollController,
              slivers: [
                SliverToBoxAdapter(
                  child: FluxdoEditor(
                    state: state,
                    focusNode: focusNode,
                    autofocus: true,
                    baseTextStyle: const TextStyle(fontSize: 16, height: 1.5),
                    onCaretRectChanged: (rect) => latestCaretRect = rect,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final targetBlock = state.blocks[180];
      expect(find.byKey(ValueKey(targetBlock.id)), findsNothing);
      expect(scrollController.offset, 0.0);

      // 将光标程序化跳至第 180 块。
      state.updateSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: targetBlock.id, offset: 4),
        ),
      );
      await tester.pump();
      await tester.pumpAndSettle();

      // 目标离屏块已强制挂载、光标矩形有效且滚动容器已自动滚动至目标位置附近。
      expect(find.byKey(ValueKey(targetBlock.id)), findsOneWidget);
      expect(
        find.byKey(ValueKey('lazy_placeholder_blk_${targetBlock.id}')),
        findsNothing,
      );
      expect(latestCaretRect, isNotNull);
      expect(latestCaretRect!.isFinite, isTrue);
      expect(scrollController.offset, greaterThan(1000));

      // 在已强制挂载的第 180 块直接输入验证编辑完全正常。
      state.insertText('★');
      await tester.pump();
      expect(
        (state.blocks[180] as TextBlock).content.text,
        contains('★'),
      );
    });

    testWidgets('处于编辑态的代码块孤岛即使滚出 600px 缓冲区也强制常驻不被卸载', (tester) async {
      tester.view.physicalSize = const Size(420, 600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final codeBlock = IslandBlock(
        id: 'pin_code',
        node: const CodeBlockNode(
          id: 'n_pin_code',
          code: 'final active = true;',
          language: 'dart',
        ),
      );
      final state = EditorState(
        blocks: [
          codeBlock,
          for (var i = 0; i < 120; i++)
            TextBlock(
              id: 'tail_$i',
              content: EditableTextContent(text: '后续段落 $i 长文填充内容'),
            ),
        ],
      );
      addTearDown(state.dispose);
      final scrollController = ScrollController();
      addTearDown(scrollController.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CustomScrollView(
              controller: scrollController,
              slivers: [
                SliverToBoxAdapter(
                  child: FluxdoEditor(
                    state: state,
                    onCodeBlockEdited: (_, _, _) {},
                  ),
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 点击代码块进入编辑态。
      await tester.tap(find.text('final active = true;'));
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsNWidgets(2));

      // 向下滚动远超 600px 缓冲区，处于编辑态的代码块仍须保持挂载不丢焦点与输入。
      scrollController.jumpTo(2600);
      await tester.pump();
      await tester.pumpAndSettle();

      expect(find.byType(EditorCodeBlock), findsOneWidget);
      expect(find.byType(TextField), findsNWidgets(2));
      expect(
        find.byKey(const ValueKey('lazy_placeholder_blk_pin_code')),
        findsNothing,
      );
    });

    testWidgets('卸载长文编辑器后彻底清理滚动监听且无挂起 Timer 或异常', (tester) async {
      tester.view.physicalSize = const Size(420, 600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final state = EditorState.fromTexts(_makeParagraphTexts(120));
      addTearDown(state.dispose);
      final scrollController = ScrollController();
      addTearDown(scrollController.dispose);

      Widget buildHost({required bool showEditor}) => MaterialApp(
        home: Scaffold(
          body: CustomScrollView(
            controller: scrollController,
            slivers: [
              SliverToBoxAdapter(
                child: showEditor
                    ? FluxdoEditor(state: state, autofocus: true)
                    : const SizedBox(height: 5000),
              ),
            ],
          ),
        ),
      );

      await tester.pumpWidget(buildHost(showEditor: true));
      await tester.pumpAndSettle();

      scrollController.jumpTo(1500);
      await tester.pump();

      // 卸载 FluxdoEditor，确认继续滚动外层 ScrollController 不触发已销毁监听异常。
      await tester.pumpWidget(buildHost(showEditor: false));
      await tester.pumpAndSettle();

      scrollController.jumpTo(2400);
      await tester.pump();
      expect(tester.takeException(), isNull);
    });
  });

  group('WP3-2 孤岛撤销栈贯通（EditorCodeBlock & EditorTableGrid）', () {
    testWidgets('EditorCodeBlock 触发 onUndoExhausted 时恢复主焦点并执行主撤销栈 undo', (
      tester,
    ) async {
      final codeIsland = IslandBlock(
        id: 'code_1',
        node: const CodeBlockNode(
          id: 'n_code',
          code: 'print(1);',
          language: 'dart',
        ),
      );
      final state = EditorState(
        blocks: [
          TextBlock(
            id: 'p_0',
            content: EditableTextContent(text: '初始正文'),
          ),
          codeIsland,
        ],
      );
      addTearDown(state.dispose);
      final focusNode = FocusNode();
      addTearDown(focusNode.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: FluxdoEditor(
                state: state,
                focusNode: focusNode,
                autofocus: true,
                onCodeBlockEdited: (ib, code, lang) {
                  state.updateIslandNode(
                    ib.id,
                    CodeBlockNode(
                      id: (ib.node as CodeBlockNode).id,
                      code: code,
                      language: lang,
                    ),
                  );
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 在主编辑器落一步可撤销历史。
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'p_0', offset: 4),
        ),
      );
      state.insertText('新增');
      state.sealHistory();
      await tester.pumpAndSettle();
      expect((state.blocks.first as TextBlock).content.text, '初始正文新增');
      expect(state.canUndo, isTrue);

      // 点击代码块进入原位编辑态，主编辑器失去 primary focus。
      await tester.tap(find.text('print(1);'));
      await tester.pumpAndSettle();
      expect(find.byType(TextField), findsNWidgets(2));
      expect(focusNode.hasPrimaryFocus, isFalse);

      // 本轮无修改直接按 Ctrl+Z：退出代码块、恢复主焦点并撤销主编辑器上一步。
      await _sendPrimaryZ(tester);
      await tester.pumpAndSettle();

      expect(find.byType(TextField), findsNothing);
      expect(focusNode.hasPrimaryFocus, isTrue);
      expect((state.blocks.first as TextBlock).content.text, '初始正文');
    });

    testWidgets('EditorTableGrid 触发 onUndoExhausted 时恢复主焦点并执行主撤销栈 undo', (
      tester,
    ) async {
      final tableIsland = IslandBlock(
        id: 'tbl_1',
        node: _buildTableNode(
          rows: const [
            ['标题一', '标题二'],
            ['单元甲', '单元乙'],
          ],
        ),
      );
      final state = EditorState(
        blocks: [
          TextBlock(
            id: 'p_0',
            content: EditableTextContent(text: '表前原文'),
          ),
          tableIsland,
        ],
      );
      addTearDown(state.dispose);
      final focusNode = FocusNode();
      addTearDown(focusNode.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: FluxdoEditor(
                state: state,
                focusNode: focusNode,
                autofocus: true,
                onTableEdited: (_, _) {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 在主编辑器落一步可撤销历史。
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'p_0', offset: 4),
        ),
      );
      state.insertText('补字');
      state.sealHistory();
      await tester.pumpAndSettle();
      expect((state.blocks.first as TextBlock).content.text, '表前原文补字');
      expect(state.canUndo, isTrue);

      // 点击表格单元格进入编辑态，主编辑器失去 primary focus。
      await tester.tap(find.text('单元甲'));
      await tester.pumpAndSettle();
      expect(find.byType(EditableText), findsOneWidget);
      expect(focusNode.hasPrimaryFocus, isFalse);

      // 单元格内无修改直接按 Ctrl+Z：退出表格编辑、恢复主焦点并衔接主撤销栈。
      await _sendPrimaryZ(tester);
      await tester.pumpAndSettle();

      expect(find.byType(EditableText), findsNothing);
      expect(focusNode.hasPrimaryFocus, isTrue);
      expect((state.blocks.first as TextBlock).content.text, '表前原文');
    });
  });
}
