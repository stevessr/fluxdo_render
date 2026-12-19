/// 波次 1（E1 + E2）核心文档模型、行内折叠、状态机与历史栈回归测试。
library;

import 'dart:ui' show TextRange;

import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/editor.dart';
import 'package:fluxdo_render/fluxdo_render.dart'
    show
        EmojiRun,
        HorizontalRuleNode,
        ImageRun,
        LinkRun,
        LocalDateRun,
        StrongRun,
        TextRun;
import 'package:fluxdo_render/semantic_editor.dart';
import 'package:fluxdo_render/src/editor/model/inline_spin.dart';

class _RecordingIntentBinding
    implements
        EditorDocumentBinding,
        EditorDocumentIntentBinding,
        EditorDocumentHistoryBinding {
  bool reject = false;
  final List<EditorStructureIntent> intents = [];
  List<EditorBlock>? Function(
    EditorDocumentHistorySnapshot snapshot,
    Object operation,
  )? onRemap;

  @override
  Object prepare(Object? previousState, List<EditorBlock> blocks) {
    if (reject) {
      throw const EditorDocumentRejection('rejected', code: 'rejected');
    }
    return List<EditorBlock>.unmodifiable(blocks);
  }

  @override
  Object prepareWithIntent(
    Object? previousState,
    List<EditorBlock> blocks,
    EditorStructureIntent intent,
  ) {
    intents.add(intent);
    return prepare(previousState, blocks);
  }

  @override
  EditorDocumentHistorySnapshot remapHistory(
    EditorDocumentHistorySnapshot snapshot,
    Object operation,
  ) {
    final blocks = onRemap != null
        ? onRemap!(snapshot, operation)!
        : snapshot.blocks.where((b) => b.id != operation).toList();
    return EditorDocumentHistorySnapshot(
      blocks,
      List<EditorBlock>.unmodifiable(blocks),
    );
  }
}

void main() {
  group('P0-02: forgetTransientBlockInHistory 守恒至少一个 TextBlock', () {
    test('删除临时块后历史快照仅剩 IslandBlock 时自动补空 TextBlock，undo 不崩溃', () {
      final state = EditorState(
        blocks: [
          const IslandBlock(
            id: 'island_0',
            node: HorizontalRuleNode(id: 'hr_0'),
          ),
          TextBlock(
            id: 'transient_1',
            content: EditableTextContent(text: '上传中...'),
          ),
        ],
      );
      addTearDown(state.dispose);
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'transient_1', offset: 0),
        ),
      );

      // 正式内容替换临时块，历史栈中存入 [island_0, transient_1]
      state.replaceBlockRange(
        1,
        1,
        [
          TextBlock(
            id: 'real_1',
            content: EditableTextContent(text: '正文内容'),
          ),
        ],
        selection: const EditorSelection.collapsed(
          EditorPosition(blockId: 'real_1', offset: 4),
        ),
      );

      state.forgetTransientBlockInHistory('transient_1');
      expect(() => state.undo(), returnsNormally);
      expect(state.blocks.any((b) => b is TextBlock), isTrue);
      expect(state.blocks.first, isA<IslandBlock>());

      // 选区落到补出的 TextBlock 后可正常编辑
      final pad = state.blocks.whereType<TextBlock>().single;
      state.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: pad.id, offset: 0)),
      );
      state.insertText('继续写作');
      expect((state.textBlockById(pad.id))!.content.text, '继续写作');
    });
  });

  group('P1-01: MarkKindProperties.requiresAttr 穷尽推导与 pending marks 隔离', () {
    test('穷尽验证 requiresAttr 与全部 MarkKind 对应关系', () {
      final attrKinds = {
        for (final k in MarkKind.values)
          if (k.requiresAttr) k,
      };
      expect(
        attrKinds,
        {
          MarkKind.link,
          MarkKind.textColor,
          MarkKind.bgColor,
          MarkKind.size,
        },
      );
    });

    test('color/bgcolor/size 区间内开启 pending 加粗打字：不产 attr:null、不挖洞且序列化合法', () {
      // 1) [color=red]he|llo[/color]
      final colorState = EditorState(
        blocks: [
          TextBlock(
            id: 'c',
            content: EditableTextContent(
              text: 'hello',
              marks: const [
                MarkSpan(
                  start: 0,
                  end: 5,
                  kind: MarkKind.textColor,
                  attr: 'red',
                ),
              ],
            ),
          ),
        ],
      );
      addTearDown(colorState.dispose);
      colorState.updateSelection(
        const EditorSelection.collapsed(EditorPosition(blockId: 'c', offset: 2)),
      );
      expect(colorState.effectiveMarksAtCaret(), isEmpty);
      colorState.toggleMark(MarkKind.strong);
      expect(colorState.effectiveMarksAtCaret(), {MarkKind.strong});
      colorState.insertText('X');
      final colorContent = colorState.textBlockById('c')!.content;
      expect(colorContent.text, 'heXllo');
      expect(
        colorContent.marks.where((m) => m.kind.requiresAttr && m.attr == null),
        isEmpty,
      );
      expect(
        colorContent.marks.where((m) => m.kind == MarkKind.textColor),
        const [
          MarkSpan(start: 0, end: 6, kind: MarkKind.textColor, attr: 'red'),
        ],
      );
      expect(
        colorContent.marks.where((m) => m.kind == MarkKind.strong),
        const [MarkSpan(start: 2, end: 3, kind: MarkKind.strong)],
      );
      final colorMd = docToMarkdown(colorState.blocks);
      expect(colorMd, contains('[color=red]'));
      expect(colorMd, isNot(contains('null')));

      // 2) [bgcolor=#ff0]hello|[/bgcolor]
      final bgState = EditorState(
        blocks: [
          TextBlock(
            id: 'bg',
            content: EditableTextContent(
              text: 'hello',
              marks: const [
                MarkSpan(
                  start: 0,
                  end: 5,
                  kind: MarkKind.bgColor,
                  attr: '#ff0',
                ),
              ],
            ),
          ),
        ],
      );
      addTearDown(bgState.dispose);
      bgState.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'bg', offset: 5),
        ),
      );
      bgState.toggleMark(MarkKind.strong);
      bgState.insertText('Y');
      final bgContent = bgState.textBlockById('bg')!.content;
      expect(
        bgContent.marks.where((m) => m.kind.requiresAttr && m.attr == null),
        isEmpty,
      );
      expect(
        bgContent.marks.where((m) => m.kind == MarkKind.bgColor),
        const [
          MarkSpan(start: 0, end: 5, kind: MarkKind.bgColor, attr: '#ff0'),
        ],
      );
      expect(
        bgContent.marks.where((m) => m.kind == MarkKind.strong),
        const [MarkSpan(start: 5, end: 6, kind: MarkKind.strong)],
      );

      // 3) [size=150]a😀|b[/size]（含代理对）
      final sizeState = EditorState(
        blocks: [
          TextBlock(
            id: 'sz',
            content: EditableTextContent(
              text: 'a😀b',
              marks: const [
                MarkSpan(start: 0, end: 4, kind: MarkKind.size, attr: '150'),
              ],
            ),
          ),
        ],
      );
      addTearDown(sizeState.dispose);
      sizeState.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'sz', offset: 3),
        ),
      );
      sizeState.toggleMark(MarkKind.strong);
      sizeState.insertText('Z');
      final sizeContent = sizeState.textBlockById('sz')!.content;
      expect(sizeContent.text, 'a😀Zb');
      expect(
        sizeContent.marks.where((m) => m.kind == MarkKind.size),
        const [MarkSpan(start: 0, end: 5, kind: MarkKind.size, attr: '150')],
      );
      expect(
        sizeContent.marks.where((m) => m.kind == MarkKind.strong),
        const [MarkSpan(start: 3, end: 4, kind: MarkKind.strong)],
      );
      expect(docToMarkdown(sizeState.blocks), contains('[size=150]'));
    });
  });

  group('P1-02: replaceAtom / replaceAtomAt 原位保留外层 marks', () {
    test('被 link 与 spoilerInline 包裹的 ImageRun 与 LocalDateRun 替换后保留全部外层样式', () {
      const img1 = ImageRun(src: 'https://example.com/1.png', alt: '图1');
      const img2 = ImageRun(
        src: 'https://example.com/1.png',
        alt: '图1改',
        scale: 50,
      );
      const date1 =
          LocalDateRun(date: '2026-01-01', fallbackText: '2026-01-01');
      const date2 =
          LocalDateRun(date: '2026-12-31', fallbackText: '2026-12-31');
      final content = EditableTextContent(
        text: 'a$kAtomChar$kAtomChar\nb',
        marks: const [
          MarkSpan(
            start: 0,
            end: 3,
            kind: MarkKind.link,
            attr: 'https://example.com',
            isAutoLink: false,
          ),
          MarkSpan(start: 1, end: 3, kind: MarkKind.spoilerInline),
        ],
        atoms: const {1: img1, 2: date1},
        softBreaks: const {3},
      );

      final direct = content.replaceAtom(1, img2);
      expect(direct.atoms[1], img2);
      expect(direct.marks, content.marks);
      expect(direct.softBreaks, content.softBreaks);

      final state = EditorState(
        blocks: [TextBlock(id: 'b0', content: content)],
      );
      addTearDown(state.dispose);

      state.replaceAtomAt('b0', 1, img2, reselect: true);
      expect(state.selection, const EditorSelection(
        base: EditorPosition(blockId: 'b0', offset: 1),
        extent: EditorPosition(blockId: 'b0', offset: 2),
      ));
      state.replaceAtomAt('b0', 2, date2);
      final after = state.textBlockById('b0')!.content;
      expect(after.atoms[1], img2);
      expect(after.atoms[2], date2);
      expect(after.marks, content.marks);
      expect(after.softBreaks, const {3});

      state.undo();
      expect(state.textBlockById('b0')!.content.atoms[2], date1);
      expect(state.textBlockById('b0')!.content.marks, content.marks);
    });
  });

  group('P1-03: applyLinkInputRule 保留内外样式并拦截 inlineCode 定界符', () {
    test('保留锚文本内部样式与外层紧贴样式，并封口历史', () {
      // 前[粗体](https://example.com)后，外层整句有 em，锚文本「粗体」有 strong
      const text = '前[粗体](https://example.com)后';
      final state = EditorState(
        blocks: [
          TextBlock(
            id: 'b0',
            content: EditableTextContent(
              text: text,
              marks: [
                MarkSpan(start: 0, end: text.length, kind: MarkKind.em),
                const MarkSpan(start: 2, end: 4, kind: MarkKind.strong),
              ],
            ),
          ),
        ],
      );
      addTearDown(state.dispose);

      state.applyLinkInputRule(
        'b0',
        start: 1,
        end: text.length - 1,
        label: '粗体',
        href: 'https://example.com',
      );
      final content = state.textBlockById('b0')!.content;
      expect(content.text, '前粗体后');
      expect(
        content.marks,
        containsAll([
          const MarkSpan(start: 0, end: 4, kind: MarkKind.em),
          const MarkSpan(start: 1, end: 3, kind: MarkKind.strong),
          const MarkSpan(
            start: 1,
            end: 3,
            kind: MarkKind.link,
            attr: 'https://example.com',
            isAutoLink: false,
          ),
        ]),
      );
    });

    test('定界符落在 inlineCode 内时拒绝触发；锚文本内含 inlineCode 时正常触发', () {
      const blockedText = '[a](https://example.com)';
      final blocked = EditorState(
        blocks: [
          TextBlock(
            id: 'b0',
            content: EditableTextContent(
              text: blockedText,
              marks: const [
                MarkSpan(start: 0, end: 1, kind: MarkKind.inlineCode),
              ],
            ),
          ),
        ],
      );
      addTearDown(blocked.dispose);
      blocked.applyLinkInputRule(
        'b0',
        start: 0,
        end: blockedText.length,
        label: 'a',
        href: 'https://example.com',
      );
      expect(blocked.textBlockById('b0')!.content.text, blockedText);

      // 尾部 `](url)` 与 inlineCode 重叠也拒绝
      final blockedTail = EditorState(
        blocks: [
          TextBlock(
            id: 'b0',
            content: EditableTextContent(
              text: blockedText,
              marks: const [
                MarkSpan(start: 2, end: 5, kind: MarkKind.inlineCode),
              ],
            ),
          ),
        ],
      );
      addTearDown(blockedTail.dispose);
      blockedTail.applyLinkInputRule(
        'b0',
        start: 0,
        end: blockedText.length,
        label: 'a',
        href: 'https://example.com',
      );
      expect(blockedTail.textBlockById('b0')!.content.text, blockedText);

      // 仅 label 内部为 inlineCode：合法，保留 inlineCode 并加 link
      const okText = '[code](https://example.com)';
      final allowed = EditorState(
        blocks: [
          TextBlock(
            id: 'b0',
            content: EditableTextContent(
              text: okText,
              marks: const [
                MarkSpan(start: 1, end: 5, kind: MarkKind.inlineCode),
              ],
            ),
          ),
        ],
      );
      addTearDown(allowed.dispose);
      allowed.applyLinkInputRule(
        'b0',
        start: 0,
        end: okText.length,
        label: 'code',
        href: 'https://example.com',
      );
      final c = allowed.textBlockById('b0')!.content;
      expect(c.text, 'code');
      expect(
        c.marks,
        containsAll([
          const MarkSpan(start: 0, end: 4, kind: MarkKind.inlineCode),
          const MarkSpan(
            start: 0,
            end: 4,
            kind: MarkKind.link,
            attr: 'https://example.com',
            isAutoLink: false,
          ),
        ]),
      );
    });
  });

  group('P1-04: removeLink 展开 LinkRun 原子、折叠拆显式链与 removeMark 残段重算', () {
    const smile = EmojiRun(name: 'smile', url: 'https://example.com/smile.png');
    const linkAtom = LinkRun(
      href: 'https://example.com',
      children: [
        StrongRun(children: [TextRun('粗'), smile]),
      ],
    );

    test('拆 LinkRun 原子保留子 marks/atoms 与外层 spoilerInline，无孤儿 FFFC 且更新反向选区', () {
      final state = EditorState(
        blocks: [
          TextBlock(
            id: 'b0',
            content: EditableTextContent(
              text: '前$kAtomChar后',
              marks: const [
                MarkSpan(start: 0, end: 3, kind: MarkKind.spoilerInline),
              ],
              atoms: const {1: linkAtom},
            ),
          ),
        ],
      );
      addTearDown(state.dispose);
      // 反向整选原子 [2 -> 1]
      state.updateSelection(
        const EditorSelection(
          base: EditorPosition(blockId: 'b0', offset: 2),
          extent: EditorPosition(blockId: 'b0', offset: 1),
        ),
      );
      state.removeLink();

      final c = state.textBlockById('b0')!.content;
      expect(c.text, '前粗$kAtomChar后');
      expect(c.atoms, const {2: smile});
      expect(
        c.marks,
        containsAll([
          const MarkSpan(start: 1, end: 3, kind: MarkKind.strong),
          // 两侧与展开后的 spoilerInline 经构造器严格邻接合并回单段 [0, 4)
          const MarkSpan(start: 0, end: 4, kind: MarkKind.spoilerInline),
        ]),
      );
      expect(c.marks.where((m) => m.kind == MarkKind.link), isEmpty);
      // 选区覆盖完整展开范围 [1, 3) 且保持反向 (base=3, extent=1)
      expect(
        state.selection,
        const EditorSelection(
          base: EditorPosition(blockId: 'b0', offset: 3),
          extent: EditorPosition(blockId: 'b0', offset: 1),
        ),
      );
    });

    test('折叠光标在显式链接内整链移除、在裸自动链内不拆、紧邻 LinkRun 原子展开', () {
      const explicitUrl = 'https://example.com';
      final state = EditorState(
        blocks: [
          TextBlock(
            id: 'b0',
            content: EditableTextContent(
              text: '点击此处 $explicitUrl $kAtomChar',
              marks: [
                const MarkSpan(
                  start: 0,
                  end: 4,
                  kind: MarkKind.link,
                  attr: explicitUrl,
                  isAutoLink: false,
                ),
                MarkSpan(
                  start: 5,
                  end: 5 + explicitUrl.length,
                  kind: MarkKind.link,
                  attr: explicitUrl,
                  isAutoLink: true,
                ),
              ],
              atoms: {5 + explicitUrl.length + 1: linkAtom},
            ),
          ),
        ],
      );
      addTearDown(state.dispose);

      // 1) 折叠光标在显式链接中段 → 整链移除，光标保持原位
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'b0', offset: 2),
        ),
      );
      state.removeLink();
      expect(state.textBlockById('b0')!.content.linkRangeAt(2), isNull);
      expect(
        state.selection,
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'b0', offset: 2),
        ),
      );

      // 2) 折叠光标在裸自动链内 → 不拆
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'b0', offset: 10),
        ),
      );
      state.removeLink();
      expect(state.textBlockById('b0')!.content.linkRangeAt(10), isNotNull);

      // 3) 折叠光标紧邻 LinkRun 原子后 → 展开原子，光标落展开末尾
      final afterAtom = state.textBlockById('b0')!.content.length;
      state.updateSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: 'b0', offset: afterAtom),
        ),
      );
      state.removeLink();
      final finalContent = state.textBlockById('b0')!.content;
      expect(finalContent.atoms.values, const [smile]);
      expect(
        state.selection,
        EditorSelection.collapsed(
          EditorPosition(blockId: 'b0', offset: finalContent.length),
        ),
      );
    });

    test('removeMark 局部切割裸自动链接时刷新合法残段 attr 并自动褪链非法残段', () {
      const url = 'https://example.com/a/b';
      final c = EditableTextContent(
        text: url,
        marks: [
          MarkSpan(
            start: 0,
            end: url.length,
            kind: MarkKind.link,
            attr: url,
            isAutoLink: true,
          ),
        ],
      );
      // 去掉末尾 `/a/b` → 左侧残段 `https://example.com` 更新 attr
      final cutTail = c.removeMark(19, url.length, MarkKind.link);
      expect(cutTail.marks, const [
        MarkSpan(
          start: 0,
          end: 19,
          kind: MarkKind.link,
          attr: 'https://example.com',
          isAutoLink: true,
        ),
      ]);
      // 去掉开头 `https://example.com` → 右侧残段 `/a/b` 非法自动褪链
      final cutHead = c.removeMark(0, 19, MarkKind.link);
      expect(cutHead.marks, isEmpty);
    });
  });

  group('P1-05 + 修补#7: 构造器严格邻接合并、排序不变量与重叠隔离', () {
    test('splitBlock + backspace 合并对粗体/代码/剧透/显式链接合并为单段，序列化无双定界符', () {
      final state = EditorState(
        blocks: [
          TextBlock(
            id: 'b0',
            content: EditableTextContent(
              text: 'abcdef',
              marks: const [
                MarkSpan(start: 0, end: 6, kind: MarkKind.strong),
                MarkSpan(start: 0, end: 6, kind: MarkKind.spoilerInline),
                MarkSpan(
                  start: 0,
                  end: 6,
                  kind: MarkKind.link,
                  attr: 'https://example.com',
                  isAutoLink: false,
                ),
              ],
            ),
          ),
        ],
      );
      addTearDown(state.dispose);
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'b0', offset: 3),
        ),
      );
      state.splitBlock();
      expect(state.blocks.length, 2);
      state.backspace();
      expect(state.blocks.length, 1);

      final merged = (state.blocks.single as TextBlock).content;
      expect(merged.text, 'abcdef');
      expect(merged.marks.where((m) => m.kind == MarkKind.strong).length, 1);
      expect(
        merged.marks.where((m) => m.kind == MarkKind.spoilerInline).length,
        1,
      );
      expect(merged.linkRangeAt(1), (0, 6, 'https://example.com'));
      expect(merged.linkRangeAt(5), (0, 6, 'https://example.com'));
      final md = docToMarkdown(state.blocks);
      expect(md, isNot(contains('****')));

      // inlineCode 拼接也不产生 ``abc``def``
      final codeA = EditableTextContent(
        text: 'abc',
        marks: const [MarkSpan(start: 0, end: 3, kind: MarkKind.inlineCode)],
      );
      final codeB = EditableTextContent(
        text: 'def',
        marks: const [MarkSpan(start: 0, end: 3, kind: MarkKind.inlineCode)],
      );
      final codeMerged = codeA.concat(codeB);
      expect(codeMerged.marks, const [
        MarkSpan(start: 0, end: 6, kind: MarkKind.inlineCode),
      ]);
      expect(
        docToMarkdown([TextBlock(id: 'c0', content: codeMerged)]),
        '`abcdef`',
      );
    });

    test('夹杂异类 mark 时仍穿透合并，合并后重排维持 (start, end) 升序（修补#7）', () {
      final c = EditableTextContent(
        text: 'abcde',
        marks: const [
          MarkSpan(start: 0, end: 2, kind: MarkKind.strong),
          MarkSpan(start: 0, end: 3, kind: MarkKind.em),
          MarkSpan(start: 2, end: 5, kind: MarkKind.strong),
        ],
      );
      expect(c.marks, const [
        MarkSpan(start: 0, end: 3, kind: MarkKind.em),
        MarkSpan(start: 0, end: 5, kind: MarkKind.strong),
      ]);
      for (var i = 1; i < c.marks.length; i++) {
        final prev = c.marks[i - 1];
        final cur = c.marks[i];
        final ordered = prev.start < cur.start ||
            (prev.start == cur.start && prev.end <= cur.end);
        expect(ordered, isTrue);
      }
    });

    test('重叠/重复 span 不误合并（保护嵌套标签计数），自动裸链相邻不合并', () {
      final nested = EditableTextContent(
        text: 'abcd',
        marks: const [
          MarkSpan(start: 0, end: 4, kind: MarkKind.em),
          MarkSpan(start: 1, end: 3, kind: MarkKind.em),
        ],
      );
      expect(nested.marks.length, 2);

      final duplicate = EditableTextContent(
        text: 'ab',
        marks: const [
          MarkSpan(start: 0, end: 2, kind: MarkKind.em),
          MarkSpan(start: 0, end: 2, kind: MarkKind.em),
        ],
      );
      expect(duplicate.marks.length, 2);

      const url = 'https://a.co';
      final bare = EditableTextContent(
        text: '$url$url',
        marks: [
          MarkSpan(
            start: 0,
            end: url.length,
            kind: MarkKind.link,
            attr: url,
            isAutoLink: true,
          ),
          MarkSpan(
            start: url.length,
            end: url.length * 2,
            kind: MarkKind.link,
            attr: url,
            isAutoLink: true,
          ),
        ],
      );
      expect(bare.marks.length, 2);
    });

    test('SemanticEditorSession 下分块再合并（concat 严格邻接合并）与语义同步无冲突', () {
      final source = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode(
                'text',
                text: 'abcdef',
                marks: [SemanticMark('strong')],
              ),
            ],
          ),
        ],
      );
      final session = SemanticEditorSession(source);
      addTearDown(session.dispose);
      final editor = session.editor;
      final id = editor.blocks.single.id;
      editor.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: id, offset: 3)),
      );
      editor.splitBlock();
      editor.backspace();
      expect(
        const SemanticDocumentCodec().serialize(session.exportTree()),
        '**abcdef**',
      );
    });
  });

  group('P1-06: spinInlineMarks 局部可折回校验与阶段二守卫兜底', () {
    test('段首交错 strong(0,2)+em(1,3)，段尾输入 *x* 光标守卫时不撕毁前部格式', () {
      final content = EditableTextContent(
        text: 'abc *x*',
        marks: const [
          MarkSpan(start: 0, end: 2, kind: MarkKind.strong),
          MarkSpan(start: 1, end: 3, kind: MarkKind.em),
        ],
      );
      // 光标位于尾部 `*x*` 内，触发 guardAtCaret
      final spun = spinInlineMarks(content, caret: 5, guardAtCaret: true);
      expect(spun.content.text, 'abc *x*');
      expect(
        spun.content.marks,
        containsAll(const [
          MarkSpan(start: 0, end: 2, kind: MarkKind.strong),
          MarkSpan(start: 1, end: 3, kind: MarkKind.em),
        ]),
      );
    });

    test('段首孤立定界符紧贴 * + em(foo)，段尾输入 *x* 光标守卫时不撕毁前部 em', () {
      final content = EditableTextContent(
        text: '*foo *x*',
        marks: const [MarkSpan(start: 1, end: 4, kind: MarkKind.em)],
      );
      final spun = spinInlineMarks(content, caret: 6, guardAtCaret: true);
      expect(spun.content.text, '*foo *x*');
      expect(
        spun.content.marks,
        const [MarkSpan(start: 1, end: 4, kind: MarkKind.em)],
      );
    });

    test('正常跨层升格 * + em(1) + * → strong(1) 仍正常生效', () {
      final content = EditableTextContent(
        text: '*1*',
        marks: const [MarkSpan(start: 1, end: 2, kind: MarkKind.em)],
      );
      final spun = spinInlineMarks(content, caret: 3, guardAtCaret: true);
      expect(spun.content.text, '1');
      expect(
        spun.content.marks,
        const [MarkSpan(start: 0, end: 1, kind: MarkKind.strong)],
      );
    });

    test('spinInlineMarksWithCarets 同步映射多个偏移坐标', () {
      final content = EditableTextContent(text: 'a **bc** d');
      final res = spinInlineMarksWithCarets(
        content,
        carets: const [0, 4, 6, 10],
        guardAtCaret: false,
      );
      expect(res.content.text, 'a bc d');
      expect(res.carets, const [0, 2, 4, 6]);
    });
  });

  group('P1-07: IR 切 WYSIWYG 收口历史栈与 undo/redo 清态', () {
    test('IR 进入物化编辑后移出并切 WYSIWYG，undo/redo 无字面星号泄漏且清 lastEditPos', () {
      final state = EditorState(
        blocks: [
          TextBlock(
            id: 'b0',
            content: EditableTextContent(
              text: 'ab cd',
              marks: const [MarkSpan(start: 0, end: 2, kind: MarkKind.strong)],
            ),
          ),
        ],
      )..mode = EditorMode.ir;
      addTearDown(state.dispose);

      // 进入粗体源缓冲编辑：纯移光标不写 L1，插入文字才提交 L1 并保持源缓冲展开
      final revBefore = state.docRevision;
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'b0', offset: 1),
        ),
      );
      expect(state.textBlockById('b0')!.content.text, 'ab cd');
      expect(state.docRevision, revBefore);
      expect(
        state.displayBlockFor(state.textBlockById('b0')!).content.text,
        '**ab** cd',
      );
      // 在展开态插入文字：活跃源缓冲为 '**aXb** cd'，L1 实时同步为折叠态 'aXb cd'
      state.insertText('X');
      expect(
        state.displayBlockFor(state.textBlockById('b0')!).content.text,
        '**aXb** cd',
      );
      expect(state.textBlockById('b0')!.content.text, 'aXb cd');
      state.sealHistory();
      state.insertText('Y');
      expect(state.lastEditPos, isNotNull);

      // 移出并切回 WYSIWYG
      state.updateSelection(
        EditorSelection.collapsed(
          EditorPosition(
            blockId: 'b0',
            offset: state.displayBlockFor(state.textBlockById('b0')!).content.length,
          ),
        ),
      );
      state.mode = EditorMode.wysiwyg;

      // undo 与 redo 均无字面 **，全部是合法 MarkKind.strong
      state.undo();
      expect(state.lastEditPos, isNull);
      final afterUndo1 = state.textBlockById('b0')!.content;
      expect(afterUndo1.text, isNot(contains('**')));
      expect(afterUndo1.text, 'aXb cd');
      expect(
        afterUndo1.marks,
        const [MarkSpan(start: 0, end: 3, kind: MarkKind.strong)],
      );

      state.undo();
      final afterUndo2 = state.textBlockById('b0')!.content;
      expect(afterUndo2.text, 'ab cd');
      expect(
        afterUndo2.marks,
        const [MarkSpan(start: 0, end: 2, kind: MarkKind.strong)],
      );

      state.redo();
      expect(state.lastEditPos, isNull);
      final afterRedo = state.textBlockById('b0')!.content;
      expect(afterRedo.text, 'aXb cd');
      expect(
        afterRedo.marks,
        const [MarkSpan(start: 0, end: 3, kind: MarkKind.strong)],
      );
    });
  });

  group('P1-08: _pendingMarks 全生命周期与 effectiveMarksAtCaret 守卫', () {
    test('点加粗后 backspace / deleteForward / imeReplace 退格均清零 pending，不留炸弹', () {
      final state = EditorState.fromTexts(['abcd']);
      addTearDown(state.dispose);
      final id = state.blocks.single.id;

      // 1) backspace 清 pending
      state.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: id, offset: 2)),
      );
      state.toggleMark(MarkKind.strong);
      expect(state.effectiveMarksAtCaret(), {MarkKind.strong});
      state.backspace();
      expect(state.pendingMarks, isNull);
      expect(state.effectiveMarksAtCaret(), isEmpty);
      state.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: id, offset: 2)),
      );
      state.insertText('x');
      expect(state.textBlockById(id)!.content.marks, isEmpty);

      // 2) deleteForward 清 pending
      state.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: id, offset: 1)),
      );
      state.toggleMark(MarkKind.em);
      state.deleteForward();
      expect(state.pendingMarks, isNull);
      expect(state.effectiveMarksAtCaret(), isEmpty);

      // 3) imeReplace 纯删除清 pending
      state.toggleMark(MarkKind.strong);
      state.imeReplace(id, 0, 1, '', caretOffset: 0);
      expect(state.pendingMarks, isNull);
      expect(state.effectiveMarksAtCaret(), isEmpty);

      // 4) imeReplace 纯光标移动清 pending
      state.toggleMark(MarkKind.strong);
      state.imeReplace(id, 0, 0, '', caretOffset: 1);
      expect(state.pendingMarks, isNull);
      expect(state.effectiveMarksAtCaret(), isEmpty);
    });

    test('IME 分段上屏、直接回车确认原文、扩展上屏结束后均正确清零 pending', () {
      // 1) 分段上屏："nihao" -> 先上屏 "你" 留 "hao" composing -> 再上屏 "好"
      final s1 = EditorState.fromTexts(['']);
      addTearDown(s1.dispose);
      final id1 = s1.blocks.single.id;
      s1.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: id1, offset: 0)),
      );
      s1.toggleMark(MarkKind.strong);
      s1.imeReplace(
        id1,
        0,
        0,
        'nihao',
        caretOffset: 5,
        composing: const TextRange(start: 0, end: 5),
      );
      expect(s1.pendingMarks, {MarkKind.strong});
      // 先上屏前两字，保留后段 composing
      s1.imeReplace(
        id1,
        0,
        2,
        '你',
        caretOffset: 1,
        composing: const TextRange(start: 1, end: 4),
      );
      // 上屏第二段 "好"，结束 composing
      s1.imeReplace(
        id1,
        1,
        4,
        '好',
        caretOffset: 2,
        composing: TextRange.empty,
      );
      expect(s1.pendingMarks, isNull);
      expect(s1.textBlockById(id1)!.content.text, '你好');
      expect(
        s1.textBlockById(id1)!.content.marks,
        const [MarkSpan(start: 0, end: 2, kind: MarkKind.strong)],
      );
      // 回到 0 打字不会定时引爆
      s1.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: id1, offset: 0)),
      );
      s1.insertText('z');
      expect(
        s1.textBlockById(id1)!.content.marks,
        const [MarkSpan(start: 1, end: 3, kind: MarkKind.strong)],
      );

      // 2) 直接确认原文上屏（!isTextChange 且 composing 变空）
      final s2 = EditorState.fromTexts(['']);
      addTearDown(s2.dispose);
      final id2 = s2.blocks.single.id;
      s2.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: id2, offset: 0)),
      );
      s2.toggleMark(MarkKind.strong);
      s2.imeReplace(
        id2,
        0,
        0,
        'abc',
        caretOffset: 3,
        composing: const TextRange(start: 0, end: 3),
      );
      s2.imeReplace(id2, 3, 3, '', caretOffset: 3, composing: TextRange.empty);
      expect(s2.pendingMarks, isNull);

      // 3) 扩展上屏（"n" -> 替换 [0, 2) 为 "node"）
      final s3 = EditorState.fromTexts(['a']);
      addTearDown(s3.dispose);
      final id3 = s3.blocks.single.id;
      s3.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: id3, offset: 1)),
      );
      s3.toggleMark(MarkKind.strong);
      s3.imeReplace(
        id3,
        1,
        1,
        'n',
        caretOffset: 2,
        composing: const TextRange(start: 1, end: 2),
      );
      s3.imeReplace(
        id3,
        0,
        2,
        'node',
        caretOffset: 4,
        composing: TextRange.empty,
      );
      expect(s3.pendingMarks, isNull);
    });

    test('绑定门禁拒绝 imeReplace/insertText 时完整保留 pendingMarks 与锚点', () {
      final binding = _RecordingIntentBinding();
      final state = EditorState(
        blocks: [
          TextBlock(id: 'a', content: EditableTextContent(text: 'hi')),
        ],
        documentBinding: binding,
      );
      addTearDown(state.dispose);
      state.updateSelection(
        const EditorSelection.collapsed(EditorPosition(blockId: 'a', offset: 2)),
      );
      state.toggleMark(MarkKind.strong);
      binding.reject = true;
      expect(
        () => state.imeReplace('a', 2, 2, 'x', caretOffset: 3),
        throwsA(isA<EditorDocumentRejection>()),
      );
      expect(state.pendingMarks, {MarkKind.strong});
      expect(state.effectiveMarksAtCaret(), {MarkKind.strong});
      binding.reject = false;
      state.imeReplace('a', 2, 2, 'x', caretOffset: 3);
      expect(state.pendingMarks, isNull);
      expect(
        state.textBlockById('a')!.content.marks,
        const [MarkSpan(start: 2, end: 3, kind: MarkKind.strong)],
      );
    });
  });

  group('P1-16 + P0-12 底座: 折叠态折算 API、intent 折叠范围与 remapDocumentHistory', () {
    test('foldInlineMarksForExport 无 32 趟截断；toFoldedPosition/Selection/exportNormalizedSnapshot 精确折算', () {
      // 40 对 **a** 全部折叠（不受默认 32 趟限制）
      final many = List.filled(40, '**a**').join(' ');
      final foldedMany = foldInlineMarksForExport(
        EditableTextContent(text: many),
        carets: [many.length],
      );
      expect(foldedMany.content.marks.length, 40);
      expect(foldedMany.content.text, List.filled(40, 'a').join(' '));
      expect(foldedMany.carets.single, foldedMany.content.length);

      // IR 模式下单块/跨块/反向选区折算
      final state = EditorState(
        blocks: [
          TextBlock(id: 'b0', content: EditableTextContent(text: '**ab** cd')),
          TextBlock(id: 'b1', content: EditableTextContent(text: 'ef *gh*')),
        ],
      )..mode = EditorMode.ir;
      addTearDown(state.dispose);

      // 跨块反向选区：base 在 b1 的 'g' 后 (offset 5 -> folded 4)，extent 在 b0 的 'b' 前 (offset 3 -> folded 1)
      const liveSel = EditorSelection(
        base: EditorPosition(blockId: 'b1', offset: 5),
        extent: EditorPosition(blockId: 'b0', offset: 3),
      );
      state.updateSelection(liveSel);
      final foldedSel = state.toFoldedSelection(liveSel);
      expect(
        foldedSel,
        const EditorSelection(
          base: EditorPosition(blockId: 'b1', offset: 4),
          extent: EditorPosition(blockId: 'b0', offset: 1),
        ),
      );
      final snap = state.exportNormalizedSnapshot();
      expect((snap.blocks[0] as TextBlock).content.text, 'ab cd');
      expect((snap.blocks[1] as TextBlock).content.text, 'ef gh');
      expect(snap.selection, foldedSel);

      // WYSIWYG 模式原样透传
      final wysiwyg = EditorState(
        blocks: [
          TextBlock(id: 'w0', content: EditableTextContent(text: '**ab**')),
        ],
      );
      addTearDown(wysiwyg.dispose);
      const pos = EditorPosition(blockId: 'w0', offset: 4);
      expect(wysiwyg.toFoldedPosition(pos), pos);
    });

    test('_commit 传给 prepareWithIntent 的 intent 范围为折叠态坐标', () {
      final binding = _RecordingIntentBinding();
      final state = EditorState(
        blocks: [
          TextBlock(
            id: 'b0',
            content: EditableTextContent(
              text: 'ab cd',
              marks: const [MarkSpan(start: 0, end: 2, kind: MarkKind.strong)],
            ),
          ),
        ],
        documentBinding: binding,
      )..mode = EditorMode.ir;
      addTearDown(state.dispose);

      // 进入粗体活跃源缓冲：displayBlock 为 '**ab** cd'，L1 保持 'ab cd'，光标落在源偏移 3（对应 folded 1）
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'b0', offset: 1),
        ),
      );
      expect(state.textBlockById('b0')!.content.text, 'ab cd');
      expect(
        state.displayBlockFor(state.textBlockById('b0')!).content.text,
        '**ab** cd',
      );
      expect(state.selection!.extent.offset, 3);
      binding.intents.clear();

      state.insertText('X');
      final insertIntent =
          binding.intents.lastWhere((e) => e.command == 'insertText');
      expect(insertIntent.startBlockId, 'b0');
      expect(insertIntent.startOffset, 1);
      expect(insertIntent.endBlockId, 'b0');
      expect(insertIntent.endOffset, 1);
    });

    test('remapDocumentHistory: IR 折算、UTF-16 代理对不拆断、删块避开 IslandBlock 且推进 idCounter', () {
      expect(snapToValidUtf16Offset('a😀b', 2), 1); // 落在高/低代理之间回退到 1
      expect(snapToValidUtf16Offset('a😀b', 3), 3); // 合法边界不变

      final binding = _RecordingIntentBinding();
      final state = EditorState(
        blocks: [
          TextBlock(id: 'e_0', content: EditableTextContent(text: '**a**😀')),
          const IslandBlock(
            id: 'island_1',
            node: HorizontalRuleNode(id: 'hr_1'),
          ),
          TextBlock(id: 'transient_2', content: EditableTextContent(text: '占位')),
        ],
        documentBinding: binding,
      )..mode = EditorMode.ir;
      addTearDown(state.dispose);

      // 1) 光标在 IR 物化态块内且目标映射后落位在代理对中间：折算 + 代理对对齐
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'e_0', offset: 6), // '**a**' (5) + 高代理半位 (1)
        ),
      );
      binding.onRemap = (snapshot, op) => [
            // 此时 snapshot.blocks 已经过 IR 折叠：e_0 文本为 'a😀' (len 3)
            ...snapshot.blocks,
            TextBlock(id: 'e_50', content: EditableTextContent(text: '新块')),
          ];
      state.remapDocumentHistory('noop');
      expect(state.selection!.extent.blockId, 'e_0');
      // 折叠态坐标折算为 offset 2（落于 'a😀' 的高/低代理中间）→ 对齐回 1；
      // 重映射后重派生活跃源缓冲 '**a**😀'，源坐标同步对齐到 😀 前（offset 5）。
      expect(state.toFoldedPosition(state.selection!.extent).offset, 1);
      expect(state.selection!.extent.offset, 5);
      // idCounter 已推进超过 e_50
      expect(state.nextBlockId(), 'e_51');

      // 2) 光标在 transient_2，删掉 transient_2 后原位相邻为 IslandBlock → 向前落到 e_0 尾部而非 IslandBlock
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'transient_2', offset: 1),
        ),
      );
      binding.onRemap = (snapshot, op) =>
          snapshot.blocks.where((b) => b.id != 'transient_2' && b.id != 'e_50').toList();
      state.remapDocumentHistory('remove_transient');
      expect(state.selection!.extent.blockId, 'e_0');
      expect(
        state.toFoldedPosition(state.selection!.extent).offset,
        state.textBlockById('e_0')!.content.length,
      );
      expect(
        state.selection!.extent.offset,
        state.displayBlockFor(state.textBlockById('e_0')!).content.length,
      );
    });
  });

  group('P2-03: 裸自动链接协议不重拼与非法形态自动褪链', () {
    test('无协议裸链改为带协议 URL 不重复拼接 http:// 或 mailto:', () {
      final web = EditableTextContent(
        text: 'example.com',
        marks: const [
          MarkSpan(
            start: 0,
            end: 11,
            kind: MarkKind.link,
            attr: 'http://example.com',
            isAutoLink: true,
          ),
        ],
      );
      final withHttps = web.replace(0, 11, 'https://example.com');
      expect(withHttps.marks.single.attr, 'https://example.com');

      final mail = EditableTextContent(
        text: 'user@example.com',
        marks: const [
          MarkSpan(
            start: 0,
            end: 16,
            kind: MarkKind.link,
            attr: 'mailto:user@example.com',
            isAutoLink: true,
          ),
        ],
      );
      final withMailto = mail.replace(0, 16, 'mailto:admin@example.com');
      expect(withMailto.marks.single.attr, 'mailto:admin@example.com');
    });

    test('裸自动链插入空格、删空主机或替换为普通词后自动褪链且无两侧残片', () {
      const url = 'https://example.com/path';
      final bare = EditableTextContent(
        text: url,
        marks: [
          MarkSpan(
            start: 0,
            end: url.length,
            kind: MarkKind.link,
            attr: url,
            isAutoLink: true,
          ),
        ],
      );
      // 1) 中间插空格 → 褪链
      expect(bare.insert(12, ' ').marks, isEmpty);
      // 2) 中段替换为空格 → replace 清除整段（不留残片）
      expect(bare.replace(10, 14, ' ').marks, isEmpty);
      // 3) 整段替换为普通词 → 褪链
      expect(bare.replace(0, url.length, 'hello').marks, isEmpty);
      // 4) 删光主机仅剩 https:// → 褪链
      expect(bare.delete(8, url.length).marks, isEmpty);

      // 合法含反斜杠路径在链接内部编辑时仍保持自动同步
      final withBackslash = bare.insert(url.length - 1, r'\tail');
      expect(withBackslash.marks.single.attr, contains(r'%5Ctail'));

      // 自定义文案链接不受褪链规则影响
      final custom = EditableTextContent(
        text: '点我',
        marks: const [
          MarkSpan(
            start: 0,
            end: 2,
            kind: MarkKind.link,
            attr: 'https://example.com',
            isAutoLink: false,
          ),
        ],
      );
      expect(custom.insert(1, ' ').marks.single.attr, 'https://example.com');
    });
  });

  group('P2-04① + P3-01③: CRLF/裸哨兵归一与 composing 越界 clamp', () {
    test('sanitizeText、insertText、imeReplace、replaceCrossBlockSelection 统一归一并修正偏移', () {
      const clean = 'plain\ntext';
      expect(identical(EditableTextContent.sanitizeText(clean), clean), isTrue);
      expect(
        EditableTextContent.sanitizeText('a\r\nb\rc${kAtomChar}d'),
        'a\nb\ncd',
      );

      final s1 = EditorState.fromTexts(['']);
      addTearDown(s1.dispose);
      final id1 = s1.blocks.single.id;
      s1.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: id1, offset: 0)),
      );
      s1.insertText('line1\r\nline2\rline3');
      expect(s1.textBlockById(id1)!.content.text, 'line1\nline2\nline3');

      final s2 = EditorState.fromTexts(['xy']);
      addTearDown(s2.dispose);
      final id2 = s2.blocks.single.id;
      s2.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: id2, offset: 1)),
      );
      // 在 offset=1 插入 'a\r\nb'（原长 4 -> 清洗后 'a\nb' 长 3），caret 5 -> 4，composing [1,5) -> [1,4)
      s2.imeReplace(
        id2,
        1,
        1,
        'a\r\nb',
        caretOffset: 5,
        composing: const TextRange(start: 1, end: 5),
      );
      expect(s2.textBlockById(id2)!.content.text, 'xa\nby');
      expect(s2.selection!.extent.offset, 4);
      expect(s2.composing, const TextRange(start: 1, end: 4));

      // 跨块替换同样归一并修正相对偏移
      final s3 = EditorState.fromTexts(['hello', 'world']);
      addTearDown(s3.dispose);
      s3.updateSelection(
        EditorSelection(
          base: EditorPosition(blockId: s3.blocks[0].id, offset: 2),
          extent: EditorPosition(blockId: s3.blocks[1].id, offset: 3),
        ),
      );
      final replaced = s3.replaceCrossBlockSelection(
        'A\r\nB',
        caretOffset: 4,
        composing: const TextRange(start: 0, end: 4),
      );
      expect(replaced, isTrue);
      expect((s3.blocks.single as TextBlock).content.text, 'heA\nBld');
      expect(s3.selection!.extent.offset, 5);
      expect(s3.composing, const TextRange(start: 2, end: 5));
    });

    test('_commit、imeReplace(!isTextChange) 与 updateComposing 对越界 composing 执行 clamp', () {
      final state = EditorState.fromTexts(['abc']);
      addTearDown(state.dispose);
      final id = state.blocks.single.id;
      state.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: id, offset: 3)),
      );

      // 1) updateComposing 越界 clamp
      state.updateComposing(const TextRange(start: 1, end: 99));
      expect(state.composing, const TextRange(start: 1, end: 3));
      // 起点也越界 → 归一为空
      state.updateComposing(const TextRange(start: 10, end: 20));
      expect(state.composing, TextRange.empty);

      // 2) imeReplace 提交路径越界 clamp
      state.imeReplace(
        id,
        1,
        3,
        'z',
        caretOffset: 2,
        composing: const TextRange(start: 0, end: 50),
      );
      expect(state.textBlockById(id)!.content.text, 'az');
      expect(state.composing, const TextRange(start: 0, end: 2));

      // 3) imeReplace !isTextChange 路径越界 clamp
      state.imeReplace(
        id,
        0,
        0,
        '',
        caretOffset: 1,
        composing: const TextRange(start: 1, end: 50),
      );
      expect(state.composing, const TextRange(start: 1, end: 2));
    });
  });
}
