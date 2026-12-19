/// Phase 1 内核微交互回归测试：
/// 1. 输入规则单槽即时回滚（块级/行内/自动链接/链接/图片/软键盘退格/自失效窗口/语义绑定）；
/// 2. WYSIWYG 行内格式边界逃逸与行内代码任意位四态对称进出；
/// 3. 清除格式命令（单块/跨块/保链接/保原子/折叠清续打态/语义绑定）与 Cmd/Ctrl+\ 快捷键。
library;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/editor.dart';
import 'package:fluxdo_render/fluxdo_render.dart'
    show
        EmojiRun,
        HorizontalRuleNode,
        ImageRun,
        InlineNode,
        LinkRun,
        MentionRun;
import 'package:fluxdo_render/semantic_editor.dart';
import 'package:fluxdo_render/src/editor/input/editor_key_handler.dart';
import 'package:fluxdo_render/src/editor/input/input_rules.dart';

EditorState makeEmptyState() {
  final s = EditorState.fromTexts(const ['']);
  addTearDown(s.dispose);
  s.updateSelection(
    EditorSelection.collapsed(
      EditorPosition(blockId: s.blocks.first.id, offset: 0),
    ),
  );
  return s;
}

EditorState makeBlocksState(List<EditorBlock> blocks) {
  final s = EditorState(blocks: blocks);
  addTearDown(s.dispose);
  return s;
}

TextBlock tb(
  String id,
  String text, {
  List<MarkSpan> marks = const [],
  Map<int, InlineNode> atoms = const {},
}) =>
    TextBlock(
      id: id,
      content: EditableTextContent(text: text, marks: marks, atoms: atoms),
    );

InputRuleOutcome typeAndApplyRule(EditorState state, String text) {
  state.insertText(text);
  final blockId = state.selection!.extent.blockId;
  return tryApplyInputRules(
    state,
    blockId,
    typedChar: text[text.length - 1],
  );
}

TextBlock firstTextBlock(EditorState state) => state.blocks.first as TextBlock;

SemanticEditorSession makeSemanticSession([String initialText = '']) {
  final doc = SemanticNode(
    'doc',
    content: [
      SemanticNode(
        'paragraph',
        content: initialText.isEmpty
            ? const []
            : [SemanticNode('text', text: initialText)],
      ),
    ],
  );
  final session = SemanticEditorSession(doc);
  addTearDown(session.dispose);
  session.editor.updateSelection(
    EditorSelection.collapsed(
      EditorPosition(
        blockId: session.editor.blocks.first.id,
        offset: initialText.length,
      ),
    ),
  );
  return session;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    debugResetModifierState();
  });

  group('undoInputRule 单槽即时回滚', () {
    test('块级规则（标题/无序列表/有序列表/引用）触发后立即退格还原字面文本且不再触发', () {
      // 1. 标题 #
      final sHeading = makeEmptyState();
      expect(typeAndApplyRule(sHeading, '# '), InputRuleOutcome.applied);
      expect(firstTextBlock(sHeading).isHeading, isTrue);
      expect(firstTextBlock(sHeading).headingLevel, 1);
      expect(firstTextBlock(sHeading).content.text, '');

      sHeading.backspace();
      expect(firstTextBlock(sHeading).isParagraph, isTrue);
      expect(firstTextBlock(sHeading).content.text, '# ');
      expect(sHeading.selection!.extent.offset, 2);

      // 第二下退格走正常删字符，不重新触发规则
      sHeading.backspace();
      expect(firstTextBlock(sHeading).isParagraph, isTrue);
      expect(firstTextBlock(sHeading).content.text, '#');

      // 2. 无序列表 -
      final sBullet = makeEmptyState();
      expect(typeAndApplyRule(sBullet, '- '), InputRuleOutcome.applied);
      expect(firstTextBlock(sBullet).isListItem, isTrue);
      expect(firstTextBlock(sBullet).ordered, isFalse);

      sBullet.backspace();
      expect(firstTextBlock(sBullet).isParagraph, isTrue);
      expect(firstTextBlock(sBullet).content.text, '- ');
      expect(sBullet.selection!.extent.offset, 2);

      // 退格还原动作本身可被 undo 撤回，回到列表项
      sBullet.undo();
      expect(firstTextBlock(sBullet).isListItem, isTrue);
      expect(firstTextBlock(sBullet).content.text, '');

      // 3. 有序列表 1.
      final sOrdered = makeEmptyState();
      expect(typeAndApplyRule(sOrdered, '1. '), InputRuleOutcome.applied);
      expect(firstTextBlock(sOrdered).isListItem, isTrue);
      expect(firstTextBlock(sOrdered).ordered, isTrue);

      sOrdered.backspace();
      expect(firstTextBlock(sOrdered).isParagraph, isTrue);
      expect(firstTextBlock(sOrdered).content.text, '1. ');
      expect(sOrdered.selection!.extent.offset, 3);

      // 4. 引用 >
      final sQuote = makeEmptyState();
      expect(typeAndApplyRule(sQuote, '> '), InputRuleOutcome.applied);
      expect(firstTextBlock(sQuote).containers.single, isA<QuoteFrame>());

      sQuote.backspace();
      expect(firstTextBlock(sQuote).containers, isEmpty);
      expect(firstTextBlock(sQuote).content.text, '> ');
      expect(sQuote.selection!.extent.offset, 2);
    });

    test('软换行段内触发块级规则拆块后，立即退格一键恢复分裂前单块字面', () {
      final s = makeEmptyState();
      s.insertText('第一行\n');
      expect(typeAndApplyRule(s, '- '), InputRuleOutcome.applied);
      expect(s.blocks, hasLength(2));
      expect((s.blocks[1] as TextBlock).isListItem, isTrue);

      s.backspace();
      expect(s.blocks, hasLength(1));
      expect(firstTextBlock(s).isParagraph, isTrue);
      expect(firstTextBlock(s).content.text, '第一行\n- ');
      expect(s.selection!.extent.offset, 6);
    });

    test('hrRequest 与 calloutRequest 保持原有清标记流程且退格安全不崩', () {
      final sHr = makeEmptyState();
      expect(typeAndApplyRule(sHr, '--- '), InputRuleOutcome.hrRequest);
      expect(firstTextBlock(sHr).content.text, '');
      sHr.backspace();
      expect(firstTextBlock(sHr).content.text, '');

      final sCallout = makeEmptyState();
      expect(typeAndApplyRule(sCallout, '[!note] '),
          InputRuleOutcome.calloutRequest);
      expect(sCallout.pendingCalloutType, 'note');
      sCallout.backspace();
      expect(firstTextBlock(sCallout).content.text, '');
    });

    test('行内规则（粗体/斜体/代码/删除线/BBCode/HTML/链接/图片/自动链接）触发后退格还原字面', () {
      // 1. **abc**
      final sBold = makeEmptyState();
      expect(typeAndApplyRule(sBold, '**abc**'), InputRuleOutcome.applied);
      expect(firstTextBlock(sBold).content.text, 'abc');
      expect(firstTextBlock(sBold).content.marks.single.kind, MarkKind.strong);

      sBold.backspace();
      expect(firstTextBlock(sBold).content.text, '**abc**');
      expect(firstTextBlock(sBold).content.marks, isEmpty);
      expect(sBold.selection!.extent.offset, 7);

      // 2. *em*
      final sEm = makeEmptyState();
      expect(typeAndApplyRule(sEm, '*em*'), InputRuleOutcome.applied);
      expect(firstTextBlock(sEm).content.marks.single.kind, MarkKind.em);
      sEm.backspace();
      expect(firstTextBlock(sEm).content.text, '*em*');
      expect(firstTextBlock(sEm).content.marks, isEmpty);

      // 3. `code`
      final sCode = makeEmptyState();
      expect(typeAndApplyRule(sCode, '`code`'), InputRuleOutcome.applied);
      expect(
          firstTextBlock(sCode).content.marks.single.kind, MarkKind.inlineCode);
      sCode.backspace();
      expect(firstTextBlock(sCode).content.text, '`code`');
      expect(firstTextBlock(sCode).content.marks, isEmpty);
      expect(sCode.selection!.extent.offset, 6);

      // 4. ~~del~~
      final sDel = makeEmptyState();
      expect(typeAndApplyRule(sDel, '~~del~~'), InputRuleOutcome.applied);
      expect(
          firstTextBlock(sDel).content.marks.single.kind, MarkKind.lineThrough);
      sDel.backspace();
      expect(firstTextBlock(sDel).content.text, '~~del~~');
      expect(firstTextBlock(sDel).content.marks, isEmpty);

      // 5. BBCode 与 HTML
      final sBb = makeEmptyState();
      expect(typeAndApplyRule(sBb, '[color=#f00]红[/color]'),
          InputRuleOutcome.applied);
      expect(
          firstTextBlock(sBb).content.marks.single.kind, MarkKind.textColor);
      sBb.backspace();
      expect(firstTextBlock(sBb).content.text, '[color=#f00]红[/color]');
      expect(firstTextBlock(sBb).content.marks, isEmpty);

      final sHtml = makeEmptyState();
      expect(typeAndApplyRule(sHtml, '<mark>高亮</mark>'),
          InputRuleOutcome.applied);
      expect(
          firstTextBlock(sHtml).content.marks.single.kind, MarkKind.markStyle);
      sHtml.backspace();
      expect(firstTextBlock(sHtml).content.text, '<mark>高亮</mark>');
      expect(firstTextBlock(sHtml).content.marks, isEmpty);

      // 6. 显式链接、带 title 链接、尖括号自动链接、图片
      final sLink = makeEmptyState();
      expect(typeAndApplyRule(sLink, '[标题](https://example.com)'),
          InputRuleOutcome.applied);
      expect(firstTextBlock(sLink).content.marks.single.kind, MarkKind.link);
      sLink.backspace();
      expect(firstTextBlock(sLink).content.text, '[标题](https://example.com)');
      expect(firstTextBlock(sLink).content.marks, isEmpty);

      final sTitleLink = makeEmptyState();
      expect(typeAndApplyRule(sTitleLink, '[标题](https://example.com "说明")'),
          InputRuleOutcome.applied);
      expect(firstTextBlock(sTitleLink).content.atoms.values.single,
          isA<LinkRun>());
      sTitleLink.backspace();
      expect(firstTextBlock(sTitleLink).content.text,
          '[标题](https://example.com "说明")');
      expect(firstTextBlock(sTitleLink).content.atoms, isEmpty);

      final sAngle = makeEmptyState();
      expect(typeAndApplyRule(sAngle, '<https://example.com>'),
          InputRuleOutcome.applied);
      expect(
          firstTextBlock(sAngle).content.atoms.values.single, isA<LinkRun>());
      sAngle.backspace();
      expect(firstTextBlock(sAngle).content.text, '<https://example.com>');
      expect(firstTextBlock(sAngle).content.atoms, isEmpty);

      final sImg = makeEmptyState();
      expect(typeAndApplyRule(sImg, '![图](https://example.com/a.png)'),
          InputRuleOutcome.applied);
      expect(
          firstTextBlock(sImg).content.atoms.values.single, isA<ImageRun>());
      sImg.backspace();
      expect(firstTextBlock(sImg).content.text, '![图](https://example.com/a.png)');
      expect(firstTextBlock(sImg).content.atoms, isEmpty);

      // 7. 空格触发自动链接
      final sAuto = makeEmptyState();
      expect(typeAndApplyRule(sAuto, 'https://example.com '),
          InputRuleOutcome.applied);
      expect(firstTextBlock(sAuto).content.marks.single.kind, MarkKind.link);
      expect(sAuto.selection!.extent.offset, 20);
      sAuto.backspace();
      expect(firstTextBlock(sAuto).content.text, 'https://example.com ');
      expect(firstTextBlock(sAuto).content.marks, isEmpty);
      expect(sAuto.selection!.extent.offset, 20);
    });

    test('移动端软键盘单步退格（imeReplace）同样命中即时回滚', () {
      final s = makeEmptyState();
      expect(typeAndApplyRule(s, '**abc**'), InputRuleOutcome.applied);
      expect(firstTextBlock(s).content.text, 'abc');
      final blockId = s.blocks.first.id;

      // 模拟软键盘删掉光标前最后一个字符 'c'
      s.imeReplace(blockId, 2, 3, '', caretOffset: 2);
      expect(firstTextBlock(s).content.text, '**abc**');
      expect(firstTextBlock(s).content.marks, isEmpty);
      expect(s.selection!.extent.offset, 7);
    });

    test('自失效窗口：移光标、续打、格式切换或前删后槽位立即失效，不误伤正常退格', () {
      // 1. 移动光标后失效
      final sMove = makeEmptyState();
      expect(typeAndApplyRule(sMove, '**abc**'), InputRuleOutcome.applied);
      sMove.moveCaretHorizontal(-1); // offset 3 -> 2
      sMove.moveCaretHorizontal(1); // 回到 offset 3
      sMove.backspace();
      expect(firstTextBlock(sMove).content.text, 'ab', reason: '移走过光标后走正常退格');
      expect(firstTextBlock(sMove).content.marks.single.kind, MarkKind.strong);

      // 2. 外部 updateSelection 跳走再跳回后失效
      final sSel = makeEmptyState();
      expect(typeAndApplyRule(sSel, '`code`'), InputRuleOutcome.applied);
      final id = sSel.blocks.first.id;
      sSel.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: id, offset: 2)),
      );
      sSel.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: id, offset: 4)),
      );
      sSel.backspace();
      expect(firstTextBlock(sSel).content.text, 'cod');
      expect(
          firstTextBlock(sSel).content.marks.single.kind, MarkKind.inlineCode);

      // 3. 续打字符后失效
      final sType = makeEmptyState();
      expect(typeAndApplyRule(sType, '# '), InputRuleOutcome.applied);
      sType.insertText('标题');
      sType.backspace();
      expect(firstTextBlock(sType).isHeading, isTrue);
      expect(firstTextBlock(sType).content.text, '标');

      // 4. toggleMark / deleteForward / clearFormatting 后失效
      final sToggle = makeEmptyState();
      expect(typeAndApplyRule(sToggle, '**xy**'), InputRuleOutcome.applied);
      sToggle.toggleMark(MarkKind.em);
      sToggle.backspace();
      expect(firstTextBlock(sToggle).content.text, 'x');

      final sDelFwd = makeEmptyState();
      expect(typeAndApplyRule(sDelFwd, '**xy**'), InputRuleOutcome.applied);
      sDelFwd.deleteForward();
      sDelFwd.backspace();
      expect(firstTextBlock(sDelFwd).content.text, 'x');
    });

    test('带 SemanticEditorSession 绑定时回滚同步一致且后续可正常继续编辑', () {
      // 块级规则 + 绑定
      final sBlock = makeSemanticSession();
      expect(typeAndApplyRule(sBlock.editor, '# '), InputRuleOutcome.applied);
      expect(sBlock.tree.content.single.type, 'heading');

      sBlock.editor.backspace();
      expect(sBlock.tree.content.single.type, 'paragraph');
      expect(sBlock.tree.content.single.textContent, '# ');
      expect(firstTextBlock(sBlock.editor).content.text, '# ');

      // 回滚后继续正常退格与打字
      sBlock.editor.backspace();
      expect(sBlock.tree.content.single.textContent, '#');
      sBlock.editor.insertText('标签');
      expect(sBlock.tree.content.single.textContent, '#标签');

      // 行内规则 + 绑定
      final sInline = makeSemanticSession();
      expect(typeAndApplyRule(sInline.editor, '**重点**'),
          InputRuleOutcome.applied);
      expect(sInline.tree.content.single.textContent, '重点');
      expect(sInline.tree.content.single.content.single.marks.single.type,
          'strong');

      sInline.editor.backspace();
      expect(sInline.tree.content.single.textContent, '**重点**');
      expect(sInline.tree.content.single.content.single.marks, isEmpty);

      // undo 恢复为粗体，redo 回到字面
      sInline.editor.undo();
      expect(sInline.tree.content.single.textContent, '重点');
      expect(sInline.tree.content.single.content.single.marks.single.type,
          'strong');
      sInline.editor.redo();
      expect(sInline.tree.content.single.textContent, '**重点**');

      // 自动链接 + 绑定
      final sAuto = makeSemanticSession();
      expect(typeAndApplyRule(sAuto.editor, 'https://example.com '),
          InputRuleOutcome.applied);
      expect(
        sAuto.tree.content.single.content.first.marks
            .any((m) => m.type == 'link'),
        isTrue,
      );
      sAuto.editor.backspace();
      expect(sAuto.tree.content.single.textContent, 'https://example.com ');
      expect(
        sAuto.tree.content.single.content
            .any((n) => n.marks.any((m) => m.type == 'link')),
        isFalse,
      );
    });
  });

  group('WYSIWYG 行内格式边界逃逸与行内代码四态进出', () {
    test('段中 inlineCode 左右边界完整四态对称双向穿越并通知监听方', () {
      // 'a code b'，inlineCode 覆盖 [2, 6)
      final s = makeBlocksState([
        tb('e_0', 'a code b', marks: const [
          MarkSpan(start: 2, end: 6, kind: MarkKind.inlineCode),
        ]),
      ]);
      var notifyCount = 0;
      s.addListener(() => notifyCount++);

      // 正向从 offset 1 按 → 穿过整个代码片段
      s.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_0', offset: 1),
      ));
      notifyCount = 0;

      // 1 -> 2（左边界外侧）
      s.moveCaretHorizontal(1);
      expect(s.selection!.extent.offset, 2);
      expect(s.effectiveMarksAtCaret(), isNot(contains(MarkKind.inlineCode)));
      expect(notifyCount, 1);

      // 2（外）-> 2（左边界内侧）
      notifyCount = 0;
      s.moveCaretHorizontal(1);
      expect(s.selection!.extent.offset, 2);
      expect(s.effectiveMarksAtCaret(), contains(MarkKind.inlineCode));
      expect(notifyCount, 1, reason: '原地翻转 pendingMarks 必须通知监听方');

      // 2（内）-> 3 -> 4 -> 5 -> 6（右边界内侧）
      s.moveCaretHorizontal(1);
      expect(s.selection!.extent.offset, 3);
      s.moveCaretHorizontal(1);
      expect(s.selection!.extent.offset, 4);
      s.moveCaretHorizontal(1);
      expect(s.selection!.extent.offset, 5);
      s.moveCaretHorizontal(1);
      expect(s.selection!.extent.offset, 6);
      expect(s.effectiveMarksAtCaret(), contains(MarkKind.inlineCode));

      // 6（内）-> 6（右边界外侧）
      notifyCount = 0;
      s.moveCaretHorizontal(1);
      expect(s.selection!.extent.offset, 6);
      expect(s.effectiveMarksAtCaret(), isNot(contains(MarkKind.inlineCode)));
      expect(notifyCount, 1);

      // 6（外）-> 7 -> 8
      s.moveCaretHorizontal(1);
      expect(s.selection!.extent.offset, 7);
      s.moveCaretHorizontal(1);
      expect(s.selection!.extent.offset, 8);

      // 反向从 offset 8 按 ← 严格镜像穿过
      s.moveCaretHorizontal(-1);
      expect(s.selection!.extent.offset, 7);
      // 7 -> 6（先落右边界外侧）
      s.moveCaretHorizontal(-1);
      expect(s.selection!.extent.offset, 6);
      expect(s.effectiveMarksAtCaret(), isNot(contains(MarkKind.inlineCode)));

      // 6（外）-> 6（切入右边界内侧）
      notifyCount = 0;
      s.moveCaretHorizontal(-1);
      expect(s.selection!.extent.offset, 6);
      expect(s.effectiveMarksAtCaret(), contains(MarkKind.inlineCode));
      expect(notifyCount, 1);

      // 6（内）-> 5 -> 4 -> 3 -> 2（先落左边界内侧）
      s.moveCaretHorizontal(-1);
      expect(s.selection!.extent.offset, 5);
      s.moveCaretHorizontal(-1);
      expect(s.selection!.extent.offset, 4);
      s.moveCaretHorizontal(-1);
      expect(s.selection!.extent.offset, 3);
      s.moveCaretHorizontal(-1);
      expect(s.selection!.extent.offset, 2);
      expect(s.effectiveMarksAtCaret(), contains(MarkKind.inlineCode));

      // 2（内）-> 2（逃出左边界外侧）
      notifyCount = 0;
      s.moveCaretHorizontal(-1);
      expect(s.selection!.extent.offset, 2);
      expect(s.effectiveMarksAtCaret(), isNot(contains(MarkKind.inlineCode)));
      expect(notifyCount, 1);

      // 2（外）-> 1 -> 0
      s.moveCaretHorizontal(-1);
      expect(s.selection!.extent.offset, 1);
      s.moveCaretHorizontal(-1);
      expect(s.selection!.extent.offset, 0);
    });

    test('段中 inlineCode 内外侧打字归属准确且保留外层嵌套粗体', () {
      // 1. 左边界内侧打字扩入代码开头
      final sLeftIn = makeBlocksState([
        tb('e_0', 'a code b', marks: const [
          MarkSpan(start: 2, end: 6, kind: MarkKind.inlineCode),
        ]),
      ]);
      sLeftIn.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_0', offset: 2),
      ));
      sLeftIn.moveCaretHorizontal(1); // 切入左边界内侧
      sLeftIn.insertText('X');
      var c = firstTextBlock(sLeftIn).content;
      expect(c.text, 'a Xcode b');
      expect(c.marks.single,
          const MarkSpan(start: 2, end: 7, kind: MarkKind.inlineCode));

      // 2. 右边界外侧打字落在正文
      final sRightOut = makeBlocksState([
        tb('e_0', 'a code b', marks: const [
          MarkSpan(start: 2, end: 6, kind: MarkKind.inlineCode),
        ]),
      ]);
      sRightOut.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_0', offset: 6),
      ));
      sRightOut.moveCaretHorizontal(1); // 逃出右边界外侧
      sRightOut.insertText('Y');
      c = firstTextBlock(sRightOut).content;
      expect(c.text, 'a codeY b');
      expect(c.marks.single,
          const MarkSpan(start: 2, end: 6, kind: MarkKind.inlineCode));

      // 3. 嵌套于外层 strong 中的段中 inlineCode：逃出 code 保留 strong
      final sNested = makeBlocksState([
        tb('e_0', 'a code b', marks: const [
          MarkSpan(start: 0, end: 8, kind: MarkKind.strong),
          MarkSpan(start: 2, end: 6, kind: MarkKind.inlineCode),
        ]),
      ]);
      sNested.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_0', offset: 6),
      ));
      expect(sNested.effectiveMarksAtCaret(),
          {MarkKind.strong, MarkKind.inlineCode});
      sNested.moveCaretHorizontal(1); // 仅剥离 inlineCode，保留 strong
      expect(sNested.selection!.extent.offset, 6);
      expect(sNested.effectiveMarksAtCaret(), {MarkKind.strong});
      sNested.insertText('Z');
      c = firstTextBlock(sNested).content;
      expect(c.text, 'a codeZ b');
      expect(
        c.marks.where((m) => m.kind == MarkKind.inlineCode).single,
        const MarkSpan(start: 2, end: 6, kind: MarkKind.inlineCode),
      );
      expect(
        c.marks.where((m) => m.kind == MarkKind.strong).single,
        const MarkSpan(start: 0, end: 9, kind: MarkKind.strong),
      );
    });

    test('单字符 inlineCode 与段首/段尾跨块对称穿越无卡死', () {
      // 单字符 inlineCode: 'axb' 中 x 为 inlineCode [1, 2)
      final sSingle = makeBlocksState([
        tb('e_0', 'axb', marks: const [
          MarkSpan(start: 1, end: 2, kind: MarkKind.inlineCode),
        ]),
      ]);
      sSingle.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_0', offset: 0),
      ));
      sSingle.moveCaretHorizontal(1); // 1(外)
      expect(sSingle.selection!.extent.offset, 1);
      expect(sSingle.effectiveMarksAtCaret(), isEmpty);
      sSingle.moveCaretHorizontal(1); // 1(内)
      expect(sSingle.selection!.extent.offset, 1);
      expect(sSingle.effectiveMarksAtCaret(), {MarkKind.inlineCode});
      sSingle.moveCaretHorizontal(1); // 2(内)
      expect(sSingle.selection!.extent.offset, 2);
      expect(sSingle.effectiveMarksAtCaret(), {MarkKind.inlineCode});
      sSingle.moveCaretHorizontal(1); // 2(外)
      expect(sSingle.selection!.extent.offset, 2);
      expect(sSingle.effectiveMarksAtCaret(), isEmpty);
      sSingle.moveCaretHorizontal(1); // 3
      expect(sSingle.selection!.extent.offset, 3);

      // 段首/段尾跨块对称：e_0='a code'，e_1='code b'
      final sMulti = makeBlocksState([
        tb('e_0', 'a code', marks: const [
          MarkSpan(start: 2, end: 6, kind: MarkKind.inlineCode),
        ]),
        tb('e_1', 'code b', marks: const [
          MarkSpan(start: 0, end: 4, kind: MarkKind.inlineCode),
        ]),
      ]);
      sMulti.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_0', offset: 6),
      ));
      // 首次 →：原地逃出 e_0 尾代码框
      sMulti.moveCaretHorizontal(1);
      expect(sMulti.selection!.extent, const EditorPosition(blockId: 'e_0', offset: 6));
      expect(sMulti.effectiveMarksAtCaret(), isEmpty);
      // 二次 →：跨入 e_1@0 外侧
      sMulti.moveCaretHorizontal(1);
      expect(sMulti.selection!.extent, const EditorPosition(blockId: 'e_1', offset: 0));
      expect(sMulti.effectiveMarksAtCaret(), isEmpty);
      // 三次 →：原地切入 e_1@0 内侧
      sMulti.moveCaretHorizontal(1);
      expect(sMulti.selection!.extent, const EditorPosition(blockId: 'e_1', offset: 0));
      expect(sMulti.effectiveMarksAtCaret(), {MarkKind.inlineCode});
      // 反方向按 ←：逃出 e_1@0 外侧 -> 跨回 e_0@6 外侧 -> 切入 e_0@6 内侧 -> 移到 e_0@5
      sMulti.moveCaretHorizontal(-1);
      expect(sMulti.selection!.extent, const EditorPosition(blockId: 'e_1', offset: 0));
      expect(sMulti.effectiveMarksAtCaret(), isEmpty);
      sMulti.moveCaretHorizontal(-1);
      expect(sMulti.selection!.extent, const EditorPosition(blockId: 'e_0', offset: 6));
      expect(sMulti.effectiveMarksAtCaret(), isEmpty);
      sMulti.moveCaretHorizontal(-1);
      expect(sMulti.selection!.extent, const EditorPosition(blockId: 'e_0', offset: 6));
      expect(sMulti.effectiveMarksAtCaret(), {MarkKind.inlineCode});
      sMulti.moveCaretHorizontal(-1);
      expect(sMulti.selection!.extent, const EditorPosition(blockId: 'e_0', offset: 5));
    });

    test('全部非链接行内样式在段尾/段首支持逃逸，段中保持丝滑逐字移动', () {
      // 1. 段尾粗体/斜体/删除线：首次 → 剥离样式，续打回纯文本；二次 → 跨入下段
      final sTail = makeBlocksState([
        tb('e_0', '重点', marks: const [
          MarkSpan(start: 0, end: 2, kind: MarkKind.strong),
          MarkSpan(start: 0, end: 2, kind: MarkKind.em),
        ]),
        tb('e_1', '下段'),
      ]);
      sTail.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_0', offset: 2),
      ));
      expect(sTail.effectiveMarksAtCaret(), {MarkKind.strong, MarkKind.em});

      sTail.moveCaretHorizontal(1);
      expect(sTail.selection!.extent,
          const EditorPosition(blockId: 'e_0', offset: 2));
      expect(sTail.effectiveMarksAtCaret(), isEmpty);

      // 二次 → 跨入下段
      sTail.moveCaretHorizontal(1);
      expect(sTail.selection!.extent,
          const EditorPosition(blockId: 'e_1', offset: 0));

      // 回到 e_0 尾逃逸后直接续打回纯文本
      sTail.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_0', offset: 2),
      ));
      sTail.moveCaretHorizontal(1);
      sTail.insertText('正文');
      final cTail = (sTail.blocks[0] as TextBlock).content;
      expect(cTail.text, '重点正文');
      expect(cTail.marks.every((m) => m.end == 2), isTrue);

      // 2. 段尾连续续打颜色样式：首次 → 脱离颜色
      final sColor = makeBlocksState([
        tb('e_0', '红字', marks: const [
          MarkSpan(start: 0, end: 2, kind: MarkKind.textColor, attr: '#f00'),
        ]),
      ]);
      sColor.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_0', offset: 2),
      ));
      // 退格并续打建立连续编辑态（_lastEditPos 落段尾）
      sColor.backspace();
      sColor.insertText('色');
      expect((sColor.blocks[0] as TextBlock).content.marks.single.end, 2);
      // 段尾按 → 原地脱离颜色延伸
      sColor.moveCaretHorizontal(1);
      sColor.insertText('普通');
      final cColor = (sColor.blocks[0] as TextBlock).content;
      expect(cColor.text, '红色普通');
      expect(
        cColor.marks.single,
        const MarkSpan(start: 0, end: 2, kind: MarkKind.textColor, attr: '#f00'),
      );

      // 3. 段首粗体：首次 ← 剥离样式，段首续打为纯文本；二次 ← 跨入上段
      final sHead = makeBlocksState([
        tb('e_0', '上段'),
        tb('e_1', '斜体', marks: const [
          MarkSpan(start: 0, end: 2, kind: MarkKind.em),
        ]),
      ]);
      sHead.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_1', offset: 0),
      ));
      expect(sHead.effectiveMarksAtCaret(), {MarkKind.em});
      sHead.moveCaretHorizontal(-1);
      expect(sHead.selection!.extent,
          const EditorPosition(blockId: 'e_1', offset: 0));
      expect(sHead.effectiveMarksAtCaret(), isEmpty);
      // 二次 ← 跨入上段尾
      sHead.moveCaretHorizontal(-1);
      expect(sHead.selection!.extent,
          const EditorPosition(blockId: 'e_0', offset: 2));

      // 4. 仅含 link 的段尾不误停，按一次 → 直接跨段
      final sLink = makeBlocksState([
        tb('e_0', '链接', marks: const [
          MarkSpan(
              start: 0, end: 2, kind: MarkKind.link, attr: 'https://example.com'),
        ]),
        tb('e_1', '下段'),
      ]);
      sLink.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_0', offset: 2),
      ));
      sLink.moveCaretHorizontal(1);
      expect(sLink.selection!.extent,
          const EditorPosition(blockId: 'e_1', offset: 0));

      // 5. 段中非 inlineCode 样式保持逐字丝滑移动
      final sMid = makeBlocksState([
        tb('e_0', 'bold tail', marks: const [
          MarkSpan(start: 0, end: 4, kind: MarkKind.strong),
        ]),
      ]);
      sMid.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_0', offset: 3),
      ));
      sMid.moveCaretHorizontal(1);
      expect(sMid.selection!.extent.offset, 4);
      sMid.moveCaretHorizontal(1);
      expect(sMid.selection!.extent.offset, 5);
    });
  });

  group('clearFormatting 清除格式与 Cmd/Ctrl+\\ 快捷键', () {
    test('单块非折叠选区清除全部非链接行内样式，严格保留链接与行内原子并支持单步撤销', () {
      const emoji = EmojiRun(name: 'smile', url: 'https://example.com/e.png');
      const mention = MentionRun(username: 'alice', href: '/u/alice');
      final text = '前粗斜码色$kAtomChar$kAtomChar链后';
      final s = makeBlocksState([
        tb(
          'e_0',
          text,
          marks: const [
            MarkSpan(start: 0, end: 9, kind: MarkKind.strong),
            MarkSpan(start: 1, end: 8, kind: MarkKind.em),
            MarkSpan(start: 2, end: 4, kind: MarkKind.inlineCode),
            MarkSpan(start: 3, end: 5, kind: MarkKind.textColor, attr: '#f00'),
            MarkSpan(start: 3, end: 5, kind: MarkKind.bgColor, attr: '#ff0'),
            MarkSpan(start: 3, end: 5, kind: MarkKind.size, attr: '150'),
            MarkSpan(start: 1, end: 6, kind: MarkKind.underline),
            MarkSpan(start: 1, end: 6, kind: MarkKind.lineThrough),
            MarkSpan(start: 1, end: 7, kind: MarkKind.spoilerInline),
            MarkSpan(start: 1, end: 5, kind: MarkKind.markStyle),
            MarkSpan(start: 1, end: 5, kind: MarkKind.superscript),
            MarkSpan(start: 5, end: 8, kind: MarkKind.link, attr: 'https://a.com',
                isAutoLink: false),
          ],
          atoms: const {5: emoji, 6: mention},
        ),
      ]);

      // 选中 [1, 8)，两端 '前' 和 '后' 保留外层 strong 残段
      s.updateSelection(const EditorSelection(
        base: EditorPosition(blockId: 'e_0', offset: 1),
        extent: EditorPosition(blockId: 'e_0', offset: 8),
      ));
      s.clearFormatting();

      final c = firstTextBlock(s).content;
      expect(c.text, text);
      expect(c.atoms[5], emoji);
      expect(c.atoms[6], mention);
      // 选区 [1, 8) 内除 link 外无任何其他 mark
      final nonLinkInRange = c.marks.where(
        (m) => m.kind != MarkKind.link && m.start < 8 && m.end > 1,
      );
      expect(nonLinkInRange, isEmpty);
      // link 完好保留
      expect(
        c.marks.where((m) => m.kind == MarkKind.link).single,
        const MarkSpan(
          start: 5,
          end: 8,
          kind: MarkKind.link,
          attr: 'https://a.com',
          isAutoLink: false,
        ),
      );
      // 选区两侧的 strong 残段保留
      expect(
        c.marks.where((m) => m.kind == MarkKind.strong).toList(),
        const [
          MarkSpan(start: 0, end: 1, kind: MarkKind.strong),
          MarkSpan(start: 8, end: 9, kind: MarkKind.strong),
        ],
      );

      // 单步 undo 完整还原全部样式
      s.undo();
      expect(firstTextBlock(s).content.marks.length, 12);
    });

    test('跨块选区（含孤岛块）清除全部非链接样式并保留链接与原子', () {
      const emoji = EmojiRun(name: 'wave', url: 'https://example.com/w.png');
      final s = makeBlocksState([
        tb('e_0', '首段粗体', marks: const [
          MarkSpan(start: 0, end: 4, kind: MarkKind.strong),
          MarkSpan(start: 2, end: 4, kind: MarkKind.link, attr: 'https://a.com'),
        ]),
        const IslandBlock(
          id: 'e_1',
          node: HorizontalRuleNode(id: 'hr_1'),
        ),
        tb('e_2', '末段$kAtomChar斜体', marks: const [
          MarkSpan(start: 0, end: 5, kind: MarkKind.em),
          MarkSpan(start: 0, end: 5, kind: MarkKind.size, attr: '120'),
        ], atoms: const {
          2: emoji,
        }),
      ]);

      s.updateSelection(const EditorSelection(
        base: EditorPosition(blockId: 'e_0', offset: 1),
        extent: EditorPosition(blockId: 'e_2', offset: 4),
      ));
      s.clearFormatting();

      final b0 = (s.blocks[0] as TextBlock).content;
      expect(b0.marks, const [
        MarkSpan(start: 0, end: 1, kind: MarkKind.strong),
        MarkSpan(start: 2, end: 4, kind: MarkKind.link, attr: 'https://a.com'),
      ]);
      expect(s.blocks[1], isA<IslandBlock>());
      final b2 = (s.blocks[2] as TextBlock).content;
      expect(b2.atoms[2], emoji);
      expect(
        b2.marks,
        unorderedEquals(const [
          MarkSpan(start: 4, end: 5, kind: MarkKind.em),
          MarkSpan(start: 4, end: 5, kind: MarkKind.size, attr: '120'),
        ]),
      );
    });

    test('范围内无可清除样式时空操作，不产历史也不递增修订号', () {
      final s = makeBlocksState([
        tb('e_0', '纯文本链接', marks: const [
          MarkSpan(start: 3, end: 5, kind: MarkKind.link, attr: 'https://a.com'),
        ]),
      ]);
      s.updateSelection(const EditorSelection(
        base: EditorPosition(blockId: 'e_0', offset: 0),
        extent: EditorPosition(blockId: 'e_0', offset: 5),
      ));
      final revBefore = s.docRevision;
      var notified = 0;
      s.addListener(() => notified++);

      s.clearFormatting();
      expect(s.docRevision, revBefore);
      expect(s.canUndo, isFalse);
      expect(notified, 0);
    });

    test('折叠光标清除 pendingMarks 后下一字以纯文本打出（链接内保留链接）', () {
      // 1. 粗体+颜色内部折叠清格式
      final s = makeBlocksState([
        tb('e_0', '重点文字', marks: const [
          MarkSpan(start: 0, end: 4, kind: MarkKind.strong),
          MarkSpan(start: 0, end: 4, kind: MarkKind.textColor, attr: '#f00'),
        ]),
      ]);
      s.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_0', offset: 2),
      ));
      expect(s.effectiveMarksAtCaret(), {MarkKind.strong});
      s.clearFormatting();
      expect(s.effectiveMarksAtCaret(), isEmpty);

      s.insertText('纯');
      final c = firstTextBlock(s).content;
      expect(c.text, '重点纯文字');
      // 偏移 2 处插入的 '纯' 不含 strong 也不含 textColor
      expect(
        c.marks.where((m) => m.start <= 2 && 2 < m.end),
        isEmpty,
      );

      // 2. 粗体链接内部折叠清格式：清除 strong，保留 link
      final sLink = makeBlocksState([
        tb('e_0', '粗体链接', marks: const [
          MarkSpan(start: 0, end: 4, kind: MarkKind.strong),
          MarkSpan(start: 0, end: 4, kind: MarkKind.link, attr: 'https://a.com',
              isAutoLink: false),
        ]),
      ]);
      sLink.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_0', offset: 2),
      ));
      sLink.clearFormatting();
      sLink.insertText('新');
      final cLink = firstTextBlock(sLink).content;
      expect(cLink.text, '粗体新链接');
      expect(cLink.linkHrefAt(3), 'https://a.com');
      expect(
        cLink.marks.where(
            (m) => m.kind == MarkKind.strong && m.start <= 2 && 2 < m.end),
        isEmpty,
      );
    });

    test('带 SemanticEditorSession 绑定时 clearFormatting 同步语义树并支持撤销', () {
      final doc = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode(
                'text',
                text: '粗斜链',
                marks: [
                  SemanticMark('strong'),
                  SemanticMark('em'),
                  SemanticMark('link', const {'href': 'https://example.com'}),
                ],
              ),
            ],
          ),
        ],
      );
      final session = SemanticEditorSession(doc);
      addTearDown(session.dispose);
      final id = session.editor.blocks.first.id;
      session.editor.updateSelection(
        EditorSelection(
          base: EditorPosition(blockId: id, offset: 0),
          extent: EditorPosition(blockId: id, offset: 3),
        ),
      );
      session.editor.clearFormatting();

      final marksAfter = session.tree.content.single.content.single.marks;
      expect(marksAfter.map((m) => m.type).toList(), ['link']);
      expect(marksAfter.single.attrs['href'], 'https://example.com');

      session.editor.undo();
      final marksUndone = session.tree.content.single.content.single.marks;
      expect(marksUndone.map((m) => m.type),
          containsAll(['strong', 'em', 'link']));
    });

    testWidgets(
      'Windows 下 Ctrl+\\ 触发 clearFormatting 与 onEdited，带 Shift/Alt 不误触发',
      variant: TargetPlatformVariant.only(TargetPlatform.windows),
      (tester) async {
        attachModifierKeyObserver();
        addTearDown(detachModifierKeyObserver);
        final s = makeBlocksState([
          tb('e_0', '粗体', marks: const [
            MarkSpan(start: 0, end: 2, kind: MarkKind.strong),
          ]),
        ]);
        s.updateSelection(const EditorSelection(
          base: EditorPosition(blockId: 'e_0', offset: 0),
          extent: EditorPosition(blockId: 'e_0', offset: 2),
        ));
        var editedCount = 0;

        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        // Ctrl + Shift + \ 不触发
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        final shiftRes = handleEditorKeyEvent(
          s,
          const KeyDownEvent(
            physicalKey: PhysicalKeyboardKey.backslash,
            logicalKey: LogicalKeyboardKey.backslash,
            timeStamp: Duration.zero,
          ),
          onEdited: () => editedCount++,
        );
        expect(shiftRes, KeyEventResult.ignored);
        expect(editedCount, 0);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);

        // Ctrl + \ 命中
        final res = handleEditorKeyEvent(
          s,
          const KeyDownEvent(
            physicalKey: PhysicalKeyboardKey.backslash,
            logicalKey: LogicalKeyboardKey.backslash,
            timeStamp: Duration.zero,
          ),
          onEdited: () => editedCount++,
        );
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);

        expect(res, KeyEventResult.handled);
        expect(editedCount, 1);
        expect(firstTextBlock(s).content.marks, isEmpty);
      },
    );

    testWidgets(
      'macOS 下 Cmd+\\ 触发 clearFormatting 与 onEdited',
      variant: TargetPlatformVariant.only(TargetPlatform.macOS),
      (tester) async {
        attachModifierKeyObserver();
        addTearDown(detachModifierKeyObserver);
        final s = makeBlocksState([
          tb('e_0', '斜体', marks: const [
            MarkSpan(start: 0, end: 2, kind: MarkKind.em),
          ]),
        ]);
        s.updateSelection(const EditorSelection(
          base: EditorPosition(blockId: 'e_0', offset: 0),
          extent: EditorPosition(blockId: 'e_0', offset: 2),
        ));
        var editedCount = 0;

        await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
        final res = handleEditorKeyEvent(
          s,
          const KeyDownEvent(
            physicalKey: PhysicalKeyboardKey.backslash,
            logicalKey: LogicalKeyboardKey.backslash,
            timeStamp: Duration.zero,
          ),
          onEdited: () => editedCount++,
        );
        await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);

        expect(res, KeyEventResult.handled);
        expect(editedCount, 1);
        expect(firstTextBlock(s).content.marks, isEmpty);
      },
    );
  });
}
