/// 波次 2（I3）语义结构操作、IR 坐标折算、嵌套行内切片/重写与局部导出回归测试。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/editor.dart';
import 'package:fluxdo_render/fluxdo_render.dart' show LinkRun;
import 'package:fluxdo_render/semantic_editor.dart';

void main() {
  group('P0-11: 混合嵌套列表重建不覆写祖先列表类型', () {
    test('文档首段回车不摧毁下文有序+无序混合嵌套列表，且撤销完整还原', () {
      final source = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [SemanticNode('text', text: '第一段')],
          ),
          SemanticNode(
            'ordered_list',
            attrs: {'order': 3, 'tight': true, '未知': '保真'},
            content: [
              SemanticNode(
                'list_item',
                content: [
                  SemanticNode(
                    'paragraph',
                    content: [SemanticNode('text', text: '有序项1')],
                  ),
                  SemanticNode(
                    'bullet_list',
                    attrs: {'tight': true},
                    content: [
                      SemanticNode(
                        'list_item',
                        content: [
                          SemanticNode(
                            'paragraph',
                            content: [SemanticNode('text', text: '无序子项1')],
                          ),
                        ],
                      ),
                    ],
                  ),
                ],
              ),
              SemanticNode(
                'list_item',
                content: [
                  SemanticNode(
                    'paragraph',
                    content: [SemanticNode('text', text: '有序项2')],
                  ),
                ],
              ),
            ],
          ),
        ],
      );
      final session = SemanticEditorSession(source);
      addTearDown(session.dispose);
      final editor = session.editor;
      final p0 = editor.blocks.first.id;
      editor.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: p0, offset: 2)),
      );

      editor.splitBlock();

      // 应变成 [第一, 段, ordered_list(order:3, 含两个 list_item)]
      expect(session.tree.content.length, 3);
      final ol = session.tree.content[2];
      expect(ol.type, 'ordered_list');
      expect(ol.attrs['order'], 3);
      expect(ol.attrs['未知'], '保真');
      expect(ol.content.length, 2);
      final nestedUl = ol.content[0].content[1];
      expect(nestedUl.type, 'bullet_list');
      expect(nestedUl.textContent, '无序子项1');
      expect(ol.content[1].textContent, '有序项2');

      editor.undo();
      expect(session.tree, source);
    });

    test('三层混合嵌套列表（ol -> ul -> ol）在子项回车保留全部祖先层级与起始编号', () {
      final source = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'ordered_list',
            attrs: {'order': 3, 'tight': true},
            content: [
              SemanticNode(
                'list_item',
                content: [
                  SemanticNode(
                    'paragraph',
                    content: [SemanticNode('text', text: '外层有序')],
                  ),
                  SemanticNode(
                    'bullet_list',
                    attrs: {'tight': true},
                    content: [
                      SemanticNode(
                        'list_item',
                        content: [
                          SemanticNode(
                            'paragraph',
                            content: [SemanticNode('text', text: '中层无序')],
                          ),
                          SemanticNode(
                            'ordered_list',
                            attrs: {'order': 1, 'tight': true},
                            content: [
                              SemanticNode(
                                'list_item',
                                content: [
                                  SemanticNode(
                                    'paragraph',
                                    content: [
                                      SemanticNode('text', text: '内层有序'),
                                    ],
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
              ),
            ],
          ),
        ],
      );
      final session = SemanticEditorSession(source);
      addTearDown(session.dispose);
      final editor = session.editor;
      final innerBlock = editor.blocks[2] as TextBlock;
      expect(innerBlock.depth, 2);
      expect(innerBlock.ordered, isTrue);
      editor.updateSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: innerBlock.id, offset: 2),
        ),
      );
      editor.splitBlock();

      final olOuter = session.tree.content.single;
      expect(olOuter.type, 'ordered_list');
      expect(olOuter.attrs['order'], 3);
      final ulMid = olOuter.content.single.content[1];
      expect(ulMid.type, 'bullet_list');
      final olInner = ulMid.content.single.content[1];
      expect(olInner.type, 'ordered_list');
      expect(olInner.attrs['order'], 1);
      expect(olInner.content.length, 2);
      expect(olInner.content[0].textContent, '内层');
      expect(olInner.content[1].textContent, '有序');
    });
  });

  group('P0-12: IR 展开态 live↔semantic 坐标折算', () {
    SemanticNode boldHelloDoc() => SemanticNode(
      'doc',
      content: [
        SemanticNode(
          'paragraph',
          content: [
            SemanticNode(
              'text',
              text: 'hello',
              marks: [SemanticMark('strong')],
            ),
          ],
        ),
      ],
    );

    test('IR 物化态 **he|llo** 中插入纯文本片段与块级片段精准落位', () {
      // 1) 单段文本片段插入
      final s1 = SemanticEditorSession(boldHelloDoc());
      addTearDown(s1.dispose);
      final e1 = s1.editor..mode = EditorMode.ir;
      final id1 = e1.blocks.single.id;
      // 点击进 folded offset 2 ('he|llo') → 混合路线 B'：活跃源缓冲为 '**hello**'，L1 保持 'hello'，源偏移 4
      e1.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: id1, offset: 2)),
      );
      expect((e1.blocks.single as TextBlock).content.text, 'hello');
      expect(
        e1.displayBlockFor(e1.blocks.single as TextBlock).content.text,
        '**hello**',
      );
      expect(e1.selection!.extent.offset, 4);

      s1.insertFragmentAtSelection(
        SemanticNode(
          'doc',
          content: [
            SemanticNode(
              'paragraph',
              content: [SemanticNode('text', text: 'X')],
            ),
          ],
        ),
      );
      expect(
        const SemanticDocumentCodec().serialize(s1.exportTree()),
        '**he**X**llo**',
      );

      // 2) 块级片段（horizontal_rule）插入
      final s2 = SemanticEditorSession(boldHelloDoc());
      addTearDown(s2.dispose);
      final e2 = s2.editor..mode = EditorMode.ir;
      final id2 = e2.blocks.single.id;
      e2.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: id2, offset: 2)),
      );
      expect((e2.blocks.single as TextBlock).content.text, 'hello');
      expect(
        e2.displayBlockFor(e2.blocks.single as TextBlock).content.text,
        '**hello**',
      );
      s2.insertFragmentAtSelection(
        SemanticNode('doc', content: [SemanticNode('horizontal_rule')]),
      );
      expect(s2.tree.content.length, 3);
      expect(s2.tree.content[0].textContent, 'he');
      expect(s2.tree.content[1].type, 'horizontal_rule');
      expect(s2.tree.content[2].textContent, 'llo');
    });

    test('IR 物化态 **he|llo** 插入上传占位与 resolveTransient 坐标不偏位', () {
      final session = SemanticEditorSession(boldHelloDoc());
      addTearDown(session.dispose);
      final editor = session.editor..mode = EditorMode.ir;
      final id = editor.blocks.single.id;
      editor.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: id, offset: 2)),
      );
      expect((editor.blocks.single as TextBlock).content.text, 'hello');
      expect(
        editor.displayBlockFor(editor.blocks.single as TextBlock).content.text,
        '**hello**',
      );
      expect(editor.selection!.extent.offset, 4);

      final token = Object();
      session.insertTransientAtSelection(
        token,
        SemanticNode(
          'paragraph',
          content: [SemanticNode('text', text: '上传中')],
        ),
      );
      expect(session.tree.content.length, 3);
      expect(session.tree.content[0].textContent, 'he');
      expect(session.tree.content[2].textContent, 'llo');

      session.resolveTransient(
        token,
        SemanticNode(
          'paragraph',
          content: [
            SemanticNode(
              'image',
              attrs: {'src': 'https://example.com/a.png', 'alt': 'a'},
            ),
          ],
        ),
      );
      expect(session.tree.content[0].textContent, 'he');
      expect(session.tree.content[1].content.single.type, 'image');
      expect(session.tree.content[2].textContent, 'llo');
    });

    test('IR 物化态多块粘贴 pasteBlocks 与跨块删除 deleteSelection 不越界不拒编', () {
      // 1) 在 '**hello** wo|rld'（前有物化粗体，光标在后续纯文本）多块粘贴
      final s1 = SemanticEditorSession(
        SemanticNode(
          'doc',
          content: [
            SemanticNode(
              'paragraph',
              content: [
                SemanticNode(
                  'text',
                  text: 'hello',
                  marks: [SemanticMark('strong')],
                ),
                SemanticNode('text', text: ' world'),
              ],
            ),
          ],
        ),
      );
      addTearDown(s1.dispose);
      final e1 = s1.editor..mode = EditorMode.ir;
      final id1 = e1.blocks.single.id;
      // 先进入 strong 触发活跃源缓冲 '**hello** world'，再执行多块粘贴：
      // 结构操作自动 flush 回 L1 折叠坐标，拆分后两侧均无损保留 strong 语义而不产生残余字面星号。
      e1.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: id1, offset: 2)),
      );
      expect((e1.blocks.single as TextBlock).content.text, 'hello world');
      expect(
        e1.displayBlockFor(e1.blocks.single as TextBlock).content.text,
        '**hello** world',
      );
      e1.pasteBlocks([
        TextBlock(id: 'p1', content: EditableTextContent(text: '甲')),
        TextBlock(id: 'p2', content: EditableTextContent(text: '乙')),
      ]);
      expect(s1.tree.content.length, 2);
      expect(s1.tree.content[0].textContent, 'he甲');
      expect(s1.tree.content[1].textContent, '乙llo world');
      expect(
        const SemanticDocumentCodec().serialize(s1.exportTree()),
        '**he**甲\n\n乙**llo** world',
      );
      e1.undo();
      expect(s1.tree.content.single.textContent, 'hello world');

      // 2) IR 物化态跨块选区删除：从 '**hello** wo[rld' 到 '下]一段'
      final s2 = SemanticEditorSession(
        SemanticNode(
          'doc',
          content: [
            SemanticNode(
              'paragraph',
              content: [
                SemanticNode(
                  'text',
                  text: 'hello',
                  marks: [SemanticMark('strong')],
                ),
                SemanticNode('text', text: ' world'),
              ],
            ),
            SemanticNode(
              'paragraph',
              content: [SemanticNode('text', text: '下一段')],
            ),
          ],
        ),
      );
      addTearDown(s2.dispose);
      final e2 = s2.editor..mode = EditorMode.ir;
      final b0 = e2.blocks[0].id;
      final b1 = e2.blocks[1].id;
      // 先进入 b0 粗体使其派生活跃源缓冲，再拖选跨块
      e2.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: b0, offset: 2)),
      );
      expect((e2.blocks[0] as TextBlock).content.text, 'hello world');
      expect(
        e2.displayBlockFor(e2.blocks[0] as TextBlock).content.text,
        '**hello** world',
      );
      // live offset 12 对应 '**hello** wo|rld'（folded offset 8）
      e2.updateSelection(
        EditorSelection(
          base: EditorPosition(blockId: b0, offset: 12),
          extent: EditorPosition(blockId: b1, offset: 1),
        ),
        deferIrReconcile: true,
      );
      e2.deleteSelection();
      expect(s2.tree.content.length, 1);
      expect(
        const SemanticDocumentCodec().serialize(s2.exportTree()),
        '**hello** wo一段',
      );
    });
  });

  group('P1-38: _sliceSemanticInline 支持 html_inline 与 check', () {
    test('checklist 项 (- [ ] 待办1) 末尾回车、局部复制、插入占位与跨块删除均正常', () {
      final source = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'bullet_list',
            attrs: {'tight': true},
            content: [
              SemanticNode(
                'list_item',
                content: [
                  SemanticNode(
                    'paragraph',
                    content: [
                      SemanticNode('check', attrs: {'checked': false}),
                      SemanticNode('text', text: ' 待办1'),
                    ],
                  ),
                ],
              ),
            ],
          ),
          SemanticNode(
            'paragraph',
            content: [SemanticNode('text', text: '下一段')],
          ),
        ],
      );
      final session = SemanticEditorSession(source);
      addTearDown(session.dispose);
      final editor = session.editor;
      final itemId = editor.blocks[0].id;

      // 1) 末尾回车不抛 EditorDocumentRejection
      editor.updateSelection(
        EditorSelection.collapsed(
          EditorPosition(
            blockId: itemId,
            offset: (editor.blocks[0] as TextBlock).content.length,
          ),
        ),
      );
      editor.splitBlock();
      expect(session.tree.content.first.content.length, 2);
      expect(
        session.tree.content.first.content.first.content.first.content.first.type,
        'check',
      );
      editor.undo();

      // 2) 局部复制：完整包含 check + 局部文字
      editor.updateSelection(
        EditorSelection(
          base: EditorPosition(blockId: itemId, offset: 0),
          extent: EditorPosition(blockId: itemId, offset: 3),
        ),
      );
      expect(editor.copySelectionAsMarkdown(), contains('[ ] 待'));

      // 3) 局部复制：复选框只占一个编辑位置，复制时还原完整标记
      editor.updateSelection(
        EditorSelection(
          base: EditorPosition(blockId: itemId, offset: 0),
          extent: EditorPosition(blockId: itemId, offset: 1),
        ),
      );
      expect(editor.copySelectionAsMarkdown(), contains('[ ]'));

      // 4) 段尾插入上传占位不崩
      final token = Object();
      editor.updateSelection(
        EditorSelection.collapsed(
          EditorPosition(
            blockId: itemId,
            offset: (editor.blocks[0] as TextBlock).content.length,
          ),
        ),
      );
      session.insertTransientAtSelection(
        token,
        SemanticNode(
          'paragraph',
          content: [SemanticNode('text', text: '占位')],
        ),
      );
      session.resolveTransient(token, null);

      // 5) 跨块删除（从「待办|1」到「下|一段」）保留 check 且不崩
      final curItemId = editor.blocks.first.id;
      final nextId = editor.blocks.last.id;
      editor.updateSelection(
        EditorSelection(
          base: EditorPosition(blockId: curItemId, offset: 4),
          extent: EditorPosition(blockId: nextId, offset: 1),
        ),
      );
      editor.deleteSelection();
      final survivingP =
          session.tree.content.first.content.first.content.first;
      expect(survivingP.content.first.type, 'check');
      expect(survivingP.textContent, ' 待办一段');
    });

    test('按 <kbd>Ctrl</kbd>+C 保存：段尾回车、标签内切分、局部复制、插图与跨块删除均正常', () {
      final source = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode('text', text: '按 '),
              SemanticNode(
                'html_inline',
                attrs: {
                  'tag': 'kbd',
                  'htmlAttrs': {'class': 'key'},
                },
                content: [SemanticNode('text', text: 'Ctrl')],
              ),
              SemanticNode('text', text: '+C 保存'),
            ],
          ),
          SemanticNode(
            'paragraph',
            content: [SemanticNode('text', text: '后续说明')],
          ),
        ],
      );
      final session = SemanticEditorSession(source);
      addTearDown(session.dispose);
      final editor = session.editor;
      final b0 = editor.blocks[0].id;
      final b1 = editor.blocks[1].id;

      // 1) 段尾回车
      editor.updateSelection(
        EditorSelection.collapsed(
          EditorPosition(
            blockId: b0,
            offset: (editor.blocks[0] as TextBlock).content.length,
          ),
        ),
      );
      editor.splitBlock();
      expect(session.tree.content.length, 3);
      expect(session.tree.content[0].content[1].type, 'html_inline');
      editor.undo();

      // 2) <kbd>Ctrl</kbd> 内部（offset 4: '按 Ct|rl+C 保存'）切分，保留标签与 htmlAttrs
      editor.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: b0, offset: 4)),
      );
      editor.splitBlock();
      expect(
        const SemanticDocumentCodec().serialize(
          SemanticNode('doc', content: [session.tree.content[0]]),
        ),
        '按 <kbd class="key">Ct</kbd>',
      );
      expect(
        const SemanticDocumentCodec().serialize(
          SemanticNode('doc', content: [session.tree.content[1]]),
        ),
        '<kbd class="key">rl</kbd>+C 保存',
      );
      editor.undo();

      // 3) 局部复制切开 <kbd> 内部 'tr'（offset 3..5）
      editor.updateSelection(
        EditorSelection(
          base: EditorPosition(blockId: b0, offset: 3),
          extent: EditorPosition(blockId: b0, offset: 5),
        ),
      );
      expect(editor.copySelectionAsMarkdown(), '<kbd class="key">tr</kbd>');

      // 4) 段尾插图片段
      editor.updateSelection(
        EditorSelection.collapsed(
          EditorPosition(
            blockId: b0,
            offset: (editor.blocks[0] as TextBlock).content.length,
          ),
        ),
      );
      session.insertFragmentAtSelection(
        SemanticNode(
          'doc',
          content: [
            SemanticNode(
              'paragraph',
              content: [
                SemanticNode(
                  'image',
                  attrs: {'src': 'https://example.com/k.png', 'alt': '图'},
                ),
              ],
            ),
          ],
        ),
      );
      expect(
        session.tree.content[0].content.any((n) => n.type == 'image'),
        isTrue,
      );
      editor.undo();

      // 5) 跨块删除（从 '+C |保存' 到 '后续|说明'）
      editor.updateSelection(
        EditorSelection(
          base: EditorPosition(blockId: b0, offset: 9),
          extent: EditorPosition(blockId: b1, offset: 2),
        ),
      );
      editor.deleteSelection();
      expect(session.tree.content.length, 1);
      expect(
        const SemanticDocumentCodec().serialize(session.exportTree()),
        '按 <kbd class="key">Ctrl</kbd>+C 说明',
      );
    });
  });

  group('P1-39 + 修补 #C5: _rewriteSemanticNested 边界输入与删空', () {
    test('#C5: <mark>重点</mark> 段首输入普通「重」落于标签外侧，不误判插进内部抛错', () {
      final source = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode(
                'html_inline',
                attrs: {'tag': 'mark'},
                content: [SemanticNode('text', text: '重点')],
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
        EditorSelection.collapsed(EditorPosition(blockId: id, offset: 0)),
      );

      editor.insertText('重');

      expect(session.tree.content.single.content.length, 2);
      expect(session.tree.content.single.content[0].type, 'text');
      expect(session.tree.content.single.content[0].text, '重');
      expect(session.tree.content.single.content[1].type, 'html_inline');
      expect(
        const SemanticDocumentCodec().serialize(session.exportTree()),
        '重<mark>重点</mark>',
      );
    });

    test('<kbd>Ctrl</kbd> 末尾插入无样式软换行产出同级节点在标签外侧', () {
      final source = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode(
                'html_inline',
                attrs: {'tag': 'kbd'},
                content: [SemanticNode('text', text: 'Ctrl')],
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
        EditorSelection.collapsed(EditorPosition(blockId: id, offset: 4)),
      );
      // 软换行不继承按键样式，应落在 <kbd> 外侧
      editor.insertText('\n');
      final children = session.tree.content.single.content;
      expect(children.length, 2);
      expect(children[0].type, 'html_inline');
      expect(children[1].type, 'hard_break');
    });

    test('check 边界输入不破坏 check；删空 check 直接跳过不产非法空 text', () {
      final source = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode('check', attrs: {'checked': false}),
              SemanticNode('text', text: ' 任务'),
            ],
          ),
        ],
      );
      final session = SemanticEditorSession(source);
      addTearDown(session.dispose);
      final editor = session.editor;
      final id = editor.blocks.single.id;

      // 在 `[ ]|` 处插入字符，保留 check 节点
      editor.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: id, offset: 1)),
      );
      editor.insertText('新');
      expect(session.tree.content.single.content.first.type, 'check');
      expect(session.tree.content.single.content[1].text, '新 任务');

      // 选中删空 `[ ]`（offset 0..1），跳过不产空 text 节点
      editor.updateSelection(
        EditorSelection(
          base: EditorPosition(blockId: id, offset: 0),
          extent: EditorPosition(blockId: id, offset: 1),
        ),
      );
      editor.deleteSelection();
      expect(session.tree.content.single.content.length, 1);
      expect(session.tree.content.single.content.single.type, 'text');
      expect(session.tree.content.single.content.single.text, '新 任务');
    });

    test('删空纯样式 <kbd>a</kbd> 与嵌套 <small><kbd>a</kbd></small> 不残留幽灵空壳标签', () {
      for (final node in [
        SemanticNode(
          'html_inline',
          attrs: {'tag': 'kbd'},
          content: [SemanticNode('text', text: 'a')],
        ),
        SemanticNode(
          'html_inline',
          attrs: {'tag': 'small'},
          content: [
            SemanticNode(
              'html_inline',
              attrs: {'tag': 'kbd'},
              content: [SemanticNode('text', text: 'a')],
            ),
          ],
        ),
      ]) {
        final session = SemanticEditorSession(
          SemanticNode(
            'doc',
            content: [
              SemanticNode('paragraph', content: [node]),
            ],
          ),
        );
        addTearDown(session.dispose);
        final editor = session.editor;
        final id = editor.blocks.single.id;
        editor.updateSelection(
          EditorSelection.collapsed(EditorPosition(blockId: id, offset: 1)),
        );
        editor.backspace();
        expect(session.tree.content.single.content, isEmpty);
        expect(
          const SemanticDocumentCodec().serialize(session.exportTree()),
          '',
        );
      }
    });
  });

  group('P1-45: 局部导出捕获 SemanticCodecUnsupported 与含脚注局部复制', () {
    test('含 [^1] 脚注的文档局部复制该段不崩溃且保留 [^1]', () {
      final source = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode('text', text: '正文引用'),
              SemanticNode('footnote_ref', attrs: {'id': 0, 'label': '1'}),
              SemanticNode('text', text: '结尾'),
            ],
          ),
          SemanticNode(
            'footnote_block',
            content: [
              SemanticNode(
                'footnote',
                attrs: {'id': 0, 'label': '1'},
                content: [
                  SemanticNode(
                    'paragraph',
                    content: [SemanticNode('text', text: '脚注说明')],
                  ),
                ],
              ),
            ],
          ),
        ],
      );
      final session = SemanticEditorSession(source);
      addTearDown(session.dispose);
      final editor = session.editor;
      final p0 = editor.blocks.first as TextBlock;
      editor.updateSelection(
        EditorSelection(
          base: EditorPosition(blockId: p0.id, offset: 0),
          extent: EditorPosition(blockId: p0.id, offset: p0.content.length),
        ),
      );
      final copied = editor.copySelectionAsMarkdown();
      expect(copied, '正文引用[^1]结尾');
    });

    test('导出遇 SemanticCodecUnsupported 时统一转换为 EditorDocumentRejection', () {
      // 含不合法 URL 的旧节点在编辑态允许构造，但导出序列化会抛 SemanticCodecUnsupported
      final badDoc = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode(
                'text',
                text: 'x',
                marks: [SemanticMark('unknown_mark_for_test')],
              ),
            ],
          ),
        ],
      );
      final session = SemanticEditorSession(badDoc);
      addTearDown(session.dispose);
      expect(
        () => session.editor.exportMarkdown(),
        throwsA(
          isA<EditorDocumentRejection>().having(
            (e) => e.code,
            'code',
            'semantic_unsupported',
          ),
        ),
      );
    });
  });

  group('P2-11⑦前半: 裸自动链接加空格清 markup / 褪链防断链', () {
    test('逐字编辑裸 linkify 链接中间加空格自动褪链，不导出断链', () {
      const url = 'https://example.com';
      final source = SemanticNode(
        'doc',
        content: [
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
      final session = SemanticEditorSession(source);
      addTearDown(session.dispose);
      final editor = session.editor;
      final id = editor.blocks.single.id;
      editor.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: id, offset: 12)),
      );
      editor.insertText(' ');

      final node = session.tree.content.single.content.single;
      expect(node.text, 'https://exam ple.com');
      expect(node.marks, isEmpty);
      expect(
        const SemanticDocumentCodec().serialize(session.exportTree()),
        'https://exam ple.com',
      );
    });

    test('带 title 的 linkify 原子链接改为含空格文本时清除 markup，转为合法显式链接并可撤销', () {
      const url = 'https://example.com';
      final source = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'paragraph',
            content: [
              SemanticNode(
                'text',
                text: url,
                marks: [
                  SemanticMark('link', {
                    'href': url,
                    'title': '标题',
                    'markup': 'linkify',
                  }),
                ],
              ),
            ],
          ),
        ],
      );
      final session = SemanticEditorSession(source);
      addTearDown(session.dispose);
      final editor = session.editor;
      final block = editor.blocks.single as TextBlock;
      expect(block.content.atoms[0], isA<LinkRun>());

      editor.editLinkAtomAt(
        block.id,
        0,
        text: 'https://exam ple.com',
        href: url,
      );
      final updated = session.tree.content.single.content.single;
      expect(updated.marks.single.attrs['markup'], isNull);
      expect(
        const SemanticDocumentCodec().serialize(session.exportTree()),
        '[https://exam ple.com](https://example.com "标题")',
      );

      editor.undo();
      expect(session.tree, source);
    });
  });
}
