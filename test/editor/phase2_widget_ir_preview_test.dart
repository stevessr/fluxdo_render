/// Phase 2 编辑器视图与交互回归测试（WP2-2A/2B/2C、WP2-3 桌面选区回调、WP2-4A 原地预览源码双态）。
library;

import 'dart:async' show Completer;

import 'package:cupertino_ui/cupertino_ui.dart' show CupertinoTextMagnifier;
import 'package:flutter/gestures.dart'
    show PointerDeviceKind, kLongPressTimeout;
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/editor.dart';
import 'package:fluxdo_render/fluxdo_render.dart';
import 'package:fluxdo_render/src/editor/widget/editable_paragraph.dart';
import 'package:fluxdo_render/src/editor/widget/editor_container_shell.dart';
import 'package:fluxdo_render/src/render/list_item_layout.dart'
    show ListMarkerDot;
import 'package:material_ui/material_ui.dart';

const TextStyle _kTestStyle = TextStyle(fontSize: 14, height: 1.5);

Widget _wrapEditor(
  Widget child, {
  EdgeInsets padding = const EdgeInsets.all(24),
  ScrollController? scrollController,
}) {
  return MaterialApp(
    home: Scaffold(
      body: SingleChildScrollView(
        controller: scrollController,
        padding: padding,
        child: SizedBox(width: 420, child: child),
      ),
    ),
  );
}

void main() {
  group('WP2-2A: IR 全语法零横向跳动块前缀（标题 # / 列表 - / 引用 >）', () {
    testWidgets('ATX 标题 # 仅在 IR 激活态显形，WYSIWYG 零变化，正文 X 坐标 0px 偏移', (
      tester,
    ) async {
      final focus = FocusNode(debugLabel: 'heading-prefix');
      final state = EditorState(
        blocks: [
          TextBlock(
            id: 'h2',
            kind: TextBlockKind.heading,
            headingLevel: 2,
            content: EditableTextContent(text: '二级标题'),
          ),
          TextBlock(id: 'p1', content: EditableTextContent(text: '普通段落')),
        ],
      );
      addTearDown(() {
        focus.dispose();
        state.dispose();
      });

      await tester.pumpWidget(
        _wrapEditor(
          FluxdoEditor(
            state: state,
            focusNode: focus,
            baseTextStyle: _kTestStyle,
            autofocus: true,
          ),
          padding: const EdgeInsets.all(36),
        ),
      );
      await tester.pump();

      // WYSIWYG 模式下光标进入标题：绝不显示 `#` 前缀
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'h2', offset: 2),
        ),
      );
      await tester.pump();
      await tester.pump();

      final headingRichFinder = find.descendant(
        of: find.byType(EditableParagraph).first,
        matching: find.byType(RichText),
      );
      final wysiwygDx = tester.getTopLeft(headingRichFinder.first).dx;
      expect(find.byKey(const ValueKey('ir-heading-prefix')), findsNothing);

      // 切换为 IR 模式但光标在普通段：标题非激活，仍不显示 `#`
      state.mode = EditorMode.ir;
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'p1', offset: 1),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(find.byKey(const ValueKey('ir-heading-prefix')), findsNothing);
      expect(tester.getTopLeft(headingRichFinder.first).dx, wysiwygDx);

      // 光标进入标题块：左侧淡显 `##`，正文 X 坐标严格 0px 偏移
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'h2', offset: 2),
        ),
      );
      await tester.pump();
      await tester.pump();

      final prefixFinder = find.byKey(const ValueKey('ir-heading-prefix'));
      expect(prefixFinder, findsOneWidget);
      expect(tester.widget<Text>(prefixFinder).data, '##');
      expect(
        tester.getTopLeft(headingRichFinder.first).dx,
        wysiwygDx,
        reason: 'IR 标题前缀展开后正文 X 坐标必须严格 0px 位移',
      );
      // 左侧留白充足时悬挂在正文左侧且完全位于视口内不被裁剪
      final prefixRect = tester.getRect(prefixFinder);
      expect(prefixRect.left, greaterThanOrEqualTo(0));
      expect(prefixRect.right, lessThanOrEqualTo(wysiwygDx));
    });

    testWidgets('ATX 标题在左侧零内边距窄空间下仍防裁切且正文 0px 偏移', (tester) async {
      final focus = FocusNode(debugLabel: 'heading-tight');
      final state = EditorState(
        blocks: [
          TextBlock(
            id: 'h6',
            kind: TextBlockKind.heading,
            headingLevel: 6,
            content: EditableTextContent(text: '六级标题'),
          ),
        ],
      )..mode = EditorMode.ir;
      addTearDown(() {
        focus.dispose();
        state.dispose();
      });

      await tester.pumpWidget(
        _wrapEditor(
          FluxdoEditor(
            state: state,
            focusNode: focus,
            baseTextStyle: _kTestStyle,
            autofocus: true,
          ),
          padding: EdgeInsets.zero,
        ),
      );
      await tester.pump();
      final headingRichFinder = find.descendant(
        of: find.byType(EditableParagraph).first,
        matching: find.byType(RichText),
      );
      final beforeDx = tester.getTopLeft(headingRichFinder.first).dx;

      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'h6', offset: 1),
        ),
      );
      await tester.pump();
      await tester.pump();

      final prefixFinder = find.byKey(const ValueKey('ir-heading-prefix'));
      expect(prefixFinder, findsOneWidget);
      expect(tester.widget<Text>(prefixFinder).data, '######');
      expect(tester.getRect(prefixFinder).left, greaterThanOrEqualTo(0));
      expect(tester.getTopLeft(headingRichFinder.first).dx, beforeDx);
    });

    testWidgets('showIrHeadingPrefix=false 时隐藏左挂 # 前缀避免与宿主块类型胶囊重叠', (
      tester,
    ) async {
      final focus = FocusNode(debugLabel: 'heading-suppress');
      final state = EditorState(
        blocks: [
          TextBlock(
            id: 'h1',
            kind: TextBlockKind.heading,
            headingLevel: 1,
            content: EditableTextContent(text: '123'),
          ),
        ],
      )..mode = EditorMode.ir;
      addTearDown(() {
        focus.dispose();
        state.dispose();
      });

      await tester.pumpWidget(
        _wrapEditor(
          FluxdoEditor(
            state: state,
            focusNode: focus,
            baseTextStyle: _kTestStyle,
            autofocus: true,
            showIrHeadingPrefix: false,
          ),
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

      expect(find.byKey(const ValueKey('ir-heading-prefix')), findsNothing);
    });

    testWidgets('列表项 - / 1. 仅在 IR 激活态切为淡色语法态，正文 X 坐标 0px 偏移', (
      tester,
    ) async {
      final focus = FocusNode(debugLabel: 'list-prefix');
      final state = EditorState(
        blocks: [
          TextBlock(
            id: 'ul_0',
            kind: TextBlockKind.listItem,
            ordered: false,
            content: EditableTextContent(text: '无序列表项'),
          ),
          TextBlock(
            id: 'ol_0',
            kind: TextBlockKind.listItem,
            ordered: true,
            content: EditableTextContent(text: '有序列表项'),
          ),
          TextBlock(id: 'p_0', content: EditableTextContent(text: '普通段')),
        ],
      );
      addTearDown(() {
        focus.dispose();
        state.dispose();
      });

      await tester.pumpWidget(
        _wrapEditor(
          FluxdoEditor(
            state: state,
            focusNode: focus,
            baseTextStyle: _kTestStyle,
            autofocus: true,
          ),
        ),
      );
      await tester.pump();

      final ulRich = find.descendant(
        of: find.byType(EditableParagraph).at(0),
        matching: find.byType(RichText),
      );
      final olRich = find.descendant(
        of: find.byType(EditableParagraph).at(1),
        matching: find.byType(RichText),
      );
      final ulBaseDx = tester.getTopLeft(ulRich.first).dx;
      final olBaseDx = tester.getTopLeft(olRich.first).dx;

      // WYSIWYG 激活列表项仍用 ListMarkerDot，无 ir-list-marker
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'ul_0', offset: 2),
        ),
      );
      await tester.pump();
      expect(find.byType(ListMarkerDot), findsOneWidget);
      expect(find.byKey(const ValueKey('ir-list-marker')), findsNothing);

      // 切换 IR 并聚焦无序列表项：圆点原位替换为淡色 `-`，正文 0px 位移
      state.mode = EditorMode.ir;
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'ul_0', offset: 2),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(find.byType(ListMarkerDot), findsNothing);
      final ulMarker = find.byKey(const ValueKey('ir-list-marker'));
      expect(ulMarker, findsOneWidget);
      expect(tester.widget<Text>(ulMarker).data, '-');
      expect(tester.getTopLeft(ulRich.first).dx, ulBaseDx);

      // 光标切入有序列表项：无序恢复圆点，有序 `1.` 切为淡色语法态，正文 0px 位移
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'ol_0', offset: 2),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(find.byType(ListMarkerDot), findsOneWidget);
      final olMarker = find.byKey(const ValueKey('ir-list-marker'));
      expect(olMarker, findsOneWidget);
      final olText = tester.widget<Text>(olMarker);
      expect(olText.data, '1.');
      final scheme = Theme.of(tester.element(olMarker)).colorScheme;
      expect(olText.style?.color, scheme.outline);
      expect(tester.getTopLeft(olRich.first).dx, olBaseDx);
    });

    testWidgets('引用 QuoteFrame（含 AI 引用块）在 IR 激活态不叠绘装饰 >，避免与 AI 徽标粘连且正文 0px 位移', (
      tester,
    ) async {
      final focus = FocusNode(debugLabel: 'quote-prefix');
      const quoteFrame = QuoteFrame(groupId: 'q_1', aiGenerated: true);
      final state = EditorState(
        blocks: [
          TextBlock(
            id: 'q_p0',
            containers: const [quoteFrame],
            content: EditableTextContent(text: '引用内容'),
          ),
          TextBlock(id: 'out_p', content: EditableTextContent(text: '外部段落')),
        ],
      );
      addTearDown(() {
        focus.dispose();
        state.dispose();
      });

      await tester.pumpWidget(
        _wrapEditor(
          FluxdoEditor(
            state: state,
            focusNode: focus,
            baseTextStyle: _kTestStyle,
            autofocus: true,
          ),
        ),
      );
      await tester.pump();

      final quoteRich = find.descendant(
        of: find.byType(EditableParagraph).first,
        matching: find.byType(RichText),
      );
      final baseDx = tester.getTopLeft(quoteRich.first).dx;

      // WYSIWYG 与 IR 模式下光标进出引用内均不叠绘 `>` 装饰，正文 X 坐标 0px 位移
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'q_p0', offset: 1),
        ),
      );
      await tester.pump();
      expect(find.byKey(const ValueKey('ir-quote-prefix')), findsNothing);

      state.mode = EditorMode.ir;
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'out_p', offset: 1),
        ),
      );
      await tester.pump();
      expect(find.byKey(const ValueKey('ir-quote-prefix')), findsNothing);
      expect(tester.getTopLeft(quoteRich.first).dx, baseDx);

      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'q_p0', offset: 1),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(find.byKey(const ValueKey('ir-quote-prefix')), findsNothing);
      expect(tester.getTopLeft(quoteRich.first).dx, baseDx);
    });

    testWidgets('垂直方向键可平滑跨过表格孤岛与 AI 引用块，绝不卡死在表格上方或产生折叠落岛', (
      tester,
    ) async {
      final focus = FocusNode(debugLabel: 'vertical-table-nav');
      const aiQuote = QuoteFrame(groupId: 'q_ai', aiGenerated: true);
      final state = EditorState(
        blocks: [
          TextBlock(id: 'p_top', content: EditableTextContent.empty),
          const IslandBlock(
            id: 'tbl_1',
            node: TableNode(
              id: 't1',
              columnCount: 2,
              hasHeader: true,
              rows: [
                [
                  TableCellData(
                    isHeader: true,
                    children: [ParagraphNode(id: 'c00', inlines: [TextRun('123')])],
                  ),
                  TableCellData(
                    isHeader: true,
                    children: [ParagraphNode(id: 'c01', inlines: [TextRun('123')])],
                  ),
                ],
                [
                  TableCellData(
                    children: [ParagraphNode(id: 'c10', inlines: [TextRun('123')])],
                  ),
                  TableCellData(
                    children: [ParagraphNode(id: 'c11', inlines: [TextRun('123')])],
                  ),
                ],
              ],
            ),
          ),
          TextBlock(
            id: 'q_body',
            containers: const [aiQuote],
            content: EditableTextContent(text: '内容'),
          ),
          TextBlock(id: 'p_bottom', content: EditableTextContent(text: '123')),
        ],
      );
      addTearDown(() {
        focus.dispose();
        state.dispose();
      });

      await tester.pumpWidget(
        _wrapEditor(
          FluxdoEditor(
            state: state,
            focusNode: focus,
            baseTextStyle: _kTestStyle,
            autofocus: true,
            onTableEdited: (_, _) {},
          ),
        ),
      );
      await tester.pump();

      // 光标停在表格上方空行
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'p_top', offset: 0),
        ),
      );
      await tester.pump();

      // 1. 按 ↓：整选表格孤岛（禁止非法折叠落岛）
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(
        state.selection,
        const EditorSelection(
          base: EditorPosition(blockId: 'tbl_1', offset: 0),
          extent: EditorPosition(blockId: 'tbl_1', offset: 1),
        ),
      );

      // 2. 再按 ↓：平滑跨过表格与 AI 徽标，落入引用正文段落
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(state.selection!.isCollapsed, isTrue);
      expect(state.selection!.extent.blockId, 'q_body');

      // 3. 再按 ↓：落入最下方普通段落
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(state.selection!.isCollapsed, isTrue);
      expect(state.selection!.extent.blockId, 'p_bottom');

      // 4. 连续按 ↑：逆向依次回到引用正文 → 选中表格 → 表格上方空行
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      expect(state.selection!.isCollapsed, isTrue);
      expect(state.selection!.extent.blockId, 'q_body');

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      expect(
        state.selection,
        const EditorSelection(
          base: EditorPosition(blockId: 'tbl_1', offset: 0),
          extent: EditorPosition(blockId: 'tbl_1', offset: 1),
        ),
      );

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump();
      expect(state.selection!.isCollapsed, isTrue);
      expect(state.selection!.extent.blockId, 'p_top');

      // 5. 即便外部意外产生折叠落岛选区，按 ↓ 仍可顺畅移出而不卡死
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'tbl_1', offset: 0),
        ),
      );
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump();
      expect(state.selection!.isCollapsed, isTrue);
      expect(state.selection!.extent.blockId, 'q_body');
    });

    testWidgets('IR 纯移动光标只刷新新旧活跃 1~2 块，不修改 docRevision 且不整树 rebuild', (
      tester,
    ) async {
      final focus = FocusNode(debugLabel: 'ir-partial-rebuild');
      final state = EditorState(
        blocks: [
          TextBlock(id: 'b0', content: EditableTextContent(text: '第一段')),
          TextBlock(
            id: 'b1',
            kind: TextBlockKind.heading,
            headingLevel: 2,
            content: EditableTextContent(text: '第二段标题'),
          ),
          TextBlock(id: 'b2', content: EditableTextContent(text: '第三段旁观者')),
        ],
      )..mode = EditorMode.ir;
      addTearDown(() {
        focus.dispose();
        state.dispose();
      });

      await tester.pumpWidget(
        _wrapEditor(
          FluxdoEditor(
            state: state,
            focusNode: focus,
            baseTextStyle: _kTestStyle,
            autofocus: true,
          ),
        ),
      );
      await tester.pump();

      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'b0', offset: 1),
        ),
      );
      await tester.pump();

      final revBefore = state.docRevision;
      final b2WidgetBefore = tester.widget<EditableParagraph>(
        find.byKey(const ValueKey('b2')),
      );

      // 光标从 b0 移到 b1：仅 b0/b1 刷新，b2 保持同一 Widget 实例且 docRevision 不变
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'b1', offset: 1),
        ),
      );
      await tester.pump();

      expect(state.docRevision, revBefore);
      expect(find.byKey(const ValueKey('ir-heading-prefix')), findsOneWidget);
      final b2WidgetAfter = tester.widget<EditableParagraph>(
        find.byKey(const ValueKey('b2')),
      );
      expect(
        identical(b2WidgetAfter, b2WidgetBefore),
        isTrue,
        reason: '非活跃旁观块 b2 在纯移光标期间不得重建',
      );
    });
  });

  group('WP2-2B: IR 100ms 点击展开冻结窗与失焦 flush', () {
    testWidgets('点击落入折叠语法区在 100ms 内保持冻结不顶跑文字，满 100ms 后展开；dispose 无残留 Timer', (
      tester,
    ) async {
      final focus = FocusNode(debugLabel: 'ir-freeze');
      final state = EditorState(
        blocks: [
          TextBlock(
            id: 'e_0',
            content: EditableTextContent(
              text: 'hello bold after',
              marks: const [MarkSpan(start: 6, end: 10, kind: MarkKind.strong)],
            ),
          ),
        ],
      )..mode = EditorMode.ir;
      addTearDown(() {
        focus.dispose();
        state.dispose();
      });

      await tester.pumpWidget(
        _wrapEditor(
          FluxdoEditor(
            state: state,
            focusNode: focus,
            baseTextStyle: _kTestStyle,
          ),
        ),
      );
      await tester.pump();

      String renderedPlainText() {
        final rich = tester.widget<RichText>(
          find
              .descendant(
                of: find.byType(EditableParagraph).first,
                matching: find.byType(RichText),
              )
              .first,
        );
        return rich.text.toPlainText();
      }

      // 初始未聚焦折叠态：不显示 `**`
      expect(renderedPlainText(), 'hello bold after');

      // 计算 'bold' 中间字符的全局点击位置
      final paraRect = tester.getRect(find.byType(EditableParagraph).first);
      final render = tester.renderObject<RenderParagraph>(
        find
            .descendant(
              of: find.byType(EditableParagraph).first,
              matching: find.byType(RichText),
            )
            .first,
      );
      final caretPos = render.getOffsetForCaret(
        const TextPosition(offset: 8),
        const Rect.fromLTWH(0, 0, 2, 21),
      );
      final tapPoint = render.localToGlobal(
        Offset(caretPos.dx + 2, caretPos.dy + 10),
      );
      expect(paraRect.contains(tapPoint), isTrue);

      await tester.tapAt(tapPoint, kind: PointerDeviceKind.mouse);
      await tester.pump(const Duration(milliseconds: 50));

      // 50ms < 100ms 冻结窗内：定界符尚未展开，避免连点/双击文字被顶跑
      expect(
        renderedPlainText(),
        'hello bold after',
        reason: '100ms 点击冻结窗内不得展开定界符',
      );
      // 纯点击浏览绝不修改底层权威块文本或自增 docRevision
      expect(state.textBlockById('e_0')!.content.text, 'hello bold after');

      // 跨越 100ms 冻结窗到期后自动展开定界符
      await tester.pump(const Duration(milliseconds: 70));
      await tester.pump();
      expect(renderedPlainText(), contains('**bold**'));

      // 再次点击外部普通文字后切回语法区并立刻卸载组件：dispose 必须取消挂起 Timer，零异常
      final outsideCaret = render.getOffsetForCaret(
        const TextPosition(offset: 1),
        const Rect.fromLTWH(0, 0, 2, 21),
      );
      await tester.tapAt(
        render.localToGlobal(Offset(outsideCaret.dx + 2, outsideCaret.dy + 10)),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump(const Duration(milliseconds: 120));
      await tester.tapAt(tapPoint, kind: PointerDeviceKind.mouse);
      await tester.pump(const Duration(milliseconds: 20));

      // 冻结 Timer 仍在运行期间直接销毁 Widget 树，验证无 pending Timer 断言失败
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });

    testWidgets('100ms 冻结窗内按方向键立刻解除冻结并展开', (tester) async {
      final focus = FocusNode(debugLabel: 'ir-freeze-key');
      final state = EditorState(
        blocks: [
          TextBlock(
            id: 'e_0',
            content: EditableTextContent(
              text: 'hello bold after',
              marks: const [MarkSpan(start: 6, end: 10, kind: MarkKind.strong)],
            ),
          ),
        ],
      )..mode = EditorMode.ir;
      addTearDown(() {
        focus.dispose();
        state.dispose();
      });

      await tester.pumpWidget(
        _wrapEditor(
          FluxdoEditor(
            state: state,
            focusNode: focus,
            baseTextStyle: _kTestStyle,
          ),
        ),
      );
      await tester.pump();

      final render = tester.renderObject<RenderParagraph>(
        find
            .descendant(
              of: find.byType(EditableParagraph).first,
              matching: find.byType(RichText),
            )
            .first,
      );
      final caretPos = render.getOffsetForCaret(
        const TextPosition(offset: 8),
        const Rect.fromLTWH(0, 0, 2, 21),
      );
      await tester.tapAt(
        render.localToGlobal(Offset(caretPos.dx + 2, caretPos.dy + 10)),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump(const Duration(milliseconds: 30));

      // 按右方向键：立刻解除冻结窗，无需等满 100ms
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      await tester.pump();

      final rich = tester.widget<RichText>(
        find
            .descendant(
              of: find.byType(EditableParagraph).first,
              matching: find.byType(RichText),
            )
            .first,
      );
      expect(rich.text.toPlainText(), contains('**bold**'));
    });

    testWidgets('失焦时自动调用 flushIrActiveBlock 将脏源缓冲安全落盘回权威块', (
      tester,
    ) async {
      final editorFocus = FocusNode(debugLabel: 'ir-blur-editor');
      final otherFocus = FocusNode(debugLabel: 'ir-blur-other');
      final state = EditorState(
        blocks: [
          TextBlock(
            id: 'e_0',
            content: EditableTextContent(
              text: 'hello bold after',
              marks: const [MarkSpan(start: 6, end: 10, kind: MarkKind.strong)],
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
        _wrapEditor(
          Column(
            children: [
              FluxdoEditor(
                state: state,
                focusNode: editorFocus,
                baseTextStyle: _kTestStyle,
                autofocus: true,
              ),
              Focus(focusNode: otherFocus, child: const SizedBox(height: 40)),
            ],
          ),
        ),
      );
      await tester.pump();

      // 光标进入加粗块并插入字符
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'e_0', offset: 10),
        ),
      );
      await tester.pump();
      state.insertText('X');
      await tester.pump();

      // 焦点移出编辑器：触发 flushIrActiveBlock，权威块同步落盘且保持粗体 mark
      otherFocus.requestFocus();
      await tester.pump();
      await tester.pump();

      final flushed = state.textBlockById('e_0')!;
      expect(flushed.content.text, contains('X'));
      expect(
        flushed.content.marks.any((m) => m.kind == MarkKind.strong),
        isTrue,
      );
    });

    testWidgets('Bug A 回归：IR 展开态同块非折叠扩选时未命中语法定界符保持隐藏不炸开', (
      tester,
    ) async {
      final focus = FocusNode(debugLabel: 'ir-range-hide');
      final state = EditorState(
        blocks: [
          TextBlock(
            id: 'e_0',
            content: EditableTextContent(
              text: 'bold and italic',
              marks: const [
                MarkSpan(start: 0, end: 4, kind: MarkKind.strong),
                MarkSpan(start: 9, end: 15, kind: MarkKind.em),
              ],
            ),
          ),
        ],
      )..mode = EditorMode.ir;
      addTearDown(() {
        focus.dispose();
        state.dispose();
      });

      await tester.pumpWidget(
        _wrapEditor(
          FluxdoEditor(
            state: state,
            focusNode: focus,
            baseTextStyle: _kTestStyle,
            autofocus: true,
          ),
        ),
      );
      await tester.pump();

      String renderedPlainText() => tester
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

      // 光标进入 bold 展开 **bold**，同时 *italic* 保持折叠
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'e_0', offset: 2),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(renderedPlainText(), '**bold** and italic');

      // 同块 Shift 扩选（形成非折叠选区）：**bold** 保持稳定且 *italic* 绝不炸开暴露
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pump();
      await tester.pump();

      expect(state.selection!.isCollapsed, isFalse);
      expect(
        renderedPlainText(),
        '**bold** and italic',
        reason: '同块非折叠扩选期间必须继续隐藏未命中的 *italic* 定界符',
      );
    });

    testWidgets('Bug C 回归：点击 100ms 展开后进入 composing 或同语法内再点击不闪退折叠', (
      tester,
    ) async {
      final focus = FocusNode(debugLabel: 'ir-freeze-advance');
      final state = EditorState(
        blocks: [
          TextBlock(
            id: 'e_0',
            content: EditableTextContent(
              text: 'hello bold after',
              marks: const [MarkSpan(start: 6, end: 10, kind: MarkKind.strong)],
            ),
          ),
        ],
      )..mode = EditorMode.ir;
      addTearDown(() {
        focus.dispose();
        state.dispose();
      });

      await tester.pumpWidget(
        _wrapEditor(
          FluxdoEditor(
            state: state,
            focusNode: focus,
            baseTextStyle: _kTestStyle,
          ),
        ),
      );
      await tester.pump();

      String renderedPlainText() => tester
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

      final render = tester.renderObject<RenderParagraph>(
        find
            .descendant(
              of: find.byType(EditableParagraph).first,
              matching: find.byType(RichText),
            )
            .first,
      );
      final caretPos = render.getOffsetForCaret(
        const TextPosition(offset: 8),
        const Rect.fromLTWH(0, 0, 2, 21),
      );
      final tapPoint = render.localToGlobal(
        Offset(caretPos.dx + 2, caretPos.dy + 10),
      );

      // 首次点击落入折叠的 bold → 满 100ms 展开
      await tester.tapAt(tapPoint, kind: PointerDeviceKind.mouse);
      await tester.pump(const Duration(milliseconds: 120));
      await tester.pump();
      expect(renderedPlainText(), contains('**bold**'));

      // 进入中文 IME composing 态：frozenRevealOffset 已推进，不得闪退折叠
      final curOff = state.selection!.extent.offset;
      state.updateComposing(TextRange(start: curOff - 1, end: curOff));
      await tester.pump();
      expect(
        renderedPlainText(),
        contains('**bold**'),
        reason: '展开后进入 composing 必须保持已展开定界符不闪退收起',
      );
      state.updateComposing(TextRange.empty);
      await tester.pump();

      // 等待超过双击窗口后在同语法 **bold** 内再次点击：不得闪退折叠或重冻回旧态
      await tester.pump(const Duration(milliseconds: 400));
      final expandedRender = tester.renderObject<RenderParagraph>(
        find
            .descendant(
              of: find.byType(EditableParagraph).first,
              matching: find.byType(RichText),
            )
            .first,
      );
      final caretInside = expandedRender.getOffsetForCaret(
        const TextPosition(offset: 10),
        const Rect.fromLTWH(0, 0, 2, 21),
      );
      await tester.tapAt(
        expandedRender.localToGlobal(
          Offset(caretInside.dx + 2, caretInside.dy + 10),
        ),
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump(const Duration(milliseconds: 30));
      expect(
        renderedPlainText(),
        contains('**bold**'),
        reason: '已在展开语法内再次点击不得闪退折叠',
      );
      await tester.pump(const Duration(milliseconds: 120));
    });
  });

  group('WP2-2C: iOS 长按即刻落精确光标并弹放大镜 + 手柄热区分离', () {
    testWidgets(
      'iOS 未聚焦长按正文立刻落折叠光标并弹出放大镜，拖动实时跟随，松手自动收起',
      variant: TargetPlatformVariant.only(TargetPlatform.iOS),
      (tester) async {
        final focus = FocusNode(debugLabel: 'ios-longpress');
        final state = EditorState.fromTexts(['alpha beta gamma']);
        addTearDown(() {
          focus.dispose();
          state.dispose();
        });

        await tester.pumpWidget(
          _wrapEditor(
            FluxdoEditor(
              state: state,
              focusNode: focus,
              baseTextStyle: _kTestStyle,
              autofocus: false,
            ),
          ),
        );
        await tester.pump();
        expect(focus.hasPrimaryFocus, isFalse);

        final para = tester.getRect(find.textContaining('alpha').first);
        final startPoint = Offset(para.left + 64, para.center.dy);
        final gesture = await tester.startGesture(
          startPoint,
          kind: PointerDeviceKind.touch,
        );
        // 仅触发长按开始，不移动手指
        await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
        await tester.pump();

        expect(focus.hasPrimaryFocus, isTrue);
        expect(state.selection, isNotNull);
        expect(
          state.selection!.isCollapsed,
          isTrue,
          reason: 'iOS 未聚焦长按正文必须直接落精确折叠光标而非选词',
        );
        final initialOffset = state.selection!.extent.offset;
        expect(
          find.byType(CupertinoTextMagnifier),
          findsOneWidget,
          reason: 'iOS 长按开始必须立刻弹出放大镜，不等待拖动',
        );

        // 继续横向拖动：光标与放大镜实时跟随
        await gesture.moveTo(Offset(para.left + 120, para.center.dy));
        await tester.pump(const Duration(milliseconds: 32));
        expect(state.selection!.isCollapsed, isTrue);
        expect(state.selection!.extent.offset, greaterThan(initialOffset));
        expect(find.byType(CupertinoTextMagnifier), findsOneWidget);

        // 松手：放大镜隐藏
        await gesture.up();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 200));
        expect(find.byType(CupertinoTextMagnifier), findsNothing);
      },
    );

    testWidgets(
      '选区手柄存在时点击手柄旁正文正常落光标，不误触发拖柄',
      variant: TargetPlatformVariant.only(TargetPlatform.android),
      (tester) async {
        final focus = FocusNode(debugLabel: 'handle-sep');
        final state = EditorState.fromTexts([
          'alpha beta gamma delta epsilon',
          'second line for tapping',
        ]);
        addTearDown(() {
          focus.dispose();
          state.dispose();
        });

        await tester.pumpWidget(
          _wrapEditor(
            FluxdoEditor(
              state: state,
              focusNode: focus,
              baseTextStyle: _kTestStyle,
              autofocus: true,
            ),
          ),
        );
        await tester.pump();

        // 长按选中首段中间词，唤起双手柄
        final para1 = tester.getRect(find.textContaining('alpha').first);
        final g = await tester.startGesture(
          Offset(para1.left + 64, para1.center.dy),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
        await g.up();
        await tester.pump();
        await tester.pump();
        expect(state.selection!.isCollapsed, isFalse);

        // 点击同段远端正文文字（手柄旁正文区域）：应直接落折叠光标而非粘连拖柄
        await tester.tapAt(
          Offset(para1.left + 190, para1.center.dy),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump();
        await tester.pump();
        expect(state.selection!.isCollapsed, isTrue);
      },
    );
  });

  group('WP2-3 支撑: 桌面端鼠标选区范围回调 onDesktopSelectionFormatBarChanged', () {
    testWidgets(
      '桌面端鼠标拖选与双击选词松手后上报范围，拖选中/打字/滚屏/失焦立即清 null',
      variant: TargetPlatformVariant.only(TargetPlatform.macOS),
      (tester) async {
        final focus = FocusNode(debugLabel: 'desktop-bar');
        final otherFocus = FocusNode(debugLabel: 'desktop-bar-other');
        final scroll = ScrollController();
        final state = EditorState.fromTexts(
          List.generate(30, (i) => 'alpha beta gamma paragraph $i'),
        );
        state.updateSelection(
          EditorSelection.collapsed(
            EditorPosition(blockId: state.blocks.first.id, offset: 0),
          ),
        );
        final reports = <({EditorSelection selection, Rect boundsGlobal})?>[];
        addTearDown(() {
          focus.dispose();
          otherFocus.dispose();
          scroll.dispose();
          state.dispose();
        });

        await tester.pumpWidget(
          _wrapEditor(
            Column(
              children: [
                FluxdoEditor(
                  state: state,
                  focusNode: focus,
                  baseTextStyle: _kTestStyle,
                  autofocus: true,
                  onDesktopSelectionFormatBarChanged: reports.add,
                ),
                Focus(focusNode: otherFocus, child: const SizedBox(height: 40)),
              ],
            ),
            scrollController: scroll,
          ),
        );
        await tester.pump();

        final para = tester.getRect(find.textContaining('paragraph 0').first);
        final drag = await tester.startGesture(
          Offset(para.left + 6, para.center.dy),
          kind: PointerDeviceKind.mouse,
        );
        await tester.pump(const Duration(milliseconds: 30));
        for (var i = 0; i < 4; i++) {
          await drag.moveBy(const Offset(18, 0));
          await tester.pump(const Duration(milliseconds: 16));
        }
        // 拖拽进行中不得上报非空选区气泡
        expect(reports.where((r) => r != null), isEmpty);

        // 松手后帧后上报非空选区与全局包围矩形
        await drag.up();
        await tester.pump();
        await tester.pump();
        expect(
          reports.isNotEmpty,
          isTrue,
          reason:
              'sel=${state.selection}, focused=${focus.hasPrimaryFocus}, '
              'reports=$reports',
        );
        final last = reports.last;
        expect(last, isNotNull);
        expect(last!.selection.isCollapsed, isFalse);
        expect(last.boundsGlobal.isEmpty, isFalse);

        // 滚屏立即上报 null
        scroll.jumpTo(40);
        await tester.pump();
        expect(reports.last, isNull, reason: '滚屏时必须立即清 null');

        // 滚回顶部后双击选词松手：再次上报非空
        scroll.jumpTo(0);
        await tester.pump();
        final p0 = tester.getRect(find.textContaining('paragraph 0').first);
        final dblPoint = Offset(p0.left + 58, p0.center.dy);
        await tester.tapAt(dblPoint, kind: PointerDeviceKind.mouse);
        await tester.pump(const Duration(milliseconds: 40));
        await tester.tapAt(dblPoint, kind: PointerDeviceKind.mouse);
        await tester.pump();
        await tester.pump();
        expect(reports.last, isNotNull, reason: '桌面双击选词松手应上报范围');

        // 打字（按键）立即上报 null
        await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
        await tester.pump();
        expect(reports.last, isNull, reason: '按键输入必须立即清 null');

        // 再次拖选后失焦立即上报 null
        final drag2 = await tester.startGesture(
          Offset(p0.left + 6, p0.center.dy),
          kind: PointerDeviceKind.mouse,
        );
        await tester.pump(const Duration(milliseconds: 30));
        await drag2.moveBy(const Offset(60, 0));
        await tester.pump(const Duration(milliseconds: 16));
        await drag2.up();
        await tester.pump();
        await tester.pump();
        expect(reports.last, isNotNull);

        otherFocus.requestFocus();
        await tester.pump();
        await tester.pump();
        expect(reports.last, isNull, reason: '失焦时必须立即清 null');
      },
    );

    testWidgets(
      '移动端恒不上报桌面选区格式条回调',
      variant: TargetPlatformVariant.only(TargetPlatform.android),
      (tester) async {
        final state = EditorState.fromTexts(['alpha beta gamma']);
        final reports = <({EditorSelection selection, Rect boundsGlobal})?>[];
        addTearDown(state.dispose);

        await tester.pumpWidget(
          _wrapEditor(
            FluxdoEditor(
              state: state,
              baseTextStyle: _kTestStyle,
              autofocus: true,
              onDesktopSelectionFormatBarChanged: reports.add,
            ),
          ),
        );
        await tester.pump();

        final para = tester.getRect(find.textContaining('alpha').first);
        final g = await tester.startGesture(
          Offset(para.left + 60, para.center.dy),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
        await g.up();
        await tester.pump();
        await tester.pump();

        expect(state.selection!.isCollapsed, isFalse);
        expect(reports.where((r) => r != null), isEmpty);
      },
    );
  });

  group('WP2-4A: EditorPreviewSourceBlock 双态切换与 FluxdoEditor 路由', () {
    testWidgets('展示态↔编辑态切换、冻结预览不重建、Tab 缩进、Esc 放弃、onCommit 提交与矩形上报', (
      tester,
    ) async {
      var previewBuilds = 0;
      final committed = <String>[];
      final editingRects = <Rect?>[];
      var exitBeforeCount = 0;
      var exitAfterCount = 0;

      Widget buildPreview() => Builder(
        builder: (context) {
          previewBuilds++;
          return const Padding(
            padding: EdgeInsets.all(8),
            child: Text('公式预览视图', key: ValueKey('math-preview-text')),
          );
        },
      );

      await tester.pumpWidget(
        _wrapEditor(
          EditorPreviewSourceBlock(
            title: '公式',
            language: 'latex',
            source: '\$\$\nE=mc^2\n\$\$',
            previewChild: buildPreview(),
            onCommit: (src) async {
              committed.add(src);
              return true;
            },
            onExitBefore: () => exitBeforeCount++,
            onExitAfter: () => exitAfterCount++,
            onEditingRectChanged: editingRects.add,
          ),
        ),
      );
      await tester.pump();

      // 展示态：渲染原预览，无源码输入框
      expect(find.byKey(const ValueKey('math-preview-text')), findsOneWidget);
      expect(find.byKey(kPreviewSourceTextFieldKey), findsNothing);

      // 点击「编辑源码」按钮进入编辑态
      await tester.tap(find.byKey(kPreviewSourceEditButtonKey));
      await tester.pump();
      await tester.pump();

      expect(find.byKey(kPreviewSourceTextFieldKey), findsOneWidget);
      expect(find.byKey(kPreviewSourceFrozenPreviewKey), findsOneWidget);
      expect(
        editingRects.where((r) => r != null),
        isNotEmpty,
        reason: '进入编辑态必须上报光标全局矩形防软键盘遮挡',
      );

      // 击键编辑源码：下方冻结预览不触发重建
      final buildsAtEditStart = previewBuilds;
      await tester.enterText(
        find.descendant(
          of: find.byKey(kPreviewSourceTextFieldKey),
          matching: find.byType(TextField),
        ),
        '\$\$\na^2 + b^2 = c^2\n\$\$',
      );
      await tester.pump();
      expect(
        previewBuilds,
        buildsAtEditStart,
        reason: '编辑态击键期间冻结预览区不得重建跳动',
      );

      // Esc 放弃修改回预览且不触发 onCommit
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(find.byKey(kPreviewSourceTextFieldKey), findsNothing);
      expect(committed, isEmpty);
      expect(editingRects.last, isNull, reason: '退出编辑态必须上报 null 清理追踪');

      // 双击预览再次进入编辑态，验证 Tab 缩进与点击「应用」提交
      final previewCenter = tester.getCenter(
        find.byKey(const ValueKey('math-preview-text')),
      );
      await tester.tapAt(previewCenter);
      await tester.pump(const Duration(milliseconds: 60));
      await tester.tapAt(previewCenter);
      await tester.pump();
      await tester.pump();
      expect(find.byKey(kPreviewSourceTextFieldKey), findsOneWidget);

      final tf = tester.widget<TextField>(
        find.descendant(
          of: find.byKey(kPreviewSourceTextFieldKey),
          matching: find.byType(TextField),
        ),
      );
      tf.controller!.selection = const TextSelection.collapsed(offset: 0);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(tf.controller!.text.startsWith('  '), isTrue);

      await tester.tap(find.byKey(kPreviewSourceApplyButtonKey));
      await tester.pump();
      await tester.pump();
      expect(committed, hasLength(1));
      expect(committed.single.startsWith('  '), isTrue);
      expect(find.byKey(kPreviewSourceTextFieldKey), findsNothing);

      // 再次打开编辑态，按 Shift+Enter 触发退出建段
      await tester.tap(find.byKey(kPreviewSourceEditButtonKey));
      await tester.pump();
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pump();
      expect(exitAfterCount, 1);

      // 首行按 ↑ 触发向上退出
      await tester.tap(find.byKey(kPreviewSourceEditButtonKey));
      await tester.pump();
      await tester.pump();
      final tf2 = tester.widget<TextField>(
        find.descendant(
          of: find.byKey(kPreviewSourceTextFieldKey),
          matching: find.byType(TextField),
        ),
      );
      tf2.controller!.selection = const TextSelection.collapsed(offset: 0);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pump(const Duration(milliseconds: 50));
      expect(exitBeforeCount, 1);

      // 末行按 ↓ 触发向下退出
      await tester.tap(find.byKey(kPreviewSourceEditButtonKey));
      await tester.pump();
      await tester.pump();
      final tf3 = tester.widget<TextField>(
        find.descendant(
          of: find.byKey(kPreviewSourceTextFieldKey),
          matching: find.byType(TextField),
        ),
      );
      tf3.controller!.selection = TextSelection.collapsed(
        offset: tf3.controller!.text.length,
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pump(const Duration(milliseconds: 50));
      expect(exitAfterCount, 2);
    });

    testWidgets('EditorPreviewSourceBlock: onCommit 返回 false 保留草稿不丢内容，失焦自动提交', (
      tester,
    ) async {
      final otherFocus = FocusNode(debugLabel: 'preview-blur-other');
      addTearDown(otherFocus.dispose);
      var acceptCommit = false;
      final committed = <String>[];

      await tester.pumpWidget(
        _wrapEditor(
          Column(
            children: [
              EditorPreviewSourceBlock(
                title: 'HTML 源码',
                language: 'html',
                source: '<div>old</div>',
                previewChild: const Text('old'),
                onCommit: (src) async {
                  committed.add(src);
                  return acceptCommit;
                },
              ),
              Focus(focusNode: otherFocus, child: const SizedBox(height: 40)),
            ],
          ),
        ),
      );
      await tester.pump();

      await tester.tap(find.byKey(kPreviewSourceEditButtonKey));
      await tester.pump();
      await tester.pump();

      await tester.enterText(
        find.descendant(
          of: find.byKey(kPreviewSourceTextFieldKey),
          matching: find.byType(TextField),
        ),
        '<div>draft</div>',
      );
      await tester.pump();

      // 首次提交宿主返回 false：停留在编辑态且保留草稿
      await tester.tap(find.byKey(kPreviewSourceApplyButtonKey));
      await tester.pump();
      await tester.pump();
      expect(committed, ['<div>draft</div>']);
      expect(find.byKey(kPreviewSourceTextFieldKey), findsOneWidget);
      final tf = tester.widget<TextField>(
        find.descendant(
          of: find.byKey(kPreviewSourceTextFieldKey),
          matching: find.byType(TextField),
        ),
      );
      expect(tf.controller!.text, '<div>draft</div>');

      // 恢复接受后失焦：自动异步提交并切回预览态
      acceptCommit = true;
      otherFocus.requestFocus();
      await tester.pump();
      await tester.pump();
      expect(committed, ['<div>draft</div>', '<div>draft</div>']);
      expect(find.byKey(kPreviewSourceTextFieldKey), findsNothing);
    });

    testWidgets(
      'FluxdoEditor 为公式/Mermaid/原始 HTML 岛路由到 EditorPreviewSourceBlock 并接通主动落盘与退出建段',
      (tester) async {
        final actions = FluxdoEditorContentActions();
        final committed = <(String, String)>[];
        final commitCompleter = Completer<bool>();
        final state = EditorState(
          blocks: [
            const IslandBlock(
              id: 'isl_math',
              node: MathBlockNode(id: 'n_m', latex: 'x+1'),
            ),
            const IslandBlock(
              id: 'isl_mermaid',
              node: CodeBlockNode(
                id: 'n_g',
                code: 'graph TD; A-->B;',
                language: 'mermaid',
              ),
            ),
            const IslandBlock(
              id: 'isl_html',
              node: CodeBlockNode(
                id: 'n_h',
                code: '<div>raw</div>',
                rawHtml: true,
              ),
            ),
            const IslandBlock(
              id: 'isl_dart',
              node: CodeBlockNode(
                id: 'n_d',
                code: 'void main() {}',
                language: 'dart',
              ),
            ),
          ],
        );
        addTearDown(state.dispose);

        await tester.pumpWidget(
          _wrapEditor(
            FluxdoEditor(
              state: state,
              contentActions: actions,
              baseTextStyle: _kTestStyle,
              onCodeBlockEdited: (_, _, _) {},
              previewSourceExtractor: (block) => switch (block.node) {
                MathBlockNode(:final latex) => '\$\$\n$latex\n\$\$',
                CodeBlockNode(:final code) => code,
                _ => '',
              },
              onPreviewSourceCommit: (block, source) {
                committed.add((block.id, source));
                if (block.id == 'isl_math' && !commitCompleter.isCompleted) {
                  return commitCompleter.future;
                }
                return Future.value(true);
              },
            ),
          ),
        );
        await tester.pump();

        // 公式、Mermaid、rawHtml 均路由至 EditorPreviewSourceBlock；普通 dart 仍走 EditorCodeBlock
        expect(find.byType(EditorPreviewSourceBlock), findsNWidgets(3));
        expect(find.byType(EditorCodeBlock), findsOneWidget);

        // 通过 state.requestIslandEdit 原地展开公式块
        state.requestIslandEdit('isl_math');
        await tester.pump();
        await tester.pump();
        expect(find.byKey(kPreviewSourceTextFieldKey), findsOneWidget);
        expect(actions.hasActivePendingInlineEdit, isTrue);

        // 修改源码并通过 contentActions.commitPendingInlineEditsAsync 主动落盘
        await tester.enterText(
          find.descendant(
            of: find.byKey(kPreviewSourceTextFieldKey),
            matching: find.byType(TextField),
          ),
          '\$\$\nx+2\n\$\$',
        );
        await tester.pump();

        final pendingFuture = actions.commitPendingInlineEditsAsync();
        await tester.pump();
        expect(committed, [('isl_math', '\$\$\nx+2\n\$\$')]);
        commitCompleter.complete(true);
        expect(await pendingFuture, isTrue);
        await tester.pump();
        expect(find.byKey(kPreviewSourceTextFieldKey), findsNothing);
      },
    );

    testWidgets('空源码公式块 autoEdit 自动进入编辑态，且未接 onPreviewSourceCommit 时保持原状', (
      tester,
    ) async {
      final state1 = EditorState(
        blocks: const [
          IslandBlock(
            id: 'empty_math',
            node: MathBlockNode(id: 'nm', latex: ''),
          ),
        ],
      );
      addTearDown(state1.dispose);

      // 接通 onPreviewSourceCommit：空公式自动展开源码编辑
      await tester.pumpWidget(
        _wrapEditor(
          FluxdoEditor(
            state: state1,
            onPreviewSourceCommit: (_, _) async => true,
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(find.byType(EditorPreviewSourceBlock), findsOneWidget);
      expect(find.byKey(kPreviewSourceTextFieldKey), findsOneWidget);

      // 未传 onPreviewSourceCommit：100% 保持原 EditorIsland 路径
      final state2 = EditorState(
        blocks: const [
          IslandBlock(
            id: 'compat_math',
            node: MathBlockNode(id: 'nm2', latex: 'a+b'),
          ),
        ],
      );
      addTearDown(state2.dispose);
      await tester.pumpWidget(_wrapEditor(FluxdoEditor(state: state2)));
      await tester.pump();
      expect(find.byType(EditorPreviewSourceBlock), findsNothing);
      expect(find.byType(EditorIsland), findsOneWidget);
    });

    testWidgets(
      'Bug B 回归：失焦已启动在途异步提交时，并发 commitPendingInlineEditsAsync 必须复等落地不丢稿',
      (tester) async {
        final actions = FluxdoEditorContentActions();
        final otherFocus = FocusNode(debugLabel: 'preview-inflight-other');
        final commitCompleter = Completer<bool>();
        var commitCallCount = 0;
        final committedSources = <String>[];
        final state = EditorState(
          blocks: const [
            IslandBlock(
              id: 'isl_math',
              node: MathBlockNode(id: 'n_m', latex: 'x+1'),
            ),
          ],
        );
        addTearDown(() {
          otherFocus.dispose();
          state.dispose();
        });

        await tester.pumpWidget(
          _wrapEditor(
            Column(
              children: [
                FluxdoEditor(
                  state: state,
                  contentActions: actions,
                  baseTextStyle: _kTestStyle,
                  onPreviewSourceCommit: (_, source) {
                    commitCallCount++;
                    committedSources.add(source);
                    return commitCompleter.future;
                  },
                ),
                Focus(focusNode: otherFocus, child: const SizedBox(height: 40)),
              ],
            ),
          ),
        );
        await tester.pump();

        // 打开编辑态并修改源码
        await tester.tap(find.byKey(kPreviewSourceEditButtonKey));
        await tester.pump();
        await tester.pump();
        await tester.enterText(
          find.descendant(
            of: find.byKey(kPreviewSourceTextFieldKey),
            matching: find.byType(TextField),
          ),
          '\$\$\nx+99\n\$\$',
        );
        await tester.pump();

        // 触发失焦：帧后自动发起在途异步 onCommit（尚未完成）
        otherFocus.requestFocus();
        await tester.pump();
        await tester.pump();
        expect(commitCallCount, 1);
        expect(committedSources, ['\$\$\nx+99\n\$\$']);
        expect(actions.hasActivePendingInlineEdit, isTrue);

        // 并发主动落盘：必须复等同一在途提交，不得提前返回 false 或重复调 onCommit
        var resolved = false;
        bool? result;
        final future = actions.commitPendingInlineEditsAsync().then((v) {
          resolved = true;
          result = v;
          return v;
        });
        await tester.pump();
        expect(resolved, isFalse, reason: '在途提交未完成前不得提前返回');
        expect(commitCallCount, 1, reason: '不得重复触发第二次 onCommit');

        // 在途提交完成：等待方收到 true 并切回预览态
        commitCompleter.complete(true);
        expect(await future, isTrue);
        expect(resolved, isTrue);
        expect(result, isTrue);
        await tester.pump();
        expect(find.byKey(kPreviewSourceTextFieldKey), findsNothing);
      },
    );

    testWidgets('EditorPreviewSourceBlock: onCommit 同步抛异常时安全回退不锁死且可重试提交', (
      tester,
    ) async {
      var shouldThrow = true;
      final committed = <String>[];

      await tester.pumpWidget(
        _wrapEditor(
          EditorPreviewSourceBlock(
            title: '公式',
            language: 'latex',
            source: 'a',
            previewChild: const Text('a'),
            onCommit: (src) {
              if (shouldThrow) throw StateError('sync fail');
              committed.add(src);
              return Future<bool>.value(true);
            },
          ),
        ),
      );
      await tester.pump();

      await tester.tap(find.byKey(kPreviewSourceEditButtonKey));
      await tester.pump();
      await tester.pump();
      await tester.enterText(
        find.descendant(
          of: find.byKey(kPreviewSourceTextFieldKey),
          matching: find.byType(TextField),
        ),
        'b',
      );
      await tester.pump();

      // 首次提交同步抛异常：不炸 LateInitializationError、保留编辑态且不锁死 _inFlightCommit
      await tester.tap(find.byKey(kPreviewSourceApplyButtonKey));
      await tester.pump();
      await tester.pump();
      expect(find.byKey(kPreviewSourceTextFieldKey), findsOneWidget);
      expect(committed, isEmpty);

      // 恢复正常后重试点击「应用」：顺利提交并切回预览态
      shouldThrow = false;
      await tester.tap(find.byKey(kPreviewSourceApplyButtonKey));
      await tester.pump();
      await tester.pump();
      expect(committed, ['b']);
      expect(find.byKey(kPreviewSourceTextFieldKey), findsNothing);
    });
  });
}
