/// 编辑器模型、键盘输入与语义编辑层回归测试。
///
/// 覆盖：
/// - P0-1：首/末孤岛文档边界跳转、按词跨岛导航与孤岛粘贴/替换不生成非法折叠落岛；
/// - P0-2：`replaceBlockRange`、`replaceCrossBlockSelection`、`removeLink` 在 IR 模式重激活源缓冲；
/// - P0-3：无 `documentBinding` 时全部结构编辑通知与 IR 源缓冲/选区坐标原子一致；
/// - P0-4：IR 展开态选中行内图片原子归回 L1 坐标，及对象解析/删除/改原子/入网格兼容 L2 折算；
/// - 协同：IR 单块展开态非折叠选区格式化保留展开态与源选区；
/// - P1-7：`EditorState.insertSoftBreak()` 显式软换行契约；
/// - P1-8：容器边界退格/前删保护、列表父项合并子项提升、嵌套引用续行退格、带头卡片中间空行回车；
/// - P1-9：空段粘贴单块标题/列表/普通引用不多造空段并落块尾（保留卡片容器与孤岛逃生空段）；
/// - P2-10：分段模式空软行按普通 Enter 分段剥离尾随多余 `\n`；
/// - P2-11：IR 嵌套样式紧贴 `inlineCode` 连通簇无损往返不退化；
/// - P2-12：`deleteSelection()` 中 `irBuf` flush 前置到孤岛四象限归一之前。
library;

import 'package:flutter/foundation.dart' show debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/editor.dart';
import 'package:fluxdo_render/src/editor/input/editor_key_handler.dart';
import 'package:fluxdo_render/src/editor/model/inline_spin.dart';
import 'package:fluxdo_render/src/editor/model/ir_active_block_buffer.dart';
import 'package:fluxdo_render/src/editor/semantic_editor/semantic_editor.dart';
import 'package:fluxdo_render/src/node/node.dart';

TextBlock _tb(
  String id,
  String text, {
  List<MarkSpan> marks = const [],
  Map<int, InlineNode> atoms = const {},
  TextBlockKind kind = TextBlockKind.paragraph,
  int headingLevel = 1,
  bool ordered = false,
  int depth = 0,
  List<ContainerFrame> containers = const [],
}) => TextBlock(
  id: id,
  content: EditableTextContent(text: text, marks: marks, atoms: atoms),
  kind: kind,
  headingLevel: headingLevel,
  ordered: ordered,
  depth: depth,
  containers: containers,
);

IslandBlock _hr(String id, {List<ContainerFrame> containers = const []}) =>
    IslandBlock(
      id: id,
      node: HorizontalRuleNode(id: 'node_$id'),
      containers: containers,
    );

KeyEvent _keyDown(
  LogicalKeyboardKey logical,
  PhysicalKeyboardKey physical, {
  Duration timeStamp = const Duration(milliseconds: 10),
}) => KeyDownEvent(
  physicalKey: physical,
  logicalKey: logical,
  timeStamp: timeStamp,
);

KeyEvent _keyUp(
  LogicalKeyboardKey logical,
  PhysicalKeyboardKey physical, {
  Duration timeStamp = const Duration(milliseconds: 20),
}) => KeyUpEvent(
  physicalKey: physical,
  logicalKey: logical,
  timeStamp: timeStamp,
);

void _dispatchWithModifiers(
  EditorState state, {
  required LogicalKeyboardKey key,
  required PhysicalKeyboardKey physical,
  List<(LogicalKeyboardKey, PhysicalKeyboardKey)> modifiers = const [],
}) {
  final hw = HardwareKeyboard.instance;
  var t = 1;
  for (final (l, p) in modifiers) {
    final ev = _keyDown(l, p, timeStamp: Duration(milliseconds: t++));
    hw.handleKeyEvent(ev);
    handleEditorKeyEvent(state, ev, onEdited: () {});
  }
  final mainDown = _keyDown(key, physical, timeStamp: Duration(milliseconds: t++));
  hw.handleKeyEvent(mainDown);
  handleEditorKeyEvent(state, mainDown, onEdited: () {});
  final mainUp = _keyUp(key, physical, timeStamp: Duration(milliseconds: t++));
  hw.handleKeyEvent(mainUp);
  handleEditorKeyEvent(state, mainUp, onEdited: () {});
  for (final (l, p) in modifiers.reversed) {
    final ev = _keyUp(l, p, timeStamp: Duration(milliseconds: t++));
    hw.handleKeyEvent(ev);
    handleEditorKeyEvent(state, ev, onEdited: () {});
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    debugResetModifierState();
    HardwareKeyboard.instance.clearState();
  });

  group('P0-1: 键盘导航与剪贴板禁止生成非法折叠落岛', () {
    test('Windows Ctrl+Home/End 与 macOS Home/End/Cmd+↑/↓ 跳首末孤岛整选 0..1', () {
      final state = EditorState(
        blocks: [_hr('isl_first'), _tb('p_mid', 'hello world'), _hr('isl_last')],
      );
      addTearDown(state.dispose);

      // Windows 平台 Ctrl+Home / Ctrl+End
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'p_mid', offset: 5),
        ),
      );
      _dispatchWithModifiers(
        state,
        key: LogicalKeyboardKey.home,
        physical: PhysicalKeyboardKey.home,
        modifiers: const [
          (LogicalKeyboardKey.controlLeft, PhysicalKeyboardKey.controlLeft),
        ],
      );
      expect(
        state.selection,
        const EditorSelection(
          base: EditorPosition(blockId: 'isl_first', offset: 0),
          extent: EditorPosition(blockId: 'isl_first', offset: 1),
        ),
      );

      _dispatchWithModifiers(
        state,
        key: LogicalKeyboardKey.end,
        physical: PhysicalKeyboardKey.end,
        modifiers: const [
          (LogicalKeyboardKey.controlLeft, PhysicalKeyboardKey.controlLeft),
        ],
      );
      expect(
        state.selection,
        const EditorSelection(
          base: EditorPosition(blockId: 'isl_last', offset: 0),
          extent: EditorPosition(blockId: 'isl_last', offset: 1),
        ),
      );

      // 已单选首孤岛时按 Shift+Ctrl+Home 也不产生孤岛折叠选区
      state.updateSelection(
        const EditorSelection(
          base: EditorPosition(blockId: 'isl_first', offset: 0),
          extent: EditorPosition(blockId: 'isl_first', offset: 1),
        ),
      );
      _dispatchWithModifiers(
        state,
        key: LogicalKeyboardKey.home,
        physical: PhysicalKeyboardKey.home,
        modifiers: const [
          (LogicalKeyboardKey.controlLeft, PhysicalKeyboardKey.controlLeft),
          (LogicalKeyboardKey.shiftLeft, PhysicalKeyboardKey.shiftLeft),
        ],
      );
      expect(state.selection!.isCollapsed, isFalse);

      // macOS 平台 Home / End / Cmd+↑ / Cmd+↓
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'p_mid', offset: 3),
        ),
      );
      _dispatchWithModifiers(
        state,
        key: LogicalKeyboardKey.home,
        physical: PhysicalKeyboardKey.home,
      );
      expect(
        state.selection,
        const EditorSelection(
          base: EditorPosition(blockId: 'isl_first', offset: 0),
          extent: EditorPosition(blockId: 'isl_first', offset: 1),
        ),
      );

      _dispatchWithModifiers(
        state,
        key: LogicalKeyboardKey.end,
        physical: PhysicalKeyboardKey.end,
      );
      expect(
        state.selection,
        const EditorSelection(
          base: EditorPosition(blockId: 'isl_last', offset: 0),
          extent: EditorPosition(blockId: 'isl_last', offset: 1),
        ),
      );

      _dispatchWithModifiers(
        state,
        key: LogicalKeyboardKey.arrowUp,
        physical: PhysicalKeyboardKey.arrowUp,
        modifiers: const [
          (LogicalKeyboardKey.metaLeft, PhysicalKeyboardKey.metaLeft),
        ],
      );
      expect(
        state.selection,
        const EditorSelection(
          base: EditorPosition(blockId: 'isl_first', offset: 0),
          extent: EditorPosition(blockId: 'isl_first', offset: 1),
        ),
      );

      _dispatchWithModifiers(
        state,
        key: LogicalKeyboardKey.arrowDown,
        physical: PhysicalKeyboardKey.arrowDown,
        modifiers: const [
          (LogicalKeyboardKey.metaLeft, PhysicalKeyboardKey.metaLeft),
        ],
      );
      expect(
        state.selection,
        const EditorSelection(
          base: EditorPosition(blockId: 'isl_last', offset: 0),
          extent: EditorPosition(blockId: 'isl_last', offset: 1),
        ),
      );
    });

    test('Ctrl+←/→（Win）与 Option+←/→（macOS）跨入/离开孤岛禁止折叠落岛', () {
      final state = EditorState(
        blocks: [_tb('p0', 'alpha'), _hr('isl'), _tb('p2', 'beta')],
      );
      addTearDown(state.dispose);

      // Windows Ctrl+→ 从文本末跨入孤岛 → 整选 0..1
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'p0', offset: 5),
        ),
      );
      _dispatchWithModifiers(
        state,
        key: LogicalKeyboardKey.arrowRight,
        physical: PhysicalKeyboardKey.arrowRight,
        modifiers: const [
          (LogicalKeyboardKey.controlLeft, PhysicalKeyboardKey.controlLeft),
        ],
      );
      expect(
        state.selection,
        const EditorSelection(
          base: EditorPosition(blockId: 'isl', offset: 0),
          extent: EditorPosition(blockId: 'isl', offset: 1),
        ),
      );

      // 单选孤岛再按 Ctrl+→ → 离开孤岛落入 p2@0，不生成 isl@1..1
      _dispatchWithModifiers(
        state,
        key: LogicalKeyboardKey.arrowRight,
        physical: PhysicalKeyboardKey.arrowRight,
        modifiers: const [
          (LogicalKeyboardKey.controlLeft, PhysicalKeyboardKey.controlLeft),
        ],
      );
      expect(
        state.selection,
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'p2', offset: 0),
        ),
      );

      // macOS Option+← 从 p2@0 跨入孤岛 → 整选 0..1，再按 Option+← 离开至 p0@5
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      _dispatchWithModifiers(
        state,
        key: LogicalKeyboardKey.arrowLeft,
        physical: PhysicalKeyboardKey.arrowLeft,
        modifiers: const [
          (LogicalKeyboardKey.altLeft, PhysicalKeyboardKey.altLeft),
        ],
      );
      expect(
        state.selection,
        const EditorSelection(
          base: EditorPosition(blockId: 'isl', offset: 0),
          extent: EditorPosition(blockId: 'isl', offset: 1),
        ),
      );
      _dispatchWithModifiers(
        state,
        key: LogicalKeyboardKey.arrowLeft,
        physical: PhysicalKeyboardKey.arrowLeft,
        modifiers: const [
          (LogicalKeyboardKey.altLeft, PhysicalKeyboardKey.altLeft),
        ],
      );
      expect(
        state.selection,
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'p0', offset: 5),
        ),
      );
    });

    test('孤岛宿主粘贴孤岛与 replaceIsland 替换为孤岛均整选 0..1 禁止折叠落岛', () {
      final state = EditorState(blocks: [_hr('isl_0'), _tb('p_1', 'tail')]);
      addTearDown(state.dispose);

      // 构造防御态孤岛折叠光标，粘贴单孤岛片段
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'isl_0', offset: 1),
        ),
      );
      state.pasteBlocks([_hr('p_frag')]);
      final pasted = state.blocks[1] as IslandBlock;
      expect(
        state.selection,
        EditorSelection(
          base: EditorPosition(blockId: pasted.id, offset: 0),
          extent: EditorPosition(blockId: pasted.id, offset: 1),
        ),
      );

      // replaceIsland 替换为孤岛末块也整选 0..1
      state.replaceIsland(pasted.id, [_hr('p_rep')]);
      final replaced = state.blocks[1] as IslandBlock;
      expect(
        state.selection,
        EditorSelection(
          base: EditorPosition(blockId: replaced.id, offset: 0),
          extent: EditorPosition(blockId: replaced.id, offset: 1),
        ),
      );
    });
  });

  group('P0-2: IR 模式核心路径落回折叠 TextBlock 自动重激活 _irBuffer', () {
    test('replaceBlockRange / deleteEditorObject 落回含粗体邻段后恢复展开态', () {
      final state = EditorState(
        blocks: [
          _tb(
            'p0',
            '粗体段',
            marks: const [MarkSpan(start: 0, end: 2, kind: MarkKind.strong)],
          ),
          _tb('p1', '待删段'),
        ],
      )..mode = EditorMode.ir;
      addTearDown(state.dispose);

      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'p1', offset: 1),
        ),
      );
      expect(deleteEditorObject(state, const EditorBlockTarget('p1')), isTrue);

      final p0 = state.blocks.single as TextBlock;
      expect(state.isIrActiveBlock('p0'), isTrue);
      expect(state.displayBlockFor(p0).content.text, '**粗体**段');
      expect(state.selection!.extent, const EditorPosition(blockId: 'p0', offset: 7));
      expect(state.irEffectiveRevealOffsetFor('p0'), 7);
    });

    test('replaceCrossBlockSelection 直接输入与带中文 composing 均激活 _irBuffer 并正确映射坐标', () {
      final state = EditorState(
        blocks: [
          _tb(
            'p0',
            '粗体前缀',
            marks: const [MarkSpan(start: 0, end: 2, kind: MarkKind.strong)],
          ),
          _tb('p1', '后段内容'),
        ],
      )..mode = EditorMode.ir;
      addTearDown(state.dispose);

      // 1) 跨块直接输入
      state.updateSelection(
        const EditorSelection(
          base: EditorPosition(blockId: 'p0', offset: 3),
          extent: EditorPosition(blockId: 'p1', offset: 2),
        ),
      );
      expect(state.replaceCrossBlockSelection('新', caretOffset: 1), isTrue);
      final p0 = state.blocks.single as TextBlock;
      expect(state.displayBlockFor(p0).content.text, '**粗体**前新内容');
      expect(state.selection!.extent, const EditorPosition(blockId: 'p0', offset: 8));
      expect(state.irEffectiveRevealOffsetFor('p0'), 8);

      // 2) 撤回后带中文 composing 跨块替换：composing 同步平移到 L2 源坐标
      state.undo();
      state.updateSelection(
        const EditorSelection(
          base: EditorPosition(blockId: 'p0', offset: 3),
          extent: EditorPosition(blockId: 'p1', offset: 2),
        ),
      );
      expect(
        state.replaceCrossBlockSelection(
          'zhong',
          caretOffset: 5,
          composing: const TextRange(start: 0, end: 5),
        ),
        isTrue,
      );
      final afterComp = state.blocks.single as TextBlock;
      expect(state.displayBlockFor(afterComp).content.text, '**粗体**前zhong内容');
      expect(state.selection!.extent.offset, 12);
      expect(state.composing, const TextRange(start: 7, end: 12));
    });

    test('折叠光标 removeLink（普通链接 / LinkRun 原子 / 早退）均维持或重激活 _irBuffer', () {
      final state = EditorState(
        blocks: [
          _tb(
            'p0',
            '粗体 链接',
            marks: const [
              MarkSpan(start: 0, end: 2, kind: MarkKind.strong),
              MarkSpan(
                start: 3,
                end: 5,
                kind: MarkKind.link,
                attr: 'https://linux.do',
                isAutoLink: false,
              ),
            ],
          ),
        ],
      )..mode = EditorMode.ir;
      addTearDown(state.dispose);

      // 1) 光标在纯文本处早退：不应破坏既有 _irBuffer
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'p0', offset: 2),
        ),
      );
      state.removeLink();
      expect(
        state.displayBlockFor(state.blocks.single as TextBlock).content.text,
        '**粗体** [链接](https://linux.do)',
      );

      // 2) 光标落入链接内移除链接后，重新激活 _irBuffer，同行粗体仍展开
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'p0', offset: 9),
        ),
      );
      state.removeLink();
      final raw = state.blocks.single as TextBlock;
      expect(raw.content.marks.where((m) => m.kind == MarkKind.link), isEmpty);
      expect(state.displayBlockFor(raw).content.text, '**粗体** 链接');
      expect(state.irEffectiveRevealOffsetFor('p0'), isNotNull);

      // 3) LinkRun 原子移除后同样重激活 _irBuffer
      final atomState = EditorState(
        blocks: [
          _tb(
            'p0',
            '粗体\uFFFC',
            marks: const [MarkSpan(start: 0, end: 2, kind: MarkKind.strong)],
            atoms: const {
              2: LinkRun(
                href: 'https://linux.do',
                children: [TextRun('标题链')],
                editorLinkTitle: 't',
              ),
            },
          ),
        ],
      )..mode = EditorMode.ir;
      addTearDown(atomState.dispose);
      atomState.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'p0', offset: 3),
        ),
      );
      atomState.removeLink();
      expect(
        atomState
            .displayBlockFor(atomState.blocks.single as TextBlock)
            .content
            .text,
        '**粗体**标题链',
      );
      expect(atomState.selection!.extent.offset, 9);
    });
  });

  group('P0-3: IR 无 documentBinding 时结构编辑通知与最终状态原子一致', () {
    void assertAtomicNotification(EditorState state, void Function() op) {
      EditorSelection? lastNotifiedSel;
      String? lastNotifiedDisplay;
      int? lastNotifiedReveal;
      var count = 0;
      void listener() {
        count++;
        lastNotifiedSel = state.selection;
        final id = state.selection?.extent.blockId;
        final block = id == null ? null : state.textBlockById(id);
        lastNotifiedDisplay =
            block == null ? null : state.displayBlockFor(block).content.text;
        lastNotifiedReveal =
            id == null ? null : state.irEffectiveRevealOffsetFor(id);
      }

      state.addListener(listener);
      try {
        op();
      } finally {
        state.removeListener(listener);
      }
      expect(count, greaterThan(0), reason: '编辑应触发通知');
      final finalId = state.selection?.extent.blockId;
      final finalBlock = finalId == null ? null : state.textBlockById(finalId);
      final finalDisplay = finalBlock == null
          ? null
          : state.displayBlockFor(finalBlock).content.text;
      final finalReveal = finalId == null
          ? null
          : state.irEffectiveRevealOffsetFor(finalId);
      expect(lastNotifiedSel, state.selection, reason: '通知后不得静默改写 selection');
      expect(
        lastNotifiedDisplay,
        finalDisplay,
        reason: '通知后不得静默切换展示文本',
      );
      expect(
        lastNotifiedReveal,
        finalReveal,
        reason: '通知后不得静默改变 IR reveal 坐标',
      );
    }

    test('mergeWithPrevious / deleteSelection / pasteBlocks / replaceAtomAt / 列表降级 / 标题降级 / 岛旁插段全部原子一致', () {
      // 1) mergeWithPrevious（#282 典型复现）
      final sMerge = EditorState(
        blocks: [
          _tb(
            'p0',
            '粗体',
            marks: const [MarkSpan(start: 0, end: 2, kind: MarkKind.strong)],
          ),
          _tb('p1', '次段'),
        ],
      )..mode = EditorMode.ir;
      addTearDown(sMerge.dispose);
      sMerge.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'p1', offset: 0),
        ),
      );
      assertAtomicNotification(sMerge, () => sMerge.backspace());
      expect(sMerge.selection!.extent, const EditorPosition(blockId: 'p0', offset: 6));
      expect(
        sMerge.displayBlockFor(sMerge.blocks.single as TextBlock).content.text,
        '**粗体**次段',
      );

      // 2) deleteSelection（跨块删除落回粗体段）
      final sDel = EditorState(
        blocks: [
          _tb(
            'p0',
            '粗体甲',
            marks: const [MarkSpan(start: 0, end: 2, kind: MarkKind.strong)],
          ),
          _tb('p1', '乙丙'),
        ],
      )..mode = EditorMode.ir;
      addTearDown(sDel.dispose);
      sDel.updateSelection(
        const EditorSelection(
          base: EditorPosition(blockId: 'p0', offset: 2),
          extent: EditorPosition(blockId: 'p1', offset: 1),
        ),
      );
      assertAtomicNotification(sDel, () => sDel.deleteSelection());
      expect(sDel.selection!.extent, const EditorPosition(blockId: 'p0', offset: 6));

      // 3) pasteBlocks
      final sPaste = EditorState(
        blocks: [
          _tb(
            'p0',
            '粗体',
            marks: const [MarkSpan(start: 0, end: 2, kind: MarkKind.strong)],
          ),
        ],
      )..mode = EditorMode.ir;
      addTearDown(sPaste.dispose);
      sPaste.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'p0', offset: 2),
        ),
      );
      assertAtomicNotification(
        sPaste,
        () => sPaste.pasteBlocks([_tb('f0', '追加')]),
      );
      expect(sPaste.selection!.extent.offset, 8);

      // 4) replaceAtomAt
      final sAtom = EditorState(
        blocks: [
          _tb(
            'p0',
            '粗体\uFFFC',
            marks: const [MarkSpan(start: 0, end: 2, kind: MarkKind.strong)],
            atoms: const {
              2: LocalDateRun(date: '2026-01-01', fallbackText: '2026-01-01'),
            },
          ),
        ],
      )..mode = EditorMode.ir;
      addTearDown(sAtom.dispose);
      sAtom.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'p0', offset: 0),
        ),
      );
      assertAtomicNotification(
        sAtom,
        () => sAtom.replaceAtomAt(
          'p0',
          6,
          const LocalDateRun(date: '2026-12-31', fallbackText: '2026-12-31'),
        ),
      );
      expect(sAtom.selection!.extent.offset, 7);

      // 5) _updateBlockAttrs（标题首退格降级）
      final sHeading = EditorState(
        blocks: [
          _tb(
            'h0',
            '粗体',
            kind: TextBlockKind.heading,
            headingLevel: 2,
            marks: const [MarkSpan(start: 0, end: 2, kind: MarkKind.strong)],
          ),
        ],
      )..mode = EditorMode.ir;
      addTearDown(sHeading.dispose);
      sHeading.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'h0', offset: 0),
        ),
      );
      assertAtomicNotification(sHeading, () => sHeading.backspace());
      expect((sHeading.blocks.single as TextBlock).isParagraph, isTrue);

      // 6) _demoteListItemWithSubtree（列表项首退格降级）
      final sList = EditorState(
        blocks: [
          _tb(
            'l0',
            '粗体',
            kind: TextBlockKind.listItem,
            marks: const [MarkSpan(start: 0, end: 2, kind: MarkKind.strong)],
          ),
        ],
      )..mode = EditorMode.ir;
      addTearDown(sList.dispose);
      sList.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'l0', offset: 0),
        ),
      );
      assertAtomicNotification(sList, () => sList.backspace());
      expect((sList.blocks.single as TextBlock).isParagraph, isTrue);

      // 7) _insertParagraphNear
      final sNear = EditorState(blocks: [_hr('isl_0'), _tb('p1', '后')]);
      sNear.mode = EditorMode.ir;
      addTearDown(sNear.dispose);
      assertAtomicNotification(
        sNear,
        () => sNear.insertParagraphNearIsland('isl_0', after: true),
      );
      expect(sNear.isIrActiveBlock(sNear.selection!.extent.blockId), isTrue);
    });
  });

  group('P0-4 & #289: IR 展开态行内图片对象坐标系与选区格式化', () {
    test('IR 展开态选中同行行内图片原子自动归回 L1 坐标，对象解析/缩放/删除/旁落全链路正常', () {
      const img = ImageRun(src: 'https://example.com/pic.png', alt: '图');
      final state = EditorState(
        blocks: [
          _tb(
            'p0',
            '粗体\uFFFC',
            marks: const [MarkSpan(start: 0, end: 2, kind: MarkKind.strong)],
            atoms: const {2: img},
          ),
        ],
      )..mode = EditorMode.ir;
      addTearDown(state.dispose);

      // 光标先进入 '**粗体**' 展开态（源文本 '**粗体**\uFFFC'，图片在源偏移 6、L1 偏移 2）
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'p0', offset: 1),
        ),
      );
      expect(
        state.displayBlockFor(state.blocks.single as TextBlock).content.text,
        '**粗体**\uFFFC',
      );

      // 1) 在展开态未退出时直接以 L2 源坐标调 resolveEditorObject，应准确折算为 L1 坐标 2
      final resolvedFromL2 = resolveEditorObject(
        state,
        const EditorImageTarget('p0', 6, 'https://example.com/pic.png'),
      );
      expect(resolvedFromL2, isNotNull);
      expect(
        resolvedFromL2!.target,
        const EditorImageTarget('p0', 2, 'https://example.com/pic.png'),
      );
      expect(resolvedFromL2.selection, const EditorSelection(
        base: EditorPosition(blockId: 'p0', offset: 2),
        extent: EditorPosition(blockId: 'p0', offset: 3),
      ));

      // 2) 在展开态直接点击选中图片（传入源坐标 6..7），应安全退回 L1 坐标 2..3 并折叠
      state.updateSelection(
        const EditorSelection(
          base: EditorPosition(blockId: 'p0', offset: 6),
          extent: EditorPosition(blockId: 'p0', offset: 7),
        ),
      );
      expect(
        state.selection,
        const EditorSelection(
          base: EditorPosition(blockId: 'p0', offset: 2),
          extent: EditorPosition(blockId: 'p0', offset: 3),
        ),
      );
      expect(
        state.displayBlockFor(state.blocks.single as TextBlock).content.text,
        '粗体\uFFFC',
      );
      final resolved = resolveEditorObject(
        state,
        const EditorImageTarget('p0', 2, 'https://example.com/pic.png'),
      );
      expect(resolved, isNotNull);

      // 3) 图片改 alt/缩放（replaceAtomAt reselect=true）在展开态下直接传 L1 坐标亦正常
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'p0', offset: 1),
        ),
      );
      state.replaceAtomAt(
        'p0',
        2,
        const ImageRun(src: 'https://example.com/pic.png', alt: '新图'),
        reselect: true,
      );
      final updatedImg =
          (state.blocks.single as TextBlock).content.atoms[2] as ImageRun;
      expect(updatedImg.alt, '新图');

      // 4) 再次进入展开态后直接调 deleteEditorObject 删除图片：不误删正文、准确删图且一步可撤销
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'p0', offset: 1),
        ),
      );
      expect(
        deleteEditorObject(
          state,
          const EditorImageTarget('p0', 6, 'https://example.com/pic.png'),
        ),
        isTrue,
      );
      expect((state.blocks.single as TextBlock).content.text, '粗体');
      expect((state.blocks.single as TextBlock).content.atoms, isEmpty);
      state.undo();
      expect((state.blocks.single as TextBlock).content.atoms[2], isA<ImageRun>());

      // 5) 展开态下 addImageAtomToGrid 传 L2 或 L1 坐标均正常入网格
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'p0', offset: 1),
        ),
      );
      expect(addImageAtomToGrid(state, 'p0', 6), isTrue);
      expect(state.blocks.whereType<IslandBlock>(), hasLength(1));
    });

    test('IR 单块展开态非折叠选区 toggleMark / clearFormatting / applyLink / removeLink 保留展开态与源选区', () {
      final state = EditorState(
        blocks: [
          _tb(
            'p0',
            '加粗词 普通词',
            marks: const [MarkSpan(start: 0, end: 3, kind: MarkKind.strong)],
          ),
        ],
      )..mode = EditorMode.ir;
      addTearDown(state.dispose);

      // 光标先进入展开态，再在展开态选中 '加粗词'（源坐标 2..5）
      state.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'p0', offset: 1),
        ),
      );
      state.updateSelection(
        const EditorSelection(
          base: EditorPosition(blockId: 'p0', offset: 2),
          extent: EditorPosition(blockId: 'p0', offset: 5),
        ),
      );

      // 点斜体：保持展开态，源文本为 '***加粗词*** 普通词'，选区精准在 3..6
      state.toggleMark(MarkKind.em);
      expect(
        state.displayBlockFor(state.blocks.single as TextBlock).content.text,
        '***加粗词*** 普通词',
      );
      expect(
        state.selection,
        const EditorSelection(
          base: EditorPosition(blockId: 'p0', offset: 3),
          extent: EditorPosition(blockId: 'p0', offset: 6),
        ),
      );
      expect(state.irEffectiveRevealOffsetFor('p0'), 3);

      // 再点斜体：精准取消斜体并回落源坐标 2..5
      state.toggleMark(MarkKind.em);
      expect(
        state.displayBlockFor(state.blocks.single as TextBlock).content.text,
        '**加粗词** 普通词',
      );
      expect(
        state.selection,
        const EditorSelection(
          base: EditorPosition(blockId: 'p0', offset: 2),
          extent: EditorPosition(blockId: 'p0', offset: 5),
        ),
      );

      // 施加链接与移除链接同样保持展开态与准确选区
      state.applyLink('https://linux.do');
      expect(
        state.displayBlockFor(state.blocks.single as TextBlock).content.text,
        contains('[**加粗词**](https://linux.do)'),
      );
      state.removeLink();
      expect(
        state.displayBlockFor(state.blocks.single as TextBlock).content.text,
        '**加粗词** 普通词',
      );
      expect(
        state.selection,
        const EditorSelection(
          base: EditorPosition(blockId: 'p0', offset: 2),
          extent: EditorPosition(blockId: 'p0', offset: 5),
        ),
      );

      // clearFormatting 保持源选区在 '加粗词' 0..3
      state.clearFormatting();
      expect(
        state.displayBlockFor(state.blocks.single as TextBlock).content.text,
        '加粗词 普通词',
      );
      expect(
        state.selection,
        const EditorSelection(
          base: EditorPosition(blockId: 'p0', offset: 0),
          extent: EditorPosition(blockId: 'p0', offset: 3),
        ),
      );
    });
  });

  group('P1-7: EditorState.insertSoftBreak() 显式软换行契约', () {
    test('普通段连续两次 insertSoftBreak 不转硬分段；列表/引用/容器/标题内均纯插 \\n 不拆块', () {
      // 1) 普通段（无论 enterInsertsSoftBreak 开/关）连续两次均插 \n 不拆块
      for (final softPref in [false, true]) {
        final s = EditorState(blocks: [_tb('p0', '首行')])
          ..enterInsertsSoftBreak = softPref;
        addTearDown(s.dispose);
        s.updateSelection(
          const EditorSelection.collapsed(
            EditorPosition(blockId: 'p0', offset: 2),
          ),
        );
        s.insertSoftBreak();
        s.insertSoftBreak();
        expect(s.blocks, hasLength(1));
        expect((s.blocks.single as TextBlock).content.text, '首行\n\n');
      }

      // 2) 列表项 / 标题 / Quote / Details / Callout / QuoteCard 全部纯插 \n 不拆块
      final cases = <TextBlock>[
        _tb('b', '列表项', kind: TextBlockKind.listItem),
        _tb('b', '标题', kind: TextBlockKind.heading, headingLevel: 2),
        _tb('b', '引用', containers: const [QuoteFrame(groupId: 'q1')]),
        _tb(
          'b',
          '详情',
          containers: const [DetailsFrame(groupId: 'd1', summary: '头')],
        ),
        _tb(
          'b',
          '提示',
          containers: const [
            CalloutFrame(groupId: 'c1', kind: CalloutKind.note, typeRaw: 'note'),
          ],
        ),
        _tb(
          'b',
          '引用卡',
          containers: const [QuoteCardFrame(groupId: 'qc1', username: 'u')],
        ),
      ];
      for (final block in cases) {
        final s = EditorState(blocks: [block]);
        addTearDown(s.dispose);
        s.updateSelection(
          EditorSelection.collapsed(
            EditorPosition(blockId: block.id, offset: block.content.length),
          ),
        );
        s.insertSoftBreak();
        s.insertText('次行');
        expect(s.blocks, hasLength(1));
        final out = s.blocks.single as TextBlock;
        expect(out.content.text, '${block.content.text}\n次行');
        expect(out.kind, block.kind);
        expect(out.containers, block.containers);
      }

      // 3) 单选孤岛调 insertSoftBreak 建空段而不删孤岛
      final sIsl = EditorState(blocks: [_hr('isl'), _tb('p1', '后')]);
      addTearDown(sIsl.dispose);
      sIsl.updateSelection(
        const EditorSelection(
          base: EditorPosition(blockId: 'isl', offset: 0),
          extent: EditorPosition(blockId: 'isl', offset: 1),
        ),
      );
      sIsl.insertSoftBreak();
      expect(sIsl.blocks, hasLength(3));
      expect(sIsl.blocks.first, isA<IslandBlock>());
    });

    test('SemanticEditorSession 下列表与引用内 insertSoftBreak 生成 hard_break 且可撤销', () {
      final session = SemanticEditorSession(
        SemanticNode(
          'doc',
          content: [
            SemanticNode(
              'bullet_list',
              content: [
                SemanticNode(
                  'list_item',
                  content: [
                    SemanticNode(
                      'paragraph',
                      content: [SemanticNode('text', text: '条目')],
                    ),
                  ],
                ),
              ],
            ),
          ],
        ),
      );
      addTearDown(session.dispose);
      final e = session.editor;
      e.updateSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: e.blocks.single.id, offset: 2),
        ),
      );
      e.insertSoftBreak();
      expect(e.blocks, hasLength(1));
      expect((e.blocks.single as TextBlock).content.text, '条目\n');
      e.undo();
      expect((e.blocks.single as TextBlock).content.text, '条目');
    });
  });

  group('P1-8: 容器边界与列表退格/前删/空行回车 5 处结构保护', () {
    test('(a) 容器外有内容普通段段首 Backspace 不吸进前邻容器；空段正常删段回容器尾', () {
      final frames = <ContainerFrame>[
        const QuoteCardFrame(groupId: 'qc', username: 'sam'),
        const DetailsFrame(groupId: 'dt', summary: '折叠'),
        const CalloutFrame(groupId: 'co', kind: CalloutKind.note, typeRaw: 'note'),
      ];
      for (final frame in frames) {
        final s = EditorState(
          blocks: [
            _tb('c0', '卡片内文', containers: [frame]),
            _tb('p1', '外部正文'),
          ],
        );
        addTearDown(s.dispose);
        s.updateSelection(
          const EditorSelection.collapsed(
            EditorPosition(blockId: 'p1', offset: 0),
          ),
        );
        s.backspace();
        expect(s.blocks, hasLength(2), reason: '容器外有内容正文不得被吸进容器');
        expect((s.blocks[0] as TextBlock).content.text, '卡片内文');
        expect((s.blocks[1] as TextBlock).content.text, '外部正文');
        expect((s.blocks[1] as TextBlock).containers, isEmpty);

        // 清空外部段后再退格：删掉空段并落回容器末段尾
        final sEmpty = EditorState(
          blocks: [
            _tb('c0', '卡片内文', containers: [frame]),
            _tb('p1', ''),
          ],
        );
        addTearDown(sEmpty.dispose);
        sEmpty.updateSelection(
          const EditorSelection.collapsed(
            EditorPosition(blockId: 'p1', offset: 0),
          ),
        );
        sEmpty.backspace();
        expect(sEmpty.blocks, hasLength(1));
        expect(sEmpty.selection!.extent, const EditorPosition(blockId: 'c0', offset: 4));
      }
    });

    test('(b) 容器末段尾 Delete 不吸外部正文；容器前普通段尾 Delete 不抽出/抹掉容器首段', () {
      const det = DetailsFrame(groupId: 'dt', summary: '折叠');

      // 1) 容器末段尾按 Delete，后接有内容普通段 → 守住边界不吸进
      final sAfter = EditorState(
        blocks: [
          _tb('c0', '卡内', containers: const [det]),
          _tb('p1', '外部正文'),
        ],
      );
      addTearDown(sAfter.dispose);
      sAfter.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'c0', offset: 2),
        ),
      );
      sAfter.deleteForward();
      expect(sAfter.blocks, hasLength(2));
      expect((sAfter.blocks[0] as TextBlock).content.text, '卡内');
      expect((sAfter.blocks[1] as TextBlock).containers, isEmpty);

      // 2) 容器前有内容普通段尾按 Delete，后接容器首段 → 不抽出/抹掉容器
      final sBefore = EditorState(
        blocks: [
          _tb('p0', '前置正文'),
          _tb('c1', '卡内', containers: const [det]),
        ],
      );
      addTearDown(sBefore.dispose);
      sBefore.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'p0', offset: 4),
        ),
      );
      sBefore.deleteForward();
      expect(sBefore.blocks, hasLength(2));
      expect((sBefore.blocks[0] as TextBlock).content.text, '前置正文');
      expect((sBefore.blocks[1] as TextBlock).containers, const [det]);

      // 3) 容器前空普通段按 Delete → 仅移除空普通段并完整保留容器
      final sBeforeEmpty = EditorState(
        blocks: [
          _tb('p0', ''),
          _tb('c1', '卡内', containers: const [det]),
        ],
      );
      addTearDown(sBeforeEmpty.dispose);
      sBeforeEmpty.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'p0', offset: 0),
        ),
      );
      sBeforeEmpty.deleteForward();
      expect(sBeforeEmpty.blocks, hasLength(1));
      expect((sBeforeEmpty.blocks.single as TextBlock).containers, const [det]);
      expect(
        sBeforeEmpty.selection!.extent,
        const EditorPosition(blockId: 'c1', offset: 0),
      );
    });

    test('(c) 段尾 Delete 合并掉带缩进子项的列表父项时，子项同步提升不悬空跳级', () {
      final s = EditorState(
        blocks: [
          _tb('p0', '前段'),
          _tb('l1', '父项', kind: TextBlockKind.listItem, depth: 0),
          _tb('l2', '子项', kind: TextBlockKind.listItem, depth: 1),
          _tb('l3', '孙项', kind: TextBlockKind.listItem, depth: 2),
          _tb('l4', '兄项', kind: TextBlockKind.listItem, depth: 0),
        ],
      );
      addTearDown(s.dispose);
      s.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'p0', offset: 2),
        ),
      );
      s.deleteForward();

      expect(s.blocks, hasLength(4));
      expect((s.blocks[0] as TextBlock).content.text, '前段父项');
      expect((s.blocks[0] as TextBlock).isParagraph, isTrue);
      expect((s.blocks[1] as TextBlock).depth, 0);
      expect((s.blocks[2] as TextBlock).depth, 1);
      expect((s.blocks[3] as TextBlock).depth, 0);

      // 撤销一步完整恢复原缩进层级
      s.undo();
      expect(s.blocks, hasLength(5));
      expect((s.blocks[2] as TextBlock).depth, 1);
      expect((s.blocks[3] as TextBlock).depth, 2);
    });

    test('(d) 嵌套引用 [Q1, Q2] 后的外层 [Q1] 续行段首 Backspace 不被误踢出 Q1', () {
      const q1 = QuoteFrame(groupId: 'q1');
      const q2 = QuoteFrame(groupId: 'q2');
      final s = EditorState(
        blocks: [
          _tb('b0', '内层引用', containers: const [q1, q2]),
          _tb('b1', '外层续行', containers: const [q1]),
        ],
      );
      addTearDown(s.dispose);
      s.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'b1', offset: 0),
        ),
      );
      s.backspace();

      expect(s.blocks, hasLength(2));
      expect(
        (s.blocks[1] as TextBlock).containers,
        const [q1],
        reason: '续行非 Q1 首段，绝不能被踢出 Q1',
      );
      expect((s.blocks[0] as TextBlock).content.text, '内层引用');
      expect((s.blocks[1] as TextBlock).content.text, '外层续行');

      // 若 [Q1] 续行为空段，则删段并回落至内层末尾
      final sEmpty = EditorState(
        blocks: [
          _tb('b0', '内层引用', containers: const [q1, q2]),
          _tb('b1', '', containers: const [q1]),
        ],
      );
      addTearDown(sEmpty.dispose);
      sEmpty.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'b1', offset: 0),
        ),
      );
      sEmpty.backspace();
      expect(sEmpty.blocks, hasLength(1));
      expect(sEmpty.selection!.extent, const EditorPosition(blockId: 'b0', offset: 4));
    });

    test('(e) Details / QuoteCard / Callout 中间空行按 Enter 不一劈为二，末空行仍可退出', () {
      final cards = <ContainerFrame>[
        const DetailsFrame(groupId: 'd1', summary: '折叠头'),
        const QuoteCardFrame(groupId: 'qc1', username: 'alice'),
        const CalloutFrame(
          groupId: 'co1',
          kind: CalloutKind.warning,
          typeRaw: 'warning',
          title: '注意',
        ),
      ];
      for (final card in cards) {
        final s = EditorState(
          blocks: [
            _tb('b0', '上段', containers: [card]),
            _tb('b1', '', containers: [card]),
            _tb('b2', '下段', containers: [card]),
          ],
        );
        addTearDown(s.dispose);
        s.updateSelection(
          const EditorSelection.collapsed(
            EditorPosition(blockId: 'b1', offset: 0),
          ),
        );
        s.splitBlock();

        // 仍为同一张卡片（全部共享同一 groupId），未劈成两张同标题卡片
        expect(s.blocks, hasLength(4));
        final groupIds = s.blocks
            .map((b) => b.containers.single.groupId)
            .toSet();
        expect(groupIds, hasLength(1));

        // 卡片末尾空行按 Enter 仍正常弹出卡片退出
        final sTail = EditorState(
          blocks: [
            _tb('b0', '上段', containers: [card]),
            _tb('b1', '', containers: [card]),
          ],
        );
        addTearDown(sTail.dispose);
        sTail.updateSelection(
          const EditorSelection.collapsed(
            EditorPosition(blockId: 'b1', offset: 0),
          ),
        );
        sTail.splitBlock();
        expect(sTail.blocks, hasLength(2));
        expect(sTail.blocks[0].containers, [card]);
        expect(sTail.blocks[1].containers, isEmpty);
      }
    });
  });

  group('P1-9: 空段粘贴单块标题/列表/普通引用不多造空段并落块尾', () {
    test('裸 pasteBlocks（WYSIWYG & IR）与卡片容器/孤岛逃生契约并存', () {
      for (final mode in EditorMode.values) {
        // 1) 空段粘贴单块标题
        final sHeading = EditorState.fromTexts([''])..mode = mode;
        addTearDown(sHeading.dispose);
        sHeading.updateSelection(
          EditorSelection.collapsed(
            EditorPosition(blockId: sHeading.blocks.single.id, offset: 0),
          ),
        );
        sHeading.pasteBlocks([
          _tb('f', '粘贴标题', kind: TextBlockKind.heading, headingLevel: 2),
        ]);
        expect(sHeading.blocks, hasLength(1));
        final h = sHeading.blocks.single as TextBlock;
        expect(h.isHeading, isTrue);
        expect(h.headingLevel, 2);
        expect(h.content.text, '粘贴标题');
        expect(
          sHeading.selection!.extent,
          EditorPosition(blockId: h.id, offset: 4),
        );

        // 2) 空段粘贴单块列表项
        final sList = EditorState.fromTexts([''])..mode = mode;
        addTearDown(sList.dispose);
        sList.updateSelection(
          EditorSelection.collapsed(
            EditorPosition(blockId: sList.blocks.single.id, offset: 0),
          ),
        );
        sList.pasteBlocks([
          _tb('f', '列表项', kind: TextBlockKind.listItem),
        ]);
        expect(sList.blocks, hasLength(1));
        final li = sList.blocks.single as TextBlock;
        expect(li.isListItem, isTrue);
        expect(sList.selection!.extent, EditorPosition(blockId: li.id, offset: 3));

        // 3) 空段粘贴单块普通引用
        final sQuote = EditorState.fromTexts([''])..mode = mode;
        addTearDown(sQuote.dispose);
        sQuote.updateSelection(
          EditorSelection.collapsed(
            EditorPosition(blockId: sQuote.blocks.single.id, offset: 0),
          ),
        );
        sQuote.pasteBlocks([
          _tb('f', '引用文', containers: const [QuoteFrame(groupId: 'q')]),
        ]);
        expect(sQuote.blocks, hasLength(1));
        final q = sQuote.blocks.single as TextBlock;
        expect(q.containers.single, isA<QuoteFrame>());
        expect(sQuote.selection!.extent, EditorPosition(blockId: q.id, offset: 3));

        // 4) 空段粘贴 QuoteCard / Details / 孤岛仍保留尾随顶层空段
        final sCard = EditorState.fromTexts([''])..mode = mode;
        addTearDown(sCard.dispose);
        sCard.updateSelection(
          EditorSelection.collapsed(
            EditorPosition(blockId: sCard.blocks.single.id, offset: 0),
          ),
        );
        sCard.pasteBlocks([
          _tb(
            'f',
            '详情内容',
            containers: const [DetailsFrame(groupId: 'd', summary: '头')],
          ),
        ]);
        expect(sCard.blocks, hasLength(2));
        expect(sCard.blocks.last.containers, isEmpty);
      }
    });

    test('SemanticEditorSession insertFragmentAtSelection 与 pasteBlocks 均不多造空段且不污染后续块', () {
      for (final mode in EditorMode.values) {
        // 1) insertFragmentAtSelection：单块标题 / 列表 / 普通引用
        final s1 = SemanticEditorSession(
          SemanticNode('doc', content: [SemanticNode('paragraph')]),
        );
        addTearDown(s1.dispose);
        s1.editor.mode = mode;
        s1.editor.updateSelection(
          EditorSelection.collapsed(
            EditorPosition(blockId: s1.editor.blocks.single.id, offset: 0),
          ),
        );
        s1.insertFragmentAtSelection(
          SemanticNode(
            'doc',
            content: [
              SemanticNode(
                'heading',
                attrs: const {'level': 2},
                content: [SemanticNode('text', text: '粘贴标题')],
              ),
            ],
          ),
        );
        expect(s1.editor.blocks, hasLength(1));
        expect(s1.tree.content, hasLength(1));
        expect(s1.tree.content.single.type, 'heading');
        expect(
          s1.editor.selection!.extent,
          EditorPosition(blockId: s1.editor.blocks.single.id, offset: 4),
        );

        // 列表片段
        final s2 = SemanticEditorSession(
          SemanticNode('doc', content: [SemanticNode('paragraph')]),
        );
        addTearDown(s2.dispose);
        s2.editor.mode = mode;
        s2.editor.updateSelection(
          EditorSelection.collapsed(
            EditorPosition(blockId: s2.editor.blocks.single.id, offset: 0),
          ),
        );
        s2.insertFragmentAtSelection(
          SemanticNode(
            'doc',
            content: [
              SemanticNode(
                'bullet_list',
                content: [
                  SemanticNode(
                    'list_item',
                    content: [
                      SemanticNode(
                        'paragraph',
                        content: [SemanticNode('text', text: '清单项')],
                      ),
                    ],
                  ),
                ],
              ),
            ],
          ),
        );
        expect(s2.editor.blocks, hasLength(1));
        expect(
          s2.editor.selection!.extent,
          EditorPosition(blockId: s2.editor.blocks.single.id, offset: 3),
        );

        // 普通引用片段
        final s3 = SemanticEditorSession(
          SemanticNode('doc', content: [SemanticNode('paragraph')]),
        );
        addTearDown(s3.dispose);
        s3.editor.mode = mode;
        s3.editor.updateSelection(
          EditorSelection.collapsed(
            EditorPosition(blockId: s3.editor.blocks.single.id, offset: 0),
          ),
        );
        s3.insertFragmentAtSelection(
          SemanticNode(
            'doc',
            content: [
              SemanticNode(
                'blockquote',
                content: [
                  SemanticNode(
                    'paragraph',
                    content: [SemanticNode('text', text: '引用段')],
                  ),
                ],
              ),
            ],
          ),
        );
        expect(s3.editor.blocks, hasLength(1));
        expect(
          s3.editor.selection!.extent,
          EditorPosition(blockId: s3.editor.blocks.single.id, offset: 3),
        );

        // 2) pasteBlocks 带后续带扩展属性段落：不造多余空段且后续段落属性完整保留
        final s4 = SemanticEditorSession(
          SemanticNode(
            'doc',
            content: [
              SemanticNode('paragraph'),
              SemanticNode(
                'paragraph',
                attrs: const {'keep': 'yes'},
                content: [SemanticNode('text', text: '后续段')],
              ),
            ],
          ),
        );
        addTearDown(s4.dispose);
        s4.editor.mode = mode;
        s4.editor.updateSelection(
          EditorSelection.collapsed(
            EditorPosition(blockId: s4.editor.blocks.first.id, offset: 0),
          ),
        );
        s4.editor.pasteBlocks([
          _tb('f_h', '新标题', kind: TextBlockKind.heading, headingLevel: 2),
        ]);
        expect(s4.editor.blocks, hasLength(2));
        expect(s4.tree.content.last.attrs['keep'], 'yes');
        expect(s4.tree.content.last.textContent, '后续段');
      }
    });
  });

  group('P2-10: 分段模式空软行按普通 Enter 分段剥离尾随多余 \\n', () {
    test('裸 EditorState 与 SemanticEditorSession 下前段不残留 \\n 且单步可撤销', () {
      final s = EditorState(blocks: [_tb('p0', '第一行\n')]);
      addTearDown(s.dispose);
      s.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'p0', offset: 4),
        ),
      );
      s.splitBlock();
      expect(s.blocks, hasLength(2));
      expect((s.blocks[0] as TextBlock).content.text, '第一行');
      expect((s.blocks[1] as TextBlock).content.text, '');
      s.undo();
      expect(s.blocks, hasLength(1));
      expect((s.blocks.single as TextBlock).content.text, '第一行\n');

      // 连续两个 \n\n 按一次 Enter 只剥离紧邻的 1 个 \n
      final sDouble = EditorState(blocks: [_tb('p0', '第一行\n\n')]);
      addTearDown(sDouble.dispose);
      sDouble.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'p0', offset: 5),
        ),
      );
      sDouble.splitBlock();
      expect(sDouble.blocks, hasLength(2));
      expect((sDouble.blocks[0] as TextBlock).content.text, '第一行\n');
      expect((sDouble.blocks[1] as TextBlock).content.text, '');

      // SemanticEditorSession 下同样无拒编且单步可撤销
      final session = SemanticEditorSession(
        SemanticNode(
          'doc',
          content: [
            SemanticNode(
              'paragraph',
              content: [
                SemanticNode('text', text: '第一行'),
                SemanticNode('hard_break'),
              ],
            ),
          ],
        ),
      );
      addTearDown(session.dispose);
      final e = session.editor;
      e.updateSelection(
        EditorSelection.collapsed(
          EditorPosition(blockId: e.blocks.single.id, offset: 4),
        ),
      );
      e.splitBlock();
      expect(e.blocks, hasLength(2));
      expect((e.blocks[0] as TextBlock).content.text, '第一行');
      expect((e.blocks[1] as TextBlock).content.text, '');
      e.undo();
      expect(e.blocks, hasLength(1));
      expect((e.blocks.single as TextBlock).content.text, '第一行\n');
    });
  });

  group('P2-11: IR 嵌套样式紧贴 inlineCode 连通簇不退化', () {
    test('strong[1,3)+em[2,3)+inlineCode[3,4) 完整物化且可无损往返，*a**b 仍拒绝', () {
      final block = _tb(
        'p0',
        'a粗斜c',
        marks: const [
          MarkSpan(start: 1, end: 3, kind: MarkKind.strong),
          MarkSpan(start: 2, end: 3, kind: MarkKind.em),
          MarkSpan(start: 3, end: 4, kind: MarkKind.inlineCode),
        ],
      );
      final derived = IrActiveBlockBuffer.derive(block, foldedCarets: const [2]);
      expect(derived.buffer.sourceContent.text, 'a**粗*斜***`c`');
      expect(
        derived.buffer.sourceContent.marks,
        isEmpty,
        reason: '内层 em 不得退化为非物化残留 mark',
      );
      expect(
        derived.buffer.syntaxHits.map((h) => h.kind).toSet(),
        {MarkKind.strong, MarkKind.em, MarkKind.inlineCode},
      );

      final folded = derived.buffer.fold(carets: derived.sourceCarets);
      expect(folded.content.text, 'a粗斜c');
      expect(folded.content.marks, hasLength(3));
      expect(
        folded.content.marks.map((m) => (m.kind, m.start, m.end)).toSet(),
        const {
          (MarkKind.strong, 1, 3),
          (MarkKind.em, 2, 3),
          (MarkKind.inlineCode, 3, 4),
        },
      );

      // 孤立 *a**b 仍严格拒绝（不误折 em）
      final rejected = spinInlineMarks(
        EditableTextContent(text: '*a**b'),
        caret: 5,
        guardAtCaret: false,
      );
      expect(rejected.content.marks, isEmpty);
      expect(rejected.content.text, '*a**b');
    });
  });

  group('P2-12: deleteSelection 将 irBuf flush 前置到孤岛四象限归一之前', () {
    test('IR 活跃态跨块选区止于孤岛前 (@0) 或起于孤岛后 (@1) 删除时保留孤岛', () {
      // 1) 止于孤岛前（textA@2 -> islandB@0），且此时 p0 处于 IR 活跃缓冲态
      final s1 = EditorState(
        blocks: [
          _tb(
            'p0',
            '粗体尾巴',
            marks: const [MarkSpan(start: 0, end: 2, kind: MarkKind.strong)],
          ),
          _hr('isl'),
          _tb('p2', '后段'),
        ],
      )..mode = EditorMode.ir;
      addTearDown(s1.dispose);
      // 先激活 p0 的 IR 源缓冲
      s1.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'p0', offset: 1),
        ),
      );
      // 再构造跨块选区 p0@6（L2 对应 L1@2）→ isl@0（止于孤岛前，孤岛应保留）
      s1.updateSelection(
        const EditorSelection(
          base: EditorPosition(blockId: 'p0', offset: 6),
          extent: EditorPosition(blockId: 'isl', offset: 0),
        ),
      );
      s1.deleteSelection();
      expect(s1.blocks, hasLength(3));
      expect(s1.blocks[1], isA<IslandBlock>());
      expect((s1.blocks[0] as TextBlock).content.text, '粗体');

      // 2) 起于孤岛后（islandA@1 -> textB@2），且此时 p1 处于 IR 活跃缓冲态
      final s2 = EditorState(
        blocks: [
          _hr('isl'),
          _tb(
            'p1',
            '粗体保留',
            marks: const [MarkSpan(start: 0, end: 2, kind: MarkKind.strong)],
          ),
        ],
      )..mode = EditorMode.ir;
      addTearDown(s2.dispose);
      s2.updateSelection(
        const EditorSelection.collapsed(
          EditorPosition(blockId: 'p1', offset: 1),
        ),
      );
      s2.updateSelection(
        const EditorSelection(
          base: EditorPosition(blockId: 'isl', offset: 1),
          extent: EditorPosition(blockId: 'p1', offset: 6),
        ),
      );
      s2.deleteSelection();
      expect(s2.blocks, hasLength(2));
      expect(s2.blocks[0], isA<IslandBlock>());
      expect((s2.blocks[1] as TextBlock).content.text, '保留');
    });
  });
}
