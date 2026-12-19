import 'package:material_ui/material_ui.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/editor.dart';
import 'package:fluxdo_render/fluxdo_render.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('E4: FluxdoEditor 热更新与生命周期', () {
    testWidgets(
      'P0-01 + 修补#1: 热换 state 后旧 state 立即 dispose 不崩，新 state 正常刷新且回填 viewId/keyboardAppearance',
      (tester) async {
        final setClientCalls = <Map<String, dynamic>>[];
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.textInput,
          (call) async {
            if (call.method == 'TextInput.setClient') {
              final args = call.arguments as List<dynamic>;
              setClientCalls.add(Map<String, dynamic>.from(args[1] as Map));
            }
            return null;
          },
        );
        addTearDown(() {
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.textInput,
            null,
          );
        });

        final focus = FocusNode(debugLabel: 'shared-focus');
        final actionsA = FluxdoEditorContentActions();
        final actionsB = FluxdoEditorContentActions();
        final stateA = EditorState.fromTexts(['old document']);
        final stateB = EditorState.fromTexts(['new document']);
        stateB.updateSelection(
          EditorSelection.collapsed(
            EditorPosition(blockId: stateB.blocks.first.id, offset: 3),
          ),
        );
        addTearDown(() {
          focus.dispose();
          stateB.dispose();
        });

        var currentState = stateA;
        var currentActions = actionsA;
        late StateSetter rebuild;

        await tester.pumpWidget(
          MaterialApp(
            theme: ThemeData.dark(),
            home: Scaffold(
              body: StatefulBuilder(
                builder: (context, setState) {
                  rebuild = setState;
                  return FluxdoEditor(
                    state: currentState,
                    focusNode: focus,
                    contentActions: currentActions,
                  );
                },
              ),
            ),
          ),
        );

        focus.requestFocus();
        await tester.pump();
        expect(focus.hasPrimaryFocus, isTrue);
        expect(find.text('old document', findRichText: true), findsOneWidget);

        setClientCalls.clear();
        rebuild(() {
          currentState = stateB;
          currentActions = actionsB;
        });
        await tester.pump();

        // 立刻销毁旧 state，验证旧 listener 与旧 IME 已彻底解绑。
        stateA.dispose();
        await tester.pump();

        expect(find.text('new document', findRichText: true), findsOneWidget);
        expect(actionsA.isAttached, isFalse);
        expect(actionsB.isAttached, isTrue);

        // 修补#1：重建 _ime 后必须立即回填 viewId 与 keyboardAppearance。
        expect(setClientCalls, isNotEmpty);
        final lastConfig = setClientCalls.last;
        expect(lastConfig['viewId'], isNotNull);
        expect(lastConfig['keyboardAppearance'], 'Brightness.dark');

        // 新 state 修改应驱动 UI 刷新且不触发旧对象访问。
        stateB.insertText('!');
        await tester.pump();
        expect(find.text('new! document', findRichText: true), findsOneWidget);
      },
    );

    testWidgets('P0-01: 热换 focusNode 后旧节点脱离按键与焦点监听，新节点接管', (tester) async {
      final focusA = FocusNode(debugLabel: 'focus-a');
      final focusB = FocusNode(debugLabel: 'focus-b');
      final state = EditorState.fromTexts(['hello']);
      state.updateSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: state.blocks.first.id, offset: 5),
        ),
      );
      addTearDown(() {
        focusA.dispose();
        focusB.dispose();
        state.dispose();
      });

      FocusNode? activeFocus = focusA;
      late StateSetter rebuild;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                rebuild = setState;
                return FluxdoEditor(state: state, focusNode: activeFocus);
              },
            ),
          ),
        ),
      );

      focusA.requestFocus();
      await tester.pump();
      expect(focusA.hasPrimaryFocus, isTrue);

      rebuild(() => activeFocus = focusB);
      await tester.pump();

      expect(focusA.onKeyEvent, isNull);
      focusB.requestFocus();
      await tester.pump();
      expect(focusB.hasPrimaryFocus, isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
      await tester.pump();
      expect((state.blocks.first as TextBlock).content.text, 'hell');

      // 切换回内置自管 FocusNode，验证同样平滑且销毁不崩。
      rebuild(() => activeFocus = null);
      await tester.pump();
      expect(focusB.onKeyEvent, isNull);
    });

    testWidgets('P3-01⑤: 失焦重置 _caretReveal 后，同偏移重新聚焦仍将光标滚回视口', (tester) async {
      final scroll = ScrollController();
      final focus = FocusNode(debugLabel: 'editor-focus');
      final otherFocus = FocusNode(debugLabel: 'other-focus');
      final state = EditorState.fromTexts([
        for (var i = 0; i < 40; i++) 'paragraph line $i',
      ]);
      state.updateSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: state.blocks.first.id, offset: 0),
        ),
      );
      addTearDown(() {
        scroll.dispose();
        focus.dispose();
        otherFocus.dispose();
        state.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                Focus(focusNode: otherFocus, child: const SizedBox(height: 10)),
                Expanded(
                  child: SingleChildScrollView(
                    controller: scroll,
                    child: FluxdoEditor(state: state, focusNode: focus),
                  ),
                ),
              ],
            ),
          ),
        ),
      );

      focus.requestFocus();
      await tester.pumpAndSettle();

      // 滚动使第一段（光标所在位置）滚出视口上方。
      scroll.jumpTo(scroll.position.maxScrollExtent);
      await tester.pump();
      expect(scroll.offset, greaterThan(100));

      // 失焦后保持光标位置不变，再次聚焦，应重新把光标滚回可见视口。
      otherFocus.requestFocus();
      await tester.pump();
      focus.requestFocus();
      await tester.pumpAndSettle();

      expect(scroll.offset, lessThan(50));
    });
  });

  group('E5: IME 跨段、单段换行与 Composing 状态机', () {
    test('P0-03①: 跨段含孤岛选区收到平台纯选区折叠报文时不删孤岛，精准映射落点', () {
      const hr = IslandBlock(
        id: 'hr_1',
        node: HorizontalRuleNode(id: 'node_hr_1'),
      );
      final state = EditorState(
        blocks: [
          TextBlock(id: 'b1', content: EditableTextContent(text: 'hello')),
          hr,
          TextBlock(id: 'b2', content: EditableTextContent(text: 'world')),
        ],
      );
      final ime = EditorImeClient(state: state);
      addTearDown(() {
        ime.detach(clearComposing: false);
        state.dispose();
      });

      void selectAcross() {
        state.updateSelection(
          const EditorSelection(
            base: EditorPosition(blockId: 'b1', offset: 2),
            extent: EditorPosition(blockId: 'b2', offset: 3),
          ),
        );
        ime.syncFromState(show: false);
        // 窗口内容: "llo\n\uFFFC\nwor" (+1 pad)
        expect(ime.currentTextEditingValue!.text, ' llo\n\uFFFC\nwor');
      }

      // 1. 折叠到首段内部 (winOffset=1 -> b1@3)
      selectAcross();
      ime.updateEditingValue(
        const TextEditingValue(
          text: ' llo\n\uFFFC\nwor',
          selection: TextSelection.collapsed(offset: 2),
        ),
      );
      expect(state.blocks.length, 3);
      expect(state.blocks[1], hr);
      expect(
        state.selection,
        EditorSelection.collapsed(
          const EditorPosition(blockId: 'b1', offset: 3),
        ),
      );

      // 2. 折叠到孤岛左侧 (winOffset=4 -> b1@5)
      selectAcross();
      ime.updateEditingValue(
        const TextEditingValue(
          text: ' llo\n\uFFFC\nwor',
          selection: TextSelection.collapsed(offset: 5),
        ),
      );
      expect(state.blocks.length, 3);
      expect(state.blocks[1], hr);
      expect(
        state.selection,
        EditorSelection.collapsed(
          const EditorPosition(blockId: 'b1', offset: 5),
        ),
      );

      // 3. 折叠到孤岛右侧 (winOffset=5 -> b2@0)
      selectAcross();
      ime.updateEditingValue(
        const TextEditingValue(
          text: ' llo\n\uFFFC\nwor',
          selection: TextSelection.collapsed(offset: 6),
        ),
      );
      expect(state.blocks.length, 3);
      expect(state.blocks[1], hr);
      expect(
        state.selection,
        EditorSelection.collapsed(
          const EditorPosition(blockId: 'b2', offset: 0),
        ),
      );

      // 4. 折叠到末段内部 (winOffset=8 -> b2@2)
      selectAcross();
      ime.updateEditingValue(
        const TextEditingValue(
          text: ' llo\n\uFFFC\nwor',
          selection: TextSelection.collapsed(offset: 9),
        ),
      );
      expect(state.blocks.length, 3);
      expect(state.blocks[1], hr);
      expect(
        state.selection,
        EditorSelection.collapsed(
          const EditorPosition(blockId: 'b2', offset: 2),
        ),
      );
    });

    test('P0-03②: 跨段选区软键盘插入纯换行走 insertNewline 且支持一次撤销', () {
      final state = EditorState.fromTexts(['alpha beta', 'gamma delta']);
      final before = state.blocks;
      state.updateSelection(
        EditorSelection(
          base: EditorPosition(blockId: state.blocks.first.id, offset: 6),
          extent: EditorPosition(blockId: state.blocks.last.id, offset: 6),
        ),
      );
      final ime = EditorImeClient(state: state);
      addTearDown(() {
        ime.detach(clearComposing: false);
        state.dispose();
      });

      ime.syncFromState(show: false);
      ime.updateEditingValue(
        const TextEditingValue(
          text: ' \n',
          selection: TextSelection.collapsed(offset: 2),
        ),
      );

      expect(state.blocks.whereType<TextBlock>().map((b) => b.content.text), [
        'alpha ',
        'delta',
      ]);
      expect(
        state.selection,
        EditorSelection.collapsed(
          EditorPosition(blockId: state.blocks.last.id, offset: 0),
        ),
      );

      state.undo();
      expect(state.blocks, before);
    });

    test('P0-03③ + 修补#2: 跨段中文组字期间不发 setEditingState，外部 syncFromState 立即清空切片', () {
      final setStateCalls = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.textInput, (call) async {
            if (call.method == 'TextInput.setEditingState') {
              final args = call.arguments as Map<dynamic, dynamic>;
              setStateCalls.add(args['text'] as String);
            }
            return null;
          });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.textInput, null);
      });

      final state = EditorState.fromTexts(['alpha beta', 'gamma delta']);
      state.updateSelection(
        EditorSelection(
          base: EditorPosition(blockId: state.blocks.first.id, offset: 6),
          extent: EditorPosition(blockId: state.blocks.last.id, offset: 6),
        ),
      );
      final ime = EditorImeClient(state: state);
      addTearDown(() {
        ime.detach(clearComposing: false);
        state.dispose();
      });

      ime.syncFromState(show: false);
      setStateCalls.clear();

      // 第 1 步组字：不应强推 setEditingState 打断 IME。
      ime.updateEditingValue(
        const TextEditingValue(
          text: ' n',
          selection: TextSelection.collapsed(offset: 2),
          composing: TextRange(start: 1, end: 2),
        ),
      );
      expect(setStateCalls, isEmpty);
      expect(
        (state.blocks.single as TextBlock).content.text,
        'alpha ndelta',
      );
      expect(state.composing, const TextRange(start: 6, end: 7));

      // 修补#2：外部强制同步整段（例如撤回/点击/程序化变更）后，切片必须立刻清空。
      ime.syncFromState(show: false, force: true);
      expect(setStateCalls, [' alpha ndelta']);

      // 平台按完整段落继续输入不应再叠加旧 prefixLen 造成越界。
      ime.updateEditingValue(
        const TextEditingValue(
          text: ' alpha 你delta',
          selection: TextSelection.collapsed(offset: 8),
        ),
      );
      expect(
        (state.blocks.single as TextBlock).content.text,
        'alpha 你delta',
      );
      expect(state.hasComposing, isFalse);
    });

    test('P0-03③ 边界加固: Android 跨段组字切片期整窗清空仅清切片，保留未选中前后文', () {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      final state = EditorState.fromTexts(['alpha beta', 'gamma delta']);
      state.updateSelection(
        EditorSelection(
          base: EditorPosition(blockId: state.blocks.first.id, offset: 6),
          extent: EditorPosition(blockId: state.blocks.last.id, offset: 6),
        ),
      );
      final ime = EditorImeClient(state: state);
      addTearDown(() {
        ime.detach(clearComposing: false);
        state.dispose();
      });

      ime.syncFromState(show: false);
      ime.updateEditingValue(
        const TextEditingValue(
          text: ' ni',
          selection: TextSelection.collapsed(offset: 3),
          composing: TextRange(start: 1, end: 3),
        ),
      );
      expect(
        (state.blocks.single as TextBlock).content.text,
        'alpha nidelta',
      );
      expect(state.composing, const TextRange(start: 6, end: 8));

      // Android IME 触发整窗清空（含 pad 删成空串），只应清掉切片 "ni"，保留 "alpha " 与 "delta"
      ime.updateEditingValue(TextEditingValue.empty);

      final merged = state.blocks.single as TextBlock;
      expect(merged.content.text, 'alpha delta');
      expect(state.hasComposing, isFalse);
      expect(
        state.selection,
        EditorSelection.collapsed(EditorPosition(blockId: merged.id, offset: 6)),
      );
      expect(ime.currentTextEditingValue!.text, ' alpha delta');
    });

    test('P1-17: detach 与 connectionClosed 清理 composing 且 connectionClosed 不触发重连', () {
      final state = EditorState.fromTexts(['hello']);
      final blockId = state.blocks.first.id;
      state.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: blockId, offset: 5)),
      );
      final ime = EditorImeClient(state: state);
      addTearDown(() {
        ime.detach(clearComposing: false);
        state.dispose();
      });

      ime.syncFromState(show: false);
      ime.updateEditingValue(
        const TextEditingValue(
          text: ' helloni',
          selection: TextSelection.collapsed(offset: 8),
          composing: TextRange(start: 6, end: 8),
        ),
      );
      expect(state.hasComposing, isTrue);

      // 1. connectionClosed 清理 composing，且期间 isApplyingPlatformUpdate 为 true 防回环重连。
      var sawApplyingFlag = false;
      state.addListener(() {
        if (ime.isApplyingPlatformUpdate) sawApplyingFlag = true;
      });
      ime.connectionClosed();
      expect(state.hasComposing, isFalse);
      expect(ime.attached, isFalse);
      expect(sawApplyingFlag, isTrue);

      // 2. 重新组字后 detach() 清理 composing。
      ime.syncFromState(show: false);
      ime.updateEditingValue(
        const TextEditingValue(
          text: ' hellonihao',
          selection: TextSelection.collapsed(offset: 11),
          composing: TextRange(start: 6, end: 11),
        ),
      );
      expect(state.hasComposing, isTrue);
      ime.detach();
      expect(state.hasComposing, isFalse);
      expect(ime.attached, isFalse);
    });

    test('P1-19: 单段非折叠选区软键盘插入纯换行删除选区并拆段且一次撤销', () {
      final state = EditorState.fromTexts(['hello world']);
      final blockId = state.blocks.first.id;
      final before = state.blocks;
      state.updateSelection(
        EditorSelection(
          base: EditorPosition(blockId: blockId, offset: 5),
          extent: EditorPosition(blockId: blockId, offset: 11),
        ),
      );
      final ime = EditorImeClient(state: state);
      addTearDown(() {
        ime.detach(clearComposing: false);
        state.dispose();
      });

      ime.syncFromState(show: false);
      // 软键盘将选中的 " world" 替换为 "\n"
      ime.updateEditingValue(
        const TextEditingValue(
          text: ' hello\n',
          selection: TextSelection.collapsed(offset: 7),
        ),
      );

      expect(state.blocks.whereType<TextBlock>().map((b) => b.content.text), [
        'hello',
        '',
      ]);
      expect(
        state.selection,
        EditorSelection.collapsed(
          EditorPosition(blockId: state.blocks.last.id, offset: 0),
        ),
      );

      state.undo();
      expect(state.blocks, before);
    });

    test('P3-01③: 混合插入含 \\n 与幻造 \\uFFFC 时同步左移修正 composing 不越界', () {
      final state = EditorState.fromTexts(['ab']);
      final blockId = state.blocks.first.id;
      state.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: blockId, offset: 1)),
      );
      final ime = EditorImeClient(state: state);
      addTearDown(() {
        ime.detach(clearComposing: false);
        state.dispose();
      });

      ime.syncFromState(show: false);
      // 在 'a' 和 'b' 之间插入 '\n' + 'ni' + '\uFFFC'，composing 覆盖插入区间
      ime.updateEditingValue(
        const TextEditingValue(
          text: ' a\nni\uFFFCb',
          selection: TextSelection.collapsed(offset: 6),
          composing: TextRange(start: 2, end: 6),
        ),
      );

      final text = (state.blocks.single as TextBlock).content.text;
      expect(text, 'anib');
      // 剥除 '\n' 与 '\uFFFC' 后 composing 从 [1, 5) 精确收窄至 [1, 3)
      expect(state.composing, const TextRange(start: 1, end: 3));
      expect(
        state.selection,
        EditorSelection.collapsed(EditorPosition(blockId: blockId, offset: 3)),
      );

      // composing 仅包裹被剥除字符时坍缩归空，不产非法范围。
      ime.syncFromState(show: false, force: true);
      ime.updateEditingValue(
        const TextEditingValue(
          text: ' ani\uFFFCb',
          selection: TextSelection.collapsed(offset: 5),
          composing: TextRange(start: 4, end: 5),
        ),
      );
      expect(state.hasComposing, isFalse);
    });
  });
}
