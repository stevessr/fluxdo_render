/// 波次 3 回归测试：E13（图片网格语义化与容器不跨界、对象精确导出、删除对象光标与
/// 父容器保活、容器内嵌孤岛、容器劈裂保 [wrap]）+ I6（poll_codec 扩展行内 token、
/// softbreak、标题 <br>、转义选项与真实 discourse-cook.js 往返）。
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/editor.dart';
import 'package:fluxdo_render/fluxdo_render.dart';
import 'package:fluxdo_render/semantic_editor.dart';
import 'package:fluxdo_render/src/editor/input/input_rules.dart';
import 'package:fluxdo_render/src/editor/model/poll_codec.dart';

import '../helpers/discourse_token_node.dart' as node_bridge;

Future<String> _cookWithNode(String raw) async {
  final process = await Process.run(
    'node',
    [
      '-e',
      r'''
const fs = require('fs');
eval(fs.readFileSync('../../assets/cook/discourse-cook.js', 'utf8'));
__fluxdoCook.init(JSON.stringify({
  siteSettings: {
    enable_markdown_linkify: true,
    discourse_math_enabled: true,
    discourse_local_dates_enabled: true,
  },
}));
process.stdout.write(__fluxdoCook.cook(JSON.parse(process.argv[1])));
''',
      jsonEncode(raw),
    ],
    stdoutEncoding: utf8,
    stderrEncoding: utf8,
  );
  expect(process.exitCode, 0, reason: '${process.stderr}');
  return process.stdout as String;
}

Future<Map<String, dynamic>> _parseWithMathAndDate(String raw) async {
  final process = await Process.run(
    'node',
    [
      '-e',
      r'''
const fs = require('fs');
eval(fs.readFileSync('../../assets/cook/discourse-cook.js', 'utf8'));
__fluxdoCook.init(JSON.stringify({
  siteSettings: {
    enable_markdown_linkify: true,
    discourse_math_enabled: true,
    discourse_local_dates_enabled: true,
  },
}));
process.stdout.write(__fluxdoCook.parseForEditor(JSON.parse(process.argv[1])));
''',
      jsonEncode(raw),
    ],
    stdoutEncoding: utf8,
    stderrEncoding: utf8,
  );
  expect(process.exitCode, 0, reason: '${process.stderr}');
  return jsonDecode(process.stdout as String) as Map<String, dynamic>;
}

SemanticNode _imageNode(
  String src, {
  String alt = '',
  int width = 100,
  int height = 80,
  int? scale,
  String? title,
  String? href,
  Map<String, dynamic> extra = const {},
}) => SemanticNode(
  'image',
  attrs: {
    'src': src,
    'data-orig-src': src,
    'alt': alt,
    'width': width,
    'height': height,
    'scale': ?scale,
    'title': ?title,
    ...extra,
  },
  marks: [
    if (href != null) SemanticMark('link', {'href': href}),
  ],
);

void main() {
  // =========================================================================
  // 1. E13：图片网格语义化操作、semantic_pad 自动清理、同容器校验、P2-04④
  // =========================================================================
  group('E13 图片网格语义操作（P0-06 / #8c / P2-04④ / 同容器防跨界）', () {
    test('单网格文档 removeImageGrid 拆壳无损保原图属性并自动退场 semantic_pad，单步 undo 还原', () {
      final img1 = _imageNode(
        'upload://g1.png',
        alt: '图一',
        scale: 75,
        title: '标题一',
        extra: {'data-custom': 'k1'},
      );
      final img2 = _imageNode(
        'upload://g2.png',
        alt: '图二',
        extra: {'data-custom': 'k2'},
      );
      final source = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'image_grid',
            attrs: {'data-mode': 'grid', 'data-grid-extra': 'keep'},
            content: [
              SemanticNode('paragraph', content: [img1, img2]),
            ],
          ),
        ],
      );
      final session = SemanticEditorSession(source);
      addTearDown(session.dispose);

      // 初始全岛文档含虚拟 semantic_pad
      expect(session.editor.blocks.length, 2);
      expect(session.editor.blocks.last.id, 'semantic_pad');

      final gridBlock = session.editor.blocks.first as IslandBlock;
      expect(removeImageGrid(session.editor, gridBlock.id), isTrue);

      // semantic_pad 已自动退场，只剩 2 个真实图段
      expect(session.editor.blocks.length, 2);
      expect(session.editor.blocks.every((b) => b is TextBlock), isTrue);
      expect(
        session.editor.blocks.any((b) => b.id == 'semantic_pad'),
        isFalse,
      );

      // 语义树无损保留两张原图的自定义属性与 title/scale
      expect(session.tree.content.length, 2);
      final outImg1 = session.tree.content[0].content.single;
      final outImg2 = session.tree.content[1].content.single;
      expect(outImg1.attrs['data-custom'], 'k1');
      expect(outImg1.attrs['scale'], 75);
      expect(outImg1.attrs['title'], '标题一');
      expect(outImg2.attrs['data-custom'], 'k2');

      // 单步 undo 完整恢复原语义树
      session.editor.undo();
      expect(session.tree.toJson(), source.toJson());
    });

    test('moveImageOutsideGrid（多图与单图网格）保原图属性/容器并清理 semantic_pad', () {
      final img1 = _imageNode(
        'upload://m1.png',
        alt: 'A',
        extra: {'data-tag': 'm1'},
      );
      final img2 = _imageNode(
        'upload://m2.png',
        alt: 'B',
        title: '第二张',
        extra: {'data-tag': 'm2'},
      );
      final source = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'blockquote',
            attrs: {'data-q': 'q1'},
            content: [
              SemanticNode(
                'image_grid',
                attrs: {'data-mode': 'carousel'},
                content: [
                  SemanticNode('paragraph', content: [img1, img2]),
                ],
              ),
            ],
          ),
        ],
      );
      final session = SemanticEditorSession(source);
      addTearDown(session.dispose);

      final gridBlock = session.editor.blocks.first as IslandBlock;
      expect(gridBlock.containers, hasLength(1));

      // 移出第 2 张图：剩余网格与新图段均保留外层 QuoteFrame（#8c），semantic_pad 自动退场
      expect(moveImageOutsideGrid(session.editor, gridBlock.id, 1), isTrue);
      expect(session.editor.blocks.length, 2);
      expect(session.editor.blocks[0], isA<IslandBlock>());
      expect(session.editor.blocks[1], isA<TextBlock>());
      expect(session.editor.blocks[0].containers, gridBlock.containers);
      expect(session.editor.blocks[1].containers, gridBlock.containers);

      // 语义树保留 blockquote 未知属性、网格 carousel 模式与被移出图的属性
      final quote = session.tree.content.single;
      expect(quote.type, 'blockquote');
      expect(quote.attrs['data-q'], 'q1');
      expect(quote.content.length, 2);
      expect(quote.content[0].attrs['data-mode'], 'carousel');
      final movedImg = quote.content[1].content.single;
      expect(movedImg.attrs['data-tag'], 'm2');
      expect(movedImg.attrs['title'], '第二张');

      // 再移出最后一张图：整岛替换，依然留在 blockquote 内
      expect(moveImageOutsideGrid(session.editor, gridBlock.id, 0), isTrue);
      expect(session.tree.content.single.content.length, 2);
      expect(
        session.tree.content.single.content[0].content.single.attrs['data-tag'],
        'm1',
      );
    });

    test('同行多图与前后文本 addImageAtomToGrid 无损切片 head/tail 并迁移原图节点，再合并后邻图', () {
      final img1 = _imageNode(
        'upload://i1.png',
        alt: '一',
        title: '首图',
        extra: {'data-id': '1'},
      );
      final img2 = _imageNode(
        'upload://i2.png',
        alt: '二',
        extra: {'data-id': '2'},
      );
      final source = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            attrs: {'data-p': 'orig'},
            content: [
              SemanticNode('text', text: '前文', marks: [SemanticMark('strong')]),
              img1,
              img2,
              SemanticNode('text', text: '后文'),
            ],
          ),
        ],
      );
      final session = SemanticEditorSession(source);
      addTearDown(session.dispose);

      final para = session.editor.blocks.single as TextBlock;
      // offset 2 为 img1（'前文' 占 0..1）
      expect(addImageAtomToGrid(session.editor, para.id, 2), isTrue);
      expect(session.editor.blocks.length, 3);
      expect((session.editor.blocks[0] as TextBlock).content.text, '前文');
      expect(session.editor.blocks[1], isA<IslandBlock>());
      expect((session.editor.blocks[2] as TextBlock).content.text, '￼后文');

      // 校验语义树：前文保留 strong、img1 保留 title 与 data-id、后段保留 img2
      expect(session.tree.content.length, 3);
      expect(session.tree.content[0].content.single.marks.single.type, 'strong');
      final gridImg1 = session.tree.content[1].content.single.content.single;
      expect(gridImg1.attrs['data-id'], '1');
      expect(gridImg1.attrs['title'], '首图');

      // 把后段中的 img2（offset 0）加入前邻同容器网格
      final tailBlock = session.editor.blocks[2] as TextBlock;
      expect(addImageAtomToGrid(session.editor, tailBlock.id, 0), isTrue);
      final gridImages = session.tree.content[1].content.single.content;
      expect(gridImages.map((n) => n.attrs['data-id']), ['1', '2']);
      expect((session.editor.blocks[2] as TextBlock).content.text, '后文');

      // 连续两步 undo 回到初始单段
      session.editor.undo();
      session.editor.undo();
      expect(session.tree.toJson(), source.toJson());
    });

    test('Discourse 高危修订：容器内图片绝不跨界误吸外部顶层网格；P2-04④ 劈开有序列表后半段 listStart=1', () {
      final topGridImg = _imageNode('upload://top.png', alt: '顶层');
      final innerImg = _imageNode('upload://inner.png', alt: '引用内');
      final source = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'image_grid',
            attrs: {'data-mode': 'grid'},
            content: [
              SemanticNode('paragraph', content: [topGridImg]),
            ],
          ),
          SemanticNode(
            'blockquote',
            content: [
              SemanticNode('paragraph', content: [innerImg]),
            ],
          ),
        ],
      );
      final session = SemanticEditorSession(source);
      addTearDown(session.dispose);

      // 引用内图片紧贴顶层网格后方，加入网格必须在引用内部原地新建，绝不并入外部顶层网格
      final innerBlock = session.editor.blocks[1] as TextBlock;
      expect(addImageAtomToGrid(session.editor, innerBlock.id, 0), isTrue);
      final islands = session.editor.blocks.whereType<IslandBlock>().toList();
      expect(islands.length, 2);
      final topGrid = islands[0].node as ImageGridNode;
      final innerGridBlock = islands[1];
      expect(topGrid.images.length, 1, reason: '顶层网格绝不能吸收引用内图片');
      expect(innerGridBlock.containers, hasLength(1), reason: '新网格保留引用容器');
      expect((innerGridBlock.node as ImageGridNode).images.length, 1);
      expect(session.tree.content.length, 2);
      expect(session.tree.content[1].type, 'blockquote');
      expect(session.tree.content[1].content.single.type, 'image_grid');

      // P2-04④：有序列表项（listStart: 5）被图片网格劈开时后半段重置 listStart=1
      final listState = EditorState(
        blocks: [
          TextBlock(
            id: 'ol_1',
            kind: TextBlockKind.listItem,
            ordered: true,
            listStart: 5,
            content: EditableTextContent.fromInlines([
              const TextRun('前'),
              const ImageRun(src: 'upload://ol.png', alt: '图'),
              const TextRun('后'),
            ]),
          ),
        ],
      );
      addTearDown(listState.dispose);
      expect(addImageAtomToGrid(listState, 'ol_1', 1), isTrue);
      expect(listState.blocks.length, 3);
      expect((listState.blocks[0] as TextBlock).listStart, 5);
      expect((listState.blocks[2] as TextBlock).listStart, 1);
    });
  });

  // =========================================================================
  // 2. E13：容器内嵌孤岛、Markdown 导出与 #8a 容器劈裂保 [wrap]
  // =========================================================================
  group('E13 容器内嵌孤岛与 #8a 容器劈裂保 [wrap]', () {
    test('容器内孤岛投影透传 containers、docToMarkdown 连续包裹，拆容器同步更新语义树', () {
      final source = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'details',
            attrs: {'open': true},
            content: [
              SemanticNode('summary', content: [SemanticNode('text', text: '代码细节')]),
              SemanticNode('paragraph', content: [SemanticNode('text', text: '说明')]),
              SemanticNode(
                'code_block',
                attrs: {'params': 'dart'},
                content: [SemanticNode('text', text: 'main() {}')],
              ),
            ],
          ),
        ],
      );
      final session = SemanticEditorSession(source);
      addTearDown(session.dispose);

      expect(session.editor.blocks.length, 2);
      final para = session.editor.blocks[0] as TextBlock;
      final codeIsland = session.editor.blocks[1] as IslandBlock;
      expect(codeIsland.containers, para.containers);
      expect(codeIsland.containers.single, isA<DetailsFrame>());

      // 扁平 markdown_serializer 同样能导出带 containers 的 IslandBlock
      final flatMd = docToMarkdown(session.editor.blocks);
      expect(
        flatMd,
        '[details="代码细节" open]\n说明\n\n```dart\nmain() {}\n```\n[/details]',
      );

      // 修改容器内代码块节点，不丢失 containers 且保留外层 details
      session.editor.updateIslandNode(
        codeIsland.id,
        const CodeBlockNode(id: 'c1', code: 'run()', language: 'dart'),
      );
      expect(session.editor.blocks[1].containers, para.containers);
      expect(session.tree.content.single.type, 'details');
      expect(session.tree.content.single.content[2].textContent, 'run()');

      // 整选容器并拆壳（unwrapEditorContainer），段落与代码块同步迁出容器
      final containerTarget = EditorContainerTarget(
        para.id,
        para.containers.single.groupId,
      );
      final resolved = resolveEditorObject(session.editor, containerTarget)!;
      expect(resolved.blocks.length, 2, reason: '容器对象应同时覆盖段落和内嵌孤岛');
      expect(unwrapEditorContainer(session.editor, containerTarget), isTrue);
      expect(session.editor.blocks.every((b) => b.containers.isEmpty), isTrue);
      expect(session.tree.content.map((n) => n.type), ['paragraph', 'code_block']);
    });

    test('#8a: 容器被劈裂产出新 groupId 时，回退复用原 frameSources/framePaths 保留未知属性与 [wrap] 顺序', () {
      // [wrap=card] 包裹带未知属性的 blockquote，内部有 3 段；把中间段移出容器（产生 2 个分离的 QuoteFrame，后半段带新 groupId）
      final source = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'wrap',
            attrs: {'data-wrap': 'card'},
            content: [
              SemanticNode(
                'blockquote',
                attrs: {'data-quote-meta': 'keep-me'},
                content: [
                  SemanticNode('paragraph', content: [SemanticNode('text', text: '上')]),
                  SemanticNode('paragraph', content: [SemanticNode('text', text: '中')]),
                  SemanticNode('paragraph', content: [SemanticNode('text', text: '下')]),
                ],
              ),
            ],
          ),
        ],
      );
      final session = SemanticEditorSession(source);
      addTearDown(session.dispose);

      final b0 = session.editor.blocks[0] as TextBlock;
      final b1 = session.editor.blocks[1] as TextBlock;
      final b2 = session.editor.blocks[2] as TextBlock;
      final splitGroupId = nextFrameGroupId();

      // 模拟 E3 _reIdDisjointContainerRuns：中间段退出引用，后半段获得新 groupId
      session.editor.replaceBlockRange(1, 2, [
        b1.copyWith(containers: const []),
        b2.copyWith(
          containers: [b2.containers.single.withGroupId(splitGroupId)],
        ),
      ]);

      // 验证语义树：外层仍是单个 wrap=card，内部顺序为 [blockquote(上), paragraph(中), blockquote(下)]，
      // 且分离出的后半段 blockquote 完整保留原未知属性 data-quote-meta='keep-me'！
      expect(session.tree.content.length, 1);
      final wrap = session.tree.content.single;
      expect(wrap.type, 'wrap');
      expect(wrap.attrs['data-wrap'], 'card');
      expect(wrap.content.map((n) => n.type), [
        'blockquote',
        'paragraph',
        'blockquote',
      ]);
      expect(wrap.content[0].attrs['data-quote-meta'], 'keep-me');
      expect(wrap.content[2].attrs['data-quote-meta'], 'keep-me');
      expect(wrap.content[0].content.single.textContent, '上');
      expect(wrap.content[1].textContent, '中');
      expect(wrap.content[2].content.single.textContent, '下');
      expect(b0.id, session.editor.blocks[0].id);
    });
  });

  // =========================================================================
  // 3. E13：exportObjectMarkdown 与 deleteEditorObject 光标/父容器保活
  // =========================================================================
  group('E13 对象精确导出与安全删除（P0-07 / P1-35）', () {
    test('P0-07: exportObjectMarkdown 精准导出 5 大场景零拒编', () {
      final dupImg = _imageNode('upload://dup.png', alt: '重复图', width: 60, height: 40);
      final linkedImg = _imageNode(
        'upload://lnk.png',
        alt: '链图',
        width: 50,
        height: 50,
        href: 'https://example.com/img',
      );
      final gridImg1 = _imageNode(
        'upload://g1.png',
        alt: '网格一',
        width: 200,
        height: 100,
        scale: 50,
      );
      final gridImg2 = _imageNode('upload://g2.png', alt: '网格二', width: 200, height: 100);

      final source = SemanticNode(
        'doc',
        content: [
          // 1) 同段两张重复图 + 带外链行内图
          SemanticNode('paragraph', content: [dupImg, dupImg, linkedImg]),
          // 2) 图片网格
          SemanticNode(
            'image_grid',
            attrs: {'data-mode': 'grid'},
            content: [
              SemanticNode('paragraph', content: [gridImg1, gridImg2]),
            ],
          ),
          // 3) 嵌套容器（blockquote > details > paragraph + code_block）
          SemanticNode(
            'blockquote',
            content: [
              SemanticNode(
                'details',
                attrs: {'open': true},
                content: [
                  SemanticNode('summary', content: [SemanticNode('text', text: '折叠头')]),
                  SemanticNode('paragraph', content: [SemanticNode('text', text: '内段')]),
                  SemanticNode(
                    'code_block',
                    attrs: {'params': 'dart'},
                    content: [SemanticNode('text', text: 'x = 1')],
                  ),
                ],
              ),
            ],
          ),
        ],
      );
      final session = SemanticEditorSession(source);
      addTearDown(session.dispose);

      final p0 = session.editor.blocks[0] as TextBlock;
      final gridBlock = session.editor.blocks[1] as IslandBlock;
      final innerPara = session.editor.blocks[2] as TextBlock;
      final innerCode = session.editor.blocks[3] as IslandBlock;

      // 场景 1：网格单图保留 origSrc 与 scale
      expect(
        session.exportObjectMarkdown(
          EditorGridImageTarget(gridBlock.id, 0, 'upload://g1.png'),
        ),
        '![网格一|200x100,50%](upload://g1.png)',
      );

      // 场景 2：同段重复图按精确 offset 导出不报歧义
      expect(
        session.exportObjectMarkdown(
          EditorImageTarget(p0.id, 1, 'upload://dup.png'),
        ),
        '![重复图|60x40](upload://dup.png)',
      );

      // 场景 3：带外链行内图完整保留链接包裹
      expect(
        session.exportObjectMarkdown(
          EditorImageTarget(p0.id, 2, 'upload://lnk.png'),
        ),
        '[![链图|50x50](upload://lnk.png)](https://example.com/img)',
      );

      // 场景 4：容器内段落与容器内代码块独立导出不拒编、不带外层壳
      expect(
        session.exportObjectMarkdown(EditorBlockTarget(innerPara.id)),
        '内段',
      );
      expect(
        session.exportObjectMarkdown(EditorBlockTarget(innerCode.id)),
        '```dart\nx = 1\n```',
      );

      // 场景 5：嵌套内层 details 容器导出保留 summary 与内嵌代码块，不带外层 > 引用
      final detailsGroupId = innerPara.containers[1].groupId;
      final innerDetailsMd = session.exportObjectMarkdown(
        EditorContainerTarget(innerPara.id, detailsGroupId),
      );
      expect(innerDetailsMd, isNotNull);
      expect(innerDetailsMd, contains('[details="折叠头" open]'));
      expect(innerDetailsMd, contains('内段'));
      expect(innerDetailsMd, contains('```dart\nx = 1\n```'));
      expect(innerDetailsMd, isNot(startsWith('>')));
    });

    test('P1-35: deleteEditorObject 禁折叠光标落 IslandBlock 且删除嵌套唯一子容器保留父容器', () {
      // 1) 删除紧邻孤岛的段落且无其他文本段：原地整选该邻近孤岛而非把折叠光标落入 IslandBlock
      final state1 = EditorState(
        blocks: [
          const IslandBlock(
            id: 'isl_code',
            node: CodeBlockNode(id: 'c', code: 'a()', language: 'dart'),
          ),
          TextBlock(id: 'p_only', content: EditableTextContent(text: '唯一段')),
        ],
      );
      addTearDown(state1.dispose);

      expect(deleteEditorObject(state1, const EditorBlockTarget('p_only')), isTrue);
      expect(state1.blocks.whereType<IslandBlock>().single.id, 'isl_code');
      expect(state1.selection!.isCollapsed, isFalse, reason: '绝不能把折叠光标落在 IslandBlock');
      expect(state1.selection!.base, const EditorPosition(blockId: 'isl_code', offset: 0));
      expect(state1.selection!.extent, const EditorPosition(blockId: 'isl_code', offset: 1));

      // 2) 删除嵌套容器内唯一子容器：保留外层 QuoteFrame 不蒸发
      const outer = QuoteFrame(groupId: 'q_outer');
      const inner = DetailsFrame(groupId: 'd_inner', summary: '内');
      final state2 = EditorState(
        blocks: [
          TextBlock(
            id: 'p_in',
            content: EditableTextContent(text: '内容'),
            containers: const [outer, inner],
          ),
        ],
      );
      addTearDown(state2.dispose);

      expect(
        deleteEditorObject(state2, const EditorContainerTarget('p_in', 'd_inner')),
        isTrue,
      );
      expect(state2.blocks.single, isA<TextBlock>());
      expect(
        state2.blocks.single.containers,
        const [outer],
        reason: '删除唯一子容器后必须保留外层父容器',
      );
      expect(state2.selection!.isCollapsed, isTrue);
    });
  });

  // =========================================================================
  // 4. I6：poll_codec 引擎侧（P1-49 / #C5 / Discourse 修订 + 真实 bundle 往返）
  // =========================================================================
  group('I6 poll_codec 扩展行内 token、softbreak、标题 <br> 与转义往返（P1-49 / #C5）', () {
    test('真实 discourse-cook.js 2 轮往返：标题 <br> & >、softbreak 多行、转义选项、多反引号代码、#dev/date/math', () async {
      const raw = '[poll type=regular results=always]\n'
          '# > 标题一<br>标题二\n'
          r'* 选项A #dev $x+1$ [date=2026-05-01]'
          '\n'
          r'* \*字面星号\* 和 ``a`b``'
          '\n'
          '* 第一行\n'
          '  第二行\n'
          '* 硬换行<br>同段\n'
          '[/poll]';

      final originCooked = await _cookWithNode(raw);
      var currentRaw = raw;
      for (var round = 0; round < 2; round++) {
        final parsed = await _parseWithMathAndDate(currentRaw);
        final doc = const SemanticDocumentCodec().parseTokens(
          parsed['tokens'] as List<dynamic>,
        );
        expect(doc.content.single.type, 'poll');
        final session = SemanticEditorSession(doc);
        addTearDown(session.dispose);

        final pollIsland = session.editor.blocks.whereType<IslandBlock>().single;
        final poll = pollIsland.node as PollNode;
        // 触发真实重建路径（绕过未修改 rawMarkdown 缓存）
        final rebuilt = serializePollNode(
          PollNode(
            id: poll.id,
            pollName: poll.pollName,
            title: poll.title,
            rawHtml: poll.rawHtml,
          ),
        );
        expect(rebuilt, contains('# > 标题一<br>标题二'));
        expect(rebuilt, contains('#dev'));
        expect(rebuilt, contains(r'$x+1$'));
        expect(rebuilt, contains('[date=2026-05-01]'));
        expect(rebuilt, contains(r'\*字面星号\*'));
        expect(rebuilt, contains('``a`b``'));
        expect(rebuilt, contains('* 第一行\n  第二行'));
        expect(rebuilt, contains('* 硬换行<br>同段'));

        final recooked = await _cookWithNode(rebuilt);
        expect(recooked, originCooked, reason: '第 ${round + 1} 轮再 cook 必须与原 cooked 完全一致');
        currentRaw = rebuilt;
      }
    });

    test('poll_codec 支持 asciimath（span.asciimath -> %...%）并继续拒绝未知/危险 html_inline token', () async {
      // 1) math_inline(mathType: asciimath) 往返保留 %a/b%
      final asciiTokens = <Map<String, dynamic>>[
        {
          'type': 'poll_open',
          'nesting': 1,
          'attrs': [
            ['class', 'poll'],
            ['data-poll-name', 'poll'],
            ['data-poll-status', 'open'],
          ],
        },
        {
          'type': 'poll_container_open',
          'nesting': 1,
          'attrs': [
            ['class', 'poll-container'],
          ],
        },
        {'type': 'bullet_list_open', 'nesting': 1},
        {
          'type': 'list_item_open',
          'nesting': 1,
          'attrs': [
            ['data-poll-option-id', 'opt1'],
          ],
        },
        {'type': 'paragraph_open', 'nesting': 1},
        {
          'type': 'inline',
          'nesting': 0,
          'children': [
            {'type': 'text', 'nesting': 0, 'content': '公式 '},
            {
              'type': 'math_inline',
              'nesting': 0,
              'content': 'a/b',
              'meta': {'mathType': 'asciimath'},
            },
          ],
        },
        {'type': 'paragraph_close', 'nesting': -1},
        {'type': 'list_item_close', 'nesting': -1},
        {'type': 'bullet_list_close', 'nesting': -1},
        {'type': 'poll_container_close', 'nesting': -1},
        {'type': 'poll_close', 'nesting': -1},
      ];
      final poll = importSemanticPollTokenNode(asciiTokens);
      expect(poll, isNotNull);
      expect(poll!.rawHtml, contains('<span class="asciimath">a/b</span>'));
      expect(serializePollNode(poll), '[poll]\n* 公式 %a/b%\n[/poll]');

      // 2) 非 <br> 的危险 html_inline 必须拒绝导入返回 null
      final badDto = await node_bridge.parse('[poll]\n* A\n[/poll]');
      final badTokens = List<dynamic>.from(badDto['tokens'] as List<dynamic>);
      final inlineTok =
          badTokens.firstWhere((t) => t['type'] == 'inline') as Map<String, dynamic>;
      inlineTok['children'] = [
        {'type': 'html_inline', 'nesting': 0, 'content': '<script>x</script>'},
      ];
      expect(importSemanticPollTokenNode(badTokens), isNull);
    });

    test('poll 选项精准 `<` 转义：非标签 `<测试>` 保留原样过哈希校验，`<script>` 转义为 `\\<script>`', () async {
      const raw = '[poll type=regular results=always]\n'
          '* 模拟甲 & <测试>\n'
          '* 含 \\<script> 字面标签\n'
          '[/poll]';
      final originCooked = await _cookWithNode(raw);
      final parsed = await _parseWithMathAndDate(raw);
      final doc = const SemanticDocumentCodec().parseTokens(
        parsed['tokens'] as List<dynamic>,
      );
      final session = SemanticEditorSession(doc);
      addTearDown(session.dispose);

      final poll =
          session.editor.blocks.whereType<IslandBlock>().single.node as PollNode;
      final rebuilt = serializePollNode(
        PollNode(
          id: poll.id,
          pollName: poll.pollName,
          title: poll.title,
          rawHtml: poll.rawHtml,
        ),
      );
      expect(rebuilt, contains('* 模拟甲 & <测试>'));
      expect(rebuilt, contains(r'* 含 \<script> 字面标签'));
      final recooked = await _cookWithNode(rebuilt);
      expect(recooked, originCooked);
    });
  });

  // =========================================================================
  // 5. #148 验收返修回归：B1（容器内多段插入孤岛共享 groupId）+ B2（实时 Auto-Linkify）
  // =========================================================================
  group('验收返修回归（#148 B1 / B2）', () {
    test('B1: 容器多段首部/中部插入孤岛占位并 resolve，全部新旧块保持同一容器 groupId 不分裂', () {
      final source = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'blockquote',
            content: [
              SemanticNode('paragraph', content: [SemanticNode('text', text: '第一段')]),
              SemanticNode('paragraph', content: [SemanticNode('text', text: '第二段')]),
            ],
          ),
        ],
      );
      final session = SemanticEditorSession(source);
      addTearDown(session.dispose);

      final first = session.editor.blocks[0] as TextBlock;
      final second = session.editor.blocks[1] as TextBlock;
      final originalGroupId = first.containers.single.groupId;
      expect(second.containers.single.groupId, originalGroupId);

      // 在首段段首（offset: 0）插入孤岛占位：新块位于未改动兄弟块 second 之前，
      // 必须复用到同一个 originalGroupId 而不是分裂出新 groupId。
      session.insertTransientAtSelection(
        'upload_head',
        SemanticNode('upload'),
        selection: EditorSelection.collapsed(
          EditorPosition(blockId: first.id, offset: 0),
        ),
      );
      expect(session.editor.blocks.length, 3);
      expect(session.editor.blocks[0], isA<IslandBlock>());
      expect(
        session.editor.blocks
            .map((b) => b.containers.single.groupId)
            .toSet(),
        {originalGroupId},
      );

      // 替换为另一孤岛（code_block），容器仍不断裂且保留原 groupId
      session.resolveTransient(
        'upload_head',
        SemanticNode(
          'code_block',
          attrs: {'params': 'dart'},
          content: [SemanticNode('text', text: 'ok()')],
        ),
      );
      expect(session.editor.blocks.length, 3);
      expect(session.editor.blocks[0], isA<IslandBlock>());
      expect(
        session.editor.blocks
            .map((b) => b.containers.single.groupId)
            .toSet(),
        {originalGroupId},
      );
      expect(session.tree.content.single.type, 'blockquote');
      expect(
        session.tree.content.single.content.map((n) => n.type),
        ['code_block', 'paragraph', 'paragraph'],
      );
    });

    test('B2: SemanticEditorSession 下实时 Auto-Linkify（空格/回车）写回 markup:linkify、零拒编且裸链导出', () {
      final session = SemanticEditorSession(
        SemanticNode(
          'doc',
          content: [
            SemanticNode(
              'paragraph',
              content: [SemanticNode('text', text: '访问 https://example.com')],
            ),
          ],
        ),
      );
      addTearDown(session.dispose);

      final b0 = session.editor.blocks.single as TextBlock;
      session.editor.updateSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: b0.id, offset: b0.content.length),
        ),
      );

      // 1) 空格触发实时 Auto-Linkify（经 input_rules）
      session.editor.insertText(' ');
      expect(
        tryApplyInputRules(session.editor, b0.id, typedChar: ' '),
        InputRuleOutcome.applied,
      );

      final para0 = session.tree.content.single;
      final linkNode0 = para0.content.firstWhere(
        (n) => n.marks.any((m) => m.type == 'link'),
      );
      final linkMark0 = linkNode0.marks.firstWhere((m) => m.type == 'link');
      expect(linkMark0.attrs['href'], 'https://example.com');
      expect(linkMark0.attrs['markup'], 'linkify');
      expect(session.editor.exportMarkdown(), '访问 https://example.com ');

      // 2) 回车触发实时 Auto-Linkify（www. 经 splitBlock、邮箱经 insertNewline 软换行）
      session.editor.insertText('www.example.com');
      session.editor.splitBlock();
      session.editor.enterInsertsSoftBreak = true;
      session.editor.insertText('a@example.com');
      session.editor.insertNewline();

      final exported = session.editor.exportMarkdown();
      expect(exported, contains('访问 https://example.com www.example.com'));
      expect(exported, contains('a@example.com'));
      expect(exported, isNot(contains('[https://example.com](')));
      expect(exported, isNot(contains('[www.example.com](')));
      expect(exported, isNot(contains('[a@example.com](')));

      // 3) 把自动链改为显式链接后清除 markup:linkify；且同段再输入同 href 裸链不互相污染
      final p0Now = session.editor.blocks.first as TextBlock;
      final urlStart = p0Now.content.text.indexOf('https://example.com');
      final urlEnd = urlStart + 'https://example.com'.length;
      session.editor.updateSelection(
        EditorSelection(
          base: EditorPosition(blockId: p0Now.id, offset: urlStart),
          extent: EditorPosition(blockId: p0Now.id, offset: urlEnd),
        ),
      );
      session.editor.applyLink('https://example.com');
      final updatedLink = session.tree.content.first.content.firstWhere(
        (n) => n.text == 'https://example.com',
      );
      final updatedMark = updatedLink.marks.firstWhere((m) => m.type == 'link');
      expect(updatedMark.attrs['href'], 'https://example.com');
      expect(updatedMark.attrs.containsKey('markup'), isFalse);
      expect(
        session.editor.exportMarkdown(),
        contains('[https://example.com](https://example.com)'),
      );

      // 在同段末尾再次输入完全相同 href 的裸链，candidates 不会误复用上面的显式 link mark
      final p0After = session.editor.blocks.first as TextBlock;
      session.editor.updateSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: p0After.id, offset: p0After.content.length),
        ),
      );
      session.editor.insertText(' https://example.com ');
      expect(
        tryApplyInputRules(session.editor, p0After.id, typedChar: ' '),
        InputRuleOutcome.applied,
      );
      final linkNodes = session.tree.content.first.content
          .where((n) => n.text == 'https://example.com')
          .toList();
      expect(linkNodes.length, 2);
      expect(
        linkNodes[0].marks.firstWhere((m) => m.type == 'link').attrs['markup'],
        isNull,
      );
      expect(
        linkNodes[1].marks.firstWhere((m) => m.type == 'link').attrs['markup'],
        'linkify',
      );
    });
  });
}
