import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/src/editor/model/editable_text_content.dart';
import 'package:fluxdo_render/src/editor/model/editor_image_commands.dart';
import 'package:fluxdo_render/src/editor/model/editor_state.dart';
import 'package:fluxdo_render/src/editor/semantic_editor/document_codec.dart';
import 'package:fluxdo_render/src/editor/semantic_editor/semantic_editor.dart';
import 'package:fluxdo_render/src/node/node.dart';

SemanticNode _p(String text, {Map<String, dynamic> attrs = const {}}) =>
    SemanticNode(
      'paragraph',
      attrs: attrs,
      content: text.isEmpty ? const [] : [SemanticNode('text', text: text)],
    );

SemanticNode _h(
  int level,
  String text, {
  Map<String, dynamic> attrs = const {},
}) => SemanticNode(
  'heading',
  attrs: {'level': level, ...attrs},
  content: text.isEmpty ? const [] : [SemanticNode('text', text: text)],
);

bool _sameContentUnorderedMarks(EditableTextContent a, EditableTextContent b) {
  if (a == b) return true;
  if (a.text != b.text ||
      a.marks.length != b.marks.length ||
      a.atoms.length != b.atoms.length ||
      a.softBreaks.length != b.softBreaks.length) {
    return false;
  }
  for (final entry in a.atoms.entries) {
    if (b.atoms[entry.key] != entry.value) return false;
  }
  if (!a.softBreaks.containsAll(b.softBreaks)) return false;
  final rest = [...b.marks];
  for (final m in a.marks) {
    if (!rest.remove(m)) return false;
  }
  return true;
}

/// 校验快路径产出的快照与对同一棵树执行全量 `SemanticEditorProjection.project`
/// 在块表、块属性、行内内容与来源节点 JSON 上严格等价。
void _expectEquivalentToFullProjection(
  SemanticEditorProjection fastSnap, {
  bool checkSchema = true,
}) {
  final full = SemanticEditorProjection.project(fastSnap.source);
  final fullBlocks = full.blocks;
  final fastBlocks = fastSnap.blocks;
  expect(fastBlocks.length, fullBlocks.length);

  for (var i = 0; i < fastBlocks.length; i++) {
    final actual = fastBlocks[i];
    final generated = fullBlocks[i];
    expect(actual.runtimeType, generated.runtimeType);
    expect(actual.containers.length, generated.containers.length);
    if (actual is TextBlock && generated is TextBlock) {
      expect(_sameContentUnorderedMarks(actual.content, generated.content), isTrue);
      expect(actual.kind, generated.kind);
      expect(actual.depth, generated.depth);
      expect(actual.headingLevel, generated.headingLevel);
      if (actual.isListItem) {
        expect(actual.ordered, generated.ordered);
        expect(actual.listStart, generated.listStart);
        expect(actual.listLoose, generated.listLoose);
      }
    }
    final fastSource = fastSnap.sources[actual.id];
    final fullSource = full.sources[generated.id];
    expect(fastSource?.toJson(), fullSource?.toJson());
  }

  if (checkSchema) {
    expect(
      () => SemanticSchema().check(
        fastSnap.source,
        strictFootnotes: false,
        allowOpaqueBlocks: true,
      ),
      returnsNormally,
    );
  }
}

void main() {
  group('快路径与全量投影严格等价', () {
    test('普通打字、段首/段中/段尾插入与删除、删空与空段输入保持未改子树与块引用复用', () {
      final p0 = _p('第一段正文', attrs: {'meta': 'p0'});
      final p1 = _p('第二段用于编辑的内容', attrs: {'meta': 'p1'});
      final p2 = _p('第三段保持不变', attrs: {'meta': 'p2'});
      final quoted = SemanticNode(
        'blockquote',
        content: [_p('引用内段落')],
      );
      final source = SemanticNode('doc', content: [p0, p1, p2, quoted]);

      var snap = SemanticEditorProjection.project(source);
      final b1 = snap.blocks[1] as TextBlock;

      // 段中插入
      final afterInsert = snap.synchronizeSnapshot([
        snap.blocks[0],
        b1.copyWith(content: EditableTextContent(text: '第二段【插入】用于编辑的内容')),
        snap.blocks[2],
        snap.blocks[3],
      ]);
      _expectEquivalentToFullProjection(afterInsert);
      expect(afterInsert.source.content[0], same(p0));
      expect(afterInsert.source.content[2], same(p2));
      expect(afterInsert.source.content[3], same(quoted));
      expect(afterInsert.blocks[0], same(snap.blocks[0]));
      expect(afterInsert.blocks[2], same(snap.blocks[2]));
      expect(afterInsert.blocks[3], same(snap.blocks[3]));
      expect(afterInsert.sources[snap.blocks[0].id], same(p0));
      expect(afterInsert.sources[snap.blocks[2].id], same(p2));
      expect(afterInsert.sources[snap.blocks[3].id], same(quoted.content.single));
      expect(afterInsert.source.content[1].attrs, {'meta': 'p1'});

      // 段首插入 + 段尾删除
      final b1AfterInsert = afterInsert.blocks[1] as TextBlock;
      final afterHeadTail = afterInsert.synchronizeSnapshot([
        afterInsert.blocks[0],
        b1AfterInsert.copyWith(
          content: EditableTextContent(text: '前缀第二段【插入】用于编辑'),
        ),
        afterInsert.blocks[2],
        afterInsert.blocks[3],
      ]);
      _expectEquivalentToFullProjection(afterHeadTail);
      expect(afterHeadTail.source.content[0], same(p0));

      // 删空整段后再输入
      final b1HeadTail = afterHeadTail.blocks[1] as TextBlock;
      final afterClear = afterHeadTail.synchronizeSnapshot([
        afterHeadTail.blocks[0],
        b1HeadTail.copyWith(content: EditableTextContent.empty),
        afterHeadTail.blocks[2],
        afterHeadTail.blocks[3],
      ]);
      _expectEquivalentToFullProjection(afterClear);
      expect(afterClear.source.content[1].content, isEmpty);

      final b1Empty = afterClear.blocks[1] as TextBlock;
      final afterRefill = afterClear.synchronizeSnapshot([
        afterClear.blocks[0],
        b1Empty.copyWith(content: EditableTextContent(text: '重新键入')),
        afterClear.blocks[2],
        afterClear.blocks[3],
      ]);
      _expectEquivalentToFullProjection(afterRefill);
      expect(afterRefill.source.content[1].textContent, '重新键入');
      expect(afterRefill.source.content[2], same(p2));

      // 无实质变更的快路径直接短路返回同一快照
      final unchanged = afterRefill.synchronizeSnapshot(afterRefill.blocks);
      expect(unchanged, same(afterRefill));
    });

    test('多种行内格式、显式链接、literalSource 剥离与未改前驱/后继原节点复用', () {
      final leading = SemanticNode(
        'text',
        text: '前导普通文本',
        attrs: {'literalSource': '前导普通文本', 'origin': 'lead'},
      );
      final bold = SemanticNode(
        'text',
        text: '加粗部分',
        marks: [SemanticMark('strong', {'extra': 's1'})],
      );
      final linkMark = SemanticMark('link', {
        'href': 'https://example.com/old',
        'title': '保留标题',
        'data-orig-href': 'https://example.com/old',
        'custom': 42,
      });
      final linkNode = SemanticNode(
        'text',
        text: '链接文字',
        attrs: {'literalSource': '链接文字'},
        marks: [SemanticMark('em'), linkMark],
      );
      final trailing = SemanticNode(
        'text',
        text: '尾部代码',
        marks: [SemanticMark('code')],
      );
      final source = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [leading, bold, linkNode, trailing],
          ),
        ],
      );

      final snap0 = SemanticEditorProjection.project(source);
      final b0 = snap0.blocks.single as TextBlock;

      // 修改中间加粗文本并同步改链接 href，保持前后未改节点原引用复用
      final newText = '前导普通文本加粗修改部分链接文字尾部代码';
      final snap1 = snap0.synchronizeSnapshot([
        b0.copyWith(
          content: EditableTextContent(
            text: newText,
            marks: [
              const MarkSpan(start: 6, end: 12, kind: MarkKind.strong),
              const MarkSpan(start: 12, end: 16, kind: MarkKind.em),
              const MarkSpan(
                start: 12,
                end: 16,
                kind: MarkKind.link,
                attr: 'https://example.com/new',
                isAutoLink: false,
              ),
              const MarkSpan(start: 16, end: 20, kind: MarkKind.inlineCode),
            ],
          ),
        ),
      ]);
      _expectEquivalentToFullProjection(snap1);

      final inlines = snap1.source.content.single.content;
      expect(inlines, hasLength(4));
      // 未改动的完整前驱与后继原节点应直接复用
      expect(inlines[0], same(leading));
      expect(inlines[3], same(trailing));
      // 中间加粗保留扩展属性
      expect(inlines[1].text, '加粗修改部分');
      expect(inlines[1].marks.single.attrs, {'extra': 's1'});
      // 链接保留 title/custom 且同步更新 href 与 data-orig-href
      expect(inlines[2].marks.map((m) => m.type).toList(), ['em', 'link']);
      expect(inlines[2].marks[1].attrs, {
        'href': 'https://example.com/new',
        'title': '保留标题',
        'data-orig-href': 'https://example.com/new',
        'custom': 42,
      });

      // 编辑前导节点触发 literalSource 剥离
      final b1 = snap1.blocks.single as TextBlock;
      final snap2 = snap1.synchronizeSnapshot([
        b1.copyWith(
          content: EditableTextContent(
            text: '前导改动普通文本加粗修改部分链接文字尾部代码',
            marks: [
              const MarkSpan(start: 8, end: 14, kind: MarkKind.strong),
              const MarkSpan(start: 14, end: 18, kind: MarkKind.em),
              const MarkSpan(
                start: 14,
                end: 18,
                kind: MarkKind.link,
                attr: 'https://example.com/new',
                isAutoLink: false,
              ),
              const MarkSpan(start: 18, end: 22, kind: MarkKind.inlineCode),
            ],
          ),
        ),
      ]);
      _expectEquivalentToFullProjection(snap2);
      final firstInline = snap2.source.content.single.content.first;
      expect(firstInline.text, '前导改动普通文本');
      expect(firstInline.attrs.containsKey('literalSource'), isFalse);
      expect(firstInline.attrs['origin'], 'lead');
      expect(snap2.source.content.single.content.last, same(trailing));
    });

    test('自动链接 linkify/bare 边界不合并规则与显式/自动切换', () {
      const url = 'https://example.com/a';
      final auto1 = SemanticNode(
        'text',
        text: url,
        marks: [
          SemanticMark('link', {'href': url, 'markup': 'linkify', 'tag': 1}),
        ],
      );
      final auto2 = SemanticNode(
        'text',
        text: url,
        marks: [
          SemanticMark('link', {'href': url, 'markup': 'bare', 'tag': 2}),
        ],
      );
      final source = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [auto1, SemanticNode('text', text: ' '), auto2],
          ),
        ],
      );

      final snap0 = SemanticEditorProjection.project(source);
      final b0 = snap0.blocks.single as TextBlock;

      // 删除两个裸自动链接中间的空格，不同来源的自动链接不得合并为单节点
      final joined = '$url$url';
      final snap1 = snap0.synchronizeSnapshot([
        b0.copyWith(
          content: EditableTextContent(
            text: joined,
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
                end: joined.length,
                kind: MarkKind.link,
                attr: url,
                isAutoLink: true,
              ),
            ],
          ),
        ),
      ]);
      _expectEquivalentToFullProjection(snap1);
      final nodes1 = snap1.source.content.single.content;
      expect(nodes1, hasLength(2));
      expect(nodes1[0], same(auto1));
      expect(nodes1[1], same(auto2));

      // 将第一个自动链接切换为显式链接（清除 markup），保留 tag 扩展属性
      final b1 = snap1.blocks.single as TextBlock;
      final snap2 = snap1.synchronizeSnapshot([
        b1.copyWith(
          content: EditableTextContent(
            text: joined,
            marks: [
              MarkSpan(
                start: 0,
                end: url.length,
                kind: MarkKind.link,
                attr: 'https://example.com/explicit',
                isAutoLink: false,
              ),
              MarkSpan(
                start: url.length,
                end: joined.length,
                kind: MarkKind.link,
                attr: url,
                isAutoLink: true,
              ),
            ],
          ),
        ),
      ]);
      _expectEquivalentToFullProjection(snap2);
      expect(snap2.source.content.single.content[0].marks.single.attrs, {
        'href': 'https://example.com/explicit',
        'tag': 1,
      });
      expect(snap2.source.content.single.content[1], same(auto2));
    });

    test('硬换行与软换行保留原节点身份、扩展属性、marks 与切换', () {
      final hard = SemanticNode(
        'hard_break',
        attrs: {'soft': false, 'ext': 'h'},
        marks: [SemanticMark('strong')],
      );
      final soft = SemanticNode(
        'hard_break',
        attrs: {'soft': true, 'ext': 's'},
      );
      final source = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode('text', text: '甲'),
              hard,
              SemanticNode('text', text: '乙'),
              soft,
              SemanticNode('text', text: '丙'),
            ],
          ),
        ],
      );

      final snap0 = SemanticEditorProjection.project(source);
      final b0 = snap0.blocks.single as TextBlock;

      // 在末尾插入新软换行，原有 hard/soft 节点均保持复用
      final snap1 = snap0.synchronizeSnapshot([
        b0.copyWith(
          content: EditableTextContent(
            text: '甲\n乙\n丙\n丁',
            marks: const [MarkSpan(start: 1, end: 2, kind: MarkKind.strong)],
            softBreaks: const {3, 5},
          ),
        ),
      ]);
      _expectEquivalentToFullProjection(snap1);
      final inlines = snap1.source.content.single.content;
      expect(inlines[1], same(hard));
      expect(inlines[3], same(soft));
      expect(inlines[5].type, 'hard_break');
      expect(inlines[5].attrs, {'soft': true});

      // 将第一个硬换行切换为软换行，保留 ext 与 strong mark
      final b1 = snap1.blocks.single as TextBlock;
      final snap2 = snap1.synchronizeSnapshot([
        b1.copyWith(
          content: EditableTextContent(
            text: '甲\n乙\n丙\n丁',
            marks: const [MarkSpan(start: 1, end: 2, kind: MarkKind.strong)],
            softBreaks: const {1, 3, 5},
          ),
        ),
      ]);
      _expectEquivalentToFullProjection(snap2);
      expect(snap2.source.content.single.content[1].attrs, {
        'soft': true,
        'ext': 'h',
      });
      expect(
        snap2.source.content.single.content[1].marks.single.type,
        'strong',
      );
      expect(snap2.source.content.single.content[3], same(soft));
    });

    test('行内 atom（相邻同型 FFFC 区分实例、旁编辑、叠加/移除外层 marks、原地改属性）', () {
      final emoji1 = SemanticNode(
        'emoji',
        attrs: {'name': 'smile', 'url': 'https://example.com/e.png', 'id': 1},
      );
      final emoji2 = SemanticNode(
        'emoji',
        attrs: {'name': 'smile', 'url': 'https://example.com/e.png', 'id': 2},
      );
      final mention = SemanticNode(
        'mention',
        attrs: {'username': 'alice', 'href': '/u/alice', 'ext': 'm'},
        marks: [SemanticMark('em')],
      );
      final source = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [
              emoji1,
              emoji2,
              SemanticNode('text', text: '中间'),
              mention,
            ],
          ),
        ],
      );

      final snap0 = SemanticEditorProjection.project(source);
      final b0 = snap0.blocks.single as TextBlock;
      final origEmoji1 = b0.content.atoms[0]!;
      final origEmoji2 = b0.content.atoms[1]!;
      final origMention = b0.content.atoms[4]!;
      expect(origEmoji1 == origEmoji2, isTrue);
      expect(identical(origEmoji1, origEmoji2), isFalse);

      // 第一步：删除第一个同型 emoji1，保留第二个 emoji2（按实例身份精确归属到 emoji2）
      final snap1 = snap0.synchronizeSnapshot([
        b0.copyWith(
          content: EditableTextContent(
            text: '$kAtomChar中间$kAtomChar',
            atoms: {0: origEmoji2, 3: origMention},
            marks: const [
              MarkSpan(start: 0, end: 1, kind: MarkKind.strong),
              MarkSpan(start: 3, end: 4, kind: MarkKind.em),
            ],
          ),
        ),
      ]);
      _expectEquivalentToFullProjection(snap1);
      final nodes1 = snap1.source.content.single.content;
      expect(nodes1[0].attrs['id'], 2);
      expect(nodes1[0].marks.single.type, 'strong');
      expect(nodes1[2], same(mention));

      // 第二步：在保留的 emoji2 与 mention 之间插入文字，两端 atom 节点均保持复用
      final b1 = snap1.blocks.single as TextBlock;
      final snap1b = snap1.synchronizeSnapshot([
        b1.copyWith(
          content: EditableTextContent(
            text: '$kAtomChar中间改动$kAtomChar',
            atoms: {0: origEmoji2, 5: origMention},
            marks: const [
              MarkSpan(start: 0, end: 1, kind: MarkKind.strong),
              MarkSpan(start: 5, end: 6, kind: MarkKind.em),
            ],
          ),
        ),
      ]);
      _expectEquivalentToFullProjection(snap1b);
      expect(snap1b.source.content.single.content[0], same(nodes1[0]));
      expect(snap1b.source.content.single.content[2], same(mention));

      // 第三步：原地修改 mention 属性（text 未变），并保留 ext 扩展属性
      final b1b = snap1b.blocks.single as TextBlock;
      final snap2 = snap1b.synchronizeSnapshot([
        b1b.copyWith(
          content: EditableTextContent(
            text: b1b.content.text,
            atoms: {
              0: origEmoji2,
              5: const MentionRun(username: 'bob', href: '/u/bob'),
            },
            marks: const [
              MarkSpan(start: 0, end: 1, kind: MarkKind.strong),
              MarkSpan(start: 5, end: 6, kind: MarkKind.em),
            ],
          ),
        ),
      ]);
      _expectEquivalentToFullProjection(snap2);
      expect(snap2.source.content.single.content[2].attrs, {
        'username': 'bob',
        'href': '/u/bob',
        'ext': 'm',
      });
    });

    test('标题等级修改与未改块及未知 attrs 保留', () {
      final p0 = _p('前置段落');
      final h1 = _h(2, '原标题', attrs: {'custom': 'keep'});
      final p2 = _p('后置段落');
      final source = SemanticNode('doc', content: [p0, h1, p2]);

      final snap0 = SemanticEditorProjection.project(source);
      final hb = snap0.blocks[1] as TextBlock;
      final snap1 = snap0.synchronizeSnapshot([
        snap0.blocks[0],
        hb.copyWith(
          headingLevel: 4,
          content: EditableTextContent(text: '新标题'),
        ),
        snap0.blocks[2],
      ]);
      _expectEquivalentToFullProjection(snap1);
      expect(snap1.source.content[0], same(p0));
      expect(snap1.source.content[2], same(p2));
      expect(snap1.source.content[1].attrs, {'level': 4, 'custom': 'keep'});
      expect(snap1.source.content[1].textContent, '新标题');
    });

    test('岛块（code_block）修改命中快路径且未改文本块与兄弟子树复用', () {
      final p0 = _p('上文');
      final code = SemanticNode(
        'code_block',
        attrs: {'params': 'dart', 'fence': '`'},
        content: [SemanticNode('text', text: 'print(1);')],
      );
      final p2 = _p('下文');
      final source = SemanticNode('doc', content: [p0, code, p2]);

      final snap0 = SemanticEditorProjection.project(source);
      final island = snap0.blocks[1] as IslandBlock;
      final oldCode = island.node as CodeBlockNode;

      final snap1 = snap0.synchronizeSnapshot([
        snap0.blocks[0],
        island.copyWith(
          node: CodeBlockNode(
            id: oldCode.id,
            code: 'print(2);',
            language: 'rust',
          ),
        ),
        snap0.blocks[2],
      ]);
      _expectEquivalentToFullProjection(snap1);
      expect(snap1.source.content[0], same(p0));
      expect(snap1.source.content[2], same(p2));
      expect(snap1.blocks[0], same(snap0.blocks[0]));
      expect(snap1.blocks[2], same(snap0.blocks[2]));
      expect(snap1.source.content[1].textContent, 'print(2);');
      expect(snap1.source.content[1].attrs['params'], 'rust');
    });

    test('存在未提交 transient 占位节点时，编辑其他段落走快路径且不污染导出树', () {
      final source = SemanticNode('doc', content: [_p('首段'), _p('末段')]);
      final session = SemanticEditorSession(source);
      addTearDown(session.dispose);

      final token = Object();
      session.insertTransientNodeAtBlock(
        1,
        token,
        SemanticNode('upload_placeholder', attrs: {'task': 't1'}),
      );
      expect(session.editor.blocks, hasLength(3));

      final lastId = session.editor.blocks.last.id;
      session.editor.imeReplace(lastId, 2, 2, '补充', caretOffset: 4);
      expect(session.tree.content.last.textContent, '末段补充');
      final exported = session.exportTree();
      expect(exported.content, hasLength(2));
      expect(exported.content[0].textContent, '首段');
      expect(exported.content[1].textContent, '末段补充');
    });

    test('details 中含历史带 mark 的 summary 时，编辑内部段落不被误拒且正确复用', () {
      final summary = SemanticNode(
        'summary',
        content: [
          SemanticNode(
            'text',
            text: '摘要',
            marks: [SemanticMark('strong')],
          ),
        ],
      );
      final innerP1 = _p('正文一');
      final innerP2 = _p('正文二');
      final source = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'details',
            attrs: {'open': true},
            content: [summary, innerP1, innerP2],
          ),
        ],
      );

      final snap0 = SemanticEditorProjection.project(source);
      final b0 = snap0.blocks[0] as TextBlock;
      final snap1 = snap0.synchronizeSnapshot([
        b0.copyWith(content: EditableTextContent(text: '正文一更新')),
        snap0.blocks[1],
      ]);
      // 跳过对全树执行无 skipNodes 的 schema 检查（因 summary 本身带历史 mark）
      _expectEquivalentToFullProjection(snap1, checkSchema: false);
      final details = snap1.source.content.single;
      expect(details.content[0], same(summary));
      expect(details.content[1].textContent, '正文一更新');
      expect(details.content[2], same(innerP2));
    });
  });

  group('SemanticEditorSession 真实意图链路快路径命中与结构回退', () {
    test('imeReplace / insertText / backspace / toggleMark / insertAtom / updateIslandNode 全部命中快路径跳过全树 project', () {
      final p0 = _p('保留段');
      final p1 = _p('编辑正文');
      final code = SemanticNode(
        'code_block',
        attrs: {'params': 'dart'},
        content: [SemanticNode('text', text: 'final a = 1;')],
      );
      final source = SemanticNode('doc', content: [p0, p1, code]);

      SemanticEditorProjection.debugFullProjectCount = 0;
      SemanticEditorProjection.debugFastPathCount = 0;

      final session = SemanticEditorSession(source);
      addTearDown(session.dispose);
      // 仅首次投影调用 1 次全树 project；EditorState 构造期初始 prepare 直接命中无变更快路径短路。
      expect(SemanticEditorProjection.debugFullProjectCount, 1);
      expect(SemanticEditorProjection.debugFastPathCount, 1);

      final editor = session.editor;
      final b1Id = editor.blocks[1].id;
      final codeId = editor.blocks[2].id;

      // 1. imeReplace 命中快路径
      SemanticEditorProjection.debugFullProjectCount = 0;
      SemanticEditorProjection.debugFastPathCount = 0;
      editor.imeReplace(b1Id, 4, 4, '内容', caretOffset: 6);
      expect(SemanticEditorProjection.debugFullProjectCount, 0);
      expect(SemanticEditorProjection.debugFastPathCount, 1);
      expect(session.tree.content[1].textContent, '编辑正文内容');
      expect(session.tree.content[0], same(p0));

      // 2. insertText 命中快路径
      SemanticEditorProjection.debugFullProjectCount = 0;
      SemanticEditorProjection.debugFastPathCount = 0;
      editor.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: b1Id, offset: 6)),
      );
      editor.insertText('!');
      expect(SemanticEditorProjection.debugFullProjectCount, 0);
      expect(SemanticEditorProjection.debugFastPathCount, 1);
      expect(session.tree.content[1].textContent, '编辑正文内容!');

      // 3. backspace 命中快路径
      SemanticEditorProjection.debugFullProjectCount = 0;
      SemanticEditorProjection.debugFastPathCount = 0;
      editor.backspace();
      expect(SemanticEditorProjection.debugFullProjectCount, 0);
      expect(SemanticEditorProjection.debugFastPathCount, 1);
      expect(session.tree.content[1].textContent, '编辑正文内容');

      // 4. toggleMark 命中快路径
      SemanticEditorProjection.debugFullProjectCount = 0;
      SemanticEditorProjection.debugFastPathCount = 0;
      editor.updateSelection(
        EditorSelection(
          base: EditorPosition(blockId: b1Id, offset: 0),
          extent: EditorPosition(blockId: b1Id, offset: 2),
        ),
      );
      editor.toggleMark(MarkKind.strong);
      expect(SemanticEditorProjection.debugFullProjectCount, 0);
      expect(SemanticEditorProjection.debugFastPathCount, 1);
      expect(session.tree.content[1].content.first.marks.single.type, 'strong');

      // 5. insertAtom（allowNewAtoms = true）命中快路径
      SemanticEditorProjection.debugFullProjectCount = 0;
      SemanticEditorProjection.debugFastPathCount = 0;
      editor.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: b1Id, offset: 6)),
      );
      editor.insertAtom(
        const EmojiRun(name: 'smile', url: 'https://example.com/smile.png'),
      );
      expect(SemanticEditorProjection.debugFullProjectCount, 0);
      expect(SemanticEditorProjection.debugFastPathCount, 1);
      expect(session.tree.content[1].content.last.type, 'emoji');

      // 6. updateIslandNode 命中快路径
      SemanticEditorProjection.debugFullProjectCount = 0;
      SemanticEditorProjection.debugFastPathCount = 0;
      editor.updateIslandNode(
        codeId,
        CodeBlockNode(id: codeId, code: 'final a = 2;', language: 'dart'),
      );
      expect(SemanticEditorProjection.debugFullProjectCount, 0);
      expect(SemanticEditorProjection.debugFastPathCount, 1);
      expect(session.tree.content[2].textContent, 'final a = 2;');
      expect(session.tree.content[0], same(p0));

      _expectEquivalentToFullProjection(
        editor.documentBindingState as SemanticEditorProjection,
      );
    });

    test('块数不变但结构变化（applyBlockInputRule 转标题/列表/引用）正确回退结构意图不抛错', () {
      final source = SemanticNode(
        'doc',
        content: [_p('# 标题文本'), _p('- 列表文本'), _p('> 引用文本')],
      );
      final session = SemanticEditorSession(source);
      addTearDown(session.dispose);
      final editor = session.editor;

      // 段落转标题（块数仍为 3）
      SemanticEditorProjection.debugFullProjectCount = 0;
      SemanticEditorProjection.debugFastPathCount = 0;
      editor.applyBlockInputRule(
        editor.blocks[0].id,
        markerLength: 2,
        transform: (b) => b.asHeading(1),
      );
      expect(SemanticEditorProjection.debugFastPathCount, 0);
      expect(SemanticEditorProjection.debugFullProjectCount, greaterThan(0));
      expect(session.tree.content[0].type, 'heading');
      expect(session.tree.content[0].attrs['level'], 1);
      expect(session.tree.content[0].textContent, '标题文本');

      // 段落转无序列表项（块数仍为 3）
      SemanticEditorProjection.debugFullProjectCount = 0;
      SemanticEditorProjection.debugFastPathCount = 0;
      editor.applyBlockInputRule(
        editor.blocks[1].id,
        markerLength: 2,
        transform: (b) => b.asListItem(ordered: false),
      );
      expect(SemanticEditorProjection.debugFastPathCount, 0);
      expect(SemanticEditorProjection.debugFullProjectCount, greaterThan(0));
      expect(session.tree.content[1].type, 'bullet_list');

      // 段落转引用容器（块数仍为 3）
      SemanticEditorProjection.debugFullProjectCount = 0;
      SemanticEditorProjection.debugFastPathCount = 0;
      editor.applyBlockInputRule(
        editor.blocks[2].id,
        markerLength: 2,
        transform: (b) => b.copyWith(
          containers: [...b.containers, QuoteFrame(groupId: nextFrameGroupId())],
        ),
      );
      expect(SemanticEditorProjection.debugFastPathCount, 0);
      expect(SemanticEditorProjection.debugFullProjectCount, greaterThan(0));
      expect(session.tree.content[2].type, 'blockquote');

      _expectEquivalentToFullProjection(
        editor.documentBindingState as SemanticEditorProjection,
      );
    });

    test('addImageAtomToGrid 即使块数与 ID 顺序不变也必须回退结构意图并无损迁移原图扩展属性', () {
      final img1 = SemanticNode(
        'image',
        attrs: {'src': 'upload://i1.png', 'alt': '一', 'data-id': 'img-1'},
      );
      final img2 = SemanticNode(
        'image',
        attrs: {'src': 'upload://i2.png', 'alt': '二', 'data-id': 'img-2'},
      );
      final source = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode('text', text: '前文'),
              img1,
              img2,
              SemanticNode('text', text: '后文'),
            ],
          ),
        ],
      );
      final session = SemanticEditorSession(source);
      addTearDown(session.dispose);

      // 第一步：将 img1 转为图片网格（1 块 -> 3 块）
      final para = session.editor.blocks.single as TextBlock;
      expect(addImageAtomToGrid(session.editor, para.id, 2), isTrue);
      expect(session.editor.blocks, hasLength(3));

      // 第二步：将后段中的 img2 合并进前邻图片网格（块数保持 3 块且 ID 顺序不变）
      final tailBlock = session.editor.blocks[2] as TextBlock;
      SemanticEditorProjection.debugFullProjectCount = 0;
      SemanticEditorProjection.debugFastPathCount = 0;
      expect(addImageAtomToGrid(session.editor, tailBlock.id, 0), isTrue);
      expect(SemanticEditorProjection.debugFastPathCount, 0);
      expect(SemanticEditorProjection.debugFullProjectCount, greaterThan(0));
      expect(session.editor.blocks, hasLength(3));
      final gridImages = session.tree.content[1].content.single.content;
      expect(gridImages.map((n) => n.attrs['data-id']).toList(), [
        'img-1',
        'img-2',
      ]);
      expect((session.editor.blocks[2] as TextBlock).content.text, '后文');
    });

    test('非标准无 summary 的 details 按不透明岛保留，同文档正文走快路径不受影响', () {
      final nonStandardDetails = SemanticNode(
        'details',
        content: [_p('无 summary 的旧节点')],
      );
      final body = _p('正文段');
      final source = SemanticNode('doc', content: [nonStandardDetails, body]);

      final session = SemanticEditorSession(source);
      addTearDown(session.dispose);
      expect(session.editor.blocks, hasLength(2));
      expect(session.editor.blocks[0], isA<IslandBlock>());

      SemanticEditorProjection.debugFullProjectCount = 0;
      SemanticEditorProjection.debugFastPathCount = 0;
      final bodyId = session.editor.blocks[1].id;
      session.editor.imeReplace(bodyId, 3, 3, '新增', caretOffset: 5);
      expect(SemanticEditorProjection.debugFullProjectCount, 0);
      expect(SemanticEditorProjection.debugFastPathCount, 1);
      expect(session.tree.content[0], same(nonStandardDetails));
      expect(session.tree.content[1].textContent, '正文段新增');
    });
  });

  group('快路径非法修改照常抛出 SemanticEditorUnsupported', () {
    test('跨不同 text attrs 替换与全选删空均拒绝', () {
      final source = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode('text', text: '甲', attrs: {'k': 1}),
              SemanticNode('text', text: '乙', attrs: {'k': 2}),
            ],
          ),
        ],
      );
      final snap = SemanticEditorProjection.project(source);
      final b = snap.blocks.single as TextBlock;

      expect(
        () => snap.synchronizeSnapshot([
          b.copyWith(content: EditableTextContent(text: '丙')),
        ]),
        throwsA(isA<SemanticEditorUnsupported>()),
      );
      expect(
        () => snap.synchronizeSnapshot([
          b.copyWith(content: EditableTextContent.empty),
        ]),
        throwsA(isA<SemanticEditorUnsupported>()),
      );
    });

    test('mark 未知属性来源歧义与未适配 MarkKind 均拒绝', () {
      final source = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode(
                'text',
                text: '甲',
                marks: [SemanticMark('strong', {'a': 1})],
              ),
              SemanticNode('text', text: '乙'),
              SemanticNode(
                'text',
                text: '丙',
                marks: [SemanticMark('strong', {'a': 2})],
              ),
            ],
          ),
        ],
      );
      final snap = SemanticEditorProjection.project(source);
      final b = snap.blocks.single as TextBlock;

      // 给中间无 mark 的 '乙' 加上 strong，两个来源 strong 属性冲突
      expect(
        () => snap.synchronizeSnapshot([
          b.copyWith(
            content: EditableTextContent(
              text: '甲乙丙',
              marks: const [MarkSpan(start: 0, end: 3, kind: MarkKind.strong)],
            ),
          ),
        ]),
        throwsA(isA<SemanticEditorUnsupported>()),
      );

      // 新增未适配的 textColor mark
      expect(
        () => snap.synchronizeSnapshot([
          b.copyWith(
            content: EditableTextContent(
              text: '甲乙丙',
              marks: const [
                MarkSpan(start: 0, end: 1, kind: MarkKind.strong),
                MarkSpan(
                  start: 1,
                  end: 2,
                  kind: MarkKind.textColor,
                  attr: '#ff0000',
                ),
                MarkSpan(start: 2, end: 3, kind: MarkKind.strong),
              ],
            ),
          ),
        ]),
        throwsA(isA<SemanticEditorUnsupported>()),
      );
    });

    test('危险链接 URL、未知来源 atom、文本与 atom 同时变化均拒绝', () {
      final emoji = SemanticNode(
        'emoji',
        attrs: {'name': 'ok', 'url': 'https://example.com/ok.png'},
      );
      final source = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [SemanticNode('text', text: '测试'), emoji],
          ),
        ],
      );
      final snap = SemanticEditorProjection.project(source);
      final b = snap.blocks.single as TextBlock;
      final origEmoji = b.content.atoms[2]!;

      // 危险链接 URL
      expect(
        () => snap.synchronizeSnapshot([
          b.copyWith(
            content: EditableTextContent(
              text: '测试$kAtomChar',
              atoms: {2: origEmoji},
              marks: const [
                MarkSpan(
                  start: 0,
                  end: 2,
                  kind: MarkKind.link,
                  attr: 'javascript:alert(1)',
                  isAutoLink: false,
                ),
              ],
            ),
          ),
        ]),
        throwsA(isA<SemanticEditorUnsupported>()),
      );

      // 未通过 allowNewAtoms 新增 atom
      expect(
        () => snap.synchronizeSnapshot([
          b.copyWith(
            content: EditableTextContent(
              text: '测试$kAtomChar$kAtomChar',
              atoms: {
                2: origEmoji,
                3: const EmojiRun(
                  name: 'new',
                  url: 'https://example.com/new.png',
                ),
              },
            ),
          ),
        ]),
        throwsA(isA<SemanticEditorUnsupported>()),
      );

      // 文本变化同时替换原位置 atom 属性
      expect(
        () => snap.synchronizeSnapshot([
          b.copyWith(
            content: EditableTextContent(
              text: '测试加字$kAtomChar',
              atoms: {
                4: const EmojiRun(
                  name: 'changed',
                  url: 'https://example.com/changed.png',
                ),
              },
            ),
          ),
        ]),
        throwsA(isA<SemanticEditorUnsupported>()),
      );
    });

    test('定点 Schema 校验仍捕获祖先容器非法属性与代码块非法 params', () {
      // 1. 祖先 quote 带非法换行 username，编辑内部段落必须触发 Schema 拒绝
      final badQuoteDoc = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'quote',
            attrs: {'username': 'bad\nuser'},
            content: [_p('引用内容')],
          ),
        ],
      );
      final badQuoteSnap = SemanticEditorProjection.project(badQuoteDoc);
      final quoteBlock = badQuoteSnap.blocks.single as TextBlock;
      expect(
        () => badQuoteSnap.synchronizeSnapshot([
          quoteBlock.copyWith(content: EditableTextContent(text: '修改引用')),
        ]),
        throwsA(isA<SemanticEditorUnsupported>()),
      );

      // 2. 根节点 doc 带非有限 JSON 属性（double.nan），编辑子段落必须触发 Schema 拒绝
      final badDoc = SemanticNode(
        'doc',
        attrs: {'broken': double.nan},
        content: [_p('段落')],
      );
      final badDocSnap = SemanticEditorProjection.project(badDoc);
      final docBlock = badDocSnap.blocks.single as TextBlock;
      expect(
        () => badDocSnap.synchronizeSnapshot([
          docBlock.copyWith(content: EditableTextContent(text: '段落改')),
        ]),
        throwsA(isA<SemanticEditorUnsupported>()),
      );

      // 3. code_block 修改语言含换行触发快路径定点 Schema 拒绝（附带正文段避免虚拟 pad 回退）
      final codeDoc = SemanticNode(
        'doc',
        content: [
          _p('说明段落'),
          SemanticNode(
            'code_block',
            attrs: {'params': 'dart'},
            content: [SemanticNode('text', text: 'a')],
          ),
        ],
      );
      final codeSnap = SemanticEditorProjection.project(codeDoc);
      final island = codeSnap.blocks[1] as IslandBlock;
      expect(
        () => codeSnap.synchronizeSnapshot([
          codeSnap.blocks[0],
          island.copyWith(
            node: CodeBlockNode(
              id: island.id,
              code: 'a',
              language: 'dart\ninject',
            ),
          ),
        ]),
        throwsA(isA<SemanticEditorUnsupported>()),
      );
    });
  });

  group('长段与长文档连续击键压测与引用复用验证', () {
    test('2000 字长段（含格式、链接、换行、atom）连续 120 次击键线性耗时且结果准确', () {
      // 构造 2000+ 字混合内容长段
      final inlines = <SemanticNode>[
        SemanticNode('text', text: 'A' * 600),
        SemanticNode(
          'text',
          text: '加粗片段' * 50,
          marks: [SemanticMark('strong')],
        ),
        SemanticNode('hard_break', attrs: {'soft': false}),
        SemanticNode(
          'text',
          text: 'https://example.com/long-path',
          marks: [
            SemanticMark('link', {
              'href': 'https://example.com/long-path',
              'markup': 'linkify',
            }),
          ],
        ),
        SemanticNode('text', text: ' '),
        SemanticNode(
          'emoji',
          attrs: {'name': 'rocket', 'url': 'https://example.com/r.png'},
        ),
        SemanticNode('text', text: 'B' * 1200),
      ];
      final source = SemanticNode(
        'doc',
        content: [SemanticNode('paragraph', content: inlines)],
      );
      final session = SemanticEditorSession(source);
      addTearDown(session.dispose);

      final blockId = session.editor.blocks.single.id;
      final initialLen = (session.editor.blocks.single as TextBlock).content.length;
      expect(initialLen, greaterThan(2000));

      // 预热
      session.editor.imeReplace(blockId, initialLen, initialLen, '预', caretOffset: initialLen + 1);
      session.editor.undo();
      expect(session.tree, same(source));

      SemanticEditorProjection.debugFullProjectCount = 0;
      SemanticEditorProjection.debugFastPathCount = 0;
      final sw = Stopwatch()..start();
      var cursor = 1000;
      for (var i = 0; i < 60; i++) {
        session.editor.imeReplace(blockId, cursor, cursor, '字', caretOffset: cursor + 1);
        cursor++;
      }
      var tail = (session.editor.blocks.single as TextBlock).content.length;
      for (var i = 0; i < 60; i++) {
        session.editor.imeReplace(blockId, tail, tail, '末', caretOffset: tail + 1);
        tail++;
      }
      sw.stop();

      expect(SemanticEditorProjection.debugFullProjectCount, 0);
      expect(SemanticEditorProjection.debugFastPathCount, 120);

      final finalBlock = session.editor.blocks.single as TextBlock;
      expect(finalBlock.content.length, initialLen + 120);
      expect(session.tree.content.single.textContent.length, initialLen + 120 - 1 - 1);
      // 未改动的换行符、自动链接与 emoji 原节点应保持复用
      final resultInlines = session.tree.content.single.content;
      expect(resultInlines[0], same(inlines[0]));
      expect(resultInlines[1], same(inlines[1]));
      expect(resultInlines[2], same(inlines[2]));
      expect(resultInlines[3], same(inlines[3]));
      expect(resultInlines[5], same(inlines[5]));
      // 线性复杂度下 120 次 2000 字长段击键应远低于 O(L²) 耗时
      expect(
        sw.elapsedMilliseconds,
        lessThan(1500),
        reason: '2000 字长段 120 次击键耗时 ${sw.elapsedMilliseconds}ms 超出线性预期',
      );

      final snap = session.editor.documentBindingState as SemanticEditorProjection;
      _expectEquivalentToFullProjection(snap);
    });

    test('100 块长文档连续 100 次击键保持线性耗时且未改块引用持续复用', () {
      final blocks = <SemanticNode>[];
      for (var i = 0; i < 100; i++) {
        if (i % 10 == 0) {
          blocks.add(_h(2, '第 $i 节标题'));
        } else if (i % 10 == 5) {
          blocks.add(
            SemanticNode(
              'code_block',
              attrs: {'params': 'dart'},
              content: [SemanticNode('text', text: 'final x$i = $i;')],
            ),
          );
        } else {
          blocks.add(_p('第 $i 段内容：用于验证百块长文档快路径增量同步与未改子树引用复用。'));
        }
      }
      final source = SemanticNode('doc', content: blocks);
      final session = SemanticEditorSession(source);
      addTearDown(session.dispose);

      const targetIndex = 51;
      final targetId = session.editor.blocks[targetIndex].id;
      final initialSnap =
          session.editor.documentBindingState as SemanticEditorProjection;
      final initialBlocks = initialSnap.blocks;
      final initialSources = initialSnap.sources;

      var offset = (initialBlocks[targetIndex] as TextBlock).content.length;
      SemanticEditorProjection.debugFullProjectCount = 0;
      SemanticEditorProjection.debugFastPathCount = 0;
      final sw = Stopwatch()..start();
      for (var step = 0; step < 100; step++) {
        session.editor.imeReplace(
          targetId,
          offset,
          offset,
          '测',
          caretOffset: offset + 1,
        );
        offset++;
      }
      sw.stop();

      expect(SemanticEditorProjection.debugFullProjectCount, 0);
      expect(SemanticEditorProjection.debugFastPathCount, 100);

      final finalSnap =
          session.editor.documentBindingState as SemanticEditorProjection;
      expect(
        finalSnap.source.content[targetIndex].textContent,
        endsWith('测' * 100),
      );
      expect(
        sw.elapsedMilliseconds,
        lessThan(1500),
        reason: '100 块长文档 100 次击键耗时 ${sw.elapsedMilliseconds}ms 超出线性预期',
      );

      // 验证全部 99 个未改块在 blocks、sources 与语义树根子节点上均严格保持 identical 复用
      for (var i = 0; i < 100; i++) {
        if (i == targetIndex) continue;
        expect(
          identical(finalSnap.blocks[i], initialBlocks[i]),
          isTrue,
          reason: '未改块 #$i 的 EditorBlock 引用未被复用',
        );
        final id = initialBlocks[i].id;
        expect(
          identical(finalSnap.sources[id], initialSources[id]),
          isTrue,
          reason: '未改块 #$i 的 sources 节点引用未被复用',
        );
        expect(
          identical(finalSnap.source.content[i], source.content[i]),
          isTrue,
          reason: '未改块 #$i 的语义树子树未被写时复制复用',
        );
      }

      _expectEquivalentToFullProjection(finalSnap);
    });
  });
}
