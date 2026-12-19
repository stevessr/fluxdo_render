import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/editor.dart';
import 'package:fluxdo_render/fluxdo_render.dart' show FootnoteRefRun;
import 'package:fluxdo_render/semantic_editor.dart';
import 'package:fluxdo_render/src/editor/input/input_rules.dart';

void main() {
  for (final mode in EditorMode.values) {
    test('$mode 手打脚注只替换当前范围，撤回恢复字面输入', () {
      final session = SemanticEditorSession(
        SemanticNode('doc', content: [SemanticNode('paragraph')]),
      );
      addTearDown(session.dispose);
      final editor = session.editor..mode = mode;
      final id = editor.blocks.first.id;
      editor.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: id, offset: 0)),
      );
      editor.onFootnoteInput = (range, needsBody) {
        expect(needsBody, isFalse);
        return session.convertTypedFootnote(range);
      };
      for (final char in '正文^[内容]'.split('')) {
        editor.insertText(char);
        tryApplyInputRules(editor, id, typedChar: char);
      }
      final body = editor.blocks.first as TextBlock;
      expect(body.content.atoms[2], isA<FootnoteRefRun>());
      expect(editor.exportMarkdown(), '正文^[内容]');
      editor.undo();
      expect((editor.blocks.first as TextBlock).content.text, '正文^[内容]');
      expect(editor.blocks, hasLength(1));
    });
  }

  test('复制脚注保留内容，文末续写停在脚注定义之前', () {
    final session = SemanticEditorSession(
      footnoteFragment([
        SemanticNode('paragraph', content: [SemanticNode('text', text: '说明')]),
      ]),
    );
    addTearDown(session.dispose);
    final editor = session.editor..onFootnoteInput = (_, _) => true;
    final id = editor.blocks.first.id;
    editor.updateSelection(
      EditorSelection(
        base: EditorPosition(blockId: id, offset: 0),
        extent: EditorPosition(blockId: id, offset: 1),
      ),
    );
    expect(editor.copySelectionAsMarkdown(), '^[说明]');
    editor.continueAfterDocument();
    expect(editor.endsWithBlankLine, isTrue);
    editor.continueAfterDocument();
    expect(editor.blocks, hasLength(3));
    editor.insertText('新段落');
    expect(editor.exportMarkdown(), '^[说明]\n\n新段落');
    expect(session.tree.content.last.type, 'footnote_block');
  });

  test('编号触发编辑时保留原文，禁用、转义和代码不触发', () {
    for (final raw in [r'\^[字面]', '`^[代码]', '[^12]']) {
      final state = EditorState.fromTexts([raw]);
      addTearDown(state.dispose);
      final id = state.blocks.single.id;
      state.updateSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: id, offset: raw.length),
        ),
      );
      expect(
        tryApplyInputRules(state, id, typedChar: ']'),
        InputRuleOutcome.none,
      );
      var called = false;
      state.onFootnoteInput = (range, needsBody) {
        expect(needsBody, isTrue);
        expect(range.base.offset, 0);
        expect(range.extent.offset, raw.length);
        called = true;
        return true;
      };
      tryApplyInputRules(state, id, typedChar: ']');
      expect(called, raw == '[^12]');
      expect((state.blocks.first as TextBlock).content.text, raw);
    }
  });
}
