/// Phase 2 混合路线 B' IR 核心引擎与投影测试。
///
/// 覆盖：
/// - `HiddenSyntaxRun` 与 `RenderTextProjection` 双向偏移/复制不变量；
/// - 活跃块单点源缓冲 `IrActiveBlockBuffer`：纯移光标零写库、`docRevision` 不变；
/// - 嵌套语法后序仅展开命中祖先链；
/// - `MarkKind.inlineCode` 展开态内部符号隔离与直接删改反引号安全回写；
/// - `hasComposing` 期间冻结展开集不断流；
/// - 切块/失焦/导出/切模式/undo-redo 自动 `flushIrActiveBlock()` 无损保留
///   `U+FFFC` atoms、`softBreaks` 与 `SemanticEditorSession` 同步；
/// - IR `Tab` 一键跃过闭定界符及列表项缩进隔离；
/// - `EditorImeClient` 在 IR 活跃块内的恒定源坐标同步与中文组词上屏。
library;

import 'package:flutter/services.dart'
    show
        KeyDownEvent,
        LogicalKeyboardKey,
        PhysicalKeyboardKey,
        TextEditingValue,
        TextRange,
        TextSelection;
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/editor.dart';
import 'package:fluxdo_render/src/editor/input/editor_key_handler.dart';
import 'package:fluxdo_render/src/editor/semantic_editor/semantic_editor.dart';
import 'package:fluxdo_render/src/flatten/inline_flattener.dart';
import 'package:fluxdo_render/src/node/inline_node.dart'
    show EditingDelimiterRun, EmojiRun, HiddenSyntaxRun;
import 'package:fluxdo_render/src/selection/projection.dart'
    show ProjectionKind;
import 'package:material_ui/material_ui.dart' show KeyEventResult, TextStyle;

const _kBaseStyle = TextStyle(fontSize: 14, height: 1.5);
const _kFlattener = InlineFlattener();
final _kPad = EditorImeClient.padCharForTesting;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('HiddenSyntaxRun 与 RenderTextProjection 双向偏移/复制不变量', () {
    test('HiddenSyntaxRun 不进 TextSpan（renderLen=0），双向偏移与纯文本复制精确', () {
      // 源文本: '**bold** mid `code` [link](https://a.test)'
      final source = EditableTextContent(
        text: '**bold** mid `code` [link](https://a.test)',
      );
      // 光标落在 ' mid ' 中间（源偏移 10），三组语法均未命中 → 全部隐藏定界符
      final inlines = source.toInlines(
        forEditing: true,
        syntaxHighlight: true,
        revealMarkdownAt: 10,
        hideUnrevealedDelimiters: true,
      );
      final hiddenRuns = inlines.whereType<HiddenSyntaxRun>().toList();
      expect(hiddenRuns.map((e) => e.rawText), ['**', '**', '`', '`', '[', '](https://a.test)']);

      final flat = _kFlattener.flatten(inlines, _kBaseStyle);
      final proj = flat.projection;

      // 1. TextPainter 渲染文本完全不含任何隐藏定界符，仅保留正文与 codePad NBSP
      final plain = flat.span.toPlainText();
      expect(plain, 'bold mid \u{00A0}code\u{00A0} link');
      expect(plain.contains('*'), isFalse);
      expect(plain.contains('`'), isFalse);
      expect(plain.contains('['), isFalse);

      // 2. ProjectionEntry 准确登记为 ProjectionKind.hiddenSyntax 且 renderLen == 0
      final hiddenEntries = proj.entries
          .where((e) => e.kind == ProjectionKind.hiddenSyntax)
          .toList();
      expect(hiddenEntries, hasLength(6));
      for (final e in hiddenEntries) {
        expect(e.renderLen, 0);
      }

      // 3. contentLength 严格等于源文本全长；纯文本复制不带出任何隐藏定界符
      expect(proj.contentLength, source.length);
      expect(proj.project(0, proj.renderLength), 'bold mid code link');
      expect(proj.logicalLength, 'bold mid code link'.length);

      // 4. 点击折叠态文字时自动跳过前置 hiddenSyntax 并累加其源长度
      // 'b|old' (render 1) -> 跳过开 '**'(2) -> 源偏移 3
      expect(proj.contentOffsetForRender(1), 3);
      // 'bold| mid' (render 4) -> 源偏移 6 ('**bold|**')
      expect(proj.contentOffsetForRender(4), 6);
      // 'bold |mid' (render 5) -> 跳过开 '**'(2)+闭 '**'(2) -> 源偏移 9 ('**bold** |mid')
      expect(proj.contentOffsetForRender(5), 9);
      // 段尾命中包含尾部 hiddenSyntax '](https://a.test)'，保证 contentOffsetForRender(renderLength) == contentLength
      expect(proj.contentOffsetForRender(proj.renderLength), source.length);

      // 5. 源偏移 → 渲染偏移在跨越 hiddenSyntax 时精准落位
      // 源偏移 0 ('|**bold**') 和 2 ('**|bold**') 均映射到 'bold' 起点 render 0
      expect(proj.renderOffsetForContent(0), 0);
      expect(proj.renderOffsetForContent(2), 0);
      // 源偏移 3 ('**b|old**') -> render 1
      expect(proj.renderOffsetForContent(3), 1);
      // 源偏移 6 ('**bold|**') 与 8 ('**bold**|') -> render 4
      expect(proj.renderOffsetForContent(6), 4);
      expect(proj.renderOffsetForContent(8), 4);
      expect(proj.renderEndForContent(6), 4);
      expect(proj.renderEndForContent(8), 4);
      // 源偏移 15 ('... `c|ode`') -> 跳过 'bold mid '(9) + 开 codePad(1) + 'c'(1) = render 11
      expect(proj.renderOffsetForContent(15), 11);
    });

    test('与软换行 ZWSP 共存且不破坏既有 EditingDelimiterRun 行为', () {
      final soft = EditableTextContent(
        text: '**ab\ncd**',
        softBreaks: const {4},
      );
      final inlines = soft.toInlines(
        forEditing: true,
        syntaxHighlight: true,
        revealMarkdownAt: null,
        hideUnrevealedDelimiters: true,
      );
      final flat = _kFlattener.flatten(inlines, _kBaseStyle);
      expect(flat.projection.contentLength, soft.length);
      expect(flat.projection.project(0, flat.projection.renderLength), 'ab\ncd');
      expect(
        flat.projection.contentOffsetForRender(flat.projection.renderLength),
        soft.length,
      );

      // 既有 EditingDelimiterRun 投影路径完整保留
      final legacy = EditableTextContent(
        text: 'bold',
        marks: const [MarkSpan(start: 0, end: 4, kind: MarkKind.strong)],
      );
      final legacyInlines = legacy.toInlines(
        forEditing: true,
        revealMarkdownAt: 2,
      );
      expect(legacyInlines.whereType<EditingDelimiterRun>(), hasLength(2));
      final legacyFlat = _kFlattener.flatten(
        legacyInlines,
        _kBaseStyle,
      );
      expect(legacyFlat.span.toPlainText(), '**bold**');
      expect(legacyFlat.projection.contentLength, 4);
    });
  });

  group('混合路线 B\' 活跃块源缓冲：纯移光标零写库与公开契约', () {
    test('纯移光标进出 strong / inlineCode / link / lineThrough 时 docRevision 与 blocks 恒不变', () {
      final state = EditorState(
        blocks: [
          TextBlock(
            id: 'h2',
            kind: TextBlockKind.heading,
            headingLevel: 2,
            containers: const [QuoteFrame(groupId: 'q_0')],
            content: EditableTextContent(
              text: 'bold code link del end',
              marks: const [
                MarkSpan(start: 0, end: 4, kind: MarkKind.strong),
                MarkSpan(start: 5, end: 9, kind: MarkKind.inlineCode),
                MarkSpan(
                  start: 10,
                  end: 14,
                  kind: MarkKind.link,
                  attr: 'https://x.test',
                  isAutoLink: false,
                ),
                MarkSpan(start: 15, end: 18, kind: MarkKind.lineThrough),
              ],
            ),
          ),
          TextBlock(id: 'p1', content: EditableTextContent(text: '第二段')),
        ],
      )..mode = EditorMode.ir;
      addTearDown(state.dispose);

      final initialBlocks = state.blocks;
      final initialRev = state.docRevision;
      final initialVisualRev = state.irVisualRevision;

      // 未选中时非活跃块，displayBlockFor O(1) 原样返回
      final rawH2 = state.blocks[0] as TextBlock;
      final rawP1 = state.blocks[1] as TextBlock;
      expect(state.isIrActiveBlock('h2'), isFalse);
      expect(identical(state.displayBlockFor(rawH2), rawH2), isTrue);
      expect(state.irEffectiveRevealOffsetFor('h2'), isNull);

      // 进入第一块并逐格穿过全部 4 种行内语法
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'h2', offset: 2),
        ),
      );
      expect(state.isIrActiveBlock('h2'), isTrue);
      expect(state.isIrActiveBlock('p1'), isFalse);
      expect(identical(state.displayBlockFor(rawP1), rawP1), isTrue);

      final displayed = state.displayBlockFor(rawH2);
      expect(
        displayed.content.text,
        '**bold** `code` [link](https://x.test) ~~del~~ end',
      );
      // 块级元数据完整保留
      expect(displayed.id, 'h2');
      expect(displayed.kind, TextBlockKind.heading);
      expect(displayed.headingLevel, 2);
      expect(displayed.containers, rawH2.containers);

      // 逐字符向右移动穿过整段，再切换至第二块并切回
      for (var step = 0; step < 50; step++) {
        state.moveCaretHorizontal(1);
      }
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'p1', offset: 1),
        ),
      );
      expect(state.isIrActiveBlock('h2'), isFalse);
      expect(state.isIrActiveBlock('p1'), isTrue);

      // 全程纯移光标零写库、零撤销步、视觉修订严格递增
      expect(identical(state.blocks, initialBlocks), isTrue);
      expect(state.docRevision, initialRev);
      expect(state.canUndo, isFalse);
      expect(state.irVisualRevision, greaterThan(initialVisualRev));
    });

    test('defer 点击冻结窗到期后调用 irEffectiveRevealOffsetFor(freeze:false) 自动推进 frozenRevealOffset', () {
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
      addTearDown(state.dispose);

      // 模拟点击落入折叠语法区：按下 defer → 松手定性单击
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'e_0', offset: 8),
        ),
        deferIrReconcile: true,
      );
      state.commitDeferredIrReconcile();
      // 冻结窗内 freeze:true 返回点击前的冻结值 null（视图保持折叠）
      expect(state.irEffectiveRevealOffsetFor('e_0', freeze: true), isNull);

      // 冻结窗到期正常渲染读取 freeze:false：返回实时源偏移 10 并同步推进 frozenRevealOffset
      final live = state.irEffectiveRevealOffsetFor('e_0', freeze: false);
      expect(live, 10);

      // 此后进入 composing 或再次查询 freeze:true，均维持已推进的 10 而不再闪退回 null
      expect(state.irEffectiveRevealOffsetFor('e_0', freeze: true), 10);
      state.updateComposing(const TextRange(start: 10, end: 11));
      expect(state.irEffectiveRevealOffsetFor('e_0'), 10);
    });
  });

  group('嵌套语法按命中祖先链后序展开', () {
    test('**foo *bar* baz** 在不同源偏移下仅展开命中的祖先链', () {
      final content = EditableTextContent(text: '**foo *bar* baz**');

      String renderPlain(int? revealAt) {
        final inlines = content.toInlines(
          forEditing: true,
          syntaxHighlight: true,
          revealMarkdownAt: revealAt,
          hideUnrevealedDelimiters: true,
        );
        return _kFlattener.flatten(inlines, _kBaseStyle).span.toPlainText();
      }

      List<String> hiddenDelims(int? revealAt) => content
          .toInlines(
            forEditing: true,
            syntaxHighlight: true,
            revealMarkdownAt: revealAt,
            hideUnrevealedDelimiters: true,
          )
          .whereType<HiddenSyntaxRun>()
          .map((e) => e.rawText)
          .toList();

      // 1. 光标在 'foo' 中（offset 3）：命中外层 **，未命中内层 *bar*
      expect(renderPlain(3), '**foo bar baz**');
      expect(hiddenDelims(3), ['*', '*']);

      // 2. 光标进入 'bar' 中（offset 8）：同时命中内层 * 与外层 **
      expect(renderPlain(8), '**foo *bar* baz**');
      expect(hiddenDelims(8), isEmpty);

      // 3. 光标在 'baz' 中（offset 13）：外层 ** 展开，内层 * 折叠隐藏
      expect(renderPlain(13), '**foo bar baz**');
      expect(hiddenDelims(13), ['*', '*']);

      // 4. 未命中（revealAt == null）：内外 4 处定界符全部隐藏
      expect(renderPlain(null), 'foo bar baz');
      expect(hiddenDelims(null), ['**', '*', '*', '**']);
    });

    test('链接内嵌粗体 [**bold**](https://x.test) 分层显隐', () {
      final content = EditableTextContent(
        text: 'pre [**bold**](https://x.test) post',
      );
      String renderPlain(int? revealAt) {
        final inlines = content.toInlines(
          forEditing: true,
          syntaxHighlight: true,
          revealMarkdownAt: revealAt,
          hideUnrevealedDelimiters: true,
        );
        return _kFlattener.flatten(inlines, _kBaseStyle).span.toPlainText();
      }

      // 在 'pre' 中：全部折叠
      expect(renderPlain(1), 'pre bold post');
      // 在 URL 内部：命中外层 link，未命中内层 strong
      final urlIdx = content.text.indexOf('https://');
      expect(renderPlain(urlIdx + 2), 'pre [bold](https://x.test) post');
      // 在 'bold' 内部：命中 link + strong 祖先链全展开
      final boldIdx = content.text.indexOf('bold');
      expect(renderPlain(boldIdx + 1), 'pre [**bold**](https://x.test) post');
    });
  });

  group('inlineCode 展开态符号隔离与直接删改反引号', () {
    test('inlineCode 内部的 * / ~ / _ 不与外部定界符误配对，且可直接删反引号还原正文', () {
      final state = EditorState(
        blocks: [
          TextBlock(
            id: 'e_0',
            content: EditableTextContent(
              text: 'bold a*b_c~d tail',
              marks: const [
                MarkSpan(start: 0, end: 4, kind: MarkKind.strong),
                MarkSpan(start: 5, end: 12, kind: MarkKind.inlineCode),
              ],
            ),
          ),
        ],
      )..mode = EditorMode.ir;
      addTearDown(state.dispose);

      // 进入块：strong 与 inlineCode 均在源缓冲安全展开，内部星号不串扰外部粗体
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'e_0', offset: 7),
        ),
      );
      final displayed =
          state.displayBlockFor(state.blocks.single as TextBlock).content;
      expect(displayed.text, '**bold** `a*b_c~d` tail');

      // 删掉闭反引号：行内代码语法解除，正文安全回写 L1 且原有 strong 完好无损
      final closeTickEnd = displayed.text.lastIndexOf('`') + 1;
      state.updateSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: 'e_0', offset: closeTickEnd),
        ),
      );
      state.backspace();
      final afterDeleteClose = (state.blocks.single as TextBlock).content;
      expect(afterDeleteClose.text, 'bold `a*b_c~d tail');
      expect(
        afterDeleteClose.marks,
        const [MarkSpan(start: 0, end: 4, kind: MarkKind.strong)],
      );

      // 再把开反引号也删掉：完全还原为纯正文
      final openTickEnd =
          state.displayBlockFor(state.blocks.single as TextBlock).content.text.indexOf('`') + 1;
      state.updateSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: 'e_0', offset: openTickEnd),
        ),
      );
      state.backspace();
      final plainL1 = (state.blocks.single as TextBlock).content;
      expect(plainL1.text, 'bold a*b_c~d tail');
      expect(
        plainL1.marks,
        const [MarkSpan(start: 0, end: 4, kind: MarkKind.strong)],
      );

      // 撤销两步完整恢复 inlineCode 与 strong
      state.sealHistory();
      state.undo();
      state.undo();
      final restored = (state.blocks.single as TextBlock).content;
      expect(restored.text, 'bold a*b_c~d tail');
      expect(restored.marks.map((m) => m.kind).toSet(), {
        MarkKind.strong,
        MarkKind.inlineCode,
      });
    });

    test('内含反引号的 inlineCode 自动留在排除区，往返零损坏', () {
      final state = EditorState(
        blocks: [
          TextBlock(
            id: 'e_0',
            content: EditableTextContent(
              text: 'x`y',
              marks: const [MarkSpan(start: 0, end: 3, kind: MarkKind.inlineCode)],
            ),
          ),
        ],
      )..mode = EditorMode.ir;
      addTearDown(state.dispose);

      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'e_0', offset: 1),
        ),
      );
      // 不可安全往返时保留在排除区，不强行拆成非法单反引号，导出保留完整 inlineCode 语义
      final disp = state.displayBlockFor(state.blocks.single as TextBlock).content;
      expect(disp.text, 'x`y');
      expect(disp.marks.single.kind, MarkKind.inlineCode);
      final exported = (state.exportBlocks().single as TextBlock).content;
      expect(exported.text, 'x`y');
      expect(exported.marks.single.kind, MarkKind.inlineCode);
      expect(state.exportMarkdown(), docToMarkdown(state.blocks));
    });
  });

  group('composing 冻结展开集与自动 flush 无损同步', () {
    test('hasComposing 期间冻结展开集且脏缓冲暂不污染 L1；切块/失焦/导出/切模式自动无损 flush', () {
      const emoji = EmojiRun(name: 'smile', url: 'https://cdn.test/s.png');
      final state = EditorState(
        blocks: [
          TextBlock(
            id: 'b0',
            content: EditableTextContent(
              text: 'bold ${kAtomChar}a\nb',
              marks: const [MarkSpan(start: 0, end: 4, kind: MarkKind.strong)],
              atoms: const {5: emoji},
              softBreaks: const {7},
            ),
          ),
          TextBlock(id: 'b1', content: EditableTextContent(text: '下段')),
        ],
      )..mode = EditorMode.ir;
      addTearDown(state.dispose);

      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'b0', offset: 2), // 源坐标 4: '**bo|ld** ￼a\nb'
        ),
      );
      final ime = EditorImeClient(state: state);
      addTearDown(ime.detach);
      final src0 = state.displayBlockFor(state.blocks[0] as TextBlock).content.text;
      expect(src0, '**bold** ${kAtomChar}a\nb');
      ime.debugAttachToBlock(
        'b0',
        EditorImeClient.debugFormat(
          TextEditingValue(
            text: src0,
            selection: const TextSelection.collapsed(offset: 4),
          ),
        ),
      );

      final revBeforeComposing = state.docRevision;
      final revealBefore = state.irEffectiveRevealOffsetFor('b0');
      expect(revealBefore, 4);

      // 组词中输入拼音 'ni'（composing 覆盖 [4, 6)）
      ime.updateEditingValue(
        TextEditingValue(
          text: '$_kPad**bonild** ${kAtomChar}a\nb',
          selection: const TextSelection.collapsed(offset: 7), // pad + 6
          composing: const TextRange(start: 5, end: 7),
        ),
      );
      expect(state.hasComposing, isTrue);
      // 冻结期内不污染 L1，且揭示偏移保持冻结不切出展开集
      expect(state.docRevision, revBeforeComposing);
      expect((state.blocks[0] as TextBlock).content.text, 'bold ${kAtomChar}a\nb');
      final frozenReveal = state.irEffectiveRevealOffsetFor('b0');
      expect(frozenReveal, isNotNull);
      expect(
        state.irEffectiveRevealOffsetFor('b0', freeze: true),
        frozenReveal,
      );

      // 脏缓冲下只读导出会自动落盘同步并完整保留 atoms + softBreaks
      final exported = state.exportBlocks();
      final exp0 = (exported[0] as TextBlock).content;
      expect(exp0.text, 'bonild ${kAtomChar}a\nb');
      expect(exp0.marks.single.kind, MarkKind.strong);
      expect(exp0.atoms[7], emoji);
      expect(exp0.softBreaks, {9});

      // 继续预编辑改为 '你' 并通过切块触发自动 flush
      ime.updateEditingValue(
        TextEditingValue(
          text: '$_kPad**bo你ld** ${kAtomChar}a\nb',
          selection: const TextSelection.collapsed(offset: 6),
          composing: const TextRange(start: 5, end: 6),
        ),
      );
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'b1', offset: 1),
        ),
      );
      final flushed = (state.blocks[0] as TextBlock).content;
      expect(flushed.text, 'bo你ld ${kAtomChar}a\nb');
      expect(flushed.marks.single.kind, MarkKind.strong);
      expect(flushed.atoms[6], emoji, reason: 'U+FFFC 原子索引精确平移不丢失');
      expect(flushed.softBreaks, {8}, reason: 'softBreaks 精确平移不丢失');
    });

    test('SemanticEditorSession 绑定下 IR 编辑与 flush/undo/redo 全量保留未知属性', () {
      final source = SemanticNode(
        'doc',
        attrs: {'meta': 'keep'},
        content: [
          SemanticNode(
            'paragraph',
            attrs: {'paraMeta': 42},
            content: [
              SemanticNode(
                'text',
                text: '链接',
                attrs: {'textMeta': 't'},
                marks: [
                  SemanticMark('link', {
                    'href': '/doc',
                    'title': '语义标题',
                    'custom': true,
                  }),
                ],
              ),
            ],
          ),
        ],
      );
      final session = SemanticEditorSession(source);
      addTearDown(session.dispose);
      final editor = session.editor..mode = EditorMode.ir;
      final id = editor.blocks.single.id;

      final revBefore = editor.docRevision;
      editor.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: id, offset: 1)),
      );
      expect(editor.docRevision, revBefore);
      expect(
        editor.displayBlockFor(editor.blocks.single as TextBlock).content.text,
        '[链接](/doc)',
      );

      // composing 脏修改 + flushIrActiveBlock
      editor.imeReplace(
        id,
        2,
        2,
        '新',
        caretOffset: 3,
        composing: const TextRange(start: 2, end: 3),
      );
      expect(editor.docRevision, revBefore, reason: 'composing 期间不写语义树');
      editor.flushIrActiveBlock();
      expect(session.tree.content.single.textContent, '链新接');
      expect(session.tree.attrs, {'meta': 'keep'});
      expect(session.tree.content.single.attrs, {'paraMeta': 42});
      expect(
        session.tree.content.single.content.single.marks.single.attrs,
        {'href': '/doc', 'title': '语义标题', 'custom': true},
      );

      // undo / redo 完整还原
      editor.undo();
      expect(session.tree.toJson(), source.toJson());
      editor.redo();
      expect(session.tree.content.single.textContent, '链新接');
    });
  });

  group('IR Tab 一键跃过闭定界符与列表缩进隔离', () {
    test('jumpOutOfIrClosingDelimiter 精准跃过 strong / inlineCode / link / lineThrough 与嵌套闭符', () {
      final state = EditorState(
        blocks: [
          TextBlock(
            id: 'e_0',
            content: EditableTextContent(
              text: 'bold code link del a b c',
              marks: const [
                MarkSpan(start: 0, end: 4, kind: MarkKind.strong),
                MarkSpan(start: 5, end: 9, kind: MarkKind.inlineCode),
                MarkSpan(
                  start: 10,
                  end: 14,
                  kind: MarkKind.link,
                  attr: 'https://x.test',
                  isAutoLink: false,
                ),
                MarkSpan(start: 15, end: 18, kind: MarkKind.lineThrough),
                MarkSpan(start: 19, end: 24, kind: MarkKind.strong),
                MarkSpan(start: 21, end: 22, kind: MarkKind.em),
              ],
            ),
          ),
        ],
      )..mode = EditorMode.ir;
      addTearDown(state.dispose);

      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'e_0', offset: 1),
        ),
      );
      final src = state.displayBlockFor(state.blocks.single as TextBlock).content.text;
      expect(
        src,
        '**bold** `code` [link](https://x.test) ~~del~~ **a *b* c**',
      );
      final revBefore = state.docRevision;

      // 1. **bold|** -> **bold**|
      final boldEnd = src.indexOf('bold') + 4;
      state.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: 'e_0', offset: boldEnd)),
      );
      expect(state.jumpOutOfIrClosingDelimiter(), isTrue);
      expect(state.selection!.extent.offset, boldEnd + 2);

      // 2. `code|` -> `code`|
      final codeEnd = src.indexOf('code') + 4;
      state.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: 'e_0', offset: codeEnd)),
      );
      expect(state.jumpOutOfIrClosingDelimiter(), isTrue);
      expect(state.selection!.extent.offset, codeEnd + 1);

      // 3. [link|](https://x.test) -> [link](https://x.test)|
      final linkEnd = src.indexOf('link') + 4;
      state.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: 'e_0', offset: linkEnd)),
      );
      expect(state.jumpOutOfIrClosingDelimiter(), isTrue);
      expect(
        state.selection!.extent.offset,
        linkEnd + '](https://x.test)'.length,
      );

      // 4. ~~del|~~ -> ~~del~~|
      final delEnd = src.indexOf('del') + 3;
      state.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: 'e_0', offset: delEnd)),
      );
      expect(state.jumpOutOfIrClosingDelimiter(), isTrue);
      expect(state.selection!.extent.offset, delEnd + 2);

      // 5. 嵌套 **a *b|* c**：先跃内层 *，再移到外层内容尾跃外层 **
      final innerEnd = src.indexOf('*b*') + 2;
      state.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: 'e_0', offset: innerEnd)),
      );
      expect(state.jumpOutOfIrClosingDelimiter(), isTrue);
      expect(state.selection!.extent.offset, innerEnd + 1);

      // 6. 内容中部（非闭定界符前）返回 false
      state.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: 'e_0', offset: boldEnd - 2)),
      );
      expect(state.jumpOutOfIrClosingDelimiter(), isFalse);

      // 全程纯光标跃出不递增 docRevision、不产生 undo
      expect(state.docRevision, revBefore);
      expect(state.canUndo, isFalse);

      // WYSIWYG 模式下始终返回 false
      state.mode = EditorMode.wysiwyg;
      expect(state.jumpOutOfIrClosingDelimiter(), isFalse);
    });

    test('EditorKeyHandler 裸 Tab：普通段跃过闭定界符，列表项仍走缩进', () {
      const tabEvent = KeyDownEvent(
        physicalKey: PhysicalKeyboardKey.tab,
        logicalKey: LogicalKeyboardKey.tab,
        timeStamp: Duration(milliseconds: 10),
      );

      // 1. 普通段在 **bold|** 处按 Tab → 跃过 **，不缩进
      final pState = EditorState(
        blocks: [
          TextBlock(
            id: 'p0',
            content: EditableTextContent(
              text: 'bold',
              marks: const [MarkSpan(start: 0, end: 4, kind: MarkKind.strong)],
            ),
          ),
        ],
      )..mode = EditorMode.ir;
      addTearDown(pState.dispose);
      pState.updateSelection(
        const EditorSelection.collapsed(EditorPosition(blockId: 'p0', offset: 2)),
      );
      pState.updateSelection(
        const EditorSelection.collapsed(EditorPosition(blockId: 'p0', offset: 6)),
      );
      expect(
        handleEditorKeyEvent(pState, tabEvent, onEdited: () {}),
        KeyEventResult.handled,
      );
      expect(pState.selection!.extent.offset, 8);
      expect(pState.canUndo, isFalse);

      // 2. 列表项内按 Tab 仍走列表缩进（非跃闭符）
      final lState = EditorState(
        blocks: [
          TextBlock(
            id: 'l0',
            kind: TextBlockKind.listItem,
            content: EditableTextContent(text: '上项'),
          ),
          TextBlock(
            id: 'l1',
            kind: TextBlockKind.listItem,
            content: EditableTextContent(
              text: 'bold',
              marks: const [MarkSpan(start: 0, end: 4, kind: MarkKind.strong)],
            ),
          ),
        ],
      )..mode = EditorMode.ir;
      addTearDown(lState.dispose);
      lState.updateSelection(
        const EditorSelection.collapsed(EditorPosition(blockId: 'l1', offset: 2)),
      );
      lState.updateSelection(
        const EditorSelection.collapsed(EditorPosition(blockId: 'l1', offset: 6)),
      );
      expect(
        handleEditorKeyEvent(lState, tabEvent, onEdited: () {}),
        KeyEventResult.handled,
      );
      expect((lState.blocks[1] as TextBlock).depth, 1, reason: '列表项 Tab 保持缩进');
    });
  });

  group('EditorImeClient 在 IR 活跃块内的恒定源坐标与中文上屏', () {
    test('穿梭折叠/展开态 IME 文本恒定为源缓冲，中文 n→ni→你 上屏精准落位且 L1 同步折叠', () {
      final state = EditorState(
        blocks: [
          TextBlock(
            id: 'e_0',
            content: EditableTextContent(
              text: 'bold code end',
              marks: const [
                MarkSpan(start: 0, end: 4, kind: MarkKind.strong),
                MarkSpan(start: 5, end: 9, kind: MarkKind.inlineCode),
              ],
            ),
          ),
        ],
      )..mode = EditorMode.ir;
      addTearDown(state.dispose);

      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'e_0', offset: 2), // 源坐标 4: '**bo|ld** `code` end'
        ),
      );
      final ime = EditorImeClient(state: state);
      addTearDown(ime.detach);
      final src = state.displayBlockFor(state.blocks.single as TextBlock).content.text;
      expect(src, '**bold** `code` end');
      ime.debugAttachToBlock(
        'e_0',
        EditorImeClient.debugFormat(
          TextEditingValue(
            text: src,
            selection: const TextSelection.collapsed(offset: 4),
          ),
        ),
      );

      // 拼音 n → ni → 你 上屏在 '**bo|ld**' 内
      ime.updateEditingValue(
        TextEditingValue(
          text: '$_kPad**bonld** `code` end',
          selection: const TextSelection.collapsed(offset: 6),
          composing: const TextRange(start: 5, end: 6),
        ),
      );
      expect(state.hasComposing, isTrue);
      ime.updateEditingValue(
        TextEditingValue(
          text: '$_kPad**bonild** `code` end',
          selection: const TextSelection.collapsed(offset: 7),
          composing: const TextRange(start: 5, end: 7),
        ),
      );
      ime.updateEditingValue(
        TextEditingValue(
          text: '$_kPad**bo你ld** `code` end',
          selection: const TextSelection.collapsed(offset: 6),
          composing: TextRange.empty,
        ),
      );

      expect(state.hasComposing, isFalse);
      expect(
        state.displayBlockFor(state.blocks.single as TextBlock).content.text,
        '**bo你ld** `code` end',
      );
      final l1 = (state.blocks.single as TextBlock).content;
      expect(l1.text, 'bo你ld code end');
      expect(l1.marks, const [
        MarkSpan(start: 0, end: 5, kind: MarkKind.strong),
        MarkSpan(start: 6, end: 10, kind: MarkKind.inlineCode),
      ]);
      // IME 窗口中不得混入渲染层 NBSP codePad
      expect(ime.debugLastSent.text.contains('\u{00A0}'), isFalse);
    });
  });
}
