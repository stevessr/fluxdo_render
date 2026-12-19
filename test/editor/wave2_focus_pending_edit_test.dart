import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/editor.dart';
import 'package:fluxdo_render/fluxdo_render.dart';
import 'package:fluxdo_render/src/editor/widget/editor_pending_edit_target.dart';
import 'package:material_ui/material_ui.dart';

/// 记录流经 TextInput 通道的文本同步调用，区分主编辑器（带 pad 空格前缀）与子 TextField。
class _TextInputSpy {
  final List<String> setEditingTexts = [];
  int setClientCount = 0;

  void install(WidgetTester tester) {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.textInput,
      (call) async {
        if (call.method == 'TextInput.setClient') {
          setClientCount++;
        } else if (call.method == 'TextInput.setEditingState') {
          final args = call.arguments as Map<dynamic, dynamic>;
          setEditingTexts.add(args['text'] as String);
        }
        return null;
      },
    );
  }

  void uninstall(WidgetTester tester) {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.textInput,
      null,
    );
  }

  void clear() {
    setClientCount = 0;
    setEditingTexts.clear();
  }
}

Future<void> _threeFingerSwipeLeft(WidgetTester tester, Offset center) async {
  final starts = <Offset>[
    center + const Offset(-40, 0),
    center,
    center + const Offset(40, 0),
  ];
  final gestures = <TestGesture>[];
  for (final s in starts) {
    gestures.add(await tester.startGesture(s, kind: PointerDeviceKind.touch));
    await tester.pump();
  }
  const steps = 4;
  for (var step = 1; step <= steps; step++) {
    final t = step / steps;
    for (var i = 0; i < 3; i++) {
      await gestures[i].moveTo(starts[i] + Offset(-80 * t, 0));
    }
    await tester.pump();
  }
  for (final g in gestures) {
    await g.up();
  }
  await tester.pump();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('E6 (P1-18): 焦点主权与子框 IME 连接隔离', () {
    testWidgets('1. _onPanEnd: 焦点在子输入框时，未聚焦主编辑区短拖不抢占子框 IME', (tester) async {
      final spy = _TextInputSpy()..install(tester);
      addTearDown(() => spy.uninstall(tester));

      final editorFocus = FocusNode(debugLabel: 'main-editor');
      final childFocus = FocusNode(debugLabel: 'child-field');
      final childController = TextEditingController(text: 'child');
      final state = EditorState.fromTexts(['hello world']);
      state.updateSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: state.blocks.first.id, offset: 5),
        ),
      );
      addTearDown(() {
        editorFocus.dispose();
        childFocus.dispose();
        childController.dispose();
        state.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                TextField(focusNode: childFocus, controller: childController),
                Expanded(
                  child: FluxdoEditor(state: state, focusNode: editorFocus),
                ),
              ],
            ),
          ),
        ),
      );

      childFocus.requestFocus();
      await tester.pump();
      expect(childFocus.hasPrimaryFocus, isTrue);
      expect(editorFocus.hasPrimaryFocus, isFalse);

      spy.clear();
      // 未聚焦主编辑区上单指横拖（_onPanStart 早退，_dragBase == null -> _onPanEnd）
      final editorCenter = tester.getCenter(find.byType(FluxdoEditor));
      final g = await tester.startGesture(
        editorCenter,
        kind: PointerDeviceKind.touch,
      );
      await g.moveBy(const Offset(40, 0));
      await tester.pump();
      await g.up();
      await tester.pump();

      expect(childFocus.hasPrimaryFocus, isTrue);
      expect(spy.setClientCount, 0);
      expect(spy.setEditingTexts, isEmpty);
    });

    testWidgets('2. _onThreeFingerGesture: 子框持焦或 composing 态不触发主文档撤销，主框正常聚焦可撤销', (
      tester,
    ) async {
      final spy = _TextInputSpy()..install(tester);
      addTearDown(() => spy.uninstall(tester));

      final editorFocus = FocusNode(debugLabel: 'main-editor');
      final codeNode = const CodeBlockNode(
        id: 'code_1',
        code: 'print(1)',
        language: 'dart',
      );
      final state = EditorState(
        blocks: [
          TextBlock(id: 'p1', content: EditableTextContent(text: 'alpha')),
          IslandBlock(id: 'isl_code', node: codeNode),
        ],
      );
      state.updateSelection(
        EditorSelection.collapsed(
          const EditorPosition(blockId: 'p1', offset: 5),
        ),
      );
      state.sealHistory();
      state.insertText(' beta');
      state.sealHistory();
      expect((state.blocks.first as TextBlock).content.text, 'alpha beta');
      addTearDown(() {
        editorFocus.dispose();
        state.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: FluxdoEditor(
              state: state,
              focusNode: editorFocus,
              onCodeBlockEdited: (block, code, lang) {},
            ),
          ),
        ),
      );

      // 进入代码块子编辑器编辑态（此时主 editorFocus.hasFocus==true 但 hasPrimaryFocus==false）
      await tester.tap(find.byType(EditorCodeBlock));
      await tester.pump();
      expect(editorFocus.hasFocus, isTrue);
      expect(editorFocus.hasPrimaryFocus, isFalse);

      spy.clear();
      await _threeFingerSwipeLeft(
        tester,
        tester.getCenter(find.byType(FluxdoEditor)),
      );
      // 子框持焦时三指左滑绝不撤销主文档，也不抢子框 IME
      expect((state.blocks.first as TextBlock).content.text, 'alpha beta');
      expect(spy.setEditingTexts.where((t) => t.startsWith(' alpha')), isEmpty);

      // 切回主编辑器并处于 CJK composing 态：三指左滑同样忽略
      editorFocus.requestFocus();
      await tester.pump();
      expect(editorFocus.hasPrimaryFocus, isTrue);
      state.updateComposing(const TextRange(start: 6, end: 10));
      await tester.pump();
      await _threeFingerSwipeLeft(
        tester,
        tester.getCenter(find.byType(FluxdoEditor)),
      );
      expect((state.blocks.first as TextBlock).content.text, 'alpha beta');

      // 清除 composing 后，主编辑器持 primaryFocus 三指左滑正常撤销
      state.updateComposing(TextRange.empty);
      await tester.pump();
      await _threeFingerSwipeLeft(
        tester,
        tester.getCenter(find.byType(FluxdoEditor)),
      );
      expect((state.blocks.first as TextBlock).content.text, 'alpha');
    });

    testWidgets('3. FluxdoEditorContentActions: 子框持焦时调用 undo/redo/move/clear 不抢 IME', (
      tester,
    ) async {
      final spy = _TextInputSpy()..install(tester);
      addTearDown(() => spy.uninstall(tester));

      final editorFocus = FocusNode(debugLabel: 'main-editor');
      final childFocus = FocusNode(debugLabel: 'child-field');
      final childController = TextEditingController(text: 'child');
      final actions = FluxdoEditorContentActions();
      final state = EditorState.fromTexts(['first line', 'second line']);
      state.updateSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: state.blocks.first.id, offset: 5),
        ),
      );
      state.sealHistory();
      state.insertText('!');
      state.sealHistory();
      addTearDown(() {
        editorFocus.dispose();
        childFocus.dispose();
        childController.dispose();
        state.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                TextField(focusNode: childFocus, controller: childController),
                Expanded(
                  child: FluxdoEditor(
                    state: state,
                    focusNode: editorFocus,
                    contentActions: actions,
                  ),
                ),
              ],
            ),
          ),
        ),
      );

      childFocus.requestFocus();
      await tester.pump();
      expect(childFocus.hasPrimaryFocus, isTrue);
      spy.clear();

      actions.moveHorizontal(1, extend: false);
      actions.moveVertical(1, extend: false);
      actions.undo();
      actions.redo();
      actions.clearObjectSelection();
      await tester.pump();

      expect(childFocus.hasPrimaryFocus, isTrue);
      expect(spy.setClientCount, 0);
      expect(spy.setEditingTexts, isEmpty);
    });

    testWidgets('4. 异步粘贴回调完成时若焦点已切入子框，绝不抢占子框 IME', (tester) async {
      final spy = _TextInputSpy()..install(tester);
      addTearDown(() => spy.uninstall(tester));

      final editorFocus = FocusNode(debugLabel: 'main-editor');
      final childFocus = FocusNode(debugLabel: 'child-field');
      final childController = TextEditingController(text: 'child');
      final actions = FluxdoEditorContentActions();
      final pasteCompleter = Completer<List<EditorBlock>?>();
      final state = EditorState.fromTexts(['hello']);
      state.updateSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: state.blocks.first.id, offset: 5),
        ),
      );
      addTearDown(() {
        editorFocus.dispose();
        childFocus.dispose();
        childController.dispose();
        state.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                TextField(focusNode: childFocus, controller: childController),
                Expanded(
                  child: FluxdoEditor(
                    state: state,
                    focusNode: editorFocus,
                    contentActions: actions,
                    richPasteImporter: () => pasteCompleter.future,
                  ),
                ),
              ],
            ),
          ),
        ),
      );

      editorFocus.requestFocus();
      await tester.pump();
      expect(editorFocus.hasPrimaryFocus, isTrue);

      // 启动异步粘贴，随后在完成前将焦点切到子输入框
      actions.paste();
      childFocus.requestFocus();
      await tester.pump();
      expect(childFocus.hasPrimaryFocus, isTrue);
      spy.clear();

      pasteCompleter.complete([
        TextBlock(id: 'p_pasted', content: EditableTextContent(text: ' world')),
      ]);
      await tester.pump();

      expect(childFocus.hasPrimaryFocus, isTrue);
      expect(spy.setClientCount, 0);
      expect(spy.setEditingTexts, isEmpty);
    });

    testWidgets('5. EditorIsland.onInsertParagraph: 点击加段把手主动请求焦点并接入 IME', (
      tester,
    ) async {
      final spy = _TextInputSpy()..install(tester);
      addTearDown(() => spy.uninstall(tester));

      final editorFocus = FocusNode(debugLabel: 'main-editor');
      final otherFocus = FocusNode(debugLabel: 'other-field');
      final state = EditorState(
        blocks: const [
          IslandBlock(
            id: 'isl_hr',
            node: HorizontalRuleNode(id: 'hr_1'),
          ),
        ],
      );
      // 选中孤岛以展示上下加段把手，但焦点初始放在外部控件
      state.updateSelection(
        const EditorSelection(
          base: EditorPosition(blockId: 'isl_hr', offset: 0),
          extent: EditorPosition(blockId: 'isl_hr', offset: 1),
        ),
      );
      addTearDown(() {
        editorFocus.dispose();
        otherFocus.dispose();
        state.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                Focus(focusNode: otherFocus, child: const SizedBox(height: 20)),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.only(top: 24),
                    child: FluxdoEditor(
                      state: state,
                      focusNode: editorFocus,
                      objectToolbarManaged: false,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      );

      otherFocus.requestFocus();
      await tester.pump();
      expect(editorFocus.hasPrimaryFocus, isFalse);
      spy.clear();

      final insertAfter = find.byKey(const ValueKey('island-insert-after'));
      expect(insertAfter, findsOneWidget);
      await tester.tap(insertAfter);
      await tester.pump();

      expect(editorFocus.hasPrimaryFocus, isTrue);
      expect(state.blocks.length, 2);
      expect(state.blocks.last, isA<TextBlock>());
      expect(spy.setClientCount, greaterThan(0));
    });
  });

  group('E12: FluxdoEditorContentActions 内联待提交落盘接线', () {
    testWidgets('无活跃内联编辑态时返回 false 且安全无副作用', (tester) async {
      final actions = FluxdoEditorContentActions();
      final state = EditorState.fromTexts(['plain text']);
      addTearDown(state.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: FluxdoEditor(state: state, contentActions: actions),
          ),
        ),
      );

      expect(actions.hasActivePendingInlineEdit, isFalse);
      expect(actions.commitPendingInlineEdits(), isFalse);
      expect(await actions.commitPendingInlineEditsAsync(), isFalse);
    });

    testWidgets('活跃 EditorPendingEditTarget: 同步/异步落盘与 Undo/Redo/硬件撤销前置落盘', (
      tester,
    ) async {
      final focus = FocusNode(debugLabel: 'main-editor');
      final actions = FluxdoEditorContentActions();
      final events = <String>[];
      final targetController = _FakePendingTargetController(events: events);
      final state = EditorState(
        blocks: [
          TextBlock(id: 'p1', content: EditableTextContent(text: 'hello')),
          const IslandBlock(
            id: 'isl_pending',
            node: HorizontalRuleNode(id: 'hr_pending'),
          ),
        ],
      );
      state.updateSelection(
        EditorSelection.collapsed(
          const EditorPosition(blockId: 'p1', offset: 5),
        ),
      );
      state.sealHistory();
      state.insertText(' world');
      state.sealHistory();
      addTearDown(() {
        focus.dispose();
        state.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: FluxdoEditor(
              state: state,
              focusNode: focus,
              contentActions: actions,
              nodeFactory: _FakePendingNodeFactory(targetController),
            ),
          ),
        ),
      );

      // 1. 活跃编辑态判定与同步落盘
      targetController.editing = true;
      expect(actions.hasActivePendingInlineEdit, isTrue);
      expect(actions.commitPendingInlineEdits(), isTrue);
      expect(events, ['sync-commit']);
      expect(actions.hasActivePendingInlineEdit, isFalse);

      // 2. 异步落盘（模拟表格等需 await 回写的组件）
      events.clear();
      targetController.editing = true;
      final asyncCompleter = Completer<void>();
      targetController.asyncGate = asyncCompleter.future;
      final commitFuture = actions.commitPendingInlineEditsAsync();
      await tester.pump();
      expect(events, ['async-start']);
      asyncCompleter.complete();
      expect(await commitFuture, isTrue);
      expect(events, ['async-start', 'async-commit']);
      expect(actions.hasActivePendingInlineEdit, isFalse);

      // 3. ContentActions.undo / redo 前置自动落盘
      events.clear();
      targetController.editing = true;
      actions.undo();
      expect(events, ['sync-commit']);
      expect((state.blocks.first as TextBlock).content.text, 'hello');

      events.clear();
      targetController.editing = true;
      actions.redo();
      expect(events, ['sync-commit']);
      expect((state.blocks.first as TextBlock).content.text, 'hello world');

      // 4. 硬件快捷键 Ctrl+Z 前置自动落盘
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      focus.requestFocus();
      await tester.pump();
      events.clear();
      targetController.editing = true;
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(events, ['sync-commit']);
      expect((state.blocks.first as TextBlock).content.text, 'hello');
    });

    testWidgets('父级 deactivate 期间触发 commitPendingInlineEdits 写回 state 不触发 build 期 setState 崩溃', (
      tester,
    ) async {
      final actions = FluxdoEditorContentActions();
      final events = <String>[];
      final targetController = _FakePendingTargetController(events: events);
      final state = EditorState(
        blocks: const [
          IslandBlock(
            id: 'isl_pending',
            node: HorizontalRuleNode(id: 'hr_pending'),
          ),
        ],
      );
      addTearDown(state.dispose);

      targetController.onSyncCommit = () {
        state.updateIslandNode(
          'isl_pending',
          const CodeBlockNode(id: 'committed', code: 'saved', language: 'dart'),
        );
      };

      var mountedHost = true;
      late StateSetter rebuild;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                rebuild = setState;
                if (!mountedHost) return const SizedBox.shrink();
                return _DeactivateCommitHost(
                  onDeactivate: () => actions.commitPendingInlineEdits(),
                  child: FluxdoEditor(
                    state: state,
                    contentActions: actions,
                    nodeFactory: _FakePendingNodeFactory(targetController),
                  ),
                );
              },
            ),
          ),
        ),
      );

      targetController.editing = true;
      expect(actions.hasActivePendingInlineEdit, isTrue);

      // 卸载宿主，触发父级 deactivate -> commitPendingInlineEdits -> updateIslandNode -> _onStateChanged
      rebuild(() => mountedHost = false);
      await tester.pump();

      expect(tester.takeException(), isNull);
      expect(events, ['sync-commit']);
      final saved =
          (state.blockById('isl_pending')! as IslandBlock).node
              as CodeBlockNode;
      expect(saved.code, 'saved');
    });
  });
}

class _DeactivateCommitHost extends StatefulWidget {
  const _DeactivateCommitHost({
    required this.onDeactivate,
    required this.child,
  });

  final VoidCallback onDeactivate;
  final Widget child;

  @override
  State<_DeactivateCommitHost> createState() => _DeactivateCommitHostState();
}

class _DeactivateCommitHostState extends State<_DeactivateCommitHost> {
  @override
  void deactivate() {
    widget.onDeactivate();
    super.deactivate();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

class _FakePendingTargetController {
  _FakePendingTargetController({required this.events});

  final List<String> events;
  bool editing = false;
  Future<void>? asyncGate;
  VoidCallback? onSyncCommit;
}

class _FakePendingNodeFactory extends NodeFactory {
  _FakePendingNodeFactory(this.controller);

  final _FakePendingTargetController controller;

  @override
  Widget build(
    BuildContext context,
    BlockNode node, {
    bool trimTop = false,
    bool trimBottom = false,
  }) {
    if (node is HorizontalRuleNode) {
      return _FakePendingEditWidget(controller: controller);
    }
    return super.build(context, node, trimTop: trimTop, trimBottom: trimBottom);
  }
}

class _FakePendingEditWidget extends StatefulWidget {
  const _FakePendingEditWidget({required this.controller});

  final _FakePendingTargetController controller;

  @override
  State<_FakePendingEditWidget> createState() => _FakePendingEditWidgetState();
}

class _FakePendingEditWidgetState extends State<_FakePendingEditWidget>
    with EditorPendingEditTarget {
  @override
  bool get isEditingPendingInline => widget.controller.editing;

  @override
  bool commitPendingInlineEdit() {
    if (!widget.controller.editing) return false;
    widget.controller.editing = false;
    widget.controller.events.add('sync-commit');
    widget.controller.onSyncCommit?.call();
    return true;
  }

  @override
  Future<bool> commitPendingInlineEditAsync() async {
    if (!widget.controller.editing) return false;
    widget.controller.events.add('async-start');
    final gate = widget.controller.asyncGate;
    widget.controller.asyncGate = null;
    if (gate != null) await gate;
    widget.controller.editing = false;
    widget.controller.events.add('async-commit');
    return true;
  }

  @override
  Widget build(BuildContext context) => const SizedBox(height: 32);
}
