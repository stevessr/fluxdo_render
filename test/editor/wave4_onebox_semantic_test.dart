import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/fluxdo_render.dart';
import 'package:fluxdo_render/semantic_editor.dart';
import 'package:fluxdo_render/src/editor/model/editable_text_content.dart';
import 'package:fluxdo_render/src/editor/model/editor_state.dart';

/// 调用真实编译后的 `assets/cook/discourse-cook.js` 解析编辑器 token 与阅读态 cooked。
Future<({List<dynamic> tokens, String cooked})> _parseAndCook(
  String raw,
) async {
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
    markdown_linkify_tlds: 'com|net|org|io|dev|me|do',
    traditional_markdown_linebreaks: false,
    enable_mentions: true,
    enable_emoji: true,
    emoji_set: 'twitter',
    spoiler_enabled: true,
    max_oneboxes_per_post: 10,
  }
}));
const raw = JSON.parse(process.argv[1]);
const dto = JSON.parse(__fluxdoCook.parseForEditor(raw));
const cooked = __fluxdoCook.cook(raw);
process.stdout.write(JSON.stringify({ tokens: dto.tokens, cooked }));
''',
      jsonEncode(raw),
    ],
    stdoutEncoding: utf8,
    stderrEncoding: utf8,
  );
  expect(process.exitCode, 0, reason: '${process.stderr}');
  final map = jsonDecode(process.stdout as String) as Map<String, dynamic>;
  return (
    tokens: map['tokens'] as List<dynamic>,
    cooked: map['cooked'] as String,
  );
}

Future<({SemanticNode doc1, String out1, String out2, String cooked})>
_expectTwoRoundTrips(String raw) async {
  const codec = SemanticDocumentCodec();
  final r0 = await _parseAndCook(raw);
  final doc1 = codec.parseTokens(r0.tokens);
  final out1 = codec.serialize(doc1);
  final r1 = await _parseAndCook(out1);
  expect(
    r1.cooked,
    r0.cooked,
    reason: '第 1 轮往返 cooked 不一致\nraw: $raw\nout1: $out1',
  );

  final doc2 = codec.parseTokens(r1.tokens);
  final out2 = codec.serialize(doc2);
  final r2 = await _parseAndCook(out2);
  expect(
    r2.cooked,
    r0.cooked,
    reason: '第 2 轮往返 cooked 不一致\nout1: $out1\nout2: $out2',
  );
  expect(out2, out1, reason: '第 2 轮序列化未收敛幂等');
  return (doc1: doc1, out1: out1, out2: out2, cooked: r0.cooked);
}

const _sampleOneboxHtml =
    '<aside class="onebox allowlistedgeneric" data-onebox-src="https://example.com/article">'
    '<header class="source"><a href="https://example.com">example.com</a></header>'
    '<article class="onebox-body"><h3><a href="https://example.com/article">示例文章标题</a></h3>'
    '<p>这是示例摘要内容</p></article></aside>';

const _sampleQuoteOneboxHtml =
    '<aside class="quote no-group" data-username="sam" data-post="2" data-topic="123">'
    '<div class="title"><a href="https://linux.do/t/topic/123/2">站内话题</a></div>'
    '<blockquote><p>引用预览正文</p></blockquote></aside>';

const _sampleLazyVideoHtml =
    '<div class="youtube-onebox lazy-video-container" '
    'data-video-id="dQw4w9WgXcQ" data-video-title="测试视频" '
    'data-provider-name="youtube">'
    '<a href="https://www.youtube.com/watch?v=dQw4w9WgXcQ" target="_blank"></a></div>';

void main() {
  const codec = SemanticDocumentCodec();

  group('I12-1: bundle leading_space 透传与 guarded cook 往返', () {
    test('行首空格抑制块级 onebox 在真实 bundle 下 2 轮守恒', () async {
      final res = await _expectTwoRoundTrips(' https://example.com/article');
      expect(res.cooked, contains('inline-onebox-loading'));
      expect(res.cooked, isNot(contains('class="onebox"')));
      expect(res.out1, ' https://example.com/article');

      // 前导空格已被保留为 text(' ')，不能被升级为块级 onebox。
      final session = SemanticEditorSession(res.doc1);
      addTearDown(session.dispose);
      final blockId = session.editor.blocks.first.id;
      expect(
        session.promoteLinkToOnebox(
          blockId: blockId,
          start: 1,
          end: 28,
          url: 'https://example.com/article',
          html: _sampleOneboxHtml,
        ),
        isFalse,
      );
    });

    test('软换行与硬换行后的行首空格链接 2 轮守恒', () async {
      final soft = await _expectTwoRoundTrips(
        '第一行\n https://example.com/article',
      );
      expect(soft.cooked, contains('inline-onebox-loading'));
      expect(soft.out1, '第一行\n https://example.com/article');

      final hard = await _expectTwoRoundTrips(
        '第一行  \n https://example.com/article',
      );
      expect(hard.cooked, contains('inline-onebox-loading'));
      expect(hard.out1, '第一行  \n https://example.com/article');
    });

    test('无前导空格独行裸链不插多余空格并保持块级 onebox 资格', () async {
      final res = await _expectTwoRoundTrips('https://example.com/article');
      expect(res.cooked, contains('class="onebox"'));
      expect(res.out1, 'https://example.com/article');
    });
  });

  group('I12-2: SemanticSchema 校验 onebox 与 onebox_inline', () {
    test('合法 onebox / onebox_inline（含外层样式与 cssClass）通过校验', () {
      final doc = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'onebox',
            attrs: {
              'url': 'https://example.com/article',
              'html': _sampleOneboxHtml,
            },
          ),
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode(
                'onebox_inline',
                attrs: {
                  'url': 'https://example.com/deep/path',
                  'title': '深链标题',
                  'cssClass': 'custom-onebox',
                },
                marks: [SemanticMark('em'), SemanticMark('strong')],
              ),
            ],
          ),
        ],
      );
      expect(() => SemanticSchema().check(doc), returnsNormally);
    });

    test('缺少必需字段、不安全 URL 或非法嵌套均拒绝', () {
      final schema = SemanticSchema();

      expect(
        () => schema.check(
          SemanticNode(
            'doc',
            content: [
              SemanticNode('onebox', attrs: {'url': 'https://example.com/a'}),
            ],
          ),
        ),
        throwsA(isA<SemanticCodecUnsupported>()),
      );

      expect(
        () => schema.check(
          SemanticNode(
            'doc',
            content: [
              SemanticNode(
                'onebox',
                attrs: {'url': 'javascript:alert(1)', 'html': '<div>x</div>'},
              ),
            ],
          ),
        ),
        throwsA(isA<SemanticCodecUnsupported>()),
      );

      expect(
        () => schema.check(
          SemanticNode(
            'doc',
            content: [
              SemanticNode(
                'onebox',
                attrs: {
                  'url': 'https://example.com/a b',
                  'html': '<div>x</div>',
                },
              ),
            ],
          ),
        ),
        throwsA(isA<SemanticCodecUnsupported>()),
      );

      expect(
        () => schema.check(
          SemanticNode(
            'doc',
            content: [
              SemanticNode(
                'paragraph',
                content: [
                  SemanticNode(
                    'onebox_inline',
                    attrs: {'url': 'https://example.com/a'},
                  ),
                ],
              ),
            ],
          ),
        ),
        throwsA(isA<SemanticCodecUnsupported>()),
      );

      expect(
        () => schema.check(
          SemanticNode(
            'doc',
            content: [
              SemanticNode(
                'paragraph',
                content: [
                  SemanticNode(
                    'onebox_inline',
                    attrs: {
                      'url': 'data:text/html,<h1>x</h1>',
                      'title': 'bad',
                    },
                  ),
                ],
              ),
            ],
          ),
        ),
        throwsA(isA<SemanticCodecUnsupported>()),
      );

      expect(
        () => schema.check(
          SemanticNode(
            'doc',
            content: [
              SemanticNode(
                'paragraph',
                content: [
                  SemanticNode(
                    'onebox_inline',
                    attrs: {
                      'url': 'https://example.com/a',
                      'title': '标题',
                    },
                    marks: [
                      SemanticMark('link', {'href': 'https://other.com'}),
                    ],
                  ),
                ],
              ),
            ],
          ),
        ),
        throwsA(isA<SemanticCodecUnsupported>()),
      );

      expect(
        () => schema.check(
          SemanticNode(
            'doc',
            content: [
              SemanticNode(
                'paragraph',
                content: [
                  SemanticNode(
                    'onebox_inline',
                    attrs: {
                      'url': 'https://example.com/a',
                      'title': '标题',
                    },
                    marks: [SemanticMark('code')],
                  ),
                ],
              ),
            ],
          ),
        ),
        throwsA(isA<SemanticCodecUnsupported>()),
      );
    });
  });

  group('I12-3: onebox / onebox_inline 序列化与真实 cook 验证', () {
    test('块级 onebox 独占行导出且文末补空段不留多余空行', () async {
      final doc = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [SemanticNode('text', text: '前文')],
          ),
          SemanticNode(
            'onebox',
            attrs: {
              'url': 'https://example.com/article',
              'html': _sampleOneboxHtml,
            },
          ),
          SemanticNode(
            'paragraph',
            content: [SemanticNode('text', text: '后文')],
          ),
        ],
      );
      final md = codec.serialize(doc);
      expect(md, '前文\n\nhttps://example.com/article\n\n后文');
      final r = await _parseAndCook(md);
      expect(r.cooked, contains('class="onebox"'));

      final docTrailingEmpty = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'onebox',
            attrs: {
              'url': 'https://example.com/article',
              'html': _sampleOneboxHtml,
            },
          ),
          SemanticNode('paragraph'),
        ],
      );
      expect(codec.serialize(docTrailingEmpty), 'https://example.com/article');
    });

    test('onebox_inline 自动补边界空格、不重复加空格且兼容外层 marks', () async {
      final inlineNode = SemanticNode(
        'onebox_inline',
        attrs: {'url': 'https://example.com/article', 'title': '示例标题'},
      );

      // 前后紧贴中文 → 补单空格，真实 cook 不吞后文。
      final mdTight = codec.serialize(
        SemanticNode(
          'doc',
          content: [
            SemanticNode(
              'paragraph',
              content: [
                SemanticNode('text', text: '前'),
                inlineNode,
                SemanticNode('text', text: '后'),
              ],
            ),
          ],
        ),
      );
      expect(mdTight, '前 https://example.com/article 后');
      final cookedTight = (await _parseAndCook(mdTight)).cooked;
      expect(
        cookedTight,
        contains('href="https://example.com/article"'),
      );
      expect(cookedTight, contains('后</p>'));

      // 前后已有空格 → 不重复加双空格。
      final mdSpaced = codec.serialize(
        SemanticNode(
          'doc',
          content: [
            SemanticNode(
              'paragraph',
              content: [
                SemanticNode('text', text: '前 '),
                inlineNode,
                SemanticNode('text', text: ' 后'),
              ],
            ),
          ],
        ),
      );
      expect(mdSpaced, '前 https://example.com/article 后');

      // 连续两个 onebox_inline → 中间补单空格。
      final mdDouble = codec.serialize(
        SemanticNode(
          'doc',
          content: [
            SemanticNode(
              'paragraph',
              content: [
                inlineNode,
                SemanticNode(
                  'onebox_inline',
                  attrs: {'url': 'https://example.com/second', 'title': '第二篇'},
                ),
              ],
            ),
          ],
        ),
      );
      expect(mdDouble, 'https://example.com/article https://example.com/second');

      // 外层 strong 独立包裹：绝不输出 `** https://...**` 导致粗体失效。
      final strongMark = SemanticMark('strong');
      final mdStrongSolo = codec.serialize(
        SemanticNode(
          'doc',
          content: [
            SemanticNode(
              'paragraph',
              content: [
                SemanticNode(
                  'onebox_inline',
                  attrs: {
                    'url': 'https://example.com/article',
                    'title': '示例标题',
                  },
                  marks: [strongMark],
                ),
              ],
            ),
          ],
        ),
      );
      expect(mdStrongSolo, '**https://example.com/article**');
      final cookedStrongSolo = (await _parseAndCook(mdStrongSolo)).cooked;
      expect(cookedStrongSolo, contains('<strong><a href="https://example.com/article"'));

      // 外层 strong 且紧贴后文：空格必须落在闭 ** 之外，防止 linkify 吞并 `**后`。
      final mdStrongAdjacent = codec.serialize(
        SemanticNode(
          'doc',
          content: [
            SemanticNode(
              'paragraph',
              content: [
                SemanticNode('text', text: '前'),
                SemanticNode(
                  'onebox_inline',
                  attrs: {
                    'url': 'https://example.com/article',
                    'title': '示例标题',
                  },
                  marks: [strongMark],
                ),
                SemanticNode('text', text: '后'),
              ],
            ),
          ],
        ),
      );
      expect(mdStrongAdjacent, '前**https://example.com/article** 后');
      final cookedStrongAdj = (await _parseAndCook(mdStrongAdjacent)).cooked;
      expect(cookedStrongAdj, contains('<strong><a href="https://example.com/article"'));
      expect(cookedStrongAdj, contains('</strong> 后</p>'));

      // 同一 strong 跨前文、onebox_inline 与后文。
      final mdStrongShared = codec.serialize(
        SemanticNode(
          'doc',
          content: [
            SemanticNode(
              'paragraph',
              content: [
                SemanticNode('text', text: '前', marks: [strongMark]),
                SemanticNode(
                  'onebox_inline',
                  attrs: {
                    'url': 'https://example.com/article',
                    'title': '示例标题',
                  },
                  marks: [strongMark],
                ),
                SemanticNode('text', text: '后', marks: [strongMark]),
              ],
            ),
          ],
        ),
      );
      expect(mdStrongShared, '**前 https://example.com/article 后**');
      final cookedStrongShared = (await _parseAndCook(mdStrongShared)).cooked;
      expect(cookedStrongShared, contains('<strong>前 <a href="https://example.com/article"'));
      expect(cookedStrongShared, contains(' 后</strong>'));
    });

    test('onebox_inline 紧跟 hashtag/mention/emoji/html_inline 时补单空格且不被 URL 吞并', () async {
      // 刻意采用 `/` 结尾 URL 验证不依赖后续原子自身的 `_outEndsWithBoundary` 判断。
      final trailingSlashOnebox = SemanticNode(
        'onebox_inline',
        attrs: {'url': 'https://example.com/article/', 'title': '示例标题'},
      );
      final md = codec.serialize(
        SemanticNode(
          'doc',
          content: [
            SemanticNode(
              'paragraph',
              content: [
                trailingSlashOnebox,
                SemanticNode('hashtag', attrs: {'ref': 'dev', 'href': ''}),
                SemanticNode('hard_break', attrs: {'soft': true}),
                trailingSlashOnebox,
                SemanticNode(
                  'mention',
                  attrs: {'username': 'alice', 'href': '/u/alice'},
                ),
                SemanticNode('hard_break', attrs: {'soft': true}),
                trailingSlashOnebox,
                SemanticNode(
                  'emoji',
                  attrs: {'name': 'smile', 'url': '/images/emoji/smile.png'},
                ),
                SemanticNode('hard_break', attrs: {'soft': true}),
                trailingSlashOnebox,
                SemanticNode(
                  'html_inline',
                  attrs: {'tag': 'kbd', 'htmlAttrs': <String, dynamic>{}},
                  content: [SemanticNode('text', text: 'Enter')],
                ),
              ],
            ),
          ],
        ),
      );
      expect(
        md,
        'https://example.com/article/ #dev\n'
        'https://example.com/article/ @alice\n'
        'https://example.com/article/ :smile:\n'
        'https://example.com/article/ <kbd>Enter</kbd>',
      );
      final cooked = (await _parseAndCook(md)).cooked;
      expect(cooked, isNot(contains('article/#dev')));
      expect(cooked, isNot(contains('article/@alice')));
      expect(cooked, isNot(contains('article/:smile:')));
      expect(cooked, contains('class="hashtag-raw"'));
      expect(cooked, contains('class="mention"'));
      expect(cooked, contains('class="emoji"'));
      expect(cooked, contains('<kbd>Enter</kbd>'));
    });
  });

  group('I12-4: 块级与行内投影及编辑保真', () {
    test('block_projection 支持标准 OneboxNode、QuoteCardNode、LazyVideoNode 与兜底', () {
      final doc = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'onebox',
            attrs: {
              'url': 'https://example.com/article',
              'html': _sampleOneboxHtml,
            },
          ),
          SemanticNode(
            'onebox',
            attrs: {
              'url': 'https://linux.do/t/topic/123/2',
              'html': _sampleQuoteOneboxHtml,
            },
          ),
          SemanticNode(
            'onebox',
            attrs: {
              'url': 'https://www.youtube.com/watch?v=dQw4w9WgXcQ',
              'html': _sampleLazyVideoHtml,
            },
          ),
          SemanticNode(
            'onebox',
            attrs: {
              'url': 'https://example.com/fallback',
              'html': '<div class="custom-card">简单卡片</div>',
            },
          ),
        ],
      );
      final projection = SemanticEditorProjection.project(doc);
      final islands = projection.blocks.whereType<IslandBlock>().toList();
      expect(islands, hasLength(4));

      final card = islands[0].node as OneboxNode;
      expect(card.url, 'https://example.com/article');
      expect(card.title, '示例文章标题');
      expect(card.description, '这是示例摘要内容');
      expect(card.sourceName, 'example.com');

      final quoteCard = islands[1].node as QuoteCardNode;
      expect(quoteCard.username, 'sam');
      expect(quoteCard.oneboxUrl, 'https://linux.do/t/topic/123/2');

      final video = islands[2].node as LazyVideoNode;
      expect(video.videoId, 'dQw4w9WgXcQ');
      expect(video.url, 'https://www.youtube.com/watch?v=dQw4w9WgXcQ');

      final fallback = islands[3].node as OneboxNode;
      expect(fallback.kind, OneboxKind.defaultKind);
      expect(fallback.url, 'https://example.com/fallback');
      expect(fallback.rawHtml, '<div class="custom-card">简单卡片</div>');
    });

    test('inline_projection 投影 onebox_inline 为 LinkRun(isOneboxLink: true) 且周边编辑保真', () {
      final doc = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode('text', text: '参考 '),
              SemanticNode(
                'onebox_inline',
                attrs: {
                  'url': 'https://example.com/article',
                  'title': '示例文章',
                  'cssClass': 'special-preview',
                },
                marks: [SemanticMark('strong')],
              ),
              SemanticNode('text', text: ' 结束'),
            ],
          ),
        ],
      );
      final session = SemanticEditorSession(doc);
      addTearDown(session.dispose);

      final block = session.editor.blocks.single as TextBlock;
      final atom = block.content.atoms[3];
      expect(atom, isA<LinkRun>());
      final link = atom as LinkRun;
      expect(link.isOneboxLink, isTrue);
      expect(link.href, 'https://example.com/article');
      expect(link.children, [const TextRun('示例文章')]);
      expect(
        block.content.marks.any(
          (m) => m.kind == MarkKind.strong && m.start == 3 && m.end == 4,
        ),
        isTrue,
      );

      // 在段末正常输入文字后，onebox_inline 的 cssClass 与 strong mark 必须完整保真。
      session.editor.updateSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: block.id, offset: block.content.length),
        ),
      );
      session.editor.insertText('！');

      final para = session.tree.content.single;
      final kept = para.content.firstWhere((n) => n.type == 'onebox_inline');
      expect(kept.attrs['cssClass'], 'special-preview');
      expect(kept.marks.map((m) => m.type), ['strong']);
      expect(
        codec.serialize(session.tree),
        '参考 **https://example.com/article** 结束！',
      );
    });
  });

  group('I12-5: SemanticEditorSession 5 个公开方法与历史/容器/选区契约', () {
    test('replaceBlockWithNode (#C6)：支持容器内精确路径替换与 recordHistory 双模式', () {
      final doc = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'quote',
            attrs: {'username': 'alice', 'postNumber': 1, 'topicId': 99},
            content: [
              SemanticNode(
                'paragraph',
                content: [SemanticNode('text', text: '前段')],
              ),
              SemanticNode(
                'onebox',
                attrs: {
                  'url': 'https://example.com/article',
                  'html': _sampleOneboxHtml,
                },
              ),
              SemanticNode(
                'paragraph',
                content: [SemanticNode('text', text: '后段')],
              ),
            ],
          ),
        ],
      );
      final session = SemanticEditorSession(doc);
      addTearDown(session.dispose);

      final beforeBlocks = session.editor.blocks;
      expect(beforeBlocks, hasLength(3));
      final frameGroupId = beforeBlocks[0].containers.single.groupId;
      final oneboxBlockId = beforeBlocks[1].id;
      final firstId = beforeBlocks[0].id;
      final thirdId = beforeBlocks[2].id;

      final replacement = SemanticNode(
        'paragraph',
        content: [SemanticNode('text', text: '已替换')],
      );
      expect(
        session.replaceBlockWithNode(
          oneboxBlockId,
          replacement,
          recordHistory: true,
        ),
        isTrue,
      );

      // 兄弟块 ID 与外层 QuoteCardFrame 均完整复用。
      expect(session.editor.blocks, hasLength(3));
      expect(session.editor.blocks[0].id, firstId);
      expect(session.editor.blocks[2].id, thirdId);
      expect(
        session.editor.blocks[1].containers.single.groupId,
        frameGroupId,
      );
      expect(
        codec.serialize(session.tree),
        '[quote="alice, post:1, topic:99"]\n前段\n\n已替换\n\n后段\n\n[/quote]',
      );

      // 单步 Undo/Redo 精确往返。
      expect(session.editor.canUndo, isTrue);
      session.editor.undo();
      expect(session.tree.content.single.content[1].type, 'onebox');
      session.editor.redo();
      expect(session.tree.content.single.content[1].type, 'paragraph');

      // 非法参数安全返回 false，不修改文档。
      expect(
        session.replaceBlockWithNode(
          'missing_block',
          SemanticNode('paragraph'),
        ),
        isFalse,
      );
      expect(
        session.replaceBlockWithNode(
          firstId,
          SemanticNode('text', text: '非法行内'),
        ),
        isFalse,
      );
      expect(
        session.replaceBlockWithNode(
          firstId,
          SemanticNode(
            'onebox',
            attrs: {'url': 'javascript:alert(1)', 'html': '<div>x</div>'},
          ),
        ),
        isFalse,
      );
    });

    test('promoteLinkToOnebox：文末补空段、recordHistory:false 不污染撤销/重做栈', () {
      final url = 'https://example.com/article';
      final doc = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [SemanticNode('text', text: '第一段')],
          ),
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode(
                'text',
                text: url,
                marks: [
                  SemanticMark('link', {'href': url, 'markup': 'linkify'}),
                ],
              ),
            ],
          ),
        ],
      );
      final session = SemanticEditorSession(doc);
      addTearDown(session.dispose);

      // 先制造 1 步 undo + 1 步 redo 栈以验证 recordHistory:false 零污染。
      final firstId = session.editor.blocks[0].id;
      final linkBlockId = session.editor.blocks[1].id;
      session.editor.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: firstId, offset: 3)),
      );
      session.editor.insertText('A');
      session.editor.sealHistory();
      session.editor.insertText('B');
      session.editor.sealHistory();
      session.editor.undo();
      expect(session.editor.canUndo, isTrue);
      expect(session.editor.canRedo, isTrue);

      // 将光标放在链接段内再升级。
      session.editor.updateSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: linkBlockId, offset: url.length),
        ),
      );
      expect(
        session.promoteLinkToOnebox(
          blockId: linkBlockId,
          start: 0,
          end: url.length,
          url: url,
          html: _sampleOneboxHtml,
          appendTrailingParagraph: true,
          recordHistory: false,
        ),
        isTrue,
      );

      // 升级后文末自动补空段，光标落到新空段 offset 0，undo/redo 栈完好未变。
      expect(session.tree.content.map((n) => n.type), [
        'paragraph',
        'onebox',
        'paragraph',
      ]);
      expect(session.editor.blocks, hasLength(3));
      final trailingBlock = session.editor.blocks[2] as TextBlock;
      expect(trailingBlock.content.text, isEmpty);
      expect(
        session.editor.selection,
        EditorSelection.collapsed(
          EditorPosition(blockId: trailingBlock.id, offset: 0),
        ),
      );
      expect(session.editor.canUndo, isTrue);
      expect(session.editor.canRedo, isTrue);
      expect(codec.serialize(session.tree), '第一段A\n\n$url');
    });

    test('promoteLinkToOnebox：软换行拆段（splitParagraphAroundOnebox）与光标精准定位', () {
      const url = 'https://example.com/mid';
      final doc = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode('text', text: '上行'),
              SemanticNode('hard_break', attrs: {'soft': true}),
              SemanticNode(
                'text',
                text: url,
                marks: [
                  SemanticMark('link', {'href': url, 'markup': 'linkify'}),
                ],
              ),
              SemanticNode('text', text: '  '),
              SemanticNode('hard_break', attrs: {'soft': true}),
              SemanticNode('text', text: '下行'),
            ],
          ),
        ],
      );
      final session = SemanticEditorSession(doc);
      addTearDown(session.dispose);

      final blockId = session.editor.blocks.single.id;
      // "上行\n" 长度 3，URL 范围 [3, 3 + url.length)，后有 2 个尾随空格与 "\n下行"。
      final start = 3;
      final end = start + url.length;
      // 光标放在 "下行" 中间偏移（3 + url.length + 2 + 1 + 1）。
      final caretInAfter = end + 2 + 1 + 1;
      session.editor.updateSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: blockId, offset: caretInAfter),
        ),
      );

      expect(
        session.promoteLinkToOnebox(
          blockId: blockId,
          start: start,
          end: end,
          url: url,
          html: _sampleOneboxHtml,
          appendTrailingParagraph: true,
          recordHistory: false,
        ),
        isTrue,
      );

      // 后段已存在，不再重复追加空段；光标精确保持在 "下行" 偏移 1。
      expect(session.tree.content.map((n) => n.type), [
        'paragraph',
        'onebox',
        'paragraph',
      ]);
      expect(session.tree.content[0].textContent, '上行');
      expect(session.tree.content[2].textContent, '下行');
      expect(
        session.editor.selection,
        EditorSelection.collapsed(
          EditorPosition(blockId: session.editor.blocks[2].id, offset: 1),
        ),
      );
      expect(codec.serialize(session.tree), '上行\n\n$url\n\n下行');
    });

    test('promoteLinkToInlineOnebox & demoteInlineOneboxToLink：保留外层 marks、光标偏移与完整闭环', () {
      const bareUrl = 'example.com/deep/page';
      const href = 'http://example.com/deep/page';
      final strong = SemanticMark('strong');
      final doc = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode('text', text: '看 '),
              SemanticNode(
                'text',
                text: bareUrl,
                marks: [
                  strong,
                  SemanticMark('link', {'href': href, 'markup': 'linkify'}),
                ],
              ),
              SemanticNode('text', text: ' 说明'),
            ],
          ),
        ],
      );
      final session = SemanticEditorSession(doc);
      addTearDown(session.dispose);

      final blockId = session.editor.blocks.single.id;
      final start = 2;
      final end = start + bareUrl.length;
      // 光标在 " 说明" 的 '说' 后。
      session.editor.updateSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: blockId, offset: end + 2),
        ),
      );

      expect(
        session.promoteLinkToInlineOnebox(
          blockId: blockId,
          start: start,
          end: end,
          url: bareUrl,
          title: '深度页面',
          cssClass: 'topic-link',
          recordHistory: false,
        ),
        isTrue,
      );

      // blockId 稳定复用，光标随文本缩短精确左移，且无 undo 步污染。
      expect(session.editor.blocks.single.id, blockId);
      expect(session.editor.canUndo, isFalse);
      expect(
        session.editor.selection,
        EditorSelection.collapsed(
          EditorPosition(blockId: blockId, offset: start + 1 + 2),
        ),
      );
      final promoted = session.tree.content.single.content[1];
      expect(promoted.type, 'onebox_inline');
      expect(promoted.attrs['cssClass'], 'topic-link');
      expect(promoted.marks.map((m) => m.type), ['strong']);

      // 用户主动「移除预览」→ 转为 <https://example.com/deep/page>（autolink），保留 strong，可单步撤销！
      expect(
        session.demoteInlineOneboxToLink(
          blockId: blockId,
          atomOffset: start,
          url: bareUrl,
          autolink: true,
          recordHistory: true,
        ),
        isTrue,
      );
      expect(
        codec.serialize(session.tree),
        '看 **<https://example.com/deep/page>** 说明',
      );
      expect(session.editor.canUndo, isTrue);
      // 光标落到 autolink 原子之后（start + 1）。
      expect(
        session.editor.selection,
        EditorSelection.collapsed(
          EditorPosition(blockId: blockId, offset: start + 1),
        ),
      );

      // 从 <https://...> 再次点「加载预览」可直接一步升级回 onebox_inline！
      expect(
        session.promoteLinkToInlineOnebox(
          blockId: blockId,
          start: start,
          end: start + 1,
          url: 'https://example.com/deep/page',
          title: '重新展开标题',
          recordHistory: false,
        ),
        isTrue,
      );
      expect(session.tree.content.single.content[1].type, 'onebox_inline');
      expect(
        session.tree.content.single.content[1].marks.map((m) => m.type),
        ['strong'],
      );

      // 超限自动退回裸链（autolink: false, recordHistory: false），保留 strong 且导出裸链。
      session.editor.updateSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: blockId, offset: start + 2),
        ),
      );
      expect(
        session.demoteInlineOneboxToLink(
          blockId: blockId,
          atomOffset: start,
          url: bareUrl,
          autolink: false,
          recordHistory: false,
        ),
        isTrue,
      );
      expect(codec.serialize(session.tree), '看 **$bareUrl** 说明');
      expect(
        session.editor.selection,
        EditorSelection.collapsed(
          EditorPosition(blockId: blockId, offset: start + 1 + bareUrl.length),
        ),
      );
    });

    test('demoteOneboxToLink：无协议自动补 https://、autolink 可逆闭环与超限无痕回退', () {
      const bareUrl = 'example.com/article';
      final doc = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'onebox',
            attrs: {'url': bareUrl, 'html': _sampleOneboxHtml},
          ),
        ],
      );
      final session = SemanticEditorSession(doc);
      addTearDown(session.dispose);

      final oneboxId = session.editor.blocks.first.id;
      expect(
        session.demoteOneboxToLink(
          oneboxId,
          url: bareUrl,
          autolink: true,
          recordHistory: true,
        ),
        isTrue,
      );
      expect(codec.serialize(session.tree), '<https://example.com/article>');
      expect(session.editor.canUndo, isTrue);

      // 撤销可还原为 onebox；重做再回 <https://...>。
      session.editor.undo();
      expect(session.tree.content.single.type, 'onebox');
      session.editor.redo();
      expect(session.tree.content.single.type, 'paragraph');

      // 从 <https://...> 再次升级为 onebox（完整可逆闭环）。
      final linkBlockId = session.editor.blocks.single.id;
      expect(
        session.promoteLinkToOnebox(
          blockId: linkBlockId,
          start: 0,
          end: 1,
          url: 'https://example.com/article',
          html: _sampleOneboxHtml,
          appendTrailingParagraph: false,
          recordHistory: false,
        ),
        isTrue,
      );
      expect(session.tree.content.single.type, 'onebox');

      // 超限退回裸链（autolink: false, recordHistory: false）。
      final rePromotedId = session.editor.blocks.first.id;
      expect(
        session.demoteOneboxToLink(
          rePromotedId,
          url: bareUrl,
          autolink: false,
          recordHistory: false,
        ),
        isTrue,
      );
      expect(codec.serialize(session.tree), bareUrl);
    });

    test('promoteLinkToInlineOnebox 兼容 html_inline 内部裸链替换不撕裂标签', () {
      const url = 'https://example.com/in-mark';
      final doc = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode(
                'html_inline',
                attrs: {'tag': 'mark', 'htmlAttrs': <String, dynamic>{}},
                content: [
                  SemanticNode(
                    'text',
                    text: url,
                    marks: [
                      SemanticMark('link', {'href': url, 'markup': 'linkify'}),
                    ],
                  ),
                ],
              ),
            ],
          ),
        ],
      );
      final session = SemanticEditorSession(doc);
      addTearDown(session.dispose);

      final blockId = session.editor.blocks.single.id;
      expect(
        session.promoteLinkToInlineOnebox(
          blockId: blockId,
          start: 0,
          end: url.length,
          url: url,
          title: '高亮内预览',
          recordHistory: false,
        ),
        isTrue,
      );
      expect(codec.serialize(session.tree), '<mark>$url</mark>');
      expect(
        session.demoteInlineOneboxToLink(
          blockId: blockId,
          atomOffset: 0,
          url: url,
          autolink: true,
          recordHistory: true,
        ),
        isTrue,
      );
      expect(codec.serialize(session.tree), '<mark><$url></mark>');
    });
  });
}
