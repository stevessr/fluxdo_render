import 'package:flutter/gestures.dart'
    show PointerDeviceKind, kSecondaryMouseButton;
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/editor.dart';
import 'package:material_ui/material_ui.dart';

import '../test_text_finders.dart';

void main() {
  testWidgets('正文右键保留反向跨段选区，点选区外时移动光标，显式块菜单仍可用', (tester) async {
    final state = EditorState.fromTexts(['first line', 'second line']);
    addTearDown(state.dispose);
    final focus = FocusNode();
    addTearDown(focus.dispose);
    final actions = FluxdoEditorContentActions();
    final positions = <Offset>[];
    final objects = <EditorObjectTarget>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: FluxdoEditor(
              state: state,
              focusNode: focus,
              contentActions: actions,
              onTextContextMenuRequested: positions.add,
              onObjectMenuRequested: (request) => objects.add(request.target),
            ),
          ),
        ),
      ),
    );
    final range = EditorSelection(
      base: EditorPosition(blockId: state.blocks.last.id, offset: 3),
      extent: EditorPosition(blockId: state.blocks.first.id, offset: 2),
    );
    state.updateSelection(range);
    await tester.pump();
    Offset point(String text, int offset) {
      var index = 0;
      var paragraph = textGeometryAt(tester);
      while (paragraph.plainText != text) {
        paragraph = textGeometryAt(tester, ++index);
      }
      final box = paragraph
          .getBoxesForSelection(
            TextSelection(baseOffset: offset, extentOffset: offset + 1),
          )
          .single
          .toRect();
      return paragraph.renderBox.localToGlobal(box.center);
    }

    Future<void> rightClick(Offset at) async {
      await tester.tapAt(
        at,
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await tester.pump();
    }

    final inside = point('first line', 4);
    await rightClick(inside);
    expect(positions, [inside]);
    expect(focus.hasPrimaryFocus, isTrue);
    expect(state.selection, range);
    final outside = point('second line', 8);
    await rightClick(outside);
    expect(positions, [inside, outside]);
    expect(state.selection!.isCollapsed, isTrue);
    expect(state.selection!.extent.blockId, state.blocks.last.id);
    expect(state.selection!.extent.offset, inInclusiveRange(8, 9));
    expect(objects, isEmpty);
    actions.showObjectMenuAt(outside);
    await tester.pump();
    expect(objects, [EditorBlockTarget(state.blocks.last.id)]);
    expect(positions, hasLength(2));
  });
}
