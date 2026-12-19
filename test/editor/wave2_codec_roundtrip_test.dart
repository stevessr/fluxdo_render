import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/semantic_editor.dart';
import 'package:fluxdo_render/src/editor/model/editor_state.dart';

/// 完整 Discourse 插件配置下的真实 bundle 桥接（含 math/spoiler/date/footnote/mention/emoji）。
Future<({List<dynamic> tokens, String cooked})> _parseAndCook(
  String raw, {
  bool inlineEmoji = false,
}) async {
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
    enable_mentions: true,
    enable_emoji: true,
    enable_inline_emoji_translation: JSON.parse(process.argv[2]),
    emoji_set: 'twitter',
    poll_enabled: true,
    poll_maximum_options: 30,
    spoiler_enabled: true,
    discourse_local_dates_enabled: true,
    enable_markdown_footnotes: true,
    discourse_math_enabled: true,
    discourse_math_enable_asciimath: true,
    discourse_math_provider: 'mathjax',
  }
}));
const raw = JSON.parse(process.argv[1]);
const dto = JSON.parse(__fluxdoCook.parseForEditor(raw));
const cooked = __fluxdoCook.cook(raw);
process.stdout.write(JSON.stringify({ tokens: dto.tokens, cooked }));
''',
      jsonEncode(raw),
      jsonEncode(inlineEmoji),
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

/// 真实 bundle 2 轮往返验证：cooked0 == cooked1 == cooked2 且 2 轮序列化幂等。
Future<({SemanticNode doc1, String out1, String out2, String cooked})>
_expectTwoRoundTrips(String raw, {bool checkIdempotent = true}) async {
  const codec = SemanticDocumentCodec();
  final r0 = await _parseAndCook(raw);
  final doc1 = codec.parseTokens(r0.tokens);
  final out1 = codec.serialize(doc1);
  final r1 = await _parseAndCook(out1);
  expect(r1.cooked, r0.cooked, reason: '第 1 轮往返 cooked 失真\nraw: $raw\nout1: $out1');

  final doc2 = codec.parseTokens(r1.tokens);
  final out2 = codec.serialize(doc2);
  final r2 = await _parseAndCook(out2);
  expect(r2.cooked, r0.cooked, reason: '第 2 轮往返 cooked 失真\nout1: $out1\nout2: $out2');
  if (checkIdempotent) {
    expect(out2, out1, reason: '第 2 轮序列化未收敛幂等');
  }
  return (doc1: doc1, out1: out1, out2: out2, cooked: r0.cooked);
}

void main() {
  const codec = SemanticDocumentCodec();

  group('P0-10 & #C2: 多 mark 确定性两步排序', () {
    test('4 层交错嵌套 mark 零越界且最优闭合重开', () async {
      final link = SemanticMark('link', {'href': 'https://example.com'});
      final em = SemanticMark('em');
      final strong = SemanticMark('strong');
      final strike = SemanticMark('strikethrough');
      final underline = SemanticMark('underline');

      final doc = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode(
                'text',
                text: 'A',
                marks: [em, strong, strike, link],
              ),
              SemanticNode('text', text: 'B', marks: [em, strike, link]),
              SemanticNode('text', text: 'C', marks: [em, link]),
              SemanticNode('text', text: 'D', marks: [link]),
            ],
          ),
          // 递增新增 3 个新 mark 的交错场景（旧 sublist 实现曾越界/倒序）
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode('text', text: 'X', marks: [em, strong]),
              SemanticNode(
                'text',
                text: 'Y',
                marks: [em, underline, strike, link],
              ),
              SemanticNode('text', text: 'Z', marks: [em, link]),
            ],
          ),
        ],
      );

      final md = codec.serialize(doc);
      expect(md, contains('[*~~**A**B~~C*D](https://example.com)'));
      final r1 = await _parseAndCook(md);
      final back = codec.serialize(codec.parseTokens(r1.tokens));
      final r2 = await _parseAndCook(back);
      expect(r2.cooked, r1.cooked);
    });
  });

  group('P1-40 & P2-11⑤ & #C4: 相邻 text/code 合并与失效 literalSource 清理', () {
    test('_rewrite 合并相邻同属性 text、清失效 literalSource，但不合自动裸链', () {
      final source = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode(
                'text',
                text: '甲',
                attrs: {'literalSource': '甲'},
                marks: [SemanticMark('strong')],
              ),
              SemanticNode(
                'text',
                text: '乙',
                attrs: {'literalSource': '乙'},
                marks: [SemanticMark('strong')],
              ),
            ],
          ),
        ],
      );
      final session = SemanticEditorSession(source);
      addTearDown(session.dispose);

      final id = session.editor.blocks.single.id;
      session.editor.imeReplace(id, 2, 2, '丙', caretOffset: 3);
      final nodes = session.tree.content.single.content;
      expect(nodes, hasLength(1));
      expect(nodes.single.text, '甲乙丙');
      expect(nodes.single.attrs.containsKey('literalSource'), isFalse);
      expect(session.editor.exportMarkdown(), '**甲乙丙**');

      // 自动裸链即使同 href 也不合并相邻两个独立链接节点
      final linkMark = SemanticMark('link', {
        'href': 'https://a.test',
        'markup': 'linkify',
      });
      final autoDoc = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode('text', text: 'https://a.test', marks: [linkMark]),
              SemanticNode('text', text: 'https://a.test', marks: [linkMark]),
            ],
          ),
        ],
      );
      final autoSession = SemanticEditorSession(autoDoc);
      addTearDown(autoSession.dispose);
      final autoId = autoSession.editor.blocks.single.id;
      autoSession.editor.imeReplace(autoId, 0, 0, '前 ', caretOffset: 2);
      final autoNodes = autoSession.tree.content.single.content;
      expect(
        autoNodes.where((n) => n.marks.any((m) => m.type == 'link')),
        hasLength(2),
      );
    });

    test('相邻同 mark code 节点合并及首尾空格/纯空格/反引号往返守恒', () async {
      final doc = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode('text', text: 'a`', marks: [SemanticMark('code')]),
              SemanticNode('text', text: 'b', marks: [SemanticMark('code')]),
            ],
          ),
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode(
                'text',
                text: ' padded ',
                marks: [SemanticMark('code')],
              ),
            ],
          ),
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode('text', text: '   ', marks: [SemanticMark('code')]),
            ],
          ),
        ],
      );
      final md = codec.serialize(doc);
      expect(md, '`` a`b ``\n\n`  padded  `\n\n`   `');
      final r1 = await _parseAndCook(md);
      final r2 = await _parseAndCook(codec.serialize(codec.parseTokens(r1.tokens)));
      expect(r2.cooked, r1.cooked);
    });
  });

  group('P1-42 & #C3 & Discourse B.4: details、显式链接 ]、图片 alt+extras、表格、Unicode 下划线', () {
    test('details 标题不转义 Markdown 符号，2 轮往返守恒', () async {
      const raw = '[details="标题 *原样* _a_ [1]"]\n正文\n[/details]';
      final res = await _expectTwoRoundTrips(raw);
      expect(res.out1, contains('[details="标题 *原样* _a_ [1]"]'));
    });

    test('显式链接与附件内转义 ]，普通正文不转义 ]', () async {
      final res1 = await _expectTwoRoundTrips(
        r'普通 [文字] 不转右括号，链接 [\[求助\] 标题](https://example.com/1)',
      );
      expect(res1.out1, contains(r'普通 \[文字]'));
      expect(res1.out1, contains(r'[\[求助\] 标题](https://example.com/1)'));

      final res2 = await _expectTwoRoundTrips(
        r'[\[2026\]财务报告.pdf|attachment](upload://report.pdf)',
      );
      expect(
        res2.out1,
        r'[\[2026\]财务报告.pdf|attachment](upload://report.pdf)',
      );
    });

    test('图片 alt 15 种边缘转义与 extras(|thumbnail/|video/|audio) 2 轮守恒', () async {
      final samples = <String>[
        r'![\_test\_](https://e.com/1.png)',
        '![_test_](https://e.com/1.png)',
        '![a_b](https://e.com/1.png)',
        r'![a\_b](https://e.com/1.png)',
        r'![a\\b](https://e.com/1.png)',
        r'![\\_test](https://e.com/1.png)',
        r'![a\\](https://e.com/1.png)',
        r'![a\\\[b\]](https://e.com/1.png)',
        r'![a\*b](https://e.com/1.png)',
        '![a*b*](https://e.com/1.png)',
        '![a|b](https://e.com/1.png)',
        r'![a\|b](https://e.com/1.png)',
        r'![a\[b\]](https://e.com/1.png)',
        r'![a\`b](https://e.com/1.png)',
        '![封面|100x200|thumbnail](https://e.com/1.png)',
        '![封面|100x200,50%|thumbnail](https://e.com/1.png)',
        '![封面|thumbnail](https://e.com/1.png)',
        '![演示|video](https://e.com/1.mp4)',
        '![录音|audio](https://e.com/1.mp3)',
      ];
      for (final raw in samples) {
        final res = await _expectTwoRoundTrips(raw);
        if (raw == '![a|b](https://e.com/1.png)') {
          // 普通含 | 描述不得误拆成 extras
          final img = res.doc1.content.single.content.single;
          expect(img.attrs['extras'], isNull);
          expect(img.attrs['alt'], 'a|b');
        }
        if (raw == '![封面|100x200|thumbnail](https://e.com/1.png)') {
          final img = res.doc1.content.single.content.single;
          expect(img.attrs['extras'], 'thumbnail');
          expect(img.attrs['origWidth'], 100);
          expect(img.attrs['origHeight'], 200);
        }
      }

      // 编辑态 alt 含换行自动折叠为空格
      final newlineImg = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode(
                'image',
                attrs: {'src': 'https://e.com/1.png', 'alt': '第一行\n第二行'},
              ),
            ],
          ),
        ],
      );
      expect(codec.serialize(newlineImg), '![第一行 第二行](https://e.com/1.png)');
    });

    test('表格 inTable hard_break 仅输出 <br> 且不对图片 \\| 双重转义', () async {
      final doc = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'table',
            content: [
              SemanticNode(
                'table_head',
                content: [
                  SemanticNode(
                    'table_row',
                    content: [
                      SemanticNode(
                        'table_cell',
                        attrs: {'header': true},
                        content: [SemanticNode('text', text: 'A|B')],
                      ),
                      SemanticNode(
                        'table_cell',
                        attrs: {'header': true},
                        content: [SemanticNode('text', text: '图')],
                      ),
                    ],
                  ),
                ],
              ),
              SemanticNode(
                'table_body',
                content: [
                  SemanticNode(
                    'table_row',
                    content: [
                      SemanticNode(
                        'table_cell',
                        content: [
                          SemanticNode('text', text: '行1'),
                          SemanticNode('hard_break', attrs: {'soft': false}),
                          SemanticNode('text', text: '行2'),
                        ],
                      ),
                      SemanticNode(
                        'table_cell',
                        content: [
                          SemanticNode(
                            'image',
                            attrs: {
                              'src': 'https://e.com/1.png',
                              'alt': '左|右',
                            },
                          ),
                        ],
                      ),
                    ],
                  ),
                ],
              ),
            ],
          ),
        ],
      );
      final md = codec.serialize(doc);
      expect(md, contains(r'| A\|B | 图 |'));
      expect(md, contains('行1<br>行2'));
      expect(md, isNot(contains('行1  <br>')));
      expect(md, contains(r'![左\|右](https://e.com/1.png)'));
      expect(md, isNot(contains(r'\\|')));
      final r1 = await _parseAndCook(md);
      final r2 = await _parseAndCook(codec.serialize(codec.parseTokens(r1.tokens)));
      expect(r2.cooked, r1.cooked);
    });

    test('Unicode 下划线词边界不误转中文/字母内部下划线', () {
      final doc = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [SemanticNode('text', text: '中文_变量_名 foo_bar _外层_')],
          ),
        ],
      );
      expect(codec.serialize(doc), r'中文_变量_名 foo_bar \_外层\_');
    });
  });

  group(r'P1-43 & #C4: 行内/行首转义、跨节点 $、反斜杠 !、hard_break 行首重置', () {
    test(r'字面 <、1)、前导空格行首、===、跨节点 $、\\![ 和 hard_break 后行首全部守恒', () async {
      final doc = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [SemanticNode('text', text: '<script> 和 <https://a.test>')],
          ),
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode('text', text: '1) 非列表'),
              SemanticNode('hard_break', attrs: {'soft': true}),
              SemanticNode('text', text: '  - 非缩进列表'),
              SemanticNode('hard_break', attrs: {'soft': true}),
              SemanticNode('text', text: '# 非标题'),
              SemanticNode('hard_break', attrs: {'soft': true}),
              SemanticNode('text', text: '==='),
            ],
          ),
          // 跨节点 $ >= 2 全部转义；单 $ 不多余转义
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode('text', text: r'价格 $5 和 '),
              SemanticNode(
                'text',
                text: r'$10',
                marks: [SemanticMark('strong')],
              ),
            ],
          ),
          SemanticNode(
            'paragraph',
            content: [SemanticNode('text', text: r'单美元 $5 不转')],
          ),
          // 偶数反斜杠 + ! 后接显式链接补 \!
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode('text', text: r'\!'),
              SemanticNode(
                'text',
                text: '链接',
                marks: [
                  SemanticMark('link', {'href': 'https://example.com'}),
                ],
              ),
            ],
          ),
        ],
      );
      final md = codec.serialize(doc);
      expect(md, contains(r'\<script>'));
      expect(md, contains(r'1\) 非列表'));
      expect(md, contains('  \\- 非缩进列表'));
      expect(md, contains(r'\# 非标题'));
      expect(md, contains(r'\==='));
      expect(md, contains(r'价格 \$5 和 **\$10**'));
      expect(md, contains(r'单美元 $5 不转'));
      expect(md, contains(r'\\\![链接](https://example.com)'));

      final r1 = await _parseAndCook(md);
      final r2 = await _parseAndCook(codec.serialize(codec.parseTokens(r1.tokens)));
      expect(r2.cooked, r1.cooked);
    });
  });

  group('P1-44 & P2-11①~④: 容器续行、整段 spoiler、callout、列表切换/0 起始、围栏/空行代码', () {
    test('quote/details/html_block 嵌套在 blockquote 内不断裂容器', () async {
      final doc = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'blockquote',
            content: [
              SemanticNode(
                'details',
                content: [
                  SemanticNode(
                    'summary',
                    content: [SemanticNode('text', text: '折叠')],
                  ),
                  SemanticNode(
                    'paragraph',
                    content: [SemanticNode('text', text: '内文')],
                  ),
                ],
              ),
              SemanticNode(
                'paragraph',
                content: [SemanticNode('text', text: '仍在引用内')],
              ),
            ],
          ),
        ],
      );
      final md = codec.serialize(doc);
      expect(md, contains('> [/details]\n>\n> 仍在引用内'));
      final r1 = await _parseAndCook(md);
      final r2 = await _parseAndCook(codec.serialize(codec.parseTokens(r1.tokens)));
      expect(r2.cooked, r1.cooked);
    });

    test('整段行内 spoiler 尾补单空格不升级块级', () async {
      final res = await _expectTwoRoundTrips('[spoiler]行内剧透[/spoiler] ');
      expect(res.out1, '[spoiler]行内剧透[/spoiler] ');
      expect(res.cooked, contains('<span class="spoiler">'));
    });

    test('Callout 带格式标题不误认、separated 空行往返守恒', () async {
      final formatted = await _expectTwoRoundTrips('> **[!note]**\n> 内容');
      expect(formatted.doc1.content.single.type, 'blockquote');

      final sep = await _expectTwoRoundTrips('> [!note]\n>\n> 分隔正文');
      expect(sep.doc1.content.single.type, 'callout');
      expect(sep.doc1.content.single.attrs['separated'], isTrue);
      expect(sep.out1, contains('> [!note]\n> \n> 分隔正文'));
    });

    test('相邻同类列表自动切换符号 + 有序列表 order=0 与 ) 分隔符往返守恒', () async {
      await _expectTwoRoundTrips('0. 零\n1. 一');
      await _expectTwoRoundTrips('1) 甲\n2) 乙');

      final adjacentBullets = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'bullet_list',
            attrs: {'bullet': '-', 'tight': true},
            content: [
              SemanticNode(
                'list_item',
                content: [
                  SemanticNode(
                    'paragraph',
                    content: [SemanticNode('text', text: '甲')],
                  ),
                ],
              ),
            ],
          ),
          SemanticNode(
            'bullet_list',
            attrs: {'bullet': '-', 'tight': true},
            content: [
              SemanticNode(
                'list_item',
                content: [
                  SemanticNode(
                    'paragraph',
                    content: [SemanticNode('text', text: '乙')],
                  ),
                ],
              ),
            ],
          ),
        ],
      );
      final bulletMd = codec.serialize(adjacentBullets);
      expect(bulletMd, contains('- 甲'));
      expect(bulletMd, contains('* 乙'));
      final r1 = await _parseAndCook(bulletMd);
      expect(codec.parseTokens(r1.tokens).content, hasLength(2));

      final adjacentOrdered = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'ordered_list',
            attrs: {'order': 1, 'marker': '.', 'tight': true},
            content: [
              SemanticNode(
                'list_item',
                content: [
                  SemanticNode(
                    'paragraph',
                    content: [SemanticNode('text', text: '一')],
                  ),
                ],
              ),
            ],
          ),
          SemanticNode(
            'ordered_list',
            attrs: {'order': 1, 'marker': '.', 'tight': true},
            content: [
              SemanticNode(
                'list_item',
                content: [
                  SemanticNode(
                    'paragraph',
                    content: [SemanticNode('text', text: '二')],
                  ),
                ],
              ),
            ],
          ),
        ],
      );
      final orderedMd = codec.serialize(adjacentOrdered);
      expect(orderedMd, contains('1. 一'));
      expect(orderedMd, contains('1) 二'));
      final r2 = await _parseAndCook(orderedMd);
      expect(codec.parseTokens(r2.tokens).content, hasLength(2));
    });

    test('波浪线围栏与空行代码块往返保真', () async {
      final tilde = await _expectTwoRoundTrips('~~~dart\nfinal x = 1;\n~~~');
      expect(tilde.out1, startsWith('~~~dart\n'));
      expect(tilde.out1, endsWith('\n~~~'));

      final emptyLine = await _expectTwoRoundTrips('```\n\n```');
      expect(emptyLine.doc1.content.single.attrs['emptyLine'], isTrue);
      expect(emptyLine.out1, '```\n\n```');

      final empty = await _expectTwoRoundTrips('```\n```');
      expect(empty.doc1.content.single.attrs['emptyLine'], isNull);
      expect(empty.out1, '```\n```');
    });
  });

  group('第三阶段 Discourse 修订: 裸链边界、标点外推、math_block 嵌套与原子空格', () {
    test('裸链后紧跟 */[/] 不加反斜杠被吞噬', () async {
      final res = await _expectTwoRoundTrips('https://example.com[后]');
      expect(res.out1, 'https://example.com[后]');
    });

    test('expelBoundaryPunctuation 中文标点外推与 expel(strike/underline)', () async {
      final doc = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode(
                'text',
                text: '注意！',
                marks: [SemanticMark('strong')],
              ),
              SemanticNode('text', text: '后续'),
            ],
          ),
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode('text', text: '前文'),
              SemanticNode(
                'text',
                text: '！强调',
                marks: [SemanticMark('strong')],
              ),
            ],
          ),
          // BBCode [b] 不触发标点外推
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode(
                'text',
                text: '注意！',
                marks: [
                  SemanticMark('strong', {'syntax': 'b'}),
                ],
              ),
              SemanticNode('text', text: '后续'),
            ],
          ),
          // strikethrough / underline 首尾空格外推
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode('text', text: '前'),
              SemanticNode(
                'text',
                text: ' 删 ',
                marks: [SemanticMark('strikethrough')],
              ),
              SemanticNode(
                'text',
                text: ' 线 ',
                marks: [SemanticMark('underline')],
              ),
              SemanticNode('text', text: '后'),
            ],
          ),
        ],
      );
      final md = codec.serialize(doc);
      expect(md, contains('**注意**！后续'));
      expect(md, contains('前文！**强调**'));
      expect(md, contains('[b]注意！[/b]后续'));
      expect(md, contains('前 ~~删~~  [u]线[/u] 后'));

      final r1 = await _parseAndCook(md);
      expect(r1.cooked, contains('<strong>注意</strong>！后续'));
      expect(r1.cooked, contains('前文！<strong>强调</strong>'));
      expect(r1.cooked, contains('<s>删</s>'));
    });

    test('math_block 嵌套引用保留 > 前缀且内部独立行 \$\$ 转义', () async {
      final doc = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'blockquote',
            content: [
              SemanticNode(
                'math_block',
                content: [SemanticNode('text', text: 'a = 1\n\$\$\nb = 2')],
              ),
            ],
          ),
        ],
      );
      final md = codec.serialize(doc);
      expect(md, [r'> $$', '> a = 1', r'> \$\$', '> b = 2', r'> $$'].join('\n'));
      final r1 = await _parseAndCook(md);
      expect(r1.cooked, contains('<blockquote>'));
      expect(r1.cooked, contains('class="math"'));
    });

    test('行内表情保留原间距，移到裸链接后仍补分隔空格', () async {
      const raw = '中文:sob: Hello:smile: 间隔 :sob:';
      final parsed = await _parseAndCook(raw, inlineEmoji: true);
      final doc = codec.parseTokens(parsed.tokens);
      final paragraph = doc.content.single;
      final emojis = paragraph.content.where((n) => n.type == 'emoji');
      expect(emojis, hasLength(3));
      expect(codec.serialize(doc), raw);

      const url = 'https://example.com/path';
      final link = SemanticNode(
        'text',
        text: url,
        marks: [
          SemanticMark('link', {'href': url, 'markup': 'linkify'}),
        ],
      );
      final moved = paragraph.copy(content: [link, emojis.first]);
      expect(codec.serialize(doc.copy(content: [moved])), '$url :sob:');
    });

    test('未开启行内表情时紧贴文字的短代码仍是普通文本', () async {
      final result = await _expectTwoRoundTrips('中文:sob:');
      expect(result.doc1.content.single.content.single.type, 'text');
      expect(result.out1, '中文:sob:');
    });

    test('行内格式的开闭标记已分隔相邻元素，保留原间距', () async {
      for (final raw in [
        '@alice**粗体**',
        '**@alice**后文',
        '#test[查看](https://example.com/link)',
        '[date=2027-03-12]`行内代码`',
        '[date-range from=2027-03-12 to=2027-03-13]~~删除~~',
        r'$x$*斜体*',
        '%a/b%[u]下划线[/u]',
        '@alice **原有空格**',
      ]) {
        final result = await _expectTwoRoundTrips(raw);
        expect(result.out1, raw);
      }
    });

    test('提及后紧跟表情，裸链接两侧紧跟日期，均保持分词结果', () async {
      for (final raw in [
        '@alice:sob:',
        '[date=2027-03-12]https://example.com/link',
        'https://example.com/link[date=2027-03-12 time="09:30"]',
        'https://example.com/link[date-range from=2027-03-12 to=2027-03-13]',
      ]) {
        final result = await _expectTwoRoundTrips(raw);
        expect(result.out1, raw);
      }
    });

    test('删掉时间后单日期不会并入裸链接，即使网址以斜杠结尾', () async {
      for (final url in ['https://example.com/link', 'https://example.com/']) {
        final parsed = await _parseAndCook('$url[date=2027-03-12 time=09:30]');
        final doc = codec.parseTokens(parsed.tokens);
        final paragraph = doc.content.single;
        final date = paragraph.content.last;
        expect(date.type, 'local_date');
        final edited = date.copy(attrs: {...date.attrs}..remove('time'));
        final changed = paragraph.copy(
          content: [paragraph.content.first, edited],
        );
        final raw = codec.serialize(doc.copy(content: [changed]));
        expect(raw, '$url [date=2027-03-12]');
        final back = codec.parseTokens((await _parseAndCook(raw)).tokens);
        expect(back.content.single.content.last.type, 'local_date');
      }
    });

    test('共同的粗体标记和裸链接无法分隔提及，仍需补空格', () {
      final mention = SemanticNode(
        'mention',
        attrs: {'username': 'alice', 'href': '/u/alice'},
      );
      final strong = [SemanticMark('strong')];
      const url = 'https://example.com/link';
      final doc = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [
              mention.copy(marks: strong),
              SemanticNode('text', text: '内容', marks: strong),
            ],
          ),
          SemanticNode(
            'paragraph',
            content: [
              mention,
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
      expect(codec.serialize(doc), '**@alice 内容**\n\n@alice $url');
    });

    test('行内原子节点边界空格保护与 math_inline 转义定界符', () {
      final doc = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode('text', text: '请看'),
              SemanticNode(
                'mention',
                attrs: {'username': 'alice', 'href': '/u/alice'},
              ),
              SemanticNode('text', text: '和'),
              SemanticNode('hashtag', attrs: {'ref': 'dev', 'href': ''}),
              SemanticNode('text', text: '还有'),
              SemanticNode(
                'emoji',
                attrs: {'name': 'smile', 'url': '/smile.png'},
              ),
              SemanticNode('text', text: '公式'),
              SemanticNode(
                'math_inline',
                attrs: {'content': r'a$b', 'mathType': 'tex'},
              ),
              SemanticNode('text', text: '日期'),
              SemanticNode('local_date', attrs: {'date': '2026-05-01'}),
              SemanticNode('text', text: '结束'),
            ],
          ),
        ],
      );
      final md = codec.serialize(doc);
      expect(
        md,
        r'请看 @alice 和 #dev 还有 :smile:公式 $a\$b$ 日期 [date=2026-05-01] 结束',
      );
    });
  });

  group('I4: 多行 literalSource、HTML 自闭合与单边 img、空附件名、行内 wrap', () {
    test('多行含转义 \\*text\\* 不误挂 literalSource 避免往返变斜体', () async {
      const raw = '\\*not italic\\*\nplain line';
      final res = await _expectTwoRoundTrips(raw);
      expect(res.cooked, isNot(contains('<em>')));
      expect(res.out1, contains(r'\*not italic\*'));
    });

    test('非法 </img>、</br> 与非 void 自闭合标签拒绝导入；单边 <img> 安全输出', () async {
      for (final bad in [
        '</img>',
        '</br>',
        '<kbd/>',
        '<span/>',
        '<strong/>',
        '<a href="https://example.com"/>',
      ]) {
        expect(
          () => codec.parseTokens([
            {'type': 'paragraph_open'},
            {'type': 'html_inline', 'content': bad},
            {'type': 'paragraph_close'},
          ]),
          throwsA(isA<SemanticCodecUnsupported>()),
          reason: '应拒绝非法 HTML 标签 $bad',
        );
      }

      // 单边 <img> 无 alt 不赘写 alt=""，去 .0，2 轮守恒
      const rawImg = '<img src="https://e.com/1.png" width="120">';
      final res = await _expectTwoRoundTrips(rawImg);
      expect(res.out1, '<img src="https://e.com/1.png" width="120">');

      final floatWidthDoc = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode(
                'image',
                attrs: {'src': 'https://e.com/1.png', 'width': 120.0, 'alt': ''},
              ),
            ],
          ),
        ],
      );
      expect(
        codec.serialize(floatWidthDoc),
        '<img src="https://e.com/1.png" width="120">',
      );
    });

    test('空附件名 [|attachment](upload://...) 拒绝导入', () {
      expect(
        () => codec.parseTokens([
          {'type': 'paragraph_open'},
          {
            'type': 'link_open',
            'markup': '',
            'attrs': [
              ['href', 'upload://abc.pdf'],
            ],
          },
          {'type': 'text', 'content': '|attachment'},
          {'type': 'link_close'},
          {'type': 'paragraph_close'},
        ]),
        throwsA(isA<SemanticCodecUnsupported>()),
      );
    });

    test('行内 [wrap=...]（span.d-wrap）与块级 wrap 区分并可编辑往返', () async {
      const inlineRaw = '前文 [wrap=tag]行内包裹[/wrap] 后文';
      final res = await _expectTwoRoundTrips(inlineRaw);
      final para = res.doc1.content.single;
      expect(para.type, 'paragraph');
      final wrapNode = para.content[1];
      expect(wrapNode.type, 'html_inline');
      expect(wrapNode.attrs['wrapInline'], isTrue);
      expect(wrapNode.attrs['data-wrap'], 'tag');

      // 可挂进 SemanticEditorSession 正常编辑并导出
      final session = SemanticEditorSession(res.doc1);
      addTearDown(session.dispose);
      final blockId = session.editor.blocks.single.id;
      final text = (session.editor.blocks.single as TextBlock).content.text;
      final pos = text.indexOf('行内包裹') + 2;
      session.editor.imeReplace(blockId, pos, pos, '新', caretOffset: pos + 1);
      expect(session.editor.exportMarkdown(), contains('行内新包裹'));

      // 块级 wrap 仍为独立 block
      const blockRaw = '[wrap=box]\n块级内容\n[/wrap]';
      final blockRes = await _expectTwoRoundTrips(blockRaw);
      expect(blockRes.doc1.content.single.type, 'wrap');
    });
  });
}
