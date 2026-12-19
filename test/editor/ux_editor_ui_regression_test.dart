/// 阶段二主编辑器视图交互、导航、IR 叠层与容器/列表/段落 UI 缺陷回归测试。
library;

import 'dart:async' show Completer;

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/editor.dart';
import 'package:fluxdo_render/fluxdo_render.dart';
import 'package:fluxdo_render/src/editor/widget/editable_paragraph.dart';
import 'package:fluxdo_render/src/editor/widget/editor_container_shell.dart';
import 'package:fluxdo_render/src/render/list_item_layout.dart'
    show HtmlListItem, ListMarkerDot;
import 'package:material_ui/material_ui.dart';

const TextStyle _kStyle = TextStyle(fontSize: 14, height: 1.5);

Widget _wrap(
  Widget child, {
  EdgeInsets padding = const EdgeInsets.all(24),
  double width = 420,
  double height = 500,
  ThemeData? theme,
  ScrollController? scrollController,
}) {
  return MaterialApp(
    theme: theme ?? ThemeData.light(useMaterial3: true),
    home: Scaffold(
      body: SizedBox(
        width: width,
        height: height,
        child: SingleChildScrollView(
          controller: scrollController,
          padding: padding,
          child: child,
        ),
      ),
    ),
  );
}

IslandBlock _tallCodeIsland(String id, {int lines = 18}) => IslandBlock(
  id: id,
  node: CodeBlockNode(
    id: 'code_$id',
    language: 'dart',
    code: List.generate(lines, (i) => 'final line$i = $i;').join('\n'),
  ),
);

void main() {
  group('P0-1: 首次聚焦、文首/文末、按词与翻页导航禁止非法折叠落岛', () {
    testWidgets('末块为孤岛且初始 selection==null 首次聚焦落最近邻 TextBlock 末尾', (
      tester,
    ) async {
      final focus = FocusNode(debugLabel: 'first-focus-island');
      final state = EditorState(
        blocks: [
          TextBlock(id: 'p0', content: EditableTextContent(text: '正文段')),
          const IslandBlock(id: 'hr0', node: HorizontalRuleNode(id: 'hr_0')),
        ],
      );
      addTearDown(() {
        focus.dispose();
        state.dispose();
      });

      await tester.pumpWidget(
        _wrap(
          FluxdoEditor(state: state, focusNode: focus, baseTextStyle: _kStyle),
        ),
      );
      await tester.pump();
      expect(state.selection, isNull);

      focus.requestFocus();
      await tester.pump();
      await tester.pump();

      expect(
        state.selection,
        const EditorSelection.collapsed(EditorPosition(blockId: 'p0', offset: 3)),
        reason: '末块为孤岛时首次聚焦不得生成孤岛折叠选区',
      );
    });

    testWidgets(
      '首/末块为孤岛按 Ctrl+Home / Ctrl+End 整选孤岛 0..1；按词跨入孤岛整选 0..1',
      (tester) async {
        final focus = FocusNode(debugLabel: 'boundary-word-island');
        final state = EditorState(
          blocks: [
            const IslandBlock(id: 'isl_first', node: HorizontalRuleNode(id: 'h1')),
            TextBlock(id: 'p_mid', content: EditableTextContent(text: 'hello world')),
            const IslandBlock(id: 'isl_last', node: HorizontalRuleNode(id: 'h2')),
          ],
        );
        addTearDown(() {
          focus.dispose();
          state.dispose();
        });

        await tester.pumpWidget(
          _wrap(
            FluxdoEditor(
              state: state,
              focusNode: focus,
              baseTextStyle: _kStyle,
              autofocus: true,
            ),
          ),
        );
        await tester.pump();

        state.updateSelection(
          const EditorSelection.collapsed(
            EditorPosition(blockId: 'p_mid', offset: 5),
          ),
        );
        await tester.pump();

        // Ctrl+Home 命中首孤岛 → 整选 0..1
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.home);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
        expect(
          state.selection,
          const EditorSelection(
            base: EditorPosition(blockId: 'isl_first', offset: 0),
            extent: EditorPosition(blockId: 'isl_first', offset: 1),
          ),
        );

        // 单选孤岛按 Ctrl+→ → 顺移到相邻文本块开头，绝不折叠落岛
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
        expect(
          state.selection,
          const EditorSelection.collapsed(
            EditorPosition(blockId: 'p_mid', offset: 0),
          ),
        );

        // Ctrl+End 命中末孤岛 → 整选 0..1
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.end);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
        expect(
          state.selection,
          const EditorSelection(
            base: EditorPosition(blockId: 'isl_last', offset: 0),
            extent: EditorPosition(blockId: 'isl_last', offset: 1),
          ),
        );

        // 文本块末尾按 Ctrl+→ 跨入末孤岛 → 整选 0..1
        state.updateSelection(
          const EditorSelection.collapsed(
            EditorPosition(blockId: 'p_mid', offset: 11),
          ),
        );
        await tester.pump();
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
        expect(
          state.selection,
          const EditorSelection(
            base: EditorPosition(blockId: 'isl_last', offset: 0),
            extent: EditorPosition(blockId: 'isl_last', offset: 1),
          ),
        );
      },
      variant: TargetPlatformVariant.only(TargetPlatform.windows),
    );

    testWidgets(
      'PageDown 命中高孤岛整选 0..1；单选中间孤岛翻页不跳飞文首/文末',
      (tester) async {
        final focus = FocusNode(debugLabel: 'page-island-nav');
        final state = EditorState(
          blocks: [
            TextBlock(id: 'p0', content: EditableTextContent(text: '顶段第一行')),
            TextBlock(id: 'p1', content: EditableTextContent(text: '第二段')),
            _tallCodeIsland('code_mid', lines: 20),
            TextBlock(id: 'p2', content: EditableTextContent(text: '孤岛下方段一')),
            TextBlock(id: 'p3', content: EditableTextContent(text: '孤岛下方段二')),
            TextBlock(id: 'p4', content: EditableTextContent(text: '孤岛下方段三')),
            TextBlock(id: 'p5', content: EditableTextContent(text: '孤岛下方段四')),
            TextBlock(id: 'p6', content: EditableTextContent(text: '孤岛下方段五')),
            TextBlock(id: 'p7', content: EditableTextContent(text: '孤岛下方段六')),
            TextBlock(id: 'p8', content: EditableTextContent(text: '孤岛下方段七')),
            TextBlock(id: 'p9', content: EditableTextContent(text: '孤岛下方段八')),
            TextBlock(id: 'p10', content: EditableTextContent(text: '最末尾段落')),
          ],
        );
        addTearDown(() {
          focus.dispose();
          state.dispose();
        });

        await tester.pumpWidget(
          _wrap(
            FluxdoEditor(
              state: state,
              focusNode: focus,
              baseTextStyle: _kStyle,
              autofocus: true,
            ),
            height: 220,
          ),
        );
        await tester.pump();
        await tester.pump();

        // 从 p0 按 PageDown：页面步长 ~187px 命中高代码块孤岛 code_mid
        state.updateSelection(
          const EditorSelection.collapsed(
            EditorPosition(blockId: 'p0', offset: 0),
          ),
        );
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.pageDown);
        await tester.pump();

        expect(
          state.selection,
          const EditorSelection(
            base: EditorPosition(blockId: 'code_mid', offset: 0),
            extent: EditorPosition(blockId: 'code_mid', offset: 1),
          ),
          reason: 'PageDown 命中孤岛必须整选 0..1，禁止折叠落岛',
        );

        // 单选 code_mid 再按 PageDown：应落在孤岛下方中间段落，绝不跳飞文末 p10
        await tester.sendKeyEvent(LogicalKeyboardKey.pageDown);
        await tester.pump();
        expect(state.selection!.isCollapsed, isTrue);
        expect(state.selection!.extent.blockId, isNot('code_mid'));
        expect(state.selection!.extent.blockId, isNot('p10'));
        expect(state.selection!.extent.blockId, isNot('p0'));
      },
      variant: TargetPlatformVariant.only(TargetPlatform.windows),
    );
  });

  group('P0-2: IR 模式失焦后再获焦重新激活 _irBuffer', () {
    testWidgets('外部夺焦触发 flush 后 requestFocus 回焦恢复 IR 语法展开', (
      tester,
    ) async {
      final editorFocus = FocusNode(debugLabel: 'ir-refocus-editor');
      final otherFocus = FocusNode(debugLabel: 'ir-refocus-other');
      final state = EditorState(
        blocks: [
          TextBlock(
            id: 'p0',
            content: EditableTextContent(
              text: '前后粗体词尾部',
              marks: const [MarkSpan(start: 2, end: 5, kind: MarkKind.strong)],
            ),
          ),
        ],
      )..mode = EditorMode.ir;
      addTearDown(() {
        editorFocus.dispose();
        otherFocus.dispose();
        state.dispose();
      });

      await tester.pumpWidget(
        _wrap(
          Column(
            children: [
              FluxdoEditor(
                state: state,
                focusNode: editorFocus,
                baseTextStyle: _kStyle,
                autofocus: true,
              ),
              Focus(focusNode: otherFocus, child: const SizedBox(height: 30)),
            ],
          ),
        ),
      );
      await tester.pump();

      String renderedText() => tester
          .widget<RichText>(
            find
                .descendant(
                  of: find.byType(EditableParagraph).first,
                  matching: find.byType(RichText),
                )
                .first,
          )
          .text
          .toPlainText();

      // 光标进入粗体内部展开
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'p0', offset: 3),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(renderedText(), contains('**粗体词**'));

      // 外部夺焦触发 flushIrActiveBlock，语法折叠
      otherFocus.requestFocus();
      await tester.pump();
      await tester.pump();
      expect(renderedText(), '前后粗体词尾部');

      // 主编辑器重新 requestFocus 获焦：必须补建 _irBuffer 并恢复展开态
      editorFocus.requestFocus();
      await tester.pump();
      await tester.pump();
      expect(
        renderedText(),
        contains('**粗体词**'),
        reason: 'IR 重新获焦时必须补建活跃源缓冲恢复行内语法展开',
      );
      expect(state.displayBlockFor(state.textBlockById('p0')!).content.text,
          contains('**粗体词**'));
    });
  });

  group('P0-4: IR 展开态点击行内图片原子统一使用 L1 坐标', () {
    testWidgets('粗体展开态点击同行行内图片，选区与 EditorImageTarget 均用 L1 坐标且可解析删除', (
      tester,
    ) async {
      final focus = FocusNode(debugLabel: 'ir-inline-img');
      const img = ImageRun(src: 'https://example.com/a.png', alt: '示例图');
      final state = EditorState(
        blocks: [
          TextBlock(
            id: 'p0',
            content: EditableTextContent(
              text: '粗体\uFFFC',
              marks: const [MarkSpan(start: 0, end: 2, kind: MarkKind.strong)],
              atoms: const {2: img},
            ),
          ),
        ],
      )..mode = EditorMode.ir;
      addTearDown(() {
        focus.dispose();
        state.dispose();
      });

      ImageAtomSelection? lastImgSel;
      EditorObjectSelection? lastObjSel;
      await tester.pumpWidget(
        _wrap(
          FluxdoEditor(
            state: state,
            focusNode: focus,
            baseTextStyle: _kStyle,
            autofocus: true,
            nodeFactory: NodeFactory(
              imageContentBuilder: (ctx, image, total) => const SizedBox(
                key: ValueKey('inline-test-img'),
                width: 80,
                height: 60,
              ),
            ),
            onImageAtomSelectionChanged: (sel) => lastImgSel = sel,
            onObjectSelectionChanged: (sel) => lastObjSel = sel,
          ),
        ),
      );
      await tester.pump();

      // 光标先落入粗体使其展开为 "**粗体**\uFFFC"（图片在源偏移 6、L1 偏移 2）
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'p0', offset: 1),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(
        state.displayBlockFor(state.textBlockById('p0')!).content.length,
        7,
      );

      // 真实点击行内图片
      final imgCenter = tester.getCenter(
        find.byKey(const ValueKey('inline-test-img')),
      );
      await tester.tapAt(imgCenter, kind: PointerDeviceKind.mouse);
      await tester.pump();
      await tester.pump();

      expect(lastImgSel, isNotNull);
      expect(lastImgSel!.offset, 2, reason: 'ImageAtomSelection.offset 须为 L1 坐标');
      expect(lastObjSel, isNotNull);
      final target = lastObjSel!.target;
      expect(target, isA<EditorImageTarget>());
      expect((target as EditorImageTarget).offset, 2);
      expect(resolveEditorObject(state, target), isNotNull);

      // 删除图片应成功且保留粗体文字
      expect(deleteEditorObject(state, target), isTrue);
      expect(state.textBlockById('p0')!.content.text, '粗体');
      expect(state.textBlockById('p0')!.content.atoms, isEmpty);
    });
  });

  group('P1-5: 忽略纯修饰键保护 _verticalGoalX 与 _caretAffinity', () {
    testWidgets(
      '长行 ↓ 经短行再按 Shift+↓ 保持列对齐，不被 Shift 冲掉 goalX',
      (tester) async {
        final focus = FocusNode(debugLabel: 'shift-goalx');
        final state = EditorState.fromTexts([
          'abcdefghijkl',
          'ab',
          '012345678901',
        ]);
        addTearDown(() {
          focus.dispose();
          state.dispose();
        });

        await tester.pumpWidget(
          _wrap(
            FluxdoEditor(
              state: state,
              focusNode: focus,
              baseTextStyle: _kStyle,
              autofocus: true,
            ),
          ),
        );
        await tester.pump();

        state.updateSelection(
          EditorSelection.collapsed(
            EditorPosition(blockId: state.blocks[0].id, offset: 10),
          ),
        );
        await tester.pump();

        // 按 ↓ 到短行 ab（列 2）
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump();
        expect(state.selection!.extent.blockId, state.blocks[1].id);
        expect(state.selection!.extent.offset, 2);

        // 先按 Shift 再按 ↓ 扩选到第三长行：应恢复到原列 10 左右，绝不掉回列 2
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.pump();

        expect(state.selection!.extent.blockId, state.blocks[2].id);
        expect(
          state.selection!.extent.offset,
          greaterThanOrEqualTo(8),
          reason: 'Shift 按下不得清空 _verticalGoalX',
        );
      },
      variant: TargetPlatformVariant.only(TargetPlatform.windows),
    );

    testWidgets(
      '软折行首行尾按 End 后按 Shift+Home 选中整首行，不被 Shift 冲掉 upstream affinity',
      (tester) async {
        final focus = FocusNode(debugLabel: 'shift-affinity');
        // 宽 140px、14px Ahem 字体每行约 10 字符 → 强制软折为两行
        final state = EditorState.fromTexts(['aaaaaaaaa bbbbbbbbb']);
        addTearDown(() {
          focus.dispose();
          state.dispose();
        });

        await tester.pumpWidget(
          _wrap(
            FluxdoEditor(
              state: state,
              focusNode: focus,
              baseTextStyle: _kStyle,
              autofocus: true,
            ),
            width: 160,
            padding: const EdgeInsets.all(10),
          ),
        );
        await tester.pump();

        // 光标落第 1 行内部后按 End 到软折行第 1 行尾（affinity=upstream）
        state.updateSelection(
          EditorSelection.collapsed(
            EditorPosition(blockId: state.blocks[0].id, offset: 2),
          ),
        );
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.end);
        await tester.pump();
        final line1End = state.selection!.extent.offset;
        expect(line1End, greaterThan(0));
        expect(line1End, lessThan('aaaaaaaaa bbbbbbbbb'.length));

        // 按 Shift+Home 应回到第 1 行行首 0，形成非空选区 line1End..0
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.home);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.pump();

        expect(state.selection!.isCollapsed, isFalse);
        expect(state.selection!.base.offset, line1End);
        expect(state.selection!.extent.offset, 0);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.windows),
    );
  });

  group('P1-6 & #283 P0-1: IR 模式下光标进显式链接触发 onLinkCaret', () {
    testWidgets('IR 活跃块进入显式链接文字与 URL 均上报有效 LinkCaretInfo，移出报 null', (
      tester,
    ) async {
      final focus = FocusNode(debugLabel: 'ir-link-caret');
      final state = EditorState(
        blocks: [
          TextBlock(
            id: 'p0',
            content: EditableTextContent.fromInlines(const [
              TextRun('点击'),
              LinkRun(
                href: 'https://linux.do',
                children: [TextRun('Linux.do 社区主页')],
              ),
              TextRun('看这里'),
            ]),
          ),
        ],
      )..mode = EditorMode.ir;
      addTearDown(() {
        focus.dispose();
        state.dispose();
      });

      final events = <LinkCaretInfo?>[];
      await tester.pumpWidget(
        _wrap(
          FluxdoEditor(
            state: state,
            focusNode: focus,
            baseTextStyle: _kStyle,
            autofocus: true,
            onLinkCaret: events.add,
          ),
        ),
      );
      await tester.pump();

      // 光标进入链接文字内部（L1 偏移 5 → 源缓冲位于 "[Linux.do 社区主页](https://linux.do)" 内）
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'p0', offset: 5),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(events, isNotEmpty);
      final info = events.last;
      expect(info, isNotNull, reason: 'IR 光标进入显式链接必须上报 LinkCaretInfo');
      expect(info!.href, 'https://linux.do');
      expect(info.text, 'Linux.do 社区主页');
      expect(info.rangeGlobal.width, greaterThan(0));

      // 光标移动至链接的 URL 源码内部，仍应维持 LinkCaretInfo
      final displayText = state.displayBlockFor(state.textBlockById('p0')!).content.text;
      final urlOffset = displayText.indexOf('linux.do') + 2;
      state.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: 'p0', offset: urlOffset)),
      );
      await tester.pump();
      await tester.pump();
      expect(events.last, isNotNull);
      expect(events.last!.href, 'https://linux.do');

      // 移出链接到前缀 → 上报 null
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'p0', offset: 1),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(events.last, isNull);
    });
  });

  group('#284 P1-7 & P1-14: PreviewSourceBlock 撤销贯通与 clearObjectSelection', () {
    testWidgets(
      'EditorPreviewSourceBlock 在源码等于初始快照时按 Ctrl+Z 透传 onUndoExhausted 贯通主撤销栈',
      (tester) async {
        final focus = FocusNode(debugLabel: 'preview-undo-exhausted');
        final state = EditorState.fromTexts(['第一段']);
        addTearDown(() {
          focus.dispose();
          state.dispose();
        });

        await tester.pumpWidget(
          _wrap(
            FluxdoEditor(
              state: state,
              focusNode: focus,
              baseTextStyle: _kStyle,
              autofocus: true,
              onPreviewSourceCommit: (_, _) => Completer<bool>().future,
            ),
          ),
        );
        await tester.pump();

        // 通过编辑插入公式孤岛，产生一条主撤销历史并自动进入源码编辑态
        final mathBlock = IslandBlock(
          id: 'math_1',
          node: const MathBlockNode(id: 'm1', latex: r'E = mc^2'),
        );
        state.replaceBlockRange(
          0,
          0,
          [state.blocks.first, mathBlock],
          selection: const EditorSelection(
            base: EditorPosition(blockId: 'math_1', offset: 0),
            extent: EditorPosition(blockId: 'math_1', offset: 1),
          ),
        );
        state.requestIslandEdit('math_1');
        await tester.pump();
        await tester.pump();

        expect(find.byType(EditableText), findsOneWidget);
        expect(state.blocks.length, 2);

        // 未改源码直接按 Ctrl+Z：应触发 onUndoExhausted 归还焦点并撤销插入公式块
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
        await tester.pump();

        expect(state.blocks.length, 1);
        expect(focus.hasPrimaryFocus, isTrue);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.windows),
    );

    testWidgets('clearObjectSelection(clearEditorSelection: false) 不破坏光标折叠回图片旁', (
      tester,
    ) async {
      final focus = FocusNode(debugLabel: 'clear-obj-sel');
      final actions = FluxdoEditorContentActions();
      final state = EditorState(
        blocks: [
          TextBlock(
            id: 'p0',
            content: EditableTextContent.fromInlines(const [
              ImageRun(src: 'https://example.com/x.png', alt: 'x'),
            ]),
          ),
        ],
      );
      addTearDown(() {
        focus.dispose();
        state.dispose();
      });

      await tester.pumpWidget(
        _wrap(
          FluxdoEditor(
            state: state,
            focusNode: focus,
            contentActions: actions,
            baseTextStyle: _kStyle,
            autofocus: true,
          ),
        ),
      );
      await tester.pump();

      // 选中图片后将光标折叠回图片旁，并调用 clearObjectSelection(clearEditorSelection: false)
      state.updateSelection(
        const EditorSelection(
          base: EditorPosition(blockId: 'p0', offset: 0),
          extent: EditorPosition(blockId: 'p0', offset: 1),
        ),
      );
      await tester.pump();
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'p0', offset: 1),
        ),
      );
      actions.clearObjectSelection(clearEditorSelection: false);
      await tester.pump();

      expect(
        state.selection,
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'p0', offset: 1),
        ),
      );
      state.insertText('abc');
      expect(state.textBlockById('p0')!.content.text, '\uFFFCabc');
    });
  });

  group('#283 P0-4 / P1-8 / P1-10 / P1-13 / P2-15: 视觉细节与主题 Token 回归', () {
    testWidgets('P0-4: 移动端窄边距下 IR 标题 # 前缀稳定上浮对齐正文左缘，不紧贴屏边', (
      tester,
    ) async {
      final focus = FocusNode(debugLabel: 'mobile-h1-prefix');
      final state = EditorState(
        blocks: [
          TextBlock(
            id: 'h1',
            kind: TextBlockKind.heading,
            headingLevel: 1,
            content: EditableTextContent(text: '移动端标题'),
          ),
        ],
      )..mode = EditorMode.ir;
      addTearDown(() {
        focus.dispose();
        state.dispose();
      });

      // 模拟移动端 16px 左 padding：Ahem 下 '#' 宽 12 + gap 3 + 安全边距 4 = 19 > 16
      await tester.pumpWidget(
        _wrap(
          FluxdoEditor(
            state: state,
            focusNode: focus,
            baseTextStyle: _kStyle,
            autofocus: true,
          ),
          width: 390,
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
        ),
      );
      await tester.pump();
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'h1', offset: 1),
        ),
      );
      await tester.pump();
      await tester.pump();

      final headingRich = find
          .descendant(
            of: find.byType(EditableParagraph).first,
            matching: find.byType(RichText),
          )
          .first;
      final prefixFinder = find.byKey(const ValueKey('ir-heading-prefix'));
      final headingRect = tester.getRect(headingRich);
      final prefixRect = tester.getRect(prefixFinder);

      // 不满足安全边距时稳定上浮至标题上方并严格对齐正文左缘
      expect(prefixRect.left, closeTo(headingRect.left, 0.5));
      expect(prefixRect.bottom, lessThanOrEqualTo(headingRect.top));
      expect(prefixRect.left, greaterThanOrEqualTo(16.0));
    });

    testWidgets('P1-8: 容器壳统一 6px 圆角、Callout 走 FluxdoRenderPalette、AI 徽章化不伤阅读态', (
      tester,
    ) async {
      const customTeal = Color(0xFF12AB89);
      final theme = ThemeData.dark(useMaterial3: true).copyWith(
        extensions: const [
          FluxdoRenderPalette(teal: customTeal),
          FluxdoRenderShapes(),
        ],
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: theme,
          home: Scaffold(
            body: ListView(
              children: const [
                EditorContainerShell(
                  frame: QuoteFrame(groupId: 'q1', aiGenerated: true),
                  children: [Text('引用正文')],
                ),
                EditorContainerShell(
                  frame: QuoteCardFrame(
                    groupId: 'qc1',
                    username: 'neo',
                    displayName: 'Neo',
                  ),
                  children: [Text('引用卡正文')],
                ),
                EditorContainerShell(
                  frame: SpoilerFrame(groupId: 'sp1'),
                  children: [Text('剧透正文')],
                ),
                EditorContainerShell(
                  frame: CalloutFrame(
                    groupId: 'co1',
                    kind: CalloutKind.tip,
                    typeRaw: 'tip',
                    title: '提示',
                  ),
                  children: [Text('提示正文')],
                ),
                // 阅读态默认裸 AiContentBadge 保持 framed=false
                AiContentBadge(key: ValueKey('reader-ai-badge')),
              ],
            ),
          ),
        ),
      );
      await tester.pump();

      // QuoteFrame / QuoteCardFrame / CalloutFrame 均包 ClipRSuperellipse(6px)
      final clips = tester
          .widgetList<ClipRSuperellipse>(find.byType(ClipRSuperellipse))
          .toList();
      expect(clips.length, greaterThanOrEqualTo(3));
      for (final clip in clips.take(3)) {
        expect(clip.borderRadius, BorderRadius.circular(6));
      }

      // CalloutFrame 图标与标题色严格使用注入的 FluxdoRenderPalette.teal
      final calloutTitle = tester.widget<Text>(find.text('提示'));
      expect(calloutTitle.style?.color, customTeal);

      // 容器壳内的 AiContentBadge 启用徽章态，阅读态默认保持 framed=false
      final shellBadge = tester.widget<AiContentBadge>(
        find.descendant(
          of: find.byType(EditorContainerShell).first,
          matching: find.byType(AiContentBadge),
        ),
      );
      expect(shellBadge.framed, isTrue);
      final readerBadge = tester.widget<AiContentBadge>(
        find.byKey(const ValueKey('reader-ai-badge')),
      );
      expect(readerBadge.framed, isFalse);
    });

    testWidgets('P1-10: 编辑态无序列表使用档位间隙且 IR 激活态 - 与圆点垂直对齐零跳动', (
      tester,
    ) async {
      final focus = FocusNode(debugLabel: 'list-align');
      final state = EditorState(
        blocks: [
          TextBlock(
            id: 'ul_0',
            kind: TextBlockKind.listItem,
            ordered: false,
            content: EditableTextContent(text: '无序项正文'),
          ),
        ],
      );
      addTearDown(() {
        focus.dispose();
        state.dispose();
      });

      await tester.pumpWidget(
        _wrap(
          FluxdoEditor(
            state: state,
            focusNode: focus,
            baseTextStyle: _kStyle,
            autofocus: true,
          ),
        ),
      );
      await tester.pump();

      final listItem = tester.widget<HtmlListItem>(find.byType(HtmlListItem));
      expect(
        listItem.markerGap,
        _kStyle.fontSize! * FluxdoTypographySpec.compact.listMarkerGapEm,
      );

      final dotCenterY = tester.getCenter(find.byType(ListMarkerDot)).dy;
      final textLeftBefore = tester
          .getTopLeft(
            find
                .descendant(
                  of: find.byType(EditableParagraph).first,
                  matching: find.byType(RichText),
                )
                .first,
          )
          .dx;

      // 切 IR 激活该列表项，验证 `-` 与原圆点垂直中心对齐且正文 0px 位移
      state.mode = EditorMode.ir;
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'ul_0', offset: 1),
        ),
      );
      await tester.pump();
      await tester.pump();

      final dashFinder = find.byKey(const ValueKey('ir-list-marker'));
      expect(dashFinder, findsOneWidget);
      final dashCenterY = tester.getCenter(dashFinder).dy;
      expect(
        (dashCenterY - dotCenterY).abs(),
        lessThanOrEqualTo(2.0),
        reason: 'IR 激活态 - 中线应贴近静默态圆点中心，避免跳动',
      );
      final textLeftAfter = tester
          .getTopLeft(
            find
                .descendant(
                  of: find.byType(EditableParagraph).first,
                  matching: find.byType(RichText),
                )
                .first,
          )
          .dx;
      expect(textLeftAfter, textLeftBefore);
    });

    testWidgets('选中图片显示描边，点击图下留白可直接续写普通段落', (
      tester,
    ) async {
      final focus = FocusNode(debugLabel: 'img-border-trailing-hint');
      final darkTheme = ThemeData.dark(useMaterial3: true);
      final state = EditorState(
        blocks: [
          TextBlock(
            id: 'p_img',
            content: EditableTextContent.fromInlines(const [
              ImageRun(src: 'https://example.com/pic.png', alt: 'pic'),
            ]),
          ),
        ],
      );
      addTearDown(() {
        focus.dispose();
        state.dispose();
      });

      await tester.pumpWidget(
        _wrap(
          FluxdoEditor(
            state: state,
            focusNode: focus,
            baseTextStyle: _kStyle,
            autofocus: true,
            showTrailingParagraph: true,
            nodeFactory: NodeFactory(
              imageContentBuilder: (ctx, image, total) => const SizedBox(
                width: 100,
                height: 80,
              ),
            ),
          ),
          theme: darkTheme,
        ),
      );
      await tester.pump();

      expect(find.text('点击此处继续输入'), findsNothing);

      // 未选图片时 selectedImageOffset 为 null
      expect(
        tester.widget<EditableParagraph>(find.byType(EditableParagraph)).selectedImageOffset,
        isNull,
      );

      // 选中单图原子后 selectedImageOffset 变为 0 且挂载前景描边 painter
      state.updateSelection(
        const EditorSelection(
          base: EditorPosition(blockId: 'p_img', offset: 0),
          extent: EditorPosition(blockId: 'p_img', offset: 1),
        ),
      );
      await tester.pump();
      await tester.pump();

      final paraWidget = tester.widget<EditableParagraph>(
        find.byType(EditableParagraph),
      );
      expect(paraWidget.selectedImageOffset, 0);
      final customPaints = tester.widgetList<CustomPaint>(
        find.descendant(
          of: find.byType(EditableParagraph),
          matching: find.byType(CustomPaint),
        ),
      );
      expect(
        customPaints.any((cp) => cp.foregroundPainter != null),
        isTrue,
        reason: '选中行内图片原子时须挂载前景描边绘制器',
      );
      await tester.tap(find.byKey(const ValueKey('editor-trailing-paragraph')));
      await tester.pump();
      expect(state.blocks, hasLength(2));
      expect(state.selection!.extent.blockId, state.blocks.last.id);
      expect(state.endsWithBlankLine, isTrue);
      state.undo();
      expect(state.blocks, hasLength(1));
    });
  });
}
