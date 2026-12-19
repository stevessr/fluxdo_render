import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/rendering.dart' show RendererBinding;
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/editor.dart';
import 'package:fluxdo_render/fluxdo_render.dart';
import 'package:fluxdo_render/semantic_editor.dart';
import 'package:fluxdo_render/src/editor/input/input_rules.dart';
import 'package:fluxdo_render/src/render/list_item_layout.dart';
import 'package:fluxdo_render/src/selection/projection_builder.dart';
import 'package:material_ui/material_ui.dart';

const _open = '<span class="chcklst-box fa fa-square-o"></span>';
const _done = '<span class="chcklst-box checked fa fa-square-check-o"></span>';
const _fixed =
    '<span class="chcklst-box checked permanent fa fa-square-check"></span>';

SemanticEditorSession _session() {
  SemanticNode item(bool checked, {bool permanent = false}) => SemanticNode(
    'list_item',
    content: [
      SemanticNode(
        'paragraph',
        content: [
          SemanticNode(
            'check',
            attrs: {'checked': checked, 'permanent': permanent},
          ),
          SemanticNode('text', text: ' 任务'),
        ],
      ),
    ],
  );
  return SemanticEditorSession(
    SemanticNode(
      'doc',
      content: [
        SemanticNode(
          'bullet_list',
          attrs: {'tight': true},
          content: [item(false), item(true), item(true, permanent: true)],
        ),
      ],
    ),
  );
}

void main() {
  test('复选框在光标投影中占一格，复制使用标记，引用定位使用原始文字', () {
    final paragraph =
        ParagraphParser().parse('<p>$_open 甲 $_done 乙 $_fixed 丙</p>').single
            as ParagraphNode;
    final projection = buildInlineProjection(paragraph.inlines);
    expect(projection.contentLength, projection.renderLength);
    expect(projection.project(0, 1, forCopy: true), '[ ]');
    expect(
      projection.project(0, projection.renderLength, forCopy: true),
      '[ ] 甲 [x] 乙 [X] 丙',
    );
    expect(projection.projectAll(), ' 甲  乙  丙');
    expect(projection.renderOffsetForContent(1), 1);
  });

  testWidgets('正文和预览按任务状态显示，首项复选框取代圆点，普通项和有序序号保留', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: FluxdoRender(
            cookedHtml:
                '<ul><li>$_open 甲</li><li><p>$_done 乙</p></li>'
                '<li>普通项</li><li>$_open</li></ul>'
                '<ol><li>$_fixed 丙</li></ol>'
                '<p><code>[x]</code> <a href="/t/1">[ ]</a></p>',
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      find.byIcon(Icons.check_box_outline_blank_rounded),
      findsNWidgets(2),
    );
    expect(find.byIcon(Icons.check_box_rounded), findsNWidgets(2));
    expect(find.byType(ListMarkerDot), findsOneWidget);
    expect(find.text('1.'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('空段落使用清单工具后立即显示复选框，输入和回车从框后开始', (tester) async {
    final session = SemanticEditorSession(
      SemanticNode('doc', content: [SemanticNode('paragraph')]),
    );
    addTearDown(session.dispose);
    final editor = session.editor;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(child: FluxdoEditor(state: editor)),
        ),
      ),
    );
    editor.updateSelection(
      EditorSelection.collapsed(
        EditorPosition(blockId: editor.blocks.first.id, offset: 0),
      ),
    );
    editor.toggleChecklist();
    await tester.pump();
    final open = find.byIcon(Icons.check_box_outline_blank_rounded);
    expect(open, findsOneWidget);
    expect(editor.selection!.extent.offset, 2);
    editor.insertText('甲');
    editor.insertNewline();
    await tester.pump();
    expect(open, findsNWidgets(2));
    editor.insertText('乙');
    final raw = const SemanticDocumentCodec().serialize(session.tree);
    expect(raw, contains('[ ] 甲'));
    expect(raw, contains('[ ] 乙'));
  });

  testWidgets('仅能切换的任务框显示手形光标，文字和永久完成项保留输入光标', (tester) async {
    final session = _session();
    addTearDown(session.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: FluxdoEditor(state: session.editor),
          ),
        ),
      ),
    );
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer();
    addTearDown(mouse.removePointer);
    Future<void> hover(Offset point, MouseCursor expected) async {
      await mouse.moveTo(point);
      expect(
        RendererBinding.instance.mouseTracker.debugDeviceActiveCursor(1),
        expected,
      );
    }

    final open = find.byIcon(Icons.check_box_outline_blank_rounded);
    final checked = find.byIcon(Icons.check_box_rounded);
    await hover(tester.getCenter(open), SystemMouseCursors.click);
    await hover(
      tester.getRect(open).centerRight + const Offset(12, 0),
      SystemMouseCursors.text,
    );
    await hover(tester.getCenter(checked.first), SystemMouseCursors.click);
    await hover(tester.getCenter(checked.last), SystemMouseCursors.text);
  });

  testWidgets('首项退格显示普通圆点，键盘全选删除后圆点和复选框全部消失', (tester) async {
    final session = _session();
    addTearDown(session.dispose);
    final editor = session.editor;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: FluxdoEditor(state: editor, autofocus: true),
          ),
        ),
      ),
    );
    await tester.pump();
    editor.updateSelection(
      EditorSelection.collapsed(
        EditorPosition(blockId: editor.blocks.first.id, offset: 2),
      ),
    );
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    await tester.pump();
    expect(find.byType(ListMarkerDot), findsOneWidget);
    expect(find.byIcon(Icons.check_box_rounded), findsNWidgets(2));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    await tester.pump();
    expect(find.byType(ListMarkerDot), findsNothing);
    expect(find.byIcon(Icons.check_box_rounded), findsNothing);
    expect(const SemanticDocumentCodec().serialize(session.tree), isEmpty);
    expect(tester.takeException(), isNull);
  });

  for (final mode in EditorMode.values) {
    test('$mode 清单全选删除不留首个列表符，继续输入是普通段落', () {
      for (final ime in [false, true]) {
        final session = _session();
        addTearDown(session.dispose);
        final editor = session.editor..mode = mode;
        final original = session.tree;
        editor.selectAll();
        if (ime) {
          final selection = editor.selection!;
          editor.updateSelection(
            EditorSelection(base: selection.extent, extent: selection.base),
          );
          final client = EditorImeClient(state: editor);
          addTearDown(client.detach);
          client.syncFromState(show: false);
          client.updateEditingValue(
            EditorImeClient.debugFormat(
              const TextEditingValue(
                selection: TextSelection.collapsed(offset: 0),
              ),
            ),
          );
        } else {
          editor.backspace();
        }
        expect((editor.blocks.single as TextBlock).isParagraph, isTrue);
        expect(const SemanticDocumentCodec().serialize(session.tree), isEmpty);
        expect(editor.selection!.isCollapsed, isTrue);
        expect(editor.selection!.extent.offset, 0);
        editor.undo();
        expect(session.tree, original);
        expect(editor.selection!.isCollapsed, isFalse);
        editor.redo();
        editor.insertText('重新输入');
        expect(const SemanticDocumentCodec().serialize(session.tree), '重新输入');
      }
    });

    test('$mode 单项普通列表全选后用输入法清空，逐字退格仍保留列表', () {
      final session = SemanticEditorSession(
        SemanticNode('doc', content: [SemanticNode('paragraph')]),
      );
      addTearDown(session.dispose);
      final editor = session.editor..mode = mode;
      final id = editor.blocks.first.id;
      editor.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: id, offset: 0)),
      );
      editor.toggleList(ordered: false);
      editor.insertText('甲');
      editor.sealHistory();
      editor.imeReplace(id, 0, 1, '', caretOffset: 0);
      expect((editor.blocks.single as TextBlock).isListItem, isTrue);
      editor.undo();
      expect((editor.blocks.single as TextBlock).content.text, '甲');
      editor.selectAll();
      editor.imeReplace(id, 0, 1, '', caretOffset: 0);
      expect((editor.blocks.single as TextBlock).isParagraph, isTrue);
      expect(const SemanticDocumentCodec().serialize(session.tree), isEmpty);
    });

    test('$mode 首项退格先移除复选框，再退格退出列表，两步各自可撤销', () {
      for (final ime in [false, true]) {
        final session = _session();
        addTearDown(session.dispose);
        final editor = session.editor..mode = mode;
        final original = session.tree;
        final id = editor.blocks.first.id;
        editor.updateSelection(
          EditorSelection.collapsed(EditorPosition(blockId: id, offset: 2)),
        );
        if (ime) {
          editor.imeReplace(id, 1, 2, '', caretOffset: 1);
        } else {
          editor.backspace();
        }
        final plain = session.tree;
        final block = editor.blocks.first as TextBlock;
        expect(block.isListItem, isTrue);
        expect(block.content.text, '任务');
        expect(
          editor.selection!.extent,
          EditorPosition(blockId: id, offset: 0),
        );
        expect(
          plain.content.single.content.skip(1),
          original.content.single.content.skip(1),
        );
        editor.backspace();
        expect((editor.blocks.first as TextBlock).isParagraph, isTrue);
        expect((editor.blocks.first as TextBlock).content.text, '任务');
        editor.undo();
        expect(session.tree, plain);
        editor.undo();
        expect(session.tree, original);
      }
    });

    test('$mode 清单首尾通过方向键跨项，光标不夹在框和空格之间', () {
      final session = _session();
      addTearDown(session.dispose);
      final editor = session.editor..mode = mode;
      final previous = editor.blocks.first;
      final start = EditorPosition(blockId: editor.blocks[1].id, offset: 2);
      editor.updateSelection(EditorSelection.collapsed(start));
      editor.moveCaretHorizontal(-1);
      expect(
        editor.selection!.extent,
        EditorPosition(blockId: previous.id, offset: previous.selectionLength),
      );
      editor.moveCaretHorizontal(1);
      expect(editor.selection!.extent, start);
      editor.moveCaretHorizontal(-1, extend: true);
      expect(editor.selection!.extent, start.copyWith(offset: 0));
    });

    test('$mode 同级后项开头退格接回上一项，保留首项状态，键盘与输入法一致', () {
      for (final ime in [false, true]) {
        final session = _session();
        addTearDown(session.dispose);
        final editor = session.editor..mode = mode;
        final original = session.tree;
        final first = editor.blocks.first;
        final id = editor.blocks[1].id;
        editor.updateSelection(
          EditorSelection.collapsed(EditorPosition(blockId: id, offset: 2)),
        );
        if (ime) {
          editor.imeReplace(id, 1, 2, '', caretOffset: 1);
        } else {
          editor.backspace();
        }
        expect(editor.blocks, hasLength(2));
        expect(
          editor.selection!.extent,
          EditorPosition(blockId: first.id, offset: first.selectionLength),
        );
        expect(
          const SemanticDocumentCodec().serialize(session.tree),
          contains('[ ] 任务任务'),
        );
        editor.undo();
        expect(session.tree, original);
        expect(
          editor.selection!.extent,
          EditorPosition(blockId: id, offset: 2),
        );
      }
    });

    test('$mode 后项退格跨过上一项的子清单，保留子项和层级', () {
      final session = _session();
      addTearDown(session.dispose);
      final editor = session.editor..mode = mode;
      final first = editor.blocks.first;
      final childId = editor.blocks[1].id;
      final lastId = editor.blocks.last.id;
      editor.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: childId, offset: 2)),
      );
      editor.indentListItem();
      final original = session.tree;
      editor.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: lastId, offset: 2)),
      );
      editor.backspace();
      expect(editor.blocks, hasLength(2));
      final child = editor.blocks.last as TextBlock;
      expect(child.id, childId);
      expect(child.depth, 1);
      expect(child.content.atoms[0], const ChecklistRun(checked: true));
      expect(
        editor.selection!.extent,
        EditorPosition(blockId: first.id, offset: first.selectionLength),
      );
      expect(
        const SemanticDocumentCodec().serialize(session.tree),
        contains('[ ] 任务任务'),
      );
      editor.undo();
      expect(session.tree, original);
    });

    test('$mode 新续空任务退格回到上一项末尾，撤销恢复空任务', () {
      final session = _session();
      addTearDown(session.dispose);
      final editor = session.editor..mode = mode;
      final first = editor.blocks.first;
      final end = EditorPosition(
        blockId: first.id,
        offset: first.selectionLength,
      );
      editor.updateSelection(EditorSelection.collapsed(end));
      editor.insertNewline();
      final withEmpty = session.tree;
      editor.backspace();
      expect(editor.blocks, hasLength(3));
      expect(editor.selection!.extent, end);
      editor.undo();
      expect(session.tree, withEmpty);
    });

    test('$mode 手打清单、行内复选框、转义和链接互不干扰', () {
      final session = SemanticEditorSession(
        SemanticNode('doc', content: [SemanticNode('paragraph')]),
      );
      addTearDown(session.dispose);
      final editor = session.editor..mode = mode;
      final id = editor.blocks.first.id;
      editor.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: id, offset: 0)),
      );
      void type(String text) {
        for (final char in text.split('')) {
          editor.insertText(char);
          tryApplyInputRules(editor, id, typedChar: char);
        }
      }

      type('- []');
      final pending = editor.blocks.single as TextBlock;
      expect(pending.content.atoms[0], const ChecklistRun(checked: false));
      expect(pending.content.text.substring(1), ' ');
      expect(editor.selection!.extent.offset, 2);
      editor.backspace();
      expect((editor.blocks.single as TextBlock).isListItem, isTrue);
      expect((editor.blocks.single as TextBlock).content.text, isEmpty);
      editor.backspace();
      expect((editor.blocks.single as TextBlock).isParagraph, isTrue);
      editor.undo();
      editor.undo();
      expect((editor.blocks.single as TextBlock).isListItem, isTrue);
      expect(editor.selection!.extent.offset, 2);
      type(' ');
      expect(editor.selection!.extent.offset, 3);
      editor.backspace();
      expect(editor.selection!.extent.offset, 2);
      type(r'甲 [x]乙 \[x] 丙 [x](https://example.org) ');
      type('`代码 [x] 示例` ');
      editor.checklistInputEnabled = false;
      type('[x] ');
      final content = (editor.blocks.single as TextBlock).content;
      expect(
        content.atoms.values.whereType<ChecklistRun>().map((a) => a.markdown),
        ['[ ]', '[x]'],
      );
      expect(
        const SemanticDocumentCodec().serialize(session.tree),
        contains('[ ] 甲 [x] 乙'),
      );
      expect(
        const SemanticDocumentCodec().serialize(session.tree),
        contains('[x](https://example.org)'),
      );
    });

    test('$mode 输入法上屏转换复选框，紧接的链接起始符恢复原始标签', () {
      for (final marker in ['[]', '[ ]', '[x]', '[X]']) {
        final session = SemanticEditorSession(
          SemanticNode('doc', content: [SemanticNode('paragraph')]),
        );
        addTearDown(session.dispose);
        final editor = session.editor..mode = mode;
        final id = editor.blocks.first.id;
        editor.updateSelection(
          EditorSelection.collapsed(EditorPosition(blockId: id, offset: 0)),
        );
        final ime = EditorImeClient(state: editor);
        addTearDown(ime.detach);
        TextEditingValue value(String text, {bool composing = false}) =>
            EditorImeClient.debugFormat(
              TextEditingValue(
                text: text,
                selection: TextSelection.collapsed(offset: text.length),
                composing: composing
                    ? TextRange(start: 0, end: text.length)
                    : TextRange.empty,
              ),
            );
        ime.debugAttachToBlock(id, value(''));
        ime.updateEditingValue(value('- '));
        expect(ime.debugLastSent.text, value('').text);
        ime.updateEditingValue(value(marker, composing: true));
        expect((editor.blocks.single as TextBlock).content.atoms, isEmpty);
        ime.updateEditingValue(value(marker));
        final block = editor.blocks.single as TextBlock;
        expect(block.taskPrefixLength, 2);
        expect(block.content.text.substring(1), ' ');
        expect(editor.selection!.extent.offset, 2);
        expect(ime.debugLastSent.text, value(block.content.text).text);
        for (final suffix in ['(', '链']) {
          final before = ime.debugLastSent;
          ime.updateEditingValue(
            TextEditingValue(
              text: '${before.text}$suffix',
              selection: TextSelection.collapsed(
                offset: before.text.length + 1,
              ),
            ),
          );
        }
        expect((editor.blocks.single as TextBlock).content.text, '$marker(链');
        expect(editor.selection!.extent.offset, marker.length + 2);
      }
    });

    test('$mode 输入法连同空格提交或在空格前补全复选框，不重复补空格', () {
      for (final trailing in [true, false]) {
        final session = SemanticEditorSession(
          SemanticNode('doc', content: [SemanticNode('paragraph')]),
        );
        addTearDown(session.dispose);
        final editor = session.editor..mode = mode;
        final id = editor.blocks.first.id;
        editor.updateSelection(
          EditorSelection.collapsed(EditorPosition(blockId: id, offset: 0)),
        );
        editor.toggleList(ordered: false);
        editor.insertText('[] 正文');
        editor.updateSelection(
          EditorSelection.collapsed(
            EditorPosition(blockId: id, offset: trailing ? 3 : 2),
          ),
        );
        tryApplyInputRules(editor, id, typedChar: trailing ? ' ' : ']');
        final block = editor.blocks.single as TextBlock;
        expect(block.taskPrefixLength, 2);
        expect(block.content.text.substring(1), ' 正文');
        expect(editor.selection!.extent.offset, 2);
      }
    });

    test('$mode 无序清单的光标避开分隔空格，单独选中空格删除仍保留任务框', () {
      final session = _session();
      addTearDown(session.dispose);
      final editor = session.editor..mode = mode;
      final original = session.tree;
      final id = editor.blocks.first.id;
      EditorPosition pos(int offset) =>
          EditorPosition(blockId: id, offset: offset);
      editor.updateSelection(EditorSelection.collapsed(pos(1)));
      expect(editor.selection!.extent, pos(2));
      editor.updateSelection(EditorSelection(base: pos(1), extent: pos(2)));
      editor.deleteSelection();
      expect(session.tree, original);
      expect(editor.selection!.extent, pos(2));
      editor.updateSelection(EditorSelection(base: pos(2), extent: pos(1)));
      editor.backspace();
      expect(session.tree, original);
      expect(editor.selection!.extent, pos(2));
      editor.updateSelection(EditorSelection(base: pos(1), extent: pos(3)));
      editor.insertText('新');
      expect(
        (editor.blocks.first as TextBlock).content.text.substring(1),
        ' 新务',
      );
      editor.undo();
      editor.updateSelection(EditorSelection(base: pos(1), extent: pos(2)));
      editor.imeReplace(id, 1, 2, '', caretOffset: 1);
      expect(session.tree, original);
      expect(editor.selection!.extent, pos(2));
      editor.updateSelection(EditorSelection(base: pos(1), extent: pos(3)));
      editor.imeReplace(id, 1, 3, '新', caretOffset: 2);
      expect(
        (editor.blocks.first as TextBlock).content.text.substring(1),
        ' 新务',
      );
      expect(editor.selection!.extent, pos(3));
    });

    test('$mode 普通段落的行内复选框只补空格，允许单独删空格', () {
      final session = SemanticEditorSession(
        SemanticNode('doc', content: [SemanticNode('paragraph')]),
      );
      addTearDown(session.dispose);
      final editor = session.editor..mode = mode;
      final id = editor.blocks.single.id;
      editor.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: id, offset: 0)),
      );
      editor.insertText('[]');
      tryApplyInputRules(editor, id, typedChar: ']');
      expect(editor.selection!.extent.offset, 2);
      editor.backspace();
      final after = editor.blocks.single as TextBlock;
      expect(after.content.atoms[0], const ChecklistRun(checked: false));
      expect(after.content.length, 1);
    });

    test('$mode 向前删除和选区删除任务前缀均可一步撤销，正文退格不影响复选框', () {
      final session = _session();
      addTearDown(session.dispose);
      final editor = session.editor..mode = mode;
      final original = session.tree;
      final id = editor.blocks.first.id;
      EditorPosition position(int offset) =>
          EditorPosition(blockId: id, offset: offset);
      for (final (offset, remove) in <(int, void Function())>[
        (0, editor.deleteForward),
        (0, () => editor.imeReplace(id, 0, 1, '', caretOffset: 0)),
        (
          1,
          () {
            editor.updateSelection(
              EditorSelection(base: position(1), extent: position(0)),
            );
            editor.deleteSelection();
          },
        ),
      ]) {
        editor.updateSelection(EditorSelection.collapsed(position(offset)));
        remove();
        final block = editor.blocks.first as TextBlock;
        expect(block.isParagraph, isTrue);
        expect(block.content.text, '任务');
        expect(editor.selection!.extent, position(0));
        expect(session.tree.content.first.type, 'paragraph');
        expect(
          session.tree.content.last.content,
          original.content.single.content.skip(1),
        );
        editor.undo();
        expect(session.tree, original);
      }
      editor.updateSelection(EditorSelection.collapsed(position(3)));
      editor.backspace();
      expect(
        (editor.blocks.first as TextBlock).content.atoms[0],
        isA<ChecklistRun>(),
      );
      expect(
        const SemanticDocumentCodec().serialize(session.tree),
        contains('[ ] 务'),
      );
    });

    testWidgets('$mode 点击只切换命中的复选框，可撤销，永久完成项保持不变', (tester) async {
      final session = _session();
      addTearDown(session.dispose);
      final editor = session.editor..mode = mode;
      String export() => const SemanticDocumentCodec().serialize(session.tree);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(child: FluxdoEditor(state: editor)),
          ),
        ),
      );
      await tester.pump();
      final open = find.byIcon(Icons.check_box_outline_blank_rounded);
      final done = find.byIcon(Icons.check_box_rounded);
      expect(open, findsOneWidget);
      expect(done, findsNWidgets(2));
      expect(find.byType(ListMarkerDot), findsNothing);
      final first = editor.blocks.first as TextBlock;
      expect(first.content.atoms[0], const ChecklistRun(checked: false));
      await tester.tapAt(
        tester.getRect(open).centerRight + const Offset(12, 0),
      );
      await tester.pump();
      expect(open, findsOneWidget);
      await tester.pump(const Duration(milliseconds: 500));
      await tester.tap(open);
      await tester.pump();
      expect(done, findsNWidgets(3));
      expect(
        editor.selection!.extent,
        EditorPosition(blockId: first.id, offset: 2),
      );
      expect(export(), contains('[x] 任务'));
      expect(export(), isNot(contains('[ ] 任务')));
      editor.undo();
      await tester.pump();
      expect(open, findsOneWidget);
      await tester.pump(const Duration(milliseconds: 500));
      await tester.tap(done.last);
      await tester.pump();
      expect(done, findsNWidgets(2));
      await tester.pump(const Duration(milliseconds: 500));
      await tester.tap(done.first);
      await tester.pump();
      expect(open, findsNWidgets(2));
      expect(export(), contains('[X] 任务'));
      expect(tester.takeException(), isNull);
    });
  }
}
