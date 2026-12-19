import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/src/editor/model/editable_text_content.dart';
import 'package:fluxdo_render/src/editor/model/editor_state.dart';
import 'package:fluxdo_render/src/editor/semantic_editor/document_codec.dart';
import 'package:fluxdo_render/src/editor/semantic_editor/semantic_editor.dart';
import 'package:fluxdo_render/src/node/node.dart';

SemanticNode _p(String text) =>
    SemanticNode('paragraph', content: [SemanticNode('text', text: text)]);

SemanticNode _footnoteEntry(int id, String text, {String? label}) =>
    SemanticNode(
      'footnote',
      attrs: {'id': id, 'label': ?label},
      content: [_p(text)],
    );

SemanticNode _footnoteRef(int id, {String? label}) =>
    SemanticNode('footnote_ref', attrs: {'id': id, 'label': ?label});

void main() {
  const codec = SemanticDocumentCodec();

  group('isSafeSemanticUrl 统一安全校验', () {
    test('放行合法协议与相对路径，拦截空白、控制字符及危险协议', () {
      for (final safe in [
        'https://linux.do/t/1',
        'http://example.com/a?b=1#c',
        'mailto:test@example.com',
        'upload://abc123.png',
        '/t/topic/1',
        '/中文路径',
        '../img/a.png',
        '#section',
      ]) {
        expect(isSafeSemanticUrl(safe), isTrue, reason: '应放行链接 $safe');
      }

      for (final unsafe in [
        '',
        ' ',
        ' https://example.com',
        'https://example.com ',
        'https://example.com/a b',
        'https://example.com/a\tb',
        'https://example.com/a\nb',
        'https://example.com/\x00',
        'javascript:alert(1)',
        'JAVASCRIPT:void(0)',
        'vbscript:msgbox(1)',
        'data:text/html,<script>',
        'blob:https://example.com/1',
        'file:///etc/passwd',
      ]) {
        expect(isSafeSemanticUrl(unsafe), isFalse, reason: '应拦截链接 $unsafe');
      }

      expect(isSafeSemanticUrl('', allowEmpty: true), isTrue);
      expect(
        isSafeSemanticUrl(
          'mailto:test@example.com',
          allowedSchemes: defaultSafeMediaSchemes,
          requireValidUri: true,
        ),
        isFalse,
      );
      expect(
        isSafeSemanticUrl(
          'upload://abc123.png',
          allowedSchemes: defaultSafeMediaSchemes,
          requireValidUri: true,
        ),
        isTrue,
      );
      expect(
        isSafeSemanticUrl(
          'http://[::1',
          allowedSchemes: defaultSafeMediaSchemes,
          requireValidUri: true,
        ),
        isFalse,
      );
    });
  });

  group('DetailsFrame 空标题与非法换行防护', () {
    test('清空已有 details 标题生成空 summary 且可正常导出与撤销', () {
      final source = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'details',
            content: [
              SemanticNode(
                'summary',
                content: [SemanticNode('text', text: '原标题')],
              ),
              _p('正文'),
            ],
          ),
        ],
      );
      final session = SemanticEditorSession(source);
      addTearDown(session.dispose);

      final block = session.editor.blocks.single as TextBlock;
      final frame = block.containers.single as DetailsFrame;
      session.editor.updateContainerFrame(
        frame.groupId,
        DetailsFrame(groupId: frame.groupId, summary: '', open: frame.open),
      );

      final details = session.tree.content.single;
      expect(details.type, 'details');
      expect(details.content.first.type, 'summary');
      expect(details.content.first.content, isEmpty);
      expect(codec.serialize(session.tree), '[details]\n正文\n\n[/details]');

      session.editor.undo();
      expect(session.tree, same(source));
    });

    test('新建空标题 details 包裹段落生成空 summary 并过 Schema', () {
      final source = SemanticNode('doc', content: [_p('内容')]);
      final session = SemanticEditorSession(source);
      addTearDown(session.dispose);

      final id = session.editor.blocks.single.id;
      session.editor.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: id, offset: 0)),
      );
      session.editor.wrapInContainer(
        DetailsFrame(groupId: nextFrameGroupId(), summary: ''),
      );

      final details = session.tree.content.single;
      expect(details.content.first.type, 'summary');
      expect(details.content.first.content, isEmpty);
      expect(codec.serialize(session.tree), '[details]\n内容\n\n[/details]');

      session.editor.undo();
      expect(session.tree, same(source));
    });

    test('DetailsFrame 标题含换行在提交前原子拒绝且不污染树', () {
      final source = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'details',
            content: [
              SemanticNode(
                'summary',
                content: [SemanticNode('text', text: '摘要')],
              ),
              _p('正文'),
            ],
          ),
        ],
      );
      final session = SemanticEditorSession(source);
      addTearDown(session.dispose);

      final block = session.editor.blocks.single as TextBlock;
      final frame = block.containers.single as DetailsFrame;
      for (final badTitle in ['第一行\n第二行', '第一行\r第二行']) {
        expect(
          () => session.editor.updateContainerFrame(
            frame.groupId,
            DetailsFrame(groupId: frame.groupId, summary: badTitle),
          ),
          throwsA(isA<EditorDocumentRejection>()),
        );
      }
      expect(session.tree, same(source));
      expect(session.editor.canUndo, isFalse);
    });
  });

  group('编辑态 URL 与差量 Schema 提交前拒编', () {
    test('链接施加非法或含空格 URL 在提交前原子拒绝', () {
      final source = SemanticNode('doc', content: [_p('点击这里')]);
      final session = SemanticEditorSession(source);
      addTearDown(session.dispose);

      final id = session.editor.blocks.single.id;
      session.editor.updateSelection(
        EditorSelection(
          base: EditorPosition(blockId: id, offset: 0),
          extent: EditorPosition(blockId: id, offset: 4),
        ),
      );
      for (final badUrl in [
        'https://example.com/a b',
        ' https://example.com',
        'javascript:alert(1)',
        'vbscript:x',
        'data:text/html,hi',
        'blob:https://example.com/1',
      ]) {
        expect(
          () => session.editor.applyLink(badUrl),
          throwsA(isA<EditorDocumentRejection>()),
        );
      }
      expect(session.tree, same(source));
      expect(session.editor.canUndo, isFalse);
    });

    test('媒体 URL 含空格或危险协议在编辑与片段插入时原子拒绝', () {
      final source = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode('image', attrs: {'src': 'https://example.com/a.png'}),
            ],
          ),
          SemanticNode('video', attrs: {'src': 'https://example.com/v.mp4'}),
        ],
      );
      final session = SemanticEditorSession(source);
      addTearDown(session.dispose);

      final textId = session.editor.blocks.first.id;
      final videoId = session.editor.blocks.last.id;
      for (final badUrl in [
        'https://example.com/a b.png',
        ' https://example.com/a.png',
        'mailto:user@example.com',
        'javascript:alert(1)',
        'data:image/png;base64,a',
      ]) {
        expect(
          () => session.editor.replaceAtomAt(textId, 0, ImageRun(src: badUrl)),
          throwsA(isA<EditorDocumentRejection>()),
        );
        expect(
          () => session.editor.updateIslandNode(
            videoId,
            VideoNode(id: videoId, src: badUrl),
          ),
          throwsA(isA<EditorDocumentRejection>()),
        );
      }

      // 片段插入含不安全链接也在提交前拒绝
      expect(
        () => session.insertFragmentAtBlock(
          0,
          SemanticNode(
            'doc',
            content: [
              SemanticNode(
                'paragraph',
                content: [
                  SemanticNode(
                    'text',
                    text: '坏链接',
                    marks: [
                      SemanticMark('link', {'href': 'https://example.com/a b'}),
                    ],
                  ),
                ],
              ),
            ],
          ),
        ),
        throwsA(isA<SemanticEditorUnsupported>()),
      );
      expect(session.tree, same(source));
      expect(session.editor.canUndo, isFalse);
    });

    test('local_date 控制字符、code_block.params 换行与 callout.title 换行提交前拒绝', () {
      final source = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode('local_date', attrs: {'date': '2026-05-01'}),
            ],
          ),
          SemanticNode(
            'code_block',
            attrs: {'params': 'dart'},
            content: [SemanticNode('text', text: 'void main() {}')],
          ),
          SemanticNode(
            'callout',
            attrs: {'typeRaw': 'note', 'title': '提示'},
            content: [_p('说明')],
          ),
        ],
      );
      final session = SemanticEditorSession(source);
      addTearDown(session.dispose);

      final dateBlockId = session.editor.blocks[0].id;
      final codeBlockId = session.editor.blocks[1].id;
      final calloutBlock = session.editor.blocks[2] as TextBlock;
      final calloutFrame = calloutBlock.containers.single as CalloutFrame;

      for (final badDate in [
        const LocalDateRun(date: '2026-05-01"x', fallbackText: '2026-05-01'),
        const LocalDateRun(
          date: '2026-05-01',
          timezone: 'Asia/Shanghai]',
          fallbackText: '2026-05-01',
        ),
        const LocalDateRun(
          date: '2026-05-01',
          format: 'LLL\n2',
          fallbackText: '2026-05-01',
        ),
        const LocalDateRun(
          date: '2026-05-01',
          timezones: ['UTC', 'Asia/[Bad]'],
          fallbackText: '2026-05-01',
        ),
      ]) {
        expect(
          () => session.editor.replaceAtomAt(dateBlockId, 0, badDate),
          throwsA(isA<EditorDocumentRejection>()),
        );
      }

      expect(
        () => session.editor.updateIslandNode(
          codeBlockId,
          CodeBlockNode(
            id: codeBlockId,
            code: 'void main() {}',
            language: 'dart\ninjected',
          ),
        ),
        throwsA(isA<EditorDocumentRejection>()),
      );

      expect(
        () => session.editor.updateContainerFrame(
          calloutFrame.groupId,
          CalloutFrame(
            groupId: calloutFrame.groupId,
            kind: calloutFrame.kind,
            typeRaw: calloutFrame.typeRaw,
            title: '第一行\n第二行',
          ),
        ),
        throwsA(isA<EditorDocumentRejection>()),
      );

      expect(session.tree, same(source));
      expect(session.editor.canUndo, isFalse);

      // 声明的 callout.separated 与 code_block.emptyLine 布尔字段合法通过
      final extendedDoc = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'callout',
            attrs: {'typeRaw': 'note', 'separated': true},
            content: [_p('正文')],
          ),
          SemanticNode(
            'code_block',
            attrs: {'params': 'dart', 'emptyLine': true},
            content: const [],
          ),
        ],
      );
      expect(() => SemanticSchema().check(extendedDoc), returnsNormally);
    });

    test('差量校验跳过未改动的旧不透明子树，且仍拦截新变更中的非法结构', () {
      final opaque = SemanticNode('legacy_plugin', attrs: {'raw': 1});
      final legacySummary = SemanticNode(
        'summary',
        content: [
          SemanticNode(
            'text',
            text: '旧摘要',
            marks: [
              SemanticMark('link', {'href': 'https://example.com'}),
            ],
          ),
        ],
      );
      final source = SemanticNode(
        'doc',
        content: [
          SemanticNode('details', content: [legacySummary, _p('旧正文')]),
          SemanticNode('quote', content: [opaque, _p('引用正文')]),
        ],
      );
      final session = SemanticEditorSession(source);
      addTearDown(session.dispose);

      // 编辑引用中的段落：旧 opaque 节点与旧 summary 保持 identical，不被误拒
      final quoteParaId = session.editor.blocks[2].id;
      session.editor.imeReplace(quoteParaId, 0, 4, '新引用', caretOffset: 3);
      expect(session.tree.content[1].content[0], same(opaque));
      expect(session.tree.content[0].content[0], same(legacySummary));
      expect(session.tree.content[1].content[1].textContent, '新引用');

      // 但在新变更中施加危险链接仍必须被拦截
      session.editor.updateSelection(
        EditorSelection(
          base: EditorPosition(blockId: quoteParaId, offset: 0),
          extent: EditorPosition(blockId: quoteParaId, offset: 3),
        ),
      );
      expect(
        () => session.editor.applyLink('javascript:alert(1)'),
        throwsA(isA<EditorDocumentRejection>()),
      );
      expect(session.tree.content[1].content[1].textContent, '新引用');
    });

    test('给带 strong 的原子追加排名更靠前的 em 后保持 schema markOrder 并可正常导出', () {
      final source = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode(
                'emoji',
                attrs: {'name': 'smile', 'url': '/smile.png'},
                marks: [SemanticMark('strong')],
              ),
            ],
          ),
        ],
      );
      final session = SemanticEditorSession(source);
      addTearDown(session.dispose);

      final id = session.editor.blocks.single.id;
      session.editor.updateSelection(
        EditorSelection(
          base: EditorPosition(blockId: id, offset: 0),
          extent: EditorPosition(blockId: id, offset: 1),
        ),
      );
      session.editor.toggleMark(MarkKind.em);

      final emoji = session.tree.content.single.content.single;
      expect(emoji.marks.map((m) => m.type).toList(), ['em', 'strong']);
      expect(session.editor.exportMarkdown(), '***:smile:***');
    });
  });

  group('脚注原子联动清理与 strictFootnotes 契约', () {
    test('backspace 删除唯一脚注引用同步移除脚注块，单步 undo/redo 完整恢复', () {
      final source = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode('text', text: '正文'),
              _footnoteRef(0),
            ],
          ),
          SemanticNode('footnote_block', content: [_footnoteEntry(0, '注释一')]),
        ],
      );
      final session = SemanticEditorSession(source);
      addTearDown(session.dispose);

      var sessionNotifications = 0;
      session.addListener(() => sessionNotifications++);

      final textId = session.editor.blocks.first.id;
      session.editor.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: textId, offset: 3)),
      );
      sessionNotifications = 0;

      session.editor.backspace();

      // 仅通知一次且状态已收敛：正文引用与底部脚注块均已清除
      expect(sessionNotifications, 1);
      expect(session.tree.content, hasLength(1));
      expect(session.tree.content.single.textContent, '正文');
      expect(session.editor.blocks, hasLength(1));
      expect(session.editor.exportMarkdown(), '正文');

      // 单步 undo 同时恢复正文引用与底部脚注块
      session.editor.undo();
      expect(session.tree, same(source));
      expect(session.editor.blocks, hasLength(2));
      expect(
        (session.editor.blocks.last as IslandBlock).node,
        isA<FootnotesSectionNode>(),
      );
      expect(session.editor.exportMarkdown(), '正文^[注释一]');

      // 单步 redo 再次同步删除
      session.editor.redo();
      expect(session.tree.content, hasLength(1));
      expect(session.editor.blocks, hasLength(1));
      expect(session.editor.exportMarkdown(), '正文');
    });

    test('选区覆盖输入（多 commit 原子事务）删除引用后仍同步清理并单步 undo', () {
      final source = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode('text', text: '甲'),
              _footnoteRef(0),
              SemanticNode('text', text: '乙'),
            ],
          ),
          SemanticNode('footnote_block', content: [_footnoteEntry(0, '注释一')]),
        ],
      );
      final session = SemanticEditorSession(source);
      addTearDown(session.dispose);

      final textId = session.editor.blocks.first.id;
      session.editor.updateSelection(
        EditorSelection(
          base: EditorPosition(blockId: textId, offset: 1),
          extent: EditorPosition(blockId: textId, offset: 2),
        ),
      );
      session.editor.insertText('改');

      expect(session.tree.content, hasLength(1));
      expect(session.tree.content.single.textContent, '甲改乙');
      expect(session.editor.blocks, hasLength(1));

      session.editor.undo();
      expect(session.tree, same(source));
      expect(session.editor.blocks, hasLength(2));
    });

    test('多脚注仅删失引条目并复用原岛 id；多处引用删一处时保留定义', () {
      final source = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode('text', text: '甲'),
              _footnoteRef(0),
              SemanticNode('text', text: '乙'),
              _footnoteRef(0),
              SemanticNode('text', text: '丙'),
              _footnoteRef(1),
            ],
          ),
          SemanticNode(
            'footnote_block',
            content: [_footnoteEntry(0, '注释一'), _footnoteEntry(1, '注释二')],
          ),
        ],
      );
      final session = SemanticEditorSession(source);
      addTearDown(session.dispose);

      final textId = session.editor.blocks.first.id;
      final footnoteIslandId = session.editor.blocks.last.id;

      // 删掉 id=0 的第一处引用：仍有第二处引用，注释一必须保留
      session.editor.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: textId, offset: 2)),
      );
      session.editor.backspace();
      expect(session.tree.content.last.type, 'footnote_block');
      expect(session.tree.content.last.content, hasLength(2));
      expect(session.editor.blocks.last.id, footnoteIslandId);

      // 删掉 id=1 的唯一引用：仅移除注释二，复用原脚注岛 id
      final textAfterFirst = (session.editor.blocks.first as TextBlock).content;
      session.editor.updateSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: textId, offset: textAfterFirst.length),
        ),
      );
      session.editor.backspace();
      expect(session.tree.content.last.type, 'footnote_block');
      expect(session.tree.content.last.content, hasLength(1));
      expect(session.tree.content.last.content.single.attrs['id'], 0);
      expect(session.editor.blocks.last.id, footnoteIslandId);
      final remainingNode =
          (session.editor.blocks.last as IslandBlock).node
              as FootnotesSectionNode;
      expect(remainingNode.entries.map((e) => e.number), ['1']);

      // 再删掉 id=0 的最后一处引用：脚注块变空自动移除
      final textAfterSecond =
          (session.editor.blocks.first as TextBlock).content;
      final refOffset = textAfterSecond.atoms.keys.single;
      session.editor.updateSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: textId, offset: refOffset + 1),
        ),
      );
      session.editor.backspace();
      expect(session.tree.content, hasLength(1));
      expect(session.editor.blocks, hasLength(1));

      // 逐步撤销恢复完整历史
      session.editor.undo();
      expect(session.tree.content.last.content, hasLength(1));
      session.editor.undo();
      expect(session.tree.content.last.content, hasLength(2));
      session.editor.undo();
      expect(session.tree, same(source));
    });

    test('deleteNodesAtBlockRange 删除含引用的整段同步清理脚注块并可单步撤销', () {
      final source = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode('text', text: '带脚注段'),
              _footnoteRef(0),
            ],
          ),
          _p('保留段'),
          SemanticNode('footnote_block', content: [_footnoteEntry(0, '注释')]),
        ],
      );
      final session = SemanticEditorSession(source);
      addTearDown(session.dispose);

      session.deleteNodesAtBlockRange(0, 1);
      expect(session.tree.content, hasLength(1));
      expect(session.tree.content.single.textContent, '保留段');
      expect(session.editor.blocks, hasLength(1));

      session.editor.undo();
      expect(session.tree, same(source));
      expect(session.editor.blocks, hasLength(3));
    });

    test('serialize 默认 strictFootnotes=false 兜底导出，导入与严格模式仍拒绝孤立脚注', () {
      final orphanRefDoc = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode('text', text: '孤立引用'),
              _footnoteRef(0),
            ],
          ),
        ],
      );
      final orphanDefDoc = SemanticNode(
        'doc',
        content: [
          _p('正文'),
          SemanticNode('footnote_block', content: [_footnoteEntry(0, '孤立定义')]),
        ],
      );

      expect(codec.serialize(orphanRefDoc), '孤立引用[^1]');
      expect(codec.serialize(orphanDefDoc), '正文\n\n[^1]: 孤立定义');

      expect(
        () => codec.serialize(orphanRefDoc, strictFootnotes: true),
        throwsA(isA<SemanticCodecUnsupported>()),
      );
      expect(
        () => codec.serialize(orphanDefDoc, strictFootnotes: true),
        throwsA(isA<SemanticCodecUnsupported>()),
      );
      expect(
        () => codec.parseTokens([
          {
            'type': 'footnote_ref',
            'meta': {'id': 0},
          },
        ]),
        throwsA(isA<SemanticCodecUnsupported>()),
      );

      // 会话中直接删掉脚注岛（留下孤立引用）导出也不崩溃
      final paired = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode('text', text: '正文'),
              _footnoteRef(0),
            ],
          ),
          SemanticNode('footnote_block', content: [_footnoteEntry(0, '定义')]),
        ],
      );
      final session = SemanticEditorSession(paired);
      addTearDown(session.dispose);
      session.deleteNodesAtBlockRange(1, 2);
      expect(session.editor.exportMarkdown(), '正文[^1]');
    });
  });
}
