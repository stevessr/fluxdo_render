/// 第 4 批编辑器核心性能优化（P-P0-1 / P-P0-2 / P-P1-8 + L-P1-19 / L-P2-13）综合回归测试。
library;

import 'package:flutter/foundation.dart' show listEquals, mapEquals, setEquals;
import 'package:flutter/gestures.dart' show PointerDeviceKind, kLongPressTimeout;
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/editor.dart';
import 'package:fluxdo_render/fluxdo_render.dart'
    show
        CodeBlockNode,
        EmojiRun,
        HorizontalRuleNode,
        ImageRun,
        MentionRun,
        NodeFactory,
        SelectionScope;
import 'package:fluxdo_render/src/editor/model/inline_spin.dart'
    show
        debugFoldInlineMarksForExportCount,
        debugScanInlineSyntaxCount,
        foldInlineMarksForExport,
        scanInlineSyntax,
        spinInlineMarksWithCarets;
import 'package:fluxdo_render/src/editor/model/ir_active_block_buffer.dart'
    show IrActiveBlockBuffer;
import 'package:fluxdo_render/src/editor/widget/editable_paragraph.dart'
    show EditableParagraph, debugEditableParagraphFlattenCount;
import 'package:fluxdo_render/src/editor/widget/editor_viewport_lazy_item.dart'
    show
        debugViewportTopLevelEntriesBuildCount,
        effectiveViewportContentWidth,
        estimateTopLevelEntryHeight;
import 'package:fluxdo_render/src/selection/selection_geometry.dart'
    show SelectableBlockId;
import 'package:fluxdo_render/src/selection/selection_registry.dart'
    show SelectionController, SelectionRegistry;
import 'package:material_ui/material_ui.dart';

class _CountingNodeFactory extends NodeFactory {
  final Map<String, int> hrBuildCounts = {};

  @override
  Widget buildHorizontalRule(BuildContext context, HorizontalRuleNode node) {
    hrBuildCounts[node.id] = (hrBuildCounts[node.id] ?? 0) + 1;
    return super.buildHorizontalRule(context, node);
  }
}

class _RecordedBindingState {
  const _RecordedBindingState(this.blocks, this.lastIntent);

  final List<EditorBlock> blocks;
  final EditorStructureIntent? lastIntent;
}

class _RecordingIntentBinding
    implements EditorDocumentBinding, EditorDocumentIntentBinding {
  int prepareCalls = 0;
  int prepareWithIntentCalls = 0;
  bool rejectNext = false;
  final List<List<EditorBlock>> seenBlocks = [];
  final List<EditorStructureIntent?> seenIntents = [];

  @override
  Object prepare(Object? previousState, List<EditorBlock> normalizedBlocks) {
    prepareCalls++;
    if (rejectNext) {
      rejectNext = false;
      throw const EditorDocumentRejection('测试主动拒绝');
    }
    seenBlocks.add(normalizedBlocks);
    seenIntents.add(null);
    return _RecordedBindingState(normalizedBlocks, null);
  }

  @override
  Object prepareWithIntent(
    Object? previousState,
    List<EditorBlock> normalizedBlocks,
    EditorStructureIntent intent,
  ) {
    prepareWithIntentCalls++;
    if (rejectNext) {
      rejectNext = false;
      throw const EditorDocumentRejection('测试主动拒绝');
    }
    seenBlocks.add(normalizedBlocks);
    seenIntents.add(intent);
    return _RecordedBindingState(normalizedBlocks, intent);
  }
}

/// 不走缓存的基线全量折叠对照实现，用于逐块等价性校验。
List<EditorBlock> _referenceFoldBlocks(List<EditorBlock> blocks) {
  return List<EditorBlock>.unmodifiable([
    for (final block in blocks)
      if (block is TextBlock)
        () {
          final res = spinInlineMarksWithCarets(
            block.content,
            carets: const [],
            guardAtCaret: false,
            maxPasses: block.content.length + 1,
          );
          return identical(res.content, block.content)
              ? block
              : block.copyWith(content: res.content);
        }()
      else
        block,
  ]);
}

void _expectBlocksEqual(List<EditorBlock> actual, List<EditorBlock> expected) {
  expect(actual.length, expected.length);
  for (var i = 0; i < actual.length; i++) {
    final a = actual[i];
    final e = expected[i];
    expect(a.runtimeType, e.runtimeType, reason: 'block #$i 类型不匹配');
    expect(a.id, e.id, reason: 'block #$i id 不匹配');
    expect(listEquals(a.containers, e.containers), isTrue, reason: 'block #$i 容器栈不匹配');
    if (a is TextBlock && e is TextBlock) {
      expect(a.kind, e.kind, reason: 'block #$i kind 不匹配');
      expect(a.headingLevel, e.headingLevel, reason: 'block #$i headingLevel 不匹配');
      expect(a.ordered, e.ordered, reason: 'block #$i ordered 不匹配');
      expect(a.depth, e.depth, reason: 'block #$i depth 不匹配');
      expect(a.listStart, e.listStart, reason: 'block #$i listStart 不匹配');
      expect(a.listLoose, e.listLoose, reason: 'block #$i listLoose 不匹配');
      expect(a.content.text, e.content.text, reason: 'block #$i text 不匹配');
      expect(listEquals(a.content.marks, e.content.marks), isTrue, reason: 'block #$i marks 不匹配');
      expect(mapEquals(a.content.atoms, e.content.atoms), isTrue, reason: 'block #$i atoms 不匹配');
      expect(
        setEquals(a.content.softBreaks, e.content.softBreaks),
        isTrue,
        reason: 'block #$i softBreaks 不匹配',
      );
    } else {
      expect(a, e, reason: 'block #$i 不匹配');
    }
  }
}

void main() {
  // =========================================================================
  // P-P0-1: FluxdoEditor 块切片、transient 语义与视口顶层项缓存 + L-P1-19 / L-P2-13
  // =========================================================================

  group('P-P0-1 FluxdoEditor 块切片与 transientBlockBuilder', () {
    testWidgets('传入非空 transientBlockBuilder 时普通打字只重建脏段，不重建无关段也不整树重建', (
      tester,
    ) async {
      final state = EditorState(
        blocks: [
          TextBlock(id: 'p0', content: EditableTextContent(text: '第一段')),
          TextBlock(id: 'p1', content: EditableTextContent(text: '第二段')),
          TextBlock(id: 'p2', content: EditableTextContent(text: '第三段')),
          const IslandBlock(
            id: 'hr3',
            node: HorizontalRuleNode(id: 'hr3'),
          ),
          const IslandBlock(
            id: 'up4',
            node: HorizontalRuleNode(id: 'up4'),
          ),
        ],
      );
      addTearDown(state.dispose);

      final factory = _CountingNodeFactory();
      const uploadProgress = 30;
      Widget? transientBuilder(BuildContext context, EditorBlock block) {
        if (block.id == 'up4') {
          return Text('上传中 $uploadProgress%', key: const ValueKey('upload-card'));
        }
        return null;
      }

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: FluxdoEditor(
                state: state,
                nodeFactory: factory,
                transientBlockBuilder: transientBuilder,
                baseTextStyle: const TextStyle(fontSize: 16, height: 1.5),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      expect(find.text('上传中 30%'), findsOneWidget);
      expect(factory.hrBuildCounts['hr3'], 1);
      expect(factory.hrBuildCounts['up4'], isNull, reason: 'transient 块不得建正常岛体');

      final p1WidgetBefore = tester.widget<EditableParagraph>(
        find.byKey(const ValueKey('p1')),
      );
      final p2WidgetBefore = tester.widget<EditableParagraph>(
        find.byKey(const ValueKey('p2')),
      );

      // 定位光标到 p0 并打字。
      state.updateSelection(
        const EditorSelection.collapsed(EditorPosition(blockId: 'p0', offset: 3)),
      );
      await tester.pump();

      debugFluxdoEditorBuildCount = 0;
      debugViewportTopLevelEntriesBuildCount = 0;
      debugEditableParagraphFlattenCount = 0;
      final hr3BuildsBefore = factory.hrBuildCounts['hr3']!;

      state.insertText('A');
      await tester.pump();
      state.insertText('B');
      await tester.pump();

      expect(debugFluxdoEditorBuildCount, 0, reason: '普通打字不应回退整树 rebuild');
      expect(debugViewportTopLevelEntriesBuildCount, 0);
      expect(debugEditableParagraphFlattenCount, 2, reason: '两次打字仅脏段 p0 各 flatten 一次');
      expect(factory.hrBuildCounts['hr3'], hr3BuildsBefore, reason: '无关孤岛块不应重建');

      final p0WidgetAfter = tester.widget<EditableParagraph>(
        find.byKey(const ValueKey('p0')),
      );
      final p1WidgetAfter = tester.widget<EditableParagraph>(
        find.byKey(const ValueKey('p1')),
      );
      final p2WidgetAfter = tester.widget<EditableParagraph>(
        find.byKey(const ValueKey('p2')),
      );
      expect(p0WidgetAfter.block.content.text, '第一段AB');
      expect(identical(p1WidgetAfter, p1WidgetBefore), isTrue, reason: '无关段落 p1 应直接复用缓存 Widget');
      expect(identical(p2WidgetAfter, p2WidgetBefore), isTrue, reason: '无关段落 p2 应直接复用缓存 Widget');
    });

    testWidgets(
      '同一 transientBlockBuilder 在无 docRevision 变化时支持进度更新、失败重试、双向切换且不提前消费 autoEdit',
      (tester) async {
        final state = EditorState(
          blocks: [
            TextBlock(id: 'p0', content: EditableTextContent(text: '正文')),
            const IslandBlock(
              id: 'code1',
              node: CodeBlockNode(
                id: 'code1',
                code: 'print(1);',
                language: 'dart',
              ),
            ),
          ],
        );
        addTearDown(state.dispose);

        // 先对 code1 发起 autoEdit 请求；初始阶段 code1 命中 transient，绝不可提前消费。
        state.requestIslandEdit('code1');

        String? mode = 'uploading'; // uploading | failed | normal
        var progress = 20;
        var p0Transient = false;

        // 刻意保持同一个函数引用，模拟宿主稳定成员方法闭包读取外部状态。
        Widget? stableTransientBuilder(BuildContext context, EditorBlock block) {
          if (block.id == 'code1') {
            if (mode == 'uploading') {
              return Text('进度 $progress%', key: const ValueKey('code1-transient'));
            }
            if (mode == 'failed') {
              return const Text('上传失败，点击重试', key: ValueKey('code1-retry'));
            }
            return null;
          }
          if (block.id == 'p0' && p0Transient) {
            return const Text('p0 临时占位', key: ValueKey('p0-transient'));
          }
          return null;
        }

        late StateSetter rebuildParent;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: StatefulBuilder(
                  builder: (context, setState) {
                    rebuildParent = setState;
                    return FluxdoEditor(
                      state: state,
                      transientBlockBuilder: stableTransientBuilder,
                      onCodeBlockEdited: (_, _, _) {},
                      baseTextStyle: const TextStyle(fontSize: 16, height: 1.5),
                    );
                  },
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        final rev0 = state.docRevision;
        expect(find.text('进度 20%'), findsOneWidget);
        expect(find.byType(EditorCodeBlock), findsNothing, reason: '命中 transient 时不得预建正常岛体');

        // 1. 同一回调在无 docRevision 变化下更新上传进度。
        rebuildParent(() => progress = 85);
        await tester.pump();
        expect(state.docRevision, rev0);
        expect(find.text('进度 85%'), findsOneWidget);

        // 2. 切换为失败重试态。
        rebuildParent(() => mode = 'failed');
        await tester.pump();
        expect(state.docRevision, rev0);
        expect(find.text('上传失败，点击重试'), findsOneWidget);

        // 3. 普通块 p0 -> transient 切换（无 docRevision 变化）。
        rebuildParent(() => p0Transient = true);
        await tester.pump();
        expect(state.docRevision, rev0);
        expect(find.text('p0 临时占位'), findsOneWidget);

        // 4. transient -> 普通块 p0 切回（无 docRevision 变化）。
        rebuildParent(() => p0Transient = false);
        await tester.pump();
        expect(find.text('p0 临时占位'), findsNothing);
        expect(find.byKey(const ValueKey('p0')), findsOneWidget);

        // 5. 在 code1 仍处于 transient 时，对 p0 打字（走切片路径），仍不得提前消费 code1 的 autoEdit。
        state.updateSelection(
          const EditorSelection.collapsed(EditorPosition(blockId: 'p0', offset: 2)),
        );
        state.insertText('!');
        await tester.pump();
        expect(find.text('上传失败，点击重试'), findsOneWidget);
        expect(find.byType(EditorCodeBlock), findsNothing);

        // 6. code1 脱离 transient 切回正常代码块：此时才构建 EditorCodeBlock 并消费 autoEdit 进入编辑态。
        rebuildParent(() => mode = 'normal');
        await tester.pump();
        await tester.pump();
        expect(find.text('上传失败，点击重试'), findsNothing);
        expect(find.byType(EditorCodeBlock), findsOneWidget);
        expect(find.byType(TextField), findsWidgets, reason: '脱离 transient 后应消费保留的 autoEdit 自动进入编辑态');
      },
    );

    testWidgets('闭包读取 state.selection 的 transientBlockBuilder 在切片更新下实时切换且不重建无关普通块', (
      tester,
    ) async {
      final state = EditorState.fromTexts(const ['段落0', '段落1', '段落2']);
      addTearDown(state.dispose);

      Widget? selectionAwareTransient(BuildContext context, EditorBlock block) {
        if (block.id == 'e_1' && state.selection?.extent.blockId == 'e_1') {
          return const Text('选中态卡片', key: ValueKey('sel-card'));
        }
        return null;
      }

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: FluxdoEditor(
                state: state,
                transientBlockBuilder: selectionAwareTransient,
                baseTextStyle: const TextStyle(fontSize: 16, height: 1.5),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final p2Before = tester.widget<EditableParagraph>(
        find.byKey(const ValueKey('e_2')),
      );
      debugFluxdoEditorBuildCount = 0;

      // 光标切入 e_1：走切片路径命中 transient。
      state.updateSelection(
        const EditorSelection.collapsed(EditorPosition(blockId: 'e_1', offset: 1)),
      );
      await tester.pump();
      expect(debugFluxdoEditorBuildCount, 0);
      expect(find.text('选中态卡片'), findsOneWidget);
      expect(
        identical(
          tester.widget<EditableParagraph>(find.byKey(const ValueKey('e_2'))),
          p2Before,
        ),
        isTrue,
      );

      // 光标离开 e_1 到 e_0：走切片路径脱离 transient 恢复正常段落。
      state.updateSelection(
        const EditorSelection.collapsed(EditorPosition(blockId: 'e_0', offset: 1)),
      );
      await tester.pump();
      expect(debugFluxdoEditorBuildCount, 0);
      expect(find.text('选中态卡片'), findsNothing);
      expect(find.byKey(const ValueKey('e_1')), findsOneWidget);
      expect(
        identical(
          tester.widget<EditableParagraph>(find.byKey(const ValueKey('e_2'))),
          p2Before,
        ),
        isTrue,
      );
    });
  });

  group('P-P0-1 视口顶层项精确缓存与长文虚拟化边界', () {
    testWidgets('40/41 顶层项阈值、缓存命中、换同 revision 新 state、改宽、容器拆合重排与离屏编辑估高更新', (
      tester,
    ) async {
      // 1. 40 个顶层项：未超默认阈值 40，直通构建无占位符。
      final state40 = EditorState.fromTexts([
        for (var i = 0; i < 40; i++) '第$i段内容',
      ]);
      addTearDown(state40.dispose);

      var editorWidth = 400.0;
      var style = const TextStyle(fontSize: 16, height: 1.5);
      var currentState = state40;
      var dummyTick = 0;
      late StateSetter setHostState;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                setHostState = setState;
                return Center(
                  child: SizedBox(
                    width: editorWidth,
                    height: 300,
                    child: MediaQuery(
                      data: MediaQueryData(size: Size(editorWidth, 300)),
                      child: SingleChildScrollView(
                        child: FluxdoEditor(
                          state: currentState,
                          baseTextStyle: style,
                          emptyParagraphHint: 'tick-$dummyTick',
                        ),
                      ),
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byType(EditorViewportLazyItem), findsNothing);

      // 无关父级 rebuild：缓存键全部相同 -> buildViewportTopLevelEntries 0 次重算。
      debugViewportTopLevelEntriesBuildCount = 0;
      setHostState(() => dummyTick++);
      await tester.pump();
      expect(debugViewportTopLevelEntriesBuildCount, 0, reason: '相同快照与宽度/字号/行高应命中顶层项缓存');

      // 2. 41 个顶层项：超阈值启用虚拟化，末尾项在离屏占位。
      final state41 = EditorState.fromTexts([
        for (var i = 0; i < 41; i++)
          i == 40
              ? '末段长文本' * 30
              : '第$i段首行内容\n第$i段次行内容用于保证末段稳定离屏',
      ]);
      addTearDown(state41.dispose);
      state41.updateSelection(
        const EditorSelection.collapsed(EditorPosition(blockId: 'e_0', offset: 0)),
      );

      debugViewportTopLevelEntriesBuildCount = 0;
      setHostState(() => currentState = state41);
      await tester.pump();
      await tester.pump();
      expect(debugViewportTopLevelEntriesBuildCount, 1);
      expect(find.byType(EditorViewportLazyItem), findsNWidgets(41));
      final lastPlaceholderFinder = find.byKey(
        const ValueKey('lazy_placeholder_blk_e_40'),
      );
      expect(lastPlaceholderFinder, findsOneWidget);
      final heightAt400 = tester.widget<SizedBox>(lastPlaceholderFinder).height!;

      // 3. 改宽（400 -> 600，有效宽变化）：缓存失效并重算估高，长文本估高减小。
      debugViewportTopLevelEntriesBuildCount = 0;
      setHostState(() => editorWidth = 600.0);
      await tester.pump();
      expect(debugViewportTopLevelEntriesBuildCount, 1);
      final heightAt600 = tester.widget<SizedBox>(lastPlaceholderFinder).height!;
      expect(heightAt600, lessThan(heightAt400));

      // 有效宽下限钳制一致性验证：170 与 150 均钳制为 160.0。
      expect(effectiveViewportContentWidth(170), 160.0);
      expect(effectiveViewportContentWidth(150), 160.0);
      setHostState(() => editorWidth = 170.0);
      await tester.pump();
      debugViewportTopLevelEntriesBuildCount = 0;
      setHostState(() => editorWidth = 150.0);
      await tester.pump();
      expect(debugViewportTopLevelEntriesBuildCount, 0, reason: '相同有效宽度 160.0 应命中缓存');

      // 改字号与行高：缓存必失效。
      setHostState(() => editorWidth = 400.0);
      await tester.pump();
      debugViewportTopLevelEntriesBuildCount = 0;
      setHostState(() => style = const TextStyle(fontSize: 20, height: 1.5));
      await tester.pump();
      expect(debugViewportTopLevelEntriesBuildCount, 1);

      debugViewportTopLevelEntriesBuildCount = 0;
      setHostState(() => style = const TextStyle(fontSize: 20, height: 2.0));
      await tester.pump();
      expect(debugViewportTopLevelEntriesBuildCount, 1);

      // 4. 离屏且从未测量的块 e_40 被编辑（替换大量多行内容，选区保持在屏 e_0）：
      //    无需父级重建，块切片路径即刻刷新离屏占位估高；后续父级重建时因 state.blocks
      //    快照已换，顶层项缓存自然失效并重算。
      final beforeEditHeight =
          tester.widget<SizedBox>(lastPlaceholderFinder).height!;
      debugFluxdoEditorBuildCount = 0;
      state41.replaceBlockRange(
        40,
        40,
        [
          TextBlock(
            id: 'e_40',
            content: EditableTextContent(
              text: List.filled(18, '新增离屏多行内容用于拉高估算高度').join('\n'),
            ),
          ),
        ],
        selection: const EditorSelection.collapsed(
          EditorPosition(blockId: 'e_0', offset: 0),
        ),
      );
      await tester.pump();
      expect(debugFluxdoEditorBuildCount, 0, reason: '同 ID 同结构替换应走块切片路径');
      final afterSliceEditHeight =
          tester.widget<SizedBox>(lastPlaceholderFinder).height!;
      expect(afterSliceEditHeight, greaterThan(beforeEditHeight));

      debugViewportTopLevelEntriesBuildCount = 0;
      setHostState(() => dummyTick++);
      await tester.pump();
      expect(debugViewportTopLevelEntriesBuildCount, 1);
      final afterEditHeight =
          tester.widget<SizedBox>(lastPlaceholderFinder).height!;
      expect(afterEditHeight, greaterThan(beforeEditHeight));

      // 5. 换同 docRevision (=0) 的新 EditorState：必清缓存并重算。
      final stateSameRev = EditorState.fromTexts([
        for (var i = 0; i < 41; i++) '新文档$i',
      ]);
      addTearDown(stateSameRev.dispose);
      expect(stateSameRev.docRevision, 0);
      expect(state40.docRevision, 0);

      setHostState(() => currentState = state40);
      await tester.pump();
      debugViewportTopLevelEntriesBuildCount = 0;
      setHostState(() => currentState = stateSameRev);
      await tester.pump();
      expect(debugViewportTopLevelEntriesBuildCount, 1);
      expect(find.byType(EditorViewportLazyItem), findsNWidgets(41));

      // 6. 容器合并与拆开重排：把前 3 块并入同一 QuoteFrame，顶层项从 41 降为 39（退出虚拟化）；
      //    再拆开容器并重排，顶层项回到 41（重新启用虚拟化）。
      const quote = QuoteFrame(groupId: 'q_merge');
      stateSameRev.replaceBlockRange(0, 2, [
        TextBlock(
          id: 'e_0',
          content: EditableTextContent(text: '引用0'),
          containers: const [quote],
        ),
        TextBlock(
          id: 'e_1',
          content: EditableTextContent(text: '引用1'),
          containers: const [quote],
        ),
        TextBlock(
          id: 'e_2',
          content: EditableTextContent(text: '引用2'),
          containers: const [quote],
        ),
      ]);
      await tester.pump();
      expect(find.byType(EditorViewportLazyItem), findsNothing, reason: '合并为 39 个顶层项后应退出虚拟化');

      stateSameRev.replaceBlockRange(0, 2, [
        TextBlock(id: 'e_2', content: EditableTextContent(text: '重排2')),
        TextBlock(id: 'e_0', content: EditableTextContent(text: '重排0')),
        TextBlock(id: 'e_1', content: EditableTextContent(text: '重排1')),
      ]);
      await tester.pump();
      expect(find.byType(EditorViewportLazyItem), findsNWidgets(41), reason: '拆容器回 41 个顶层项后应重新启用虚拟化');
    });

    testWidgets(
      '切片路径离屏同 ID 替换块（未测量与已实测后重新离屏）无需父级重建即可刷新占位高度并失效过期实测高度',
      (tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(400, 600);
        addTearDown(tester.view.reset);

        final scrollController = ScrollController();
        addTearDown(scrollController.dispose);
        final state = EditorState.fromTexts([
          for (var i = 0; i < 45; i++)
            '第$i段首行内容\n第$i段次行内容用于保证末尾块稳定离屏',
        ]);
        addTearDown(state.dispose);
        state.updateSelection(
          const EditorSelection.collapsed(
            EditorPosition(blockId: 'e_0', offset: 0),
          ),
        );

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                controller: scrollController,
                child: SizedBox(
                  width: 400,
                  child: FluxdoEditor(
                    state: state,
                    baseTextStyle: const TextStyle(fontSize: 16, height: 1.5),
                    transientBlockBuilder: (_, _) => null,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        final lastPlaceholder = find.byKey(
          const ValueKey('lazy_placeholder_blk_e_44'),
        );
        expect(lastPlaceholder, findsOneWidget);
        final initialHeight = tester.widget<SizedBox>(lastPlaceholder).height!;

        // 1. 从未测量的离屏块 e_44 同 ID 替换为 20 行长文本（不触发父级重建）：
        //    切片路径必须立即更新占位估高，且整树 build 计数为 0。
        debugFluxdoEditorBuildCount = 0;
        state.replaceBlockRange(
          44,
          44,
          [
            TextBlock(
              id: 'e_44',
              content: EditableTextContent(
                text: List.filled(20, '未测量离屏块新增多行文本').join('\n'),
              ),
            ),
          ],
          selection: const EditorSelection.collapsed(
            EditorPosition(blockId: 'e_0', offset: 0),
          ),
        );
        await tester.pump();
        expect(debugFluxdoEditorBuildCount, 0);
        final expandedHeight = tester.widget<SizedBox>(lastPlaceholder).height!;
        expect(
          expandedHeight,
          greaterThan(initialHeight + 200),
          reason: '未测量离屏块同 ID 替换应不依赖父级 rebuild 即时刷新占位估高',
        );

        // 2. 滚到底部让 e_44 真实挂载并完成高度实测，再滚回顶部使其重新离屏占位。
        scrollController.jumpTo(scrollController.position.maxScrollExtent);
        await tester.pump();
        await tester.pump();
        expect(lastPlaceholder, findsNothing, reason: '滚到底部后 e_44 应真实挂载并实测');

        scrollController.jumpTo(0);
        await tester.pump();
        await tester.pump();
        expect(lastPlaceholder, findsOneWidget, reason: '滚回顶部后 e_44 应恢复离屏占位');
        final measuredHeight = tester.widget<SizedBox>(lastPlaceholder).height!;
        expect(measuredHeight, greaterThan(250));

        // 3. 对已实测过的离屏块 e_44 做同 ID 替换改为极短单行文本（不触发父级重建）：
        //    必须清除过期实测高度缓存并即时回落为新估高，且不触发整树 build。
        debugFluxdoEditorBuildCount = 0;
        state.replaceBlockRange(
          44,
          44,
          [TextBlock(id: 'e_44', content: EditableTextContent(text: '短'))],
          selection: const EditorSelection.collapsed(
            EditorPosition(blockId: 'e_0', offset: 0),
          ),
        );
        await tester.pump();
        expect(debugFluxdoEditorBuildCount, 0);
        final shrunkHeight = tester.widget<SizedBox>(lastPlaceholder).height!;
        expect(
          shrunkHeight,
          lessThan(100),
          reason: '已实测离屏块内容变更后过期实测高度必须失效并刷新占位',
        );

        // 4. 在屏已挂载块高频打字保持切片路径零整树 build 且持续挂载。
        debugFluxdoEditorBuildCount = 0;
        state.insertText('x');
        await tester.pump();
        expect(debugFluxdoEditorBuildCount, 0);
        expect(
          find.byKey(const ValueKey('lazy_placeholder_blk_e_0')),
          findsNothing,
        );
      },
    );

    testWidgets(
      '同事务中末段从已实测强制挂载转为离屏占位且由长变短，单次 pump 即按新估高占位且整树 build 为 0',
      (tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(400, 600);
        addTearDown(tester.view.reset);

        const baseStyle = TextStyle(fontSize: 16, height: 1.5);
        final scrollController = ScrollController();
        addTearDown(scrollController.dispose);
        final state = EditorState.fromTexts([
          for (var i = 0; i < 44; i++)
            '第$i段首行内容\n第$i段次行内容用于保证末段位于视口外',
          List.filled(20, '初始已实测强制挂载的末段长文本').join('\n'),
        ]);
        addTearDown(state.dispose);
        // 视口停留在文首，但选区落在末段 e_44，使其强制挂载并完成高度实测。
        state.updateSelection(
          const EditorSelection.collapsed(
            EditorPosition(blockId: 'e_44', offset: 0),
          ),
        );

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                controller: scrollController,
                child: SizedBox(
                  width: 400,
                  child: FluxdoEditor(
                    state: state,
                    baseTextStyle: baseStyle,
                    transientBlockBuilder: (_, _) => null,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        final lastPlaceholder = find.byKey(
          const ValueKey('lazy_placeholder_blk_e_44'),
        );
        expect(
          lastPlaceholder,
          findsNothing,
          reason: '末段因选区强制挂载，首帧后应处于真实挂载并完成实测态',
        );

        // 同一编辑事务：将末段同 ID 替换为极短单行文本，同时把选区移回首段 e_0 解除强制挂载。
        final shortBlock = TextBlock(
          id: 'e_44',
          content: EditableTextContent(text: '短'),
        );
        debugFluxdoEditorBuildCount = 0;
        state.replaceBlockRange(
          44,
          44,
          [shortBlock],
          selection: const EditorSelection.collapsed(
            EditorPosition(blockId: 'e_0', offset: 0),
          ),
        );
        await tester.pump();

        expect(debugFluxdoEditorBuildCount, 0);
        expect(
          lastPlaceholder,
          findsOneWidget,
          reason: '选区移回首段后末段应在同帧从强制挂载切为离屏占位',
        );
        final expectedHeight = estimateTopLevelEntryHeight(
          [shortBlock],
          0,
          1,
          baseStyle: baseStyle,
          viewportWidth: 400.0,
        );
        expect(
          tester.widget<SizedBox>(lastPlaceholder).height,
          closeTo(expectedHeight, 0.01),
          reason: '同事务解挂并变短后占位高度必须精确等于新估高，绝不能沿用旧实测高度',
        );
      },
    );

    testWidgets(
      '持续挂载的固定高度 transient 块修改底层文本后，滚出视口仍保留原实测固定高度',
      (tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(400, 600);
        addTearDown(tester.view.reset);

        const baseStyle = TextStyle(fontSize: 16, height: 1.5);
        final scrollController = ScrollController();
        addTearDown(scrollController.dispose);
        final state = EditorState.fromTexts([
          for (var i = 0; i < 45; i++)
            '第$i段首行内容\n第$i段次行内容用于保证滚到底部后首段彻底离屏',
        ]);
        addTearDown(state.dispose);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                controller: scrollController,
                child: SizedBox(
                  width: 400,
                  child: FluxdoEditor(
                    state: state,
                    baseTextStyle: baseStyle,
                    transientBlockBuilder: (_, block) {
                      if (block.id == 'e_0') {
                        return const SizedBox(
                          key: ValueKey('fixed_transient_e0'),
                          height: 180,
                        );
                      }
                      return null;
                    },
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        expect(
          find.byKey(const ValueKey('fixed_transient_e0')),
          findsOneWidget,
          reason: '首段应处于持续挂载态并由固定高度 transient 组件实测为 180px',
        );

        // 在持续挂载期间修改 e_0 底层文本，但 transient 仍返回同一固定高度组件（不重排高度）。
        debugFluxdoEditorBuildCount = 0;
        state.replaceBlockRange(0, 0, [
          TextBlock(id: 'e_0', content: EditableTextContent(text: '极短')),
        ]);
        await tester.pump();
        expect(debugFluxdoEditorBuildCount, 0);
        expect(
          find.byKey(const ValueKey('fixed_transient_e0')),
          findsOneWidget,
        );

        // 滚到底部将 e_0 卸载为离屏占位：必须沿用原实测固定高度 180，绝不回退为底层文本估高。
        scrollController.jumpTo(scrollController.position.maxScrollExtent);
        await tester.pump();
        await tester.pump();
        final firstPlaceholder = find.byKey(
          const ValueKey('lazy_placeholder_blk_e_0'),
        );
        expect(firstPlaceholder, findsOneWidget);
        expect(
          tester.widget<SizedBox>(firstPlaceholder).height,
          closeTo(180.0, 1.0),
          reason: '持续挂载且未改变真实布局高度的 transient 块离屏后应保留实测高度 180',
        );
      },
    );

    testWidgets(
      '同键引用组 [A, B] 已实测后一次编辑删除 B（保留未变的 A）并移至离屏占位，单次 pump 即按单块 [A] 新估高占位',
      (tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(400, 600);
        addTearDown(tester.view.reset);

        const baseStyle = TextStyle(fontSize: 16, height: 1.5);
        const quote = QuoteFrame(groupId: 'q_tail');
        final scrollController = ScrollController();
        addTearDown(scrollController.dispose);
        final state = EditorState(
          blocks: [
            for (var i = 0; i < 44; i++)
              TextBlock(
                id: 'e_$i',
                content: EditableTextContent(
                  text: '第$i段首行内容\n第$i段次行内容用于保证末尾引用组离屏',
                ),
              ),
            TextBlock(
              id: 'q_a',
              content: EditableTextContent(text: '引用首块'),
              containers: const [quote],
            ),
            TextBlock(
              id: 'q_b',
              content: EditableTextContent(
                text: List.filled(18, '引用次块超长多行内容').join('\n'),
              ),
              containers: const [quote],
            ),
          ],
        );
        addTearDown(state.dispose);
        // 视口在文首，选区落在 q_b 使整个引用组 [q_a, q_b] 强制挂载并实测双块大高度。
        state.updateSelection(
          const EditorSelection.collapsed(
            EditorPosition(blockId: 'q_b', offset: 0),
          ),
        );

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                controller: scrollController,
                child: SizedBox(
                  width: 400,
                  child: FluxdoEditor(
                    state: state,
                    baseTextStyle: baseStyle,
                    transientBlockBuilder: (_, _) => null,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        final quotePlaceholder = find.byKey(
          const ValueKey('lazy_placeholder_shell_q_tail_q_a_0'),
        );
        expect(
          quotePlaceholder,
          findsNothing,
          reason: '引用组因选区在 q_b 强制挂载，首帧后已完成双块高度实测',
        );

        // 单次编辑事务删除 q_b（q_a 本身未变化），并将选区移回首段 e_0 令引用组转为离屏占位。
        state.replaceBlockRange(
          45,
          45,
          const [],
          selection: const EditorSelection.collapsed(
            EditorPosition(blockId: 'e_0', offset: 0),
          ),
        );
        await tester.pump();

        expect(quotePlaceholder, findsOneWidget);
        final expectedSingleHeight = estimateTopLevelEntryHeight(
          [state.blocks.last],
          0,
          1,
          baseStyle: baseStyle,
          viewportWidth: 400.0,
        );
        expect(expectedSingleHeight, lessThan(120));
        expect(
          tester.widget<SizedBox>(quotePlaceholder).height,
          closeTo(expectedSingleHeight, 0.01),
          reason: '同键引用组 [A, B] 删 B 后即便 A 未变也必须失效旧双块实测并按单块 [A] 新估高占位',
        );
      },
    );

    testWidgets(
      '视口上方已实测短块同事务变长延入可见窗口并解除强制挂载，单次 pump 当帧直接维持挂载不闪空占位',
      (tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(400, 600);
        addTearDown(tester.view.reset);

        const baseStyle = TextStyle(fontSize: 16, height: 1.5);
        final scrollController = ScrollController();
        addTearDown(scrollController.dispose);
        final state = EditorState.fromTexts([
          for (var i = 0; i < 60; i++)
            i == 10 ? '上方短块' : '第$i段首行内容\n第$i段次行内容用于构造稳定滚动高度',
        ]);
        addTearDown(state.dispose);
        // 选区放在 e_10，令其在滚出 _windowTop 上方后仍强制挂载并完成短高度实测。
        state.updateSelection(
          const EditorSelection.collapsed(
            EditorPosition(blockId: 'e_10', offset: 0),
          ),
        );

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                controller: scrollController,
                child: SizedBox(
                  width: 400,
                  child: FluxdoEditor(
                    state: state,
                    baseTextStyle: baseStyle,
                    transientBlockBuilder: (_, _) => null,
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        // 滚至中段 pixels=1400（挂载窗口约 [800, 2600]），e_10 旧底边约 592 < 800。
        scrollController.jumpTo(1400.0);
        await tester.pump();
        await tester.pump();

        expect(
          find.byKey(const ValueKey('lazy_placeholder_blk_e_9')),
          findsOneWidget,
          reason: 'e_9 位于 _windowTop 上方应已离屏占位',
        );
        expect(
          find.byKey(const ValueKey('lazy_placeholder_blk_e_11')),
          findsOneWidget,
          reason: '紧邻下方的 e_11 亦位于 _windowTop 上方，实证短块 e_10 旧底边严格 < _windowTop',
        );
        expect(
          find.byKey(const ValueKey('lazy_placeholder_blk_e_10')),
          findsNothing,
          reason: 'e_10 因选区强制挂载，已实测其短高度',
        );

        // 同一编辑事务：把 e_10 替换为 25 行长文本（新底边约 560+608=1168 >= 800），
        // 同时将选区移至远端 e_59 解除 e_10 的强制挂载。
        debugFluxdoEditorBuildCount = 0;
        state.replaceBlockRange(
          10,
          10,
          [
            TextBlock(
              id: 'e_10',
              content: EditableTextContent(
                text: List.filled(25, '视口上方变长后的新长文本内容').join('\n'),
              ),
            ),
          ],
          selection: const EditorSelection.collapsed(
            EditorPosition(blockId: 'e_59', offset: 0),
          ),
        );
        await tester.pump();

        expect(debugFluxdoEditorBuildCount, 0);
        expect(
          find.byKey(const ValueKey('lazy_placeholder_blk_e_10')),
          findsNothing,
          reason: '变长后新底边已延入可见窗口，当帧应直接维持真实挂载绝不闪空占位',
        );
        expect(
          find.textContaining('视口上方变长后的新长文本内容'),
          findsOneWidget,
        );
      },
    );
  });

  group('L-P1-19 & L-P2-13 FluxdoEditor 侧跨文件契约对接', () {
    testWidgets('块删减、等长重排与替换整个 EditorState 正确裁剪/重置 SelectionRegistry 逻辑块表', (
      tester,
    ) async {
      final state1 = EditorState.fromTexts(const ['甲甲甲', '乙乙乙', '丙丙丙']);
      final state2 = EditorState.fromTexts(const ['新文档唯一段']);
      addTearDown(state1.dispose);
      addTearDown(state2.dispose);

      var current = state1;
      late StateSetter setHostState;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                setHostState = setState;
                return SingleChildScrollView(
                  child: FluxdoEditor(state: current),
                );
              },
            ),
          ),
        ),
      );
      await tester.pump();

      final scope = tester.widget<SelectionScope>(find.byType(SelectionScope));
      final registry = scope.controller.registry;
      expect(registry.length, 3);
      expect(registry.logicalById(const SelectableBlockId(2)), isNotNull);

      // 1. 删除末块：高位幽灵块 docOrder=2 应被 pruneChunkLogical 清除。
      state1.replaceBlockRange(2, 2, const []);
      await tester.pump();
      expect(registry.length, 2);
      expect(registry.logicalById(const SelectableBlockId(2)), isNull);

      // 2. 等长重排 [e_0, e_1] -> [e_1, e_0]：被换占槽位经 invalidatedOrders 裁剪并写入新投影。
      final b0 = state1.blocks[0];
      final b1 = state1.blocks[1];
      state1.replaceBlockRange(0, 1, [b1, b0]);
      await tester.pump();
      expect(registry.length, 2);
      final order0Text = registry
          .logicalById(const SelectableBlockId(0))!
          .projection
          .project(0, 3);
      final order1Text = registry
          .logicalById(const SelectableBlockId(1))!
          .projection
          .project(0, 3);
      expect(order0Text, '乙乙乙');
      expect(order1Text, '甲甲甲');

      // 3. 整体替换 EditorState：resetLogical 清空旧表，仅保留新文档 1 个逻辑块。
      setHostState(() => current = state2);
      await tester.pump();
      expect(registry.length, 1);
      expect(registry.logicalById(const SelectableBlockId(1)), isNull);
      expect(
        registry.logicalById(const SelectableBlockId(0))!.projection.project(0, 6),
        '新文档唯一段',
      );
    });

    testWidgets('FluxdoEditor 在 deactivate/activate 与 dispose 时安全回收句柄与放大镜无异常', (
      tester,
    ) async {
      final state = EditorState.fromTexts(const ['第一段内容', '第二段内容']);
      addTearDown(state.dispose);
      final key = GlobalKey();
      var moveSlot = false;
      late StateSetter setHostState;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                setHostState = setState;
                final editor = FluxdoEditor(key: key, state: state);
                return moveSlot
                    ? Padding(padding: const EdgeInsets.all(4), child: editor)
                    : editor;
              },
            ),
          ),
        ),
      );
      await tester.pump();

      // reparent 触发 deactivate -> activate。
      setHostState(() => moveSlot = true);
      await tester.pump();
      expect(find.byType(FluxdoEditor), findsOneWidget);

      // 卸载触发 dispose。
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      '拖动手柄期间 reparent（deactivate/activate）不会卡死后续点按、聚焦与选区手势',
      variant: TargetPlatformVariant.only(TargetPlatform.android),
      (tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(600, 600);
        addTearDown(tester.view.reset);

        final state = EditorState.fromTexts(const [
          'alpha beta gamma delta',
          'spacer line one',
          'spacer line two',
          'spacer line three',
          'aa bb cc dd ee ff',
        ]);
        final focusNode = FocusNode(debugLabel: 'reparent-handle-drag');
        addTearDown(() {
          focusNode.dispose();
          state.dispose();
        });

        final editorKey = GlobalKey();
        var moveSlot = false;
        late StateSetter setHostState;

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Padding(
                padding: const EdgeInsets.only(top: 120, left: 16, right: 16),
                child: StatefulBuilder(
                  builder: (context, setState) {
                    setHostState = setState;
                    final editor = FluxdoEditor(
                      key: editorKey,
                      state: state,
                      focusNode: focusNode,
                      baseTextStyle: const TextStyle(fontSize: 16, height: 1.5),
                    );
                    return moveSlot
                        ? Padding(
                            padding: const EdgeInsets.all(8),
                            child: editor,
                          )
                        : editor;
                  },
                ),
              ),
            ),
          ),
        );
        await tester.pump();

        // 1. 触摸长按进入触摸选区态，并设置跨词选区弹出双范围手柄。
        final p0Rect = tester.getRect(find.textContaining('alpha beta').first);
        final initialLongPress = await tester.startGesture(
          Offset(p0Rect.left + 20, p0Rect.center.dy),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
        await initialLongPress.up();
        await tester.pump();
        await tester.pump();

        state.updateSelection(
          EditorSelection(
            base: EditorPosition(blockId: state.blocks[0].id, offset: 0),
            extent: EditorPosition(blockId: state.blocks[0].id, offset: 10),
          ),
        );
        await tester.pump();
        await tester.pump();

        Finder handleOffstages() => find.descendant(
          of: find.byType(Overlay),
          matching: find.byWidgetPredicate(
            (w) =>
                w is Offstage &&
                w.child is TapRegion &&
                (w.child as TapRegion).groupId == EditableText,
          ),
        );

        expect(handleOffstages(), findsNWidgets(2));
        expect(
          tester
              .widgetList<Offstage>(handleOffstages())
              .every((o) => !o.offstage),
          isTrue,
        );

        // 2. 按住 end 手柄并拖动使其真正进入 _handleDragging == true。
        final endHandleCenter = tester.getCenter(handleOffstages().last);
        final drag = await tester.startGesture(
          endHandleCenter,
          kind: PointerDeviceKind.touch,
        );
        await tester.pump(const Duration(milliseconds: 16));
        for (var i = 0; i < 4; i++) {
          await drag.moveBy(const Offset(16, 0));
          await tester.pump(const Duration(milliseconds: 16));
        }
        expect(
          state.selection!.extent.offset,
          greaterThan(10),
          reason: '拖动 end 手柄后选区应已扩展，确认拖动处于进行中',
        );

        // 3. 保持手指不松手期间触发 GlobalKey reparent（deactivate -> activate），随后再松手。
        setHostState(() => moveSlot = true);
        await tester.pump();
        await tester.pump();
        await drag.up();
        await tester.pump(const Duration(milliseconds: 500));

        // 4. 点按目标段左侧：必须能正常响应点按、保持主焦点并将折叠光标落到目标段。
        final p2Rect = tester.getRect(
          find.textContaining('aa bb cc').first,
        );
        await tester.tapAt(
          Offset(p2Rect.left + 16, p2Rect.center.dy),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump();
        await tester.pump();
        expect(focusNode.hasPrimaryFocus, isTrue);
        expect(state.selection, isNotNull);
        expect(state.selection!.isCollapsed, isTrue);
        expect(
          state.selection!.extent.blockId,
          state.blocks[4].id,
          reason: 'reparent 中断手柄拖动后，后续点按绝不能被残留的 _handleDragging 吞掉',
        );

        // 5. 长按目标段中间词 'cc' 选词后记录初始端点，再向右拖动跨词并断言端点确实扩展。
        await tester.pump(const Duration(milliseconds: 500));
        final lp2 = await tester.startGesture(
          Offset(p2Rect.left + 112, p2Rect.center.dy),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump(kLongPressTimeout + const Duration(milliseconds: 50));
        final initialLongPressSel = state.selection;
        expect(initialLongPressSel, isNotNull);
        expect(initialLongPressSel!.isCollapsed, isFalse);
        expect(initialLongPressSel.extent.blockId, state.blocks[4].id);

        for (var i = 0; i < 4; i++) {
          await lp2.moveBy(const Offset(24, 0));
          await tester.pump(const Duration(milliseconds: 16));
        }
        await lp2.up();
        await tester.pump();
        await tester.pump();

        expect(state.selection!.isCollapsed, isFalse);
        expect(state.selection!.extent.blockId, state.blocks[4].id);
        expect(
          state.selection!.extent.offset,
          greaterThan(initialLongPressSel.extent.offset),
          reason: '长按选词后再执行 moveBy 必须持续扩展选区端点',
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'IR 模式拖动手柄跨段保持按下时切换 suppressSelectionHandles 触发普通 hide()，延迟 IR 收敛与正常松手完全一致',
      variant: TargetPlatformVariant.only(TargetPlatform.android),
      (tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(600, 600);
        addTearDown(tester.view.reset);

        Future<
          ({
            EditorSelection? selection,
            int? frozenRevealOffset,
            int? paragraphRevealAt,
            String displayText,
          })
        >
        runIrDragScenario({required bool cancelBySuppress}) async {
          final state = EditorState(
            blocks: [
              TextBlock(
                id: 'b0',
                content: EditableTextContent(text: 'first line text here'),
              ),
              TextBlock(
                id: 'b1',
                content: EditableTextContent(
                  text: 'markmarkmark',
                  marks: const [
                    MarkSpan(start: 0, end: 12, kind: MarkKind.strong),
                  ],
                ),
              ),
            ],
          )..mode = EditorMode.ir;
          final focusNode = FocusNode(
            debugLabel: cancelBySuppress ? 'ir-cancel' : 'ir-normal',
          );
          addTearDown(() {
            focusNode.dispose();
            state.dispose();
          });

          var suppressHandles = false;
          late StateSetter setHostState;
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: Padding(
                  padding: const EdgeInsets.only(top: 48, left: 16, right: 16),
                  child: StatefulBuilder(
                    builder: (context, setState) {
                      setHostState = setState;
                      return FluxdoEditor(
                        state: state,
                        focusNode: focusNode,
                        suppressSelectionHandles: suppressHandles,
                        baseTextStyle: const TextStyle(
                          fontSize: 16,
                          height: 1.5,
                        ),
                      );
                    },
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          await tester.pump();

          final p0Rect = tester.getRect(
            find.textContaining('first line text').first,
          );
          final p1Rect = tester.getRect(
            find.textContaining('markmarkmark').first,
          );

          // 1. 触摸点按第一段，弹出折叠单手柄。
          await tester.tapAt(
            Offset(p0Rect.left + 80, p0Rect.center.dy),
            kind: PointerDeviceKind.touch,
          );
          await tester.pump();
          await tester.pump();
          expect(find.byKey(kCollapsedHandleKey), findsOneWidget);

          // 2. 按住折叠单手柄并向下拖跨至第二段 strong 区间，保持手指不松手。
          final handleCenter = tester.getCenter(
            find.byKey(kCollapsedHandleKey),
          );
          final drag = await tester.startGesture(
            handleCenter,
            kind: PointerDeviceKind.touch,
          );
          await tester.pump(const Duration(milliseconds: 16));
          // 先水平突破 18px touch slop 进入拖动（不偏移 Y 轴），再纯垂直下移至第二段行中心。
          await drag.moveBy(const Offset(20, 0));
          await tester.pump(const Duration(milliseconds: 16));
          final dy = p1Rect.center.dy - p0Rect.center.dy;
          for (var i = 0; i < 2; i++) {
            await drag.moveBy(Offset(0, dy / 2));
            await tester.pump(const Duration(milliseconds: 16));
          }

          expect(state.selection, isNotNull);
          expect(state.selection!.isCollapsed, isTrue);
          expect(state.selection!.extent.blockId, 'b1');
          expect(
            state.irEffectiveRevealOffsetFor('b1', freeze: true),
            isNull,
            reason: '拖动跨段保持按下期间应维持延迟 IR 冻结态，尚未提交收敛',
          );

          if (cancelBySuppress) {
            // 3A. 保持按下，宿主切换 suppressSelectionHandles: true 触发普通 hide() 取消拖动。
            setHostState(() => suppressHandles = true);
            await tester.pump();
            await tester.pump();
            await tester.pump();
            expect(find.byKey(kCollapsedHandleKey), findsNothing);
            // 确认延迟 IR 挂起位已被取消路径自动收敛（再次调用不再推进版本号）。
            final revAfterCancel = state.irVisualRevision;
            state.commitDeferredIrReconcile();
            expect(
              state.irVisualRevision,
              revAfterCancel,
              reason: '普通 hide() 取消拖动后必须自动提交延迟 IR，不得遗留挂起态',
            );
            await drag.up();
            await tester.pump();
            await tester.pump();
          } else {
            // 3B. 对照组：正常松手触发 onDragEnd。
            await drag.up();
            await tester.pump();
            await tester.pump();
          }

          final b1Paragraph = tester
              .widgetList<EditableParagraph>(find.byType(EditableParagraph))
              .firstWhere((w) => w.block.id == 'b1');
          final result = (
            selection: state.selection,
            frozenRevealOffset: state.irEffectiveRevealOffsetFor(
              'b1',
              freeze: true,
            ),
            paragraphRevealAt: b1Paragraph.revealMarkdownAt,
            displayText: state
                .displayBlockFor(state.textBlockById('b1')!)
                .content
                .text,
          );

          if (cancelBySuppress) {
            // 验证取消拖动后后续点按未卡死。
            await tester.tapAt(
              Offset(p0Rect.left + 16, p0Rect.center.dy),
              kind: PointerDeviceKind.touch,
            );
            await tester.pump();
            expect(state.selection!.extent.blockId, 'b0');
          }
          expect(tester.takeException(), isNull);
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          return result;
        }

        final normal = await runIrDragScenario(cancelBySuppress: false);
        final canceled = await runIrDragScenario(cancelBySuppress: true);

        expect(normal.frozenRevealOffset, isNotNull);
        expect(canceled.selection, normal.selection);
        expect(canceled.frozenRevealOffset, normal.frozenRevealOffset);
        expect(canceled.paragraphRevealAt, normal.paragraphRevealAt);
        expect(canceled.displayText, normal.displayText);
      },
    );

    testWidgets(
      'A 排队普通 hide() 延迟 IR 取消回调后，在帧后执行前切换为挂起态文档 B：A 正确收口且不误提交 B',
      variant: TargetPlatformVariant.only(TargetPlatform.android),
      (tester) async {
        tester.view.devicePixelRatio = 1.0;
        tester.view.physicalSize = const Size(600, 600);
        addTearDown(tester.view.reset);

        final stateA = EditorState(
          blocks: [
            TextBlock(
              id: 'a0',
              content: EditableTextContent(text: 'first line text here'),
            ),
            TextBlock(
              id: 'a1',
              content: EditableTextContent(
                text: 'markmarkmark',
                marks: const [
                  MarkSpan(start: 0, end: 12, kind: MarkKind.strong),
                ],
              ),
            ),
          ],
        )..mode = EditorMode.ir;
        final stateB = EditorState(
          blocks: [
            TextBlock(
              id: 'b0',
              content: EditableTextContent(text: 'doc b first line'),
            ),
            TextBlock(
              id: 'b1',
              content: EditableTextContent(
                text: 'boldword',
                marks: const [
                  MarkSpan(start: 0, end: 8, kind: MarkKind.strong),
                ],
              ),
            ),
          ],
        )..mode = EditorMode.ir;
        final focusNode = FocusNode(debugLabel: 'switch-state-ir-cancel');
        addTearDown(() {
          focusNode.dispose();
          stateA.dispose();
          stateB.dispose();
        });

        // 预先让文档 B 进入延迟 IR 挂起态（_irReconcilePending == true）。
        stateB.updateSelection(
          const EditorSelection.collapsed(
            EditorPosition(blockId: 'b0', offset: 0),
          ),
        );
        stateB.updateSelection(
          const EditorSelection.collapsed(
            EditorPosition(blockId: 'b1', offset: 4),
          ),
          deferIrReconcile: true,
        );
        expect(stateB.irEffectiveRevealOffsetFor('b1', freeze: true), isNull);

        var currentState = stateA;
        var suppressHandles = false;
        late StateSetter setHostState;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Padding(
                padding: const EdgeInsets.only(top: 120, left: 16, right: 16),
                child: StatefulBuilder(
                  builder: (context, setState) {
                    setHostState = setState;
                    return FluxdoEditor(
                      state: currentState,
                      focusNode: focusNode,
                      suppressSelectionHandles: suppressHandles,
                      baseTextStyle: const TextStyle(fontSize: 16, height: 1.5),
                    );
                  },
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        final p0Rect = tester.getRect(
          find.textContaining('first line text').first,
        );
        final p1Rect = tester.getRect(
          find.textContaining('markmarkmark').first,
        );

        // 1. 在文档 A 中点按 a0 弹出折叠单手柄，并拖跨至 a1 进入延迟 IR 挂起态。
        await tester.tapAt(
          Offset(p0Rect.left + 80, p0Rect.center.dy),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump();
        await tester.pump();
        expect(find.byKey(kCollapsedHandleKey), findsOneWidget);

        final drag = await tester.startGesture(
          tester.getCenter(find.byKey(kCollapsedHandleKey)),
          kind: PointerDeviceKind.touch,
        );
        await tester.pump(const Duration(milliseconds: 16));
        await drag.moveBy(const Offset(20, 0));
        await tester.pump(const Duration(milliseconds: 16));
        final dy = p1Rect.center.dy - p0Rect.center.dy;
        for (var i = 0; i < 2; i++) {
          await drag.moveBy(Offset(0, dy / 2));
          await tester.pump(const Duration(milliseconds: 16));
        }
        expect(stateA.selection!.extent.blockId, 'a1');
        expect(stateA.irEffectiveRevealOffsetFor('a1', freeze: true), isNull);

        // 2. 切换 suppressSelectionHandles 触发普通 hide()，仅 pump 1 帧使取消回调入队但尚未执行。
        setHostState(() => suppressHandles = true);
        await tester.pump();
        expect(
          stateA.irEffectiveRevealOffsetFor('a1', freeze: true),
          isNull,
          reason: '此时 A 的取消回调刚在帧后入队，尚未进入下一帧执行',
        );

        // 3. 在 A 的排队回调执行前立刻切换编辑器 state 为挂起态文档 B（保持 suppressHandles）。
        setHostState(() => currentState = stateB);
        await tester.pump();
        await tester.pump();
        expect(find.byKey(kCollapsedHandleKey), findsNothing);

        // 4. 校验 A 的延迟 IR 已在切文档时收口（无挂起残留），且 B 的延迟 IR 挂起位未被 A 的旧回调提前提交。
        final aRevAfterSwitch = stateA.irVisualRevision;
        stateA.commitDeferredIrReconcile();
        expect(
          stateA.irVisualRevision,
          aRevAfterSwitch,
          reason: '切离 A 时 A 已排队的延迟 IR 必须立即收口，不得残留挂起位',
        );

        final bRevBeforeManualCommit = stateB.irVisualRevision;
        stateB.commitDeferredIrReconcile();
        expect(
          stateB.irVisualRevision,
          bRevBeforeManualCommit + 1,
          reason: 'A 的旧取消回调必须按代际与目标 state 隔离，绝不可提前提交 B 的延迟 IR 挂起位',
        );

        await drag.up();
        await tester.pump();
        expect(tester.takeException(), isNull);
      },
    );
  });

  // =========================================================================
  // P-P0-2: EditorState._commit 导出优化与 IR 折叠缓存
  // =========================================================================

  group('P-P0-2 EditorState._commit 导出优化与 IR 折叠缓存', () {
    test('与原全量折叠导出逐块完全等价（块属性/容器/marks/atoms/软换行/选区/语义树）', () {
      const quote = QuoteFrame(groupId: 'q1');
      const details = DetailsFrame(groupId: 'd1', summary: '详情');
      const emoji = EmojiRun(name: 'smile', url: '/e/smile.png');
      const mention = MentionRun(username: 'alice', href: '/u/alice');
      const image = ImageRun(src: 'https://example.com/a.png', alt: 'a');

      final contentWithAtomsAndSoftBreak = EditableTextContent(
        text: '**粗体** 第一行\n*斜体* $kAtomChar $kAtomChar $kAtomChar',
        atoms: const {
          16: emoji,
          18: mention,
          20: image,
        },
        softBreaks: const {10},
      );

      final binding = _RecordingIntentBinding();
      final state = EditorState(
        blocks: [
          TextBlock(
            id: 'h1',
            kind: TextBlockKind.heading,
            headingLevel: 2,
            content: EditableTextContent(text: '标题 **加粗**'),
          ),
          TextBlock(
            id: 'li1',
            kind: TextBlockKind.listItem,
            ordered: true,
            depth: 1,
            listStart: 3,
            listLoose: true,
            containers: const [quote],
            content: contentWithAtomsAndSoftBreak,
          ),
          TextBlock(
            id: 'p_details',
            containers: const [details],
            content: EditableTextContent(
              text: '含 [链接](https://a.com) 和 `code` 与 [color=red]红字[/color]',
            ),
          ),
          const IslandBlock(
            id: 'hr_island',
            node: HorizontalRuleNode(id: 'hr_island'),
          ),
        ],
        documentBinding: binding,
      )..mode = EditorMode.ir;
      addTearDown(state.dispose);

      // 对 h1 发起一次编辑，核对绑定收到的语义块快照与无缓存基线逐块一致。
      state.updateSelection(
        const EditorSelection.collapsed(EditorPosition(blockId: 'h1', offset: 2)),
      );
      state.insertText('新');

      final exported = state.exportBlocks();
      final expected = _referenceFoldBlocks(state.blocks);
      _expectBlocksEqual(exported, expected);

      final bindingState = state.documentBindingState! as _RecordedBindingState;
      _expectBlocksEqual(bindingState.blocks, expected);

      final snapshot = state.exportNormalizedSnapshot();
      _expectBlocksEqual(snapshot.blocks, expected);
      expect(snapshot.selection, isNotNull);
    });

    test('长文 IR 单块编辑时未改块折叠次数为 0，且消除活跃块二次折叠', () {
      final binding = _RecordingIntentBinding();
      final state = EditorState(
        blocks: [
          for (var i = 0; i < 40; i++)
            TextBlock(
              id: 'b_$i',
              content: EditableTextContent(
                text: '第$i段 **粗体$i** 与 *斜体$i* 及字面 * 标记',
              ),
            ),
        ],
        documentBinding: binding,
      )..mode = EditorMode.ir;
      addTearDown(state.dispose);

      // 预热一次整篇导出，让全部 40 块初始不可变内容建立缓存。
      state.exportBlocks();

      // 光标进入第 0 块（派生源缓冲）。
      state.updateSelection(
        const EditorSelection.collapsed(EditorPosition(blockId: 'b_0', offset: 2)),
      );

      // 连续在块 0 输入普通字符与闭合定界符：
      // 39 个未改块必须 0 次折叠；活跃块仅在 _commitIrSourceEdit 折 1 次，_commit 导出 0 二次折叠。
      final bindingCallsBefore = binding.prepareWithIntentCalls;
      debugFoldInlineMarksForExportCount = 0;
      state.insertText('X');
      expect(
        binding.prepareWithIntentCalls,
        bindingCallsBefore + 1,
        reason: '每次提交仍须逐次调用 binding.prepareWithIntent',
      );
      // 活跃块 b_0 含残留孤立 `*` 且非空 marks，可能触发 1 次提交前选区映射 + 1 次源折叠，
      // 绝不会对 39 个未改块执行任何折叠（远小于 40）。
      expect(
        debugFoldInlineMarksForExportCount,
        lessThanOrEqualTo(3),
        reason: '39 个未改块折叠调用次数应为 0',
      );

      // 再构造一个纯普通文本 + 闭合粗体的活跃块，严格验证单次按键总折叠调用次数 = 1（0 二次折叠）。
      final cleanBinding = _RecordingIntentBinding();
      final cleanState = EditorState(
        blocks: [
          TextBlock(id: 'c_0', content: EditableTextContent(text: 'hello ')),
          for (var i = 1; i < 30; i++)
            TextBlock(
              id: 'c_$i',
              content: EditableTextContent(text: '其他段$i **粗体** 和 *斜体*'),
            ),
        ],
        documentBinding: cleanBinding,
      )..mode = EditorMode.ir;
      addTearDown(cleanState.dispose);

      cleanState.exportBlocks();
      cleanState.updateSelection(
        const EditorSelection.collapsed(EditorPosition(blockId: 'c_0', offset: 6)),
      );
      debugFoldInlineMarksForExportCount = 0;
      cleanState.insertText('**ok**');
      expect(
        debugFoldInlineMarksForExportCount,
        1,
        reason: '仅活跃块在 _commitIrSourceEdit 折叠 1 次，_commit 导出与 29 个未改块均为 0 次',
      );
      final latestBlocks =
          (cleanState.documentBindingState! as _RecordedBindingState).blocks;
      expect((latestBlocks[0] as TextBlock).content.text, 'hello ok');
      expect(
        (latestBlocks[0] as TextBlock).content.marks.single.kind,
        MarkKind.strong,
      );
    });

    test('含残余异族定界符的稳定混合内容（如 **ok** x_y）登记自映射，总折叠次数严格为 1；保留同区间/相交/非幂等安全拦截', () {
      for (final sample in const [
        '**ok** x_y',
        '**ok** foo_bar_baz',
        '[b]ok[/b] x_y',
        '**ok** `code` x_y',
      ]) {
        final binding = _RecordingIntentBinding();
        final state = EditorState(
          blocks: [
            TextBlock(id: 'm_0', content: EditableTextContent(text: '')),
            for (var i = 1; i < 10; i++)
              TextBlock(
                id: 'm_$i',
                content: EditableTextContent(text: '其他段$i **粗体** 和 *斜体*'),
              ),
          ],
          documentBinding: binding,
        )..mode = EditorMode.ir;
        addTearDown(state.dispose);

        state.exportBlocks();
        state.updateSelection(
          const EditorSelection.collapsed(
            EditorPosition(blockId: 'm_0', offset: 0),
          ),
        );
        debugFoldInlineMarksForExportCount = 0;
        state.insertText(sample);
        expect(
          debugFoldInlineMarksForExportCount,
          1,
          reason: '$sample 应登记自映射，单次活跃块提交总折叠次数必须为 1',
        );
        final boundBlocks =
            (state.documentBindingState! as _RecordedBindingState).blocks;
        _expectBlocksEqual(boundBlocks, _referenceFoldBlocks(state.blocks));
      }

      // 同区间混有保留 mark 与可物化 mark（**`a`** x_y）、同区间多可物化 mark（*__a__* x_y）、
      // 跨族 BBCode + '(' + 残余 '_' 与同族 '*__a__' 均不得误自映射，保证 marks 顺序与无缓存基线逐项一致。
      for (final unsafeSample in const [
        '**`a`** x_y',
        '*__a__* x_y',
        '*__a__',
        '[u]ok[/u](https://x.com) x_y',
      ]) {
        final binding = _RecordingIntentBinding();
        final state = EditorState(
          blocks: [TextBlock(id: 'u_0', content: EditableTextContent(text: ''))],
          documentBinding: binding,
        )..mode = EditorMode.ir;
        addTearDown(state.dispose);

        state.updateSelection(
          const EditorSelection.collapsed(
            EditorPosition(blockId: 'u_0', offset: 0),
          ),
        );
        state.insertText(unsafeSample);
        final boundBlocks =
            (state.documentBindingState! as _RecordedBindingState).blocks;
        final referenceBlocks = _referenceFoldBlocks(state.blocks);
        _expectBlocksEqual(boundBlocks, referenceBlocks);
        if (unsafeSample == '**`a`** x_y') {
          expect(
            (boundBlocks[0] as TextBlock).content.marks
                .map((m) => m.kind)
                .toList(),
            [MarkKind.inlineCode, MarkKind.strong],
            reason: '**`a`** x_y 绑定收到的 marks 顺序必须与参考导出逐项一致',
          );
        }
      }
      // 包含 200+ 个交替互不相交 inlineCode 与 strong 加残余 '_'：单趟 O(M) 判定通过，
      // 导出与参考逐项一致且保持精确 1 次折叠。
      final alternating =
          '${List.generate(120, (i) => '**b$i** `c$i`').join(' ')} x_y';
      final altBinding = _RecordingIntentBinding();
      final altState = EditorState(
        blocks: [TextBlock(id: 'alt_0', content: EditableTextContent(text: ''))],
        documentBinding: altBinding,
      )..mode = EditorMode.ir;
      addTearDown(altState.dispose);
      altState.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'alt_0', offset: 0),
        ),
      );
      debugFoldInlineMarksForExportCount = 0;
      altState.insertText(alternating);
      expect(
        debugFoldInlineMarksForExportCount,
        1,
        reason: '240 个交替互不相交 inlineCode 与 strong 加残余 _ 应单趟 O(M) 放行自映射，精确 1 次折叠',
      );
      final altBound =
          (altState.documentBindingState! as _RecordedBindingState).blocks;
      expect((altBound[0] as TextBlock).content.marks.length, 240);
      _expectBlocksEqual(altBound, _referenceFoldBlocks(altState.blocks));
    });

    test('无绑定时跳过 exportBlocks 但仍为 transactionGuards 保留 intent.withRange（含逆向选区）', () {
      EditorStructureIntent? capturedIntent;
      final guardExtension = FluxdoEditorExtension(
        id: 'capture-intent',
        transactionGuards: [
          (_, ctx) {
            capturedIntent = ctx.intent;
          },
        ],
      );

      final state = EditorState(
        blocks: [
          for (var i = 0; i < 20; i++)
            TextBlock(
              id: 'nb_$i',
              content: EditableTextContent(text: '**bold** 段$i'),
            ),
        ],
        extensions: [guardExtension],
      )..mode = EditorMode.ir;
      addTearDown(state.dispose);

      // 逆向跨块选区：base 在 nb_2 @2，extent 在 nb_0 @4。
      state.updateSelection(
        const EditorSelection(
          base: EditorPosition(blockId: 'nb_2', offset: 2),
          extent: EditorPosition(blockId: 'nb_0', offset: 4),
        ),
      );

      debugFoldInlineMarksForExportCount = 0;
      state.deleteSelection();

      // 无绑定跳过了 18 个块的整篇 exportBlocks：
      // 仅发生 1 次合并残余折叠 + 2 次提交前选区端点（nb_0 / nb_2）折叠折算 = 3 次，
      // 其余 17 个未触及块折叠次数为 0。
      expect(debugFoldInlineMarksForExportCount, 3);
      expect(capturedIntent, isNotNull);
      expect(capturedIntent!.command, 'deleteSelection');
      expect(capturedIntent!.startBlockId, 'nb_0');
      expect(capturedIntent!.startOffset, 2);
      expect(capturedIntent!.endBlockId, 'nb_2');
      expect(capturedIntent!.endOffset, 0);

      // 无绑定且无 transactionGuards 时连 intent.withRange 折算也省略（仅合并残余 1 次折叠）。
      final plainState = EditorState(
        blocks: [
          for (var i = 0; i < 20; i++)
            TextBlock(
              id: 'pnb_$i',
              content: EditableTextContent(text: '**bold** 段$i'),
            ),
        ],
      )..mode = EditorMode.ir;
      addTearDown(plainState.dispose);
      plainState.updateSelection(
        const EditorSelection(
          base: EditorPosition(blockId: 'pnb_2', offset: 2),
          extent: EditorPosition(blockId: 'pnb_0', offset: 4),
        ),
      );
      debugFoldInlineMarksForExportCount = 0;
      plainState.deleteSelection();
      expect(debugFoldInlineMarksForExportCount, 1);
    });

    test('覆盖绑定拒绝重试、守卫改第二块、undo/redo、中文 composing 后 flush、超过 32 对定界符与 WYSIWYG 字面', () {
      // 1. 绑定拒绝重试 + 守卫改第二块 + undo/redo。
      var enableGuard = false;
      final guardExt = FluxdoEditorExtension(
        id: 'mutate-second-block',
        transactionGuards: [
          (s, ctx) {
            if (!enableGuard || ctx.pass > 0) return;
            final b1 = s.textBlockById('g_1');
            if (b1 != null && !b1.content.text.endsWith('!')) {
              s.imeReplace(
                'g_1',
                b1.content.length,
                b1.content.length,
                '!',
                caretOffset: b1.content.length + 1,
              );
            }
          },
        ],
      );
      final binding = _RecordingIntentBinding();
      final state = EditorState(
        blocks: [
          TextBlock(id: 'g_0', content: EditableTextContent(text: '甲')),
          TextBlock(id: 'g_1', content: EditableTextContent(text: '乙')),
        ],
        documentBinding: binding,
        extensions: [guardExt],
      )..mode = EditorMode.ir;
      addTearDown(state.dispose);

      state.updateSelection(
        const EditorSelection.collapsed(EditorPosition(blockId: 'g_0', offset: 1)),
      );
      binding.rejectNext = true;
      expect(
        () => state.insertText('被拒'),
        throwsA(isA<EditorDocumentRejection>()),
      );
      expect((state.blocks[0] as TextBlock).content.text, '甲');
      expect(state.canUndo, isFalse);

      // 重试成功，且守卫改第二块同时同步进 binding。
      enableGuard = true;
      state.insertText('成功');
      expect((state.blocks[0] as TextBlock).content.text, '甲成功');
      expect((state.blocks[1] as TextBlock).content.text, '乙!');
      final synced =
          (state.documentBindingState! as _RecordedBindingState).blocks;
      expect((synced[0] as TextBlock).content.text, '甲成功');
      expect((synced[1] as TextBlock).content.text, '乙!');

      // undo / redo 恢复全部两块与绑定快照。
      enableGuard = false;
      state.undo();
      expect((state.blocks[0] as TextBlock).content.text, '甲');
      expect((state.blocks[1] as TextBlock).content.text, '乙');
      state.redo();
      expect((state.blocks[0] as TextBlock).content.text, '甲成功');
      expect((state.blocks[1] as TextBlock).content.text, '乙!');

      // 2. 中文 composing 脏缓冲后调用无参 exportBlocks() 必须触发落盘并折叠。
      state.updateSelection(
        const EditorSelection.collapsed(EditorPosition(blockId: 'g_0', offset: 3)),
      );
      state.imeReplace(
        'g_0',
        3,
        3,
        'ni',
        caretOffset: 5,
        composing: const TextRange(start: 3, end: 5),
      );
      expect(state.hasComposing, isTrue);
      final flushedExport = state.exportBlocks();
      expect((flushedExport[0] as TextBlock).content.text, '甲成功ni');
      // 上屏确认中文
      state.imeReplace(
        'g_0',
        3,
        5,
        '你好',
        caretOffset: 5,
        composing: TextRange.empty,
      );
      expect(state.hasComposing, isFalse);
      expect((state.blocks[0] as TextBlock).content.text, '甲成功你好');

      // 3. 超过 32 对定界符（40 对）：全部正确折叠，二次导出缓存命中 0 折叠。
      final manyPairs = List.generate(40, (i) => '**w$i**').join(' ');
      final longContent = EditableTextContent(text: manyPairs);
      debugFoldInlineMarksForExportCount = 0;
      final firstFold = foldInlineMarksForExport(longContent);
      expect(firstFold.content.marks.length, 40);
      expect(debugFoldInlineMarksForExportCount, 1);
      final secondFold = foldInlineMarksForExport(longContent);
      expect(identical(secondFold.content, firstFold.content), isTrue);
      expect(debugFoldInlineMarksForExportCount, 1);

      // 4. WYSIWYG 模式字面 Markdown：导出与绑定不得折叠字面 `**literal**`。
      final wysiwygBinding = _RecordingIntentBinding();
      final wysiwyg = EditorState(
        blocks: [TextBlock(id: 'w_0', content: EditableTextContent(text: ''))],
        documentBinding: wysiwygBinding,
      );
      addTearDown(wysiwyg.dispose);
      expect(wysiwyg.mode, EditorMode.wysiwyg);
      wysiwyg.updateSelection(
        const EditorSelection.collapsed(EditorPosition(blockId: 'w_0', offset: 0)),
      );
      wysiwyg.insertText('**literal** *keep*');
      final exportedWysiwyg = wysiwyg.exportBlocks();
      expect((exportedWysiwyg[0] as TextBlock).content.text, '**literal** *keep*');
      expect((exportedWysiwyg[0] as TextBlock).content.marks, isEmpty);
      final boundWysiwyg =
          (wysiwyg.documentBindingState! as _RecordedBindingState).blocks;
      expect((boundWysiwyg[0] as TextBlock).content.text, '**literal** *keep*');
      expect((boundWysiwyg[0] as TextBlock).content.marks, isEmpty);

      // 5. 混合残留定界符非幂等边界 `*__a__`：不误自映射，与原 exportBlocks 完全一致。
      final trickyBinding = _RecordingIntentBinding();
      final tricky = EditorState(
        blocks: [TextBlock(id: 't_0', content: EditableTextContent(text: ''))],
        documentBinding: trickyBinding,
      )..mode = EditorMode.ir;
      addTearDown(tricky.dispose);
      tricky.updateSelection(
        const EditorSelection.collapsed(EditorPosition(blockId: 't_0', offset: 0)),
      );
      tricky.insertText('*__a__');
      final expectedTricky = _referenceFoldBlocks(tricky.blocks);
      final boundTricky =
          (tricky.documentBindingState! as _RecordedBindingState).blocks;
      _expectBlocksEqual(boundTricky, expectedTricky);
    });
  });

  // =========================================================================
  // P-P1-8: EditableParagraph 精准显隐签名、共享 scanInlineSyntax 缓存、hasOnlyEmojiLine 早退
  // =========================================================================

  group('P-P1-8 EditableParagraph 编辑热路径三重优化', () {
    testWidgets('同一区间光标微移不增 scanInlineSyntax 与 flatten 计数；跨嵌套边界实时更新 span 与投影', (
      tester,
    ) async {
      // 索引布局:
      // 0..2: '前 '
      // 2..23: '**outer *inner* end**' (strong [2,23], em [10,17])
      // 23..25: ' 后'
      final content = EditableTextContent(
        text: '前 **outer *inner* end** 后',
      );
      final block = TextBlock(id: 'p_ir', content: content);
      final controller = SelectionController(SelectionRegistry());
      addTearDown(controller.dispose);

      int? revealAt;
      late StateSetter setHostState;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SelectionScope(
              controller: controller,
              child: StatefulBuilder(
                builder: (context, setState) {
                  setHostState = setState;
                  return EditableParagraph(
                    block: block,
                    documentOrder: 0,
                    baseStyle: const TextStyle(fontSize: 16, height: 1.5),
                    syntaxHighlight: true,
                    hideUnrevealedDelimiters: true,
                    revealMarkdownAt: revealAt,
                  );
                },
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final hiddenProj =
          controller.registry.logicalById(const SelectableBlockId(0))!.projection;
      // 所有定界符（** ** * * 共 6 个字符）隐藏：渲染长度 = 25 - 6 = 19。
      expect(hiddenProj.renderLength, 19);

      // 清零计数，在纯文本区 [0, 1] 与 null 之间移动：命中集合均为空 -> 0 扫描、0 flatten！
      debugScanInlineSyntaxCount = 0;
      debugEditableParagraphFlattenCount = 0;

      for (final offset in <int?>[0, 1, -3, 24, 25, 99, null]) {
        setHostState(() => revealAt = offset);
        await tester.pump();
      }
      expect(debugScanInlineSyntaxCount, 0);
      expect(debugEditableParagraphFlattenCount, 0);

      // 跨入外层 strong [2, 23]：触发 1 次重 flatten，scanInlineSyntax 仍命中缓存为 0！
      setHostState(() => revealAt = 4);
      await tester.pump();
      expect(debugScanInlineSyntaxCount, 0);
      expect(debugEditableParagraphFlattenCount, 1);
      final outerProj =
          controller.registry.logicalById(const SelectableBlockId(0))!.projection;
      // 外层 ** ** (4 chars) 显形，内层 * * (2 chars) 仍隐藏：渲染长度 = 25 - 2 = 23。
      expect(outerProj.renderLength, 23);
      expect(outerProj.contentOffsetForRender(outerProj.renderOffsetForContent(4)), 4);

      // 外层 strong 区间（未入内层 em [10, 17]）内微移：0 flatten、0 scan。
      for (final offset in [2, 3, 5, 9, 18, 22, 23]) {
        setHostState(() => revealAt = offset);
        await tester.pump();
      }
      expect(debugScanInlineSyntaxCount, 0);
      expect(debugEditableParagraphFlattenCount, 1);

      // 跨入内层 em 边界 [10, 17]：触发第 2 次重 flatten，全部定界符显形（25 chars）。
      setHostState(() => revealAt = 10);
      await tester.pump();
      expect(debugScanInlineSyntaxCount, 0);
      expect(debugEditableParagraphFlattenCount, 2);
      final innerProj =
          controller.registry.logicalById(const SelectableBlockId(0))!.projection;
      expect(innerProj.renderLength, 25);
      expect(innerProj.contentOffsetForRender(innerProj.renderOffsetForContent(13)), 13);

      // 内层 em 区间内微移：0 flatten、0 scan。
      for (final offset in [11, 12, 14, 16, 17]) {
        setHostState(() => revealAt = offset);
        await tester.pump();
      }
      expect(debugScanInlineSyntaxCount, 0);
      expect(debugEditableParagraphFlattenCount, 2);

      // 退回外层 strong（17 -> 18）：触发第 3 次重 flatten，投影缩回 23。
      setHostState(() => revealAt = 18);
      await tester.pump();
      expect(debugEditableParagraphFlattenCount, 3);
      expect(
        controller.registry
            .logicalById(const SelectableBlockId(0))!
            .projection
            .renderLength,
        23,
      );
    });

    testWidgets('共享一次 scanInlineSyntax 缓存并隔离仅 marks 变化；覆盖显式链接、自动裸链与 inline code', (
      tester,
    ) async {
      // 1. 同一不可变 EditableTextContent 跨 IrActiveBlockBuffer / toInlines / EditableParagraph(含剧透) 只扫描 1 次。
      final sharedContent = EditableTextContent(
        text: '[spoiler]剧透[/spoiler] 与 [显式](https://a.com) 和 `**code**`',
      );
      final sharedBlock = TextBlock(id: 'shared', content: sharedContent);
      final buffer = IrActiveBlockBuffer.fromPair(
        blockId: 'shared',
        baseContent: sharedContent,
        sourceContent: sharedContent,
        revealOffset: 0,
      );

      debugScanInlineSyntaxCount = 0;
      expect(buffer.syntaxHits, isNotEmpty);
      sharedContent.toInlines(
        forEditing: true,
        syntaxHighlight: true,
        hideUnrevealedDelimiters: true,
        revealMarkdownAt: 0,
      );

      int? revealAt = 0;
      late StateSetter setHostState;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                setHostState = setState;
                return EditableParagraph(
                  block: sharedBlock,
                  documentOrder: 0,
                  baseStyle: const TextStyle(fontSize: 16, height: 1.5),
                  syntaxHighlight: true,
                  hideUnrevealedDelimiters: true,
                  revealMarkdownAt: revealAt,
                );
              },
            ),
          ),
        ),
      );
      await tester.pump();
      expect(
        debugScanInlineSyntaxCount,
        1,
        reason: 'IrActiveBlockBuffer / toInlines / EditableParagraph / spoiler 边框必须共用同一份扫描缓存',
      );

      // 在 inline code `**code**` 内部微移（跨越字面 `**`）不得重 flatten。
      final codeStart = sharedContent.text.indexOf('`**code**`');
      setHostState(() => revealAt = codeStart + 1);
      await tester.pump();
      debugEditableParagraphFlattenCount = 0;
      for (var off = codeStart; off <= codeStart + '`**code**`'.length; off++) {
        setHostState(() => revealAt = off);
        await tester.pump();
      }
      expect(debugEditableParagraphFlattenCount, 0);
      expect(debugScanInlineSyntaxCount, 1);

      // 显式链接 `[显式](https://a.com)` 内部微移不重 flatten，跨出边界触发重 flatten。
      final linkStart = sharedContent.text.indexOf('[显式]');
      final linkLen = '[显式](https://a.com)'.length;
      setHostState(() => revealAt = linkStart);
      await tester.pump();
      debugEditableParagraphFlattenCount = 0;
      setHostState(() => revealAt = linkStart + linkLen);
      await tester.pump();
      expect(debugEditableParagraphFlattenCount, 0);
      setHostState(() => revealAt = linkStart + linkLen + 1);
      await tester.pump();
      expect(debugEditableParagraphFlattenCount, 1);

      // 2. 自动裸链 vs 显式链接 mark：自动裸链被 revealableMarksAt 排除，进出不触发重 flatten；
      //    显式不可往返链接 mark 进出必触发重 flatten。
      final bareAndExplicit = EditableTextContent(
        text: '看 https://auto.dev 与 点击这里',
        marks: const [
          MarkSpan(
            start: 2,
            end: 18,
            kind: MarkKind.link,
            attr: 'https://auto.dev',
            isAutoLink: true,
          ),
          MarkSpan(
            start: 21,
            end: 25,
            kind: MarkKind.link,
            attr: 'https://explicit.dev',
            isAutoLink: false,
          ),
        ],
      );
      var activeBlock = TextBlock(id: 'links', content: bareAndExplicit);
      revealAt = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                setHostState = setState;
                return EditableParagraph(
                  block: activeBlock,
                  documentOrder: 0,
                  baseStyle: const TextStyle(fontSize: 16, height: 1.5),
                  syntaxHighlight: true,
                  hideUnrevealedDelimiters: true,
                  revealMarkdownAt: revealAt,
                );
              },
            ),
          ),
        ),
      );
      await tester.pump();

      debugEditableParagraphFlattenCount = 0;
      // 进出自动裸链 [2, 18]：0 重 flatten。
      for (final off in [2, 10, 18, 19]) {
        setHostState(() => revealAt = off);
        await tester.pump();
      }
      expect(debugEditableParagraphFlattenCount, 0);

      // 移入显式链接 mark [21, 25]：触发重 flatten；内部微移 0 重 flatten。
      setHostState(() => revealAt = 21);
      await tester.pump();
      expect(debugEditableParagraphFlattenCount, 1);
      for (final off in [22, 23, 25]) {
        setHostState(() => revealAt = off);
        await tester.pump();
      }
      expect(debugEditableParagraphFlattenCount, 1);

      // 3. 仅 marks 变化（相同纯文本）：必须独立缓存扫描结果并触发重 flatten。
      final sameTextPlain = EditableTextContent(text: '**bold**');
      final sameTextCode = EditableTextContent(
        text: '**bold**',
        marks: const [MarkSpan(start: 0, end: 8, kind: MarkKind.inlineCode)],
      );
      expect(scanInlineSyntax(sameTextPlain), hasLength(1));
      expect(scanInlineSyntax(sameTextCode), isEmpty);

      setHostState(() {
        activeBlock = TextBlock(id: 'links', content: sameTextPlain);
        revealAt = 3;
      });
      await tester.pump();
      debugEditableParagraphFlattenCount = 0;
      setHostState(() {
        activeBlock = TextBlock(id: 'links', content: sameTextCode);
      });
      await tester.pump();
      expect(debugEditableParagraphFlattenCount, 1);
    });

    testWidgets('hasOnlyEmojiLine 早退与 3/4 个 emoji、软换行、图片和 size mark 的 forceStrutHeight', (
      tester,
    ) async {
      const e1 = EmojiRun(name: 'a', url: '/a.png');
      const e2 = EmojiRun(name: 'b', url: '/b.png');
      const e3 = EmojiRun(name: 'c', url: '/c.png');
      const e4 = EmojiRun(name: 'd', url: '/d.png');
      const img = ImageRun(src: 'https://example.com/p.png');
      const mention = MentionRun(username: 'bob', href: '/u/bob');

      // 无 EmojiRun 原子：快速早退 false。
      expect(EditableTextContent(text: '纯文本').hasOnlyEmojiLine, isFalse);
      expect(
        EditableTextContent(text: kAtomChar, atoms: const {0: img}).hasOnlyEmojiLine,
        isFalse,
      );
      expect(
        EditableTextContent(
          text: kAtomChar,
          atoms: const {0: mention},
        ).hasOnlyEmojiLine,
        isFalse,
      );

      // 3 个 emoji（含软换行第二行文字）-> true；4 个 emoji 同行 -> false。
      final threeEmojiWithSoftBreak = EditableTextContent(
        text: '$kAtomChar $kAtomChar $kAtomChar\n普通文字',
        atoms: const {0: e1, 2: e2, 4: e3},
        softBreaks: const {5},
      );
      final fourEmojiSingleLine = EditableTextContent(
        text: '$kAtomChar$kAtomChar$kAtomChar$kAtomChar',
        atoms: const {0: e1, 1: e2, 2: e3, 3: e4},
      );
      expect(threeEmojiWithSoftBreak.hasOnlyEmojiLine, isTrue);
      expect(fourEmojiSingleLine.hasOnlyEmojiLine, isFalse);

      Future<bool?> pumpAndReadForceStrut(EditableTextContent content) async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: EditableParagraph(
                block: TextBlock(id: 'strut', content: content),
                documentOrder: 0,
                baseStyle: const TextStyle(fontSize: 16, height: 1.5),
                emojiImageBuilder: (_, _, _) => const SizedBox(width: 16, height: 16),
                imageContentBuilder: (_, _, _) => const SizedBox(width: 40, height: 40),
              ),
            ),
          ),
        );
        await tester.pump();
        final textWidget = tester.widget<Text>(find.byType(Text));
        return textWidget.strutStyle?.forceStrutHeight;
      }

      expect(await pumpAndReadForceStrut(threeEmojiWithSoftBreak), isFalse);
      expect(await pumpAndReadForceStrut(fourEmojiSingleLine), isTrue);
      expect(
        await pumpAndReadForceStrut(
          EditableTextContent(text: '图$kAtomChar', atoms: const {1: img}),
        ),
        isFalse,
      );
      expect(
        await pumpAndReadForceStrut(
          EditableTextContent(
            text: '大字',
            marks: const [MarkSpan(start: 0, end: 2, kind: MarkKind.size, attr: '180')],
          ),
        ),
        isFalse,
      );
      expect(
        await pumpAndReadForceStrut(
          EditableTextContent(
            text: '原字',
            marks: const [MarkSpan(start: 0, end: 2, kind: MarkKind.size, attr: '100')],
          ),
        ),
        isTrue,
      );
    });

    testWidgets('FluxdoEditor 集成下 IR 跨嵌套边界时 caret 同步更新且区段内微移不重 flatten', (
      tester,
    ) async {
      final state = EditorState(
        blocks: [
          TextBlock(
            id: 'ir_caret',
            content: EditableTextContent(text: 'a **bb *cc* dd** e'),
          ),
        ],
      )..mode = EditorMode.ir;
      addTearDown(state.dispose);

      final focusNode = FocusNode();
      addTearDown(focusNode.dispose);
      Rect? latestCaret;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: FluxdoEditor(
                state: state,
                focusNode: focusNode,
                autofocus: true,
                baseTextStyle: const TextStyle(fontSize: 16, height: 1.5),
                onCaretRectChanged: (rect) => latestCaret = rect,
              ),
            ),
          ),
        ),
      );
      focusNode.requestFocus();
      await tester.pump();
      await tester.pump();

      // 激活到块内并进入外层 strong 区间。
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'ir_caret', offset: 4),
        ),
      );
      await tester.pump();
      await tester.pump();
      final caretOuter1 = latestCaret;
      expect(caretOuter1, isNotNull);

      // 同一外层区间微移（offset 4 -> 5）：不重 flatten，但光标横坐标右移。
      debugEditableParagraphFlattenCount = 0;
      debugScanInlineSyntaxCount = 0;
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'ir_caret', offset: 5),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(debugEditableParagraphFlattenCount, 0);
      expect(debugScanInlineSyntaxCount, 0);
      expect(latestCaret, isNotNull);
      expect(latestCaret!.left, greaterThan(caretOuter1!.left));

      // 跨入内层 *cc* 边界：触发重 flatten，光标坐标继续准确同步。
      final innerOffset =
          state.displayBlockFor(state.blocks[0] as TextBlock).content.text.indexOf('*cc*') + 1;
      state.updateSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: 'ir_caret', offset: innerOffset),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(debugEditableParagraphFlattenCount, 1);
      expect(latestCaret, isNotNull);
    });
  });
}
