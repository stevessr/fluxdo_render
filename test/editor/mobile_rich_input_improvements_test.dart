import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/editor.dart';
import 'package:fluxdo_render/fluxdo_render.dart' show HorizontalRuleNode;
import 'package:fluxdo_render/semantic_editor.dart';
import 'package:fluxdo_render/src/editor/semantic_editor/token_parser.dart';
import 'package:fluxdo_render/src/editor/semantic_editor/token_serializer.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  group('软换行与块级命令协同', () {
    test('软换行段末尾行设标题只影响当前行，不把上一段变成标题，且一步撤销', () {
      final state = EditorState.fromTexts(const ['第一行\n第二行']);
      addTearDown(state.dispose);
      final id = state.blocks.first.id;
      state.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: id, offset: 6)),
      );

      state.setHeading(2);
      expect(state.blocks.length, 2);
      final first = state.blocks[0] as TextBlock;
      final second = state.blocks[1] as TextBlock;
      expect(first.isHeading, isFalse);
      expect(first.content.text, '第一行');
      expect(second.isHeading, isTrue);
      expect(second.headingLevel, 2);
      expect(second.content.text, '第二行');

      // 再点同级标题切回正文
      state.toggleHeading(2);
      expect((state.blocks[1] as TextBlock).isHeading, isFalse);

      // 撤销恢复到合并的原始段落
      state.undo();
      state.undo();
      expect(state.blocks.length, 1);
      expect((state.blocks.first as TextBlock).content.text, '第一行\n第二行');
      expect((state.blocks.first as TextBlock).isHeading, isFalse);
    });

    test('彩色软行拆为标题后保留各块颜色和反向选区，一步撤销', () {
      final state = EditorState.fromTexts(const ['上行\n中行\n下行']);
      addTearDown(state.dispose);
      final id = state.blocks.single.id;
      state.updateSelection(
        EditorSelection(
          base: EditorPosition(blockId: id, offset: 1),
          extent: EditorPosition(blockId: id, offset: 7),
        ),
      );
      state.applyTextColor('#F00');
      final before = state.blocks.single;
      final selection = EditorSelection(
        base: EditorPosition(blockId: id, offset: 5),
        extent: EditorPosition(blockId: id, offset: 3),
      );
      state.updateSelection(selection);

      state.setHeading(2);

      final blocks = state.blocks.cast<TextBlock>();
      expect(blocks.map((block) => block.content.text), ['上行', '中行', '下行']);
      expect(blocks[1].headingLevel, 2);
      final marks = blocks.map((block) => block.content.marks.single);
      expect(marks.map((mark) => (mark.kind, mark.attr)), [
        (MarkKind.textColor, '#F00'),
        (MarkKind.textColor, '#F00'),
        (MarkKind.textColor, '#F00'),
      ]);
      expect(marks.map((mark) => (mark.start, mark.end)), [
        (1, 2),
        (0, 2),
        (0, 1),
      ]);
      expect(
        state.selection,
        EditorSelection(
          base: EditorPosition(blockId: blocks[1].id, offset: 2),
          extent: EditorPosition(blockId: blocks[1].id, offset: 0),
        ),
      );

      state.undo();
      expect(state.blocks.single, same(before));
      expect(state.selection, selection);
    });

    test('软换行段内空行设标题只拆出新标题行', () {
      final state = EditorState.fromTexts(const ['第一行\n']);
      addTearDown(state.dispose);
      final id = state.blocks.first.id;
      state.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: id, offset: 4)),
      );

      state.toggleHeading(3);
      expect(state.blocks.length, 2);
      expect((state.blocks[0] as TextBlock).isHeading, isFalse);
      expect((state.blocks[0] as TextBlock).content.text, '第一行');
      expect((state.blocks[1] as TextBlock).headingLevel, 3);
      expect((state.blocks[1] as TextBlock).content.text, '');
    });

    test('软换行段中间行切换列表与引用只拆出中间行', () {
      final state = EditorState.fromTexts(const ['上行\n中行\n下行']);
      addTearDown(state.dispose);
      final id = state.blocks.first.id;
      state.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: id, offset: 4)),
      );

      state.toggleList(ordered: false);
      expect(state.blocks.length, 3);
      expect((state.blocks[0] as TextBlock).isListItem, isFalse);
      expect((state.blocks[0] as TextBlock).content.text, '上行');
      expect((state.blocks[1] as TextBlock).isListItem, isTrue);
      expect((state.blocks[1] as TextBlock).content.text, '中行');
      expect((state.blocks[2] as TextBlock).isListItem, isFalse);
      expect((state.blocks[2] as TextBlock).content.text, '下行');

      // 对下行切引用不影响其他块
      state.updateSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: state.blocks[2].id, offset: 1),
        ),
      );
      state.toggleQuote();
      expect((state.blocks[2] as TextBlock).quoteDepth, 1);
      expect((state.blocks[0] as TextBlock).quoteDepth, 0);
    });

    test('软换行模式下空行再按一次回车自动转为真分段', () {
      final state = EditorState.fromTexts(const ['第一行'])
        ..enterInsertsSoftBreak = true;
      addTearDown(state.dispose);
      final id = state.blocks.first.id;
      state.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: id, offset: 3)),
      );

      // 第一次回车：软换行
      state.insertNewline();
      expect(state.blocks.length, 1);
      expect((state.blocks.first as TextBlock).content.text, '第一行\n');

      // 第二次回车（当前软行为空）：去掉尾随 \n 并真分段
      state.insertNewline();
      expect(state.blocks.length, 2);
      expect((state.blocks[0] as TextBlock).content.text, '第一行');
      expect((state.blocks[1] as TextBlock).content.text, '');
    });

    test('标题块首退格先降级为正文再合并', () {
      final state = EditorState.fromTexts(const ['上一段', '标题']);
      addTearDown(state.dispose);
      final hId = state.blocks[1].id;
      state.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: hId, offset: 0)),
      );
      state.setHeading(2);
      expect((state.blocks[1] as TextBlock).headingLevel, 2);

      // 第一次退格：降级为正文，不立即与上段合并
      state.backspace();
      expect(state.blocks.length, 2);
      expect((state.blocks[1] as TextBlock).isHeading, isFalse);

      // 第二次退格：与上段合并
      state.backspace();
      expect(state.blocks.length, 1);
      expect((state.blocks.first as TextBlock).content.text, '上一段标题');
    });

    test('跨块选区 toggleMark 统一施加与移除格式', () {
      final state = EditorState.fromTexts(const ['甲乙', '丙丁']);
      addTearDown(state.dispose);
      state.updateSelection(
        EditorSelection(
          base: EditorPosition(blockId: state.blocks[0].id, offset: 0),
          extent: EditorPosition(blockId: state.blocks[1].id, offset: 2),
        ),
      );

      state.toggleMark(MarkKind.strong);
      expect(
        (state.blocks[0] as TextBlock).content.marksAt(1),
        contains(MarkKind.strong),
      );
      expect(
        (state.blocks[1] as TextBlock).content.marksAt(1),
        contains(MarkKind.strong),
      );

      state.toggleMark(MarkKind.strong);
      expect(
        (state.blocks[0] as TextBlock).content.marksAt(1),
        isNot(contains(MarkKind.strong)),
      );
      expect(
        (state.blocks[1] as TextBlock).content.marksAt(1),
        isNot(contains(MarkKind.strong)),
      );
    });

    test('pastePlainText 识别分割线与单换行块前缀', () {
      final state = EditorState.fromTexts(const ['']);
      addTearDown(state.dispose);
      state.updateSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: state.blocks.first.id, offset: 0),
        ),
      );

      state.pastePlainText('#### 标题\n* 列表项\n\n---');
      expect((state.blocks[0] as TextBlock).headingLevel, 4);
      expect((state.blocks[0] as TextBlock).content.text, '标题');
      expect((state.blocks[1] as TextBlock).isListItem, isTrue);
      expect((state.blocks[1] as TextBlock).content.text, '列表项');
      expect(
        state.blocks.any(
          (b) => b is IslandBlock && b.node is HorizontalRuleNode,
        ),
        isTrue,
      );
    });
  });

  group('移动端 IME 块首退格与回车钩子', () {
    test('IME 块首退格触发 state.backspace() 降级标题而非直接合并', () {
      TestWidgetsFlutterBinding.ensureInitialized();
      final state = EditorState.fromTexts(const ['上段', '标题']);
      addTearDown(state.dispose);
      final hId = state.blocks[1].id;
      state.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: hId, offset: 0)),
      );
      state.setHeading(3);

      final ime = EditorImeClient(state: state);
      ime.debugAttachToBlock(
        hId,
        EditorImeClient.debugFormat(
          const TextEditingValue(
            text: '标题',
            selection: TextSelection.collapsed(offset: 0),
          ),
        ),
      );
      addTearDown(ime.detach);
      // 模拟移动端带哨兵退格（哨兵被删）
      ime.updateEditingValue(
        const TextEditingValue(
          text: '标题',
          selection: TextSelection.collapsed(offset: 0),
        ),
      );
      expect(state.blocks.length, 2);
      expect((state.blocks[1] as TextBlock).isHeading, isFalse);
    });

    test('IME 软行分隔线回调获得拆出的目标块', () {
      TestWidgetsFlutterBinding.ensureInitialized();
      const before = '上一行\n---';
      final state = EditorState.fromTexts(const [before]);
      addTearDown(state.dispose);
      final id = state.blocks.single.id;
      state.updateSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: id, offset: before.length),
        ),
      );
      String? requestedBlock;
      final ime = EditorImeClient(state: state)
        ..onHorizontalRuleRequest = (blockId) => requestedBlock = blockId;
      ime.debugAttachToBlock(
        id,
        EditorImeClient.debugFormat(
          TextEditingValue(
            text: before,
            selection: TextSelection.collapsed(offset: before.length),
          ),
        ),
      );
      addTearDown(ime.detach);

      ime.updateEditingValue(
        EditorImeClient.debugFormat(
          TextEditingValue(
            text: '$before ',
            selection: TextSelection.collapsed(offset: before.length + 1),
          ),
        ),
      );

      expect(state.blocks, hasLength(2));
      expect(state.textBlockById(id)!.content.text, '上一行');
      expect(requestedBlock, state.blocks.last.id);
      expect(state.selection?.extent.blockId, requestedBlock);
    });

    test('IME 回车动作优先触发 onBeforeNewline 钩子', () {
      TestWidgetsFlutterBinding.ensureInitialized();
      final state = EditorState.fromTexts(const ['hello']);
      addTearDown(state.dispose);
      final id = state.blocks.first.id;
      state.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: id, offset: 5)),
      );
      var intercepted = 0;
      final ime = EditorImeClient(state: state)
        ..onBeforeNewline = () {
          intercepted++;
          return true;
        };
      ime.debugAttachToBlock(
        id,
        EditorImeClient.debugFormat(
          const TextEditingValue(
            text: 'hello',
            selection: TextSelection.collapsed(offset: 5),
          ),
        ),
      );
      addTearDown(ime.detach);
      ime.performAction(TextInputAction.newline);
      expect(intercepted, 1);
      expect((state.blocks.first as TextBlock).content.text, 'hello');
    });
  });

  group('语义解析与序列化改进', () {
    test('序列化普通正文方括号不转义右括号，图片 alt 仍转义右括号', () {
      final doc = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [SemanticNode('text', text: '[奖品1]：[描述]')],
          ),
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode(
                'image',
                attrs: {'src': 'upload://a.png', 'alt': 'a]b'},
              ),
            ],
          ),
        ],
      );
      final md = serializeSemantic(doc);
      final parts = md.split('\n\n');
      expect(parts.first, isNot(contains(r'\]')));
      expect(parts.first, contains(r'\[奖品1]：\[描述]'));
      expect(parts.last, contains(r'![a\]b](upload://a.png)'));
    });

    test('token_parser 兼容 link_open(hashtag-cooked) 与行内 HTML 注释', () {
      final doc = SemanticTokenParser().parseTokens([
        {'type': 'paragraph_open', 'tag': 'p', 'nesting': 1, 'attrs': null},
        {
          'type': 'inline',
          'tag': '',
          'nesting': 0,
          'content': '#公益推广 <!-- 提示 -->',
          'children': [
            {
              'type': 'link_open',
              'tag': 'a',
              'nesting': 1,
              'attrs': [
                ['class', 'hashtag-cooked'],
                ['href', '/tag/公益推广'],
                ['data-type', 'tag'],
                ['data-slug', '公益推广'],
              ],
            },
            {'type': 'span_open', 'tag': 'span', 'nesting': 1, 'attrs': null},
            {'type': 'text', 'tag': '', 'nesting': 0, 'content': '公益推广'},
            {'type': 'span_close', 'tag': 'span', 'nesting': -1, 'attrs': null},
            {'type': 'link_close', 'tag': 'a', 'nesting': -1, 'attrs': null},
            {'type': 'text', 'tag': '', 'nesting': 0, 'content': ' '},
            {
              'type': 'html_inline',
              'tag': '',
              'nesting': 0,
              'content': '<!-- 提示 -->',
            },
          ],
        },
        {'type': 'paragraph_close', 'tag': 'p', 'nesting': -1, 'attrs': null},
      ]);
      final paragraph = doc.content.single;
      expect(paragraph.content.first.type, 'hashtag');
      expect(paragraph.content.first.attrs['ref'], '公益推广');
    });
  });

  testWidgets('suppressSelectionHandles 为 true 时隐藏光标水滴托柄，恢复后重新出现', (
    tester,
  ) async {
    final state = EditorState.fromTexts(const ['测试文本内容']);
    addTearDown(state.dispose);
    final suppress = ValueNotifier<bool>(false);
    addTearDown(suppress.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(platform: TargetPlatform.android),
        home: Scaffold(
          body: ValueListenableBuilder<bool>(
            valueListenable: suppress,
            builder: (_, value, _) => FluxdoEditor(
              state: state,
              suppressSelectionHandles: value,
            ),
          ),
        ),
      ),
    );

    // 触摸点击正文落光标，Android 显示单光标水滴拖柄
    await tester.tap(find.text('测试文本内容', findRichText: true));
    await tester.pumpAndSettle();
    expect(find.byKey(kCollapsedHandleKey), findsOneWidget);

    // 模拟展开功能面板：抑制手柄
    suppress.value = true;
    await tester.pumpAndSettle();
    expect(find.byKey(kCollapsedHandleKey), findsNothing);

    // 收起面板后恢复显示
    suppress.value = false;
    await tester.pumpAndSettle();
    expect(find.byKey(kCollapsedHandleKey), findsOneWidget);
  });
}
