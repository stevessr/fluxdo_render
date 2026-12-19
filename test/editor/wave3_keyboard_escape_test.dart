import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/editor.dart';
import 'package:fluxdo_render/fluxdo_render.dart';
import 'package:fluxdo_render/src/editor/input/editor_key_handler.dart';
import 'package:fluxdo_render/src/editor/widget/editor_container_shell.dart';
import 'package:fluxdo_render/src/editor/widget/editor_pending_edit_target.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    debugResetModifierState();
  });

  group('E8 (P1-20): 左右 Shift 分键追踪、非 Windows 豁免与生命周期重置', () {
    testWidgets(
      'Windows 下按住左 Shift 再按放右 Shift 仍保持扩选状态',
      variant: TargetPlatformVariant.only(TargetPlatform.windows),
      (tester) async {
        final focus = FocusNode(debugLabel: 'win-shift');
      final state = EditorState.fromTexts(['hello world']);
      state.updateSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: state.blocks.first.id, offset: 5),
        ),
      );
      addTearDown(() {
        focus.dispose();
        state.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: FluxdoEditor(state: state, focusNode: focus),
          ),
        ),
      );
      focus.requestFocus();
      await tester.pump();

      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftRight);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftRight);
      expect(shiftModifierHeld(), isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump();
      expect(state.selection!.isCollapsed, isFalse);
      expect(state.selection!.base.offset, 5);
      expect(state.selection!.extent.offset, 4);

      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      expect(shiftModifierHeld(), isFalse);
    });

    testWidgets(
      'macOS 不受 Windows 本地 Shift 合取门误杀，正常 Shift+方向键扩选',
      variant: TargetPlatformVariant.only(TargetPlatform.macOS),
      (tester) async {
        final focus = FocusNode(debugLabel: 'mac-shift');
      final state = EditorState.fromTexts(['hello world']);
      state.updateSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: state.blocks.first.id, offset: 5),
        ),
      );
      addTearDown(() {
        focus.dispose();
        state.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: FluxdoEditor(state: state, focusNode: focus),
          ),
        ),
      );
      focus.requestFocus();
      await tester.pump();

      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      // 模拟本地跟踪尚未观测到该次按下（如焦点切入前已按住 Shift）
      debugResetModifierState();
      expect(shiftModifierHeld(), isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump();
      expect(state.selection!.isCollapsed, isFalse);
      expect(state.selection!.extent.offset, 4);

      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    });

    testWidgets(
      '切后台后自动重置本地修饰键跟踪状态',
      variant: TargetPlatformVariant.only(TargetPlatform.windows),
      (tester) async {
        final focus = FocusNode(debugLabel: 'bg-reset');
      final state = EditorState.fromTexts(['hello']);
      addTearDown(() {
        focus.dispose();
        state.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: FluxdoEditor(state: state, focusNode: focus),
          ),
        ),
      );
      focus.requestFocus();
      await tester.pump();

      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      expect(shiftModifierHeld(), isTrue);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      expect(shiftModifierHeld(), isFalse);

      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
    });
  });

  group('E8 (P2-06①~⑤ & Discourse 快捷键): 硬件键盘导航、删词、互斥与智能格式', () {
    test('P2-06①: 跨段选区按可打印字符不提前 deleteSelection，直接交还 IME 原子替换', () {
      final state = EditorState.fromTexts(['first para', 'second para']);
      state.updateSelection(
        EditorSelection(
          base: EditorPosition(blockId: state.blocks.first.id, offset: 3),
          extent: EditorPosition(blockId: state.blocks.last.id, offset: 4),
        ),
      );
      addTearDown(state.dispose);

      final result = handleEditorKeyEvent(
        state,
        const KeyDownEvent(
          physicalKey: PhysicalKeyboardKey.keyA,
          logicalKey: LogicalKeyboardKey.keyA,
          character: 'a',
          timeStamp: Duration.zero,
        ),
        onEdited: () {},
      );

      expect(result, KeyEventResult.skipRemainingHandlers);
      expect(state.blocks.length, 2);
      expect(state.selection!.isSingleBlock, isFalse);
    });

    testWidgets(
      'P2-06②③: Windows Home/End 视觉行首尾、Ctrl+Home/End 文首尾、Ctrl+←/→ 词移动、Ctrl+Backspace 删词、Ctrl+Y 重做',
      variant: TargetPlatformVariant.only(TargetPlatform.windows),
      (tester) async {
        final focus = FocusNode(debugLabel: 'win-nav');
      final state = EditorState.fromTexts(['hello world', 'foo bar baz']);
      final secondId = state.blocks.last.id;
      state.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: secondId, offset: 5)),
      );
      addTearDown(() {
        focus.dispose();
        state.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: FluxdoEditor(state: state, focusNode: focus),
          ),
        ),
      );
      focus.requestFocus();
      await tester.pump();

      // Home -> 当前行首（仍在第 2 段 offset 0，而非第 1 段）
      await tester.sendKeyEvent(LogicalKeyboardKey.home);
      await tester.pump();
      expect(state.selection!.extent, EditorPosition(blockId: secondId, offset: 0));

      // End -> 当前行尾
      await tester.sendKeyEvent(LogicalKeyboardKey.end);
      await tester.pump();
      expect(state.selection!.extent, EditorPosition(blockId: secondId, offset: 11));

      // Ctrl+Home -> 文首
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.home);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(
        state.selection!.extent,
        EditorPosition(blockId: state.blocks.first.id, offset: 0),
      );

      // Ctrl+→ 按词右移
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(state.selection!.extent.offset, 5);

      // Ctrl+End -> 文尾，随后 Ctrl+Backspace 删最后一词 "baz"
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.end);
      await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect((state.blocks.last as TextBlock).content.text, 'foo bar ');

      // Ctrl+Z 撤销 -> Ctrl+Y 重做
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect((state.blocks.last as TextBlock).content.text, 'foo bar baz');

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyY);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect((state.blocks.last as TextBlock).content.text, 'foo bar ');
    });

    testWidgets(
      'P2-06②③: macOS Home/End 跳文首尾、Cmd+←/→ 视觉行首尾、Option+←/→ 词移动、Cmd+Backspace 删至行首',
      variant: TargetPlatformVariant.only(TargetPlatform.macOS),
      (tester) async {
        final focus = FocusNode(debugLabel: 'mac-nav');
      final state = EditorState.fromTexts(['first line', 'second line']);
      final secondId = state.blocks.last.id;
      state.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: secondId, offset: 6)),
      );
      addTearDown(() {
        focus.dispose();
        state.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: FluxdoEditor(state: state, focusNode: focus),
          ),
        ),
      );
      focus.requestFocus();
      await tester.pump();

      // macOS Home -> 文首（第 1 段 offset 0）
      await tester.sendKeyEvent(LogicalKeyboardKey.home);
      await tester.pump();
      expect(
        state.selection!.extent,
        EditorPosition(blockId: state.blocks.first.id, offset: 0),
      );

      // macOS End -> 文尾（第 2 段末尾）
      await tester.sendKeyEvent(LogicalKeyboardKey.end);
      await tester.pump();
      expect(
        state.selection!.extent,
        EditorPosition(blockId: secondId, offset: 11),
      );

      // Cmd+← -> 当前视觉行首（仍在第 2 段 offset 0）
      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await tester.pump();
      expect(state.selection!.extent, EditorPosition(blockId: secondId, offset: 0));

      // Option+→ 按词右移到 "second" 尾
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await tester.pump();
      expect(state.selection!.extent.offset, 6);

      // Cmd+Backspace 删至行首 -> 删掉 "second"
      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await tester.pump();
      expect((state.blocks.last as TextBlock).content.text, ' line');
    });

    testWidgets(
      'P2-06④ (Discourse 修订): 普通段落 Tab 不硬插 \\t，列表项正常缩进，Ctrl+Tab 放行',
      variant: TargetPlatformVariant.only(TargetPlatform.windows),
      (tester) async {
        final focus = FocusNode(debugLabel: 'tab-test');
      final state = EditorState.fromTexts(['plain paragraph']);
      final id = state.blocks.first.id;
      state.updateSelection(
        EditorSelection.collapsed(EditorPosition(blockId: id, offset: 5)),
      );
      addTearDown(() {
        focus.dispose();
        state.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: FluxdoEditor(state: state, focusNode: focus),
          ),
        ),
      );
      focus.requestFocus();
      await tester.pump();

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect((state.blocks.first as TextBlock).content.text, 'plain paragraph');
      expect(focus.hasPrimaryFocus, isTrue);

      // Ctrl+Tab 不被编辑器吞掉（返回 ignored）
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      final ctrlTabResult = handleEditorKeyEvent(
        state,
        const KeyDownEvent(
          physicalKey: PhysicalKeyboardKey.tab,
          logicalKey: LogicalKeyboardKey.tab,
          timeStamp: Duration.zero,
        ),
        onEdited: () {},
      );
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      expect(ctrlTabResult, KeyEventResult.ignored);
    });

    testWidgets(
      'P2-06⑤ + Discourse 快捷键: 修饰键互斥、Cmd/Ctrl+U/Shift+V/Shift+_/Ctrl+M/Alt+0..6/智能 E',
      variant: TargetPlatformVariant.only(TargetPlatform.windows),
      (tester) async {
        final focus = FocusNode(debugLabel: 'shortcuts-test');
      final state = EditorState.fromTexts(['hello world']);
      final id = state.blocks.first.id;
      state.updateSelection(
        EditorSelection(
          base: EditorPosition(blockId: id, offset: 0),
          extent: EditorPosition(blockId: id, offset: 5),
        ),
      );
      var pastedPlain = 0;
      var toggledMode = 0;
      final importedMarkdowns = <String>[];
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
              onPastePlainText: () async {
                pastedPlain++;
              },
              onToggleEditorMode: () {
                toggledMode++;
              },
              markdownImporter: (md) async {
                importedMarkdowns.add(md);
                return [
                  const IslandBlock(
                    id: 'isl_imported',
                    node: HorizontalRuleNode(id: 'hr_imported'),
                  ),
                ];
              },
            ),
          ),
        ),
      );
      focus.requestFocus();
      await tester.pump();

      // 1. 修饰键互斥：Ctrl+Shift+B 不得触发粗体
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect((state.blocks.first as TextBlock).content.marks, isEmpty);

      // 2. Ctrl+U 切换下划线
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyU);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(
        (state.blocks.first as TextBlock).content.marks.any(
          (m) => m.kind == MarkKind.underline,
        ),
        isTrue,
      );

      // 3. Ctrl+Shift+V 触发纯文本粘贴回调
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(pastedPlain, 1);

      // 4. Ctrl+M 切换富文本/源码
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyM);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(toggledMode, 1);

      // 5. Ctrl+Alt+5 保留 H5，Ctrl+Alt+0 清回正文
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.digit5);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect((state.blocks.first as TextBlock).headingLevel, 5);

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.digit0);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect((state.blocks.first as TextBlock).isParagraph, isTrue);

      // 6. Ctrl+E 行内选区 -> 切 inlineCode
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyE);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(
        (state.blocks.first as TextBlock).content.marks.any(
          (m) => m.kind == MarkKind.inlineCode,
        ),
        isTrue,
      );

      // 7. Ctrl+E 空普通段 -> 智能插入代码块围栏
      final firstLen = (state.blocks.first as TextBlock).content.text.length;
      state.updateSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: state.blocks.first.id, offset: firstLen),
        ),
      );
      state.insertNewline();
      final emptyBlock = state.blocks.whereType<TextBlock>().firstWhere(
        (b) => b.content.text.isEmpty,
      );
      state.updateSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: emptyBlock.id, offset: 0),
        ),
      );
      await tester.pump();

      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyE);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(importedMarkdowns, contains('```\n\n```'));

      // 8. Ctrl+Shift+_ -> 插入分隔线
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.minus);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(importedMarkdowns, contains('---'));
    });

    testWidgets(
      'Cmd/Ctrl+E 加固: 剥离选区 \\uFFFC 哨兵，且异步导入期间热换 state 不错插',
      variant: TargetPlatformVariant.only(TargetPlatform.windows),
      (tester) async {
        final focus = FocusNode(debugLabel: 'code-fence-guard');
        final oldState = EditorState(
          blocks: [
            TextBlock(
              id: 'p1',
              content: EditableTextContent(
                text: 'a\uFFFCb',
                atoms: {1: const EmojiRun(name: 'smile', url: '')},
              ),
            ),
            TextBlock(
              id: 'p2',
              content: EditableTextContent(text: 'line2'),
            ),
          ],
        );
        final newState = EditorState.fromTexts(['fresh state']);
        oldState.updateSelection(
          const EditorSelection(
            base: EditorPosition(blockId: 'p1', offset: 0),
            extent: EditorPosition(blockId: 'p2', offset: 5),
          ),
        );
        final completer = Completer<List<EditorBlock>?>();
        String? capturedMarkdown;
        addTearDown(() {
          focus.dispose();
          oldState.dispose();
          newState.dispose();
        });

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: FluxdoEditor(
                state: oldState,
                focusNode: focus,
                markdownImporter: (md) {
                  capturedMarkdown = md;
                  return completer.future;
                },
              ),
            ),
          ),
        );
        focus.requestFocus();
        await tester.pump();

        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyE);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();

        expect(capturedMarkdown, '```\nab\n\nline2\n```');
        expect(capturedMarkdown!.contains('\uFFFC'), isFalse);

        // 异步导入未完成前热换 state，完成时不得错插进 newState 或 oldState
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: FluxdoEditor(state: newState, focusNode: focus),
            ),
          ),
        );
        await tester.pump();

        completer.complete([
          const IslandBlock(
            id: 'isl_stale',
            node: HorizontalRuleNode(id: 'hr_stale'),
          ),
        ]);
        await tester.pump();

        expect((newState.blocks.single as TextBlock).content.text, 'fresh state');
        expect(
          oldState.blocks.whereType<IslandBlock>(),
          isEmpty,
        );
      },
    );
  });

  group('E8 (P1-21 修补#3): hasLocalEscapeTarget 精确判定，绝不误拦按钮焦点', () {
    testWidgets('上传卡片按钮持焦时 hasLocalEscapeTarget 为 false；内联编辑或对象选中时为 true', (
      tester,
    ) async {
      final editorFocus = FocusNode(debugLabel: 'main');
      final uploadBtnFocus = FocusNode(debugLabel: 'upload-cancel-btn');
      final actions = FluxdoEditorContentActions();
      final pendingController = _PendingFlagController();
      final state = EditorState(
        blocks: [
          TextBlock(id: 'p1', content: EditableTextContent(text: 'text')),
          const IslandBlock(
            id: 'isl_upload',
            node: ParagraphNode(id: 'transient_upload', inlines: []),
          ),
          const IslandBlock(
            id: 'isl_pending',
            node: HorizontalRuleNode(id: 'hr_pending'),
          ),
        ],
      );
      addTearDown(() {
        editorFocus.dispose();
        uploadBtnFocus.dispose();
        state.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: FluxdoEditor(
              state: state,
              focusNode: editorFocus,
              contentActions: actions,
              nodeFactory: _PendingFlagNodeFactory(pendingController),
              transientBlockBuilder: (context, block) {
                if (block.id != 'isl_upload') return null;
                return TextButton(
                  focusNode: uploadBtnFocus,
                  onPressed: () {},
                  child: const Text('取消上传'),
                );
              },
            ),
          ),
        ),
      );

      // 聚焦上传卡片内的普通按钮（此时 editorFocus.hasFocus==true 但 hasPrimaryFocus==false）
      uploadBtnFocus.requestFocus();
      await tester.pump();
      expect(editorFocus.hasFocus, isTrue);
      expect(editorFocus.hasPrimaryFocus, isFalse);
      // 修补#3：普通按钮聚焦绝不触发 hasLocalEscapeTarget！
      expect(actions.hasLocalEscapeTarget, isFalse);

      // 活跃内联编辑态 -> true
      pendingController.editing = true;
      expect(actions.hasLocalEscapeTarget, isTrue);
      pendingController.editing = false;
      expect(actions.hasLocalEscapeTarget, isFalse);

      // 显式选中对象 -> true，清空后回 false
      actions.selectObject(const EditorBlockTarget('isl_pending'));
      await tester.pump();
      expect(actions.hasLocalEscapeTarget, isTrue);
      actions.clearObjectSelection();
      await tester.pump();
      expect(actions.hasLocalEscapeTarget, isFalse);
    });
  });

  group('E13 (P1-34): FluxdoEditor.buildLevel 容器内嵌孤岛连续包裹不分裂', () {
    testWidgets('引用容器内夹带孤岛（分隔线/代码块）时只渲染单个 EditorContainerShell', (
      tester,
    ) async {
      final quote = QuoteFrame(groupId: 'q_group_1');
      final state = EditorState(
        blocks: [
          TextBlock(
            id: 'p_top',
            content: EditableTextContent(text: '引用上文'),
            containers: [quote],
          ),
          IslandBlock(
            id: 'isl_mid',
            node: const HorizontalRuleNode(id: 'hr_mid'),
            containers: [quote],
          ),
          TextBlock(
            id: 'p_bot',
            content: EditableTextContent(text: '引用下文'),
            containers: [quote],
          ),
        ],
      );
      addTearDown(state.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: FluxdoEditor(state: state)),
        ),
      );
      await tester.pump();

      // 同一 QuoteFrame 包裹上文 + 孤岛 + 下文，只应存在 1 个壳，绝不分裂成 2 个壳
      expect(find.byType(EditorContainerShell), findsOneWidget);
      expect(find.text('引用上文', findRichText: true), findsOneWidget);
      expect(find.text('引用下文', findRichText: true), findsOneWidget);
      expect(find.byType(EditorIsland), findsOneWidget);
    });
  });
}

class _PendingFlagController {
  bool editing = false;
}

class _PendingFlagNodeFactory extends NodeFactory {
  _PendingFlagNodeFactory(this.controller);

  final _PendingFlagController controller;

  @override
  Widget build(
    BuildContext context,
    BlockNode node, {
    bool trimTop = false,
    bool trimBottom = false,
  }) {
    if (node is HorizontalRuleNode) {
      return _PendingFlagWidget(controller: controller);
    }
    return super.build(context, node, trimTop: trimTop, trimBottom: trimBottom);
  }
}

class _PendingFlagWidget extends StatefulWidget {
  const _PendingFlagWidget({required this.controller});

  final _PendingFlagController controller;

  @override
  State<_PendingFlagWidget> createState() => _PendingFlagWidgetState();
}

class _PendingFlagWidgetState extends State<_PendingFlagWidget>
    with EditorPendingEditTarget {
  @override
  bool get isEditingPendingInline => widget.controller.editing;

  @override
  bool commitPendingInlineEdit() {
    if (!widget.controller.editing) return false;
    widget.controller.editing = false;
    return true;
  }

  @override
  Widget build(BuildContext context) => const SizedBox(height: 24);
}
