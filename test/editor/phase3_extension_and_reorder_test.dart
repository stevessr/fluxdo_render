/// Phase 3 引擎微内核扩展点与块级重排回归测试：
/// 1. FluxdoEditorExtension / EditorExtensionRegistry 优先级排序、按键拦截与透传、
///    transactionGuards 后置规范化与最大轮次防死循环、commands/inputRules/pasteHandlers 分发；
/// 2. moveCurrentBlock / moveBlockById / canMoveBlockById 全场景覆盖（段落、标题、孤岛块、
///    顶层容器整组、容器内部子块、嵌套容器、列表子树）；
/// 3. Alt+↑ / Alt+↓ 快捷键、macOS Alt 词级导航/删除零回归、单步 undo/redo、
///    IR 脏态自动 flush、SemanticEditorSession 语义树无损同步与门禁拒绝安全回滚。
library;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/editor.dart';
import 'package:fluxdo_render/fluxdo_render.dart'
    show
        CodeBlockNode,
        ImageGridNode,
        ImageRun,
        ParagraphNode,
        TableCellData,
        TableNode,
        TextRun;
import 'package:fluxdo_render/semantic_editor.dart';
import 'package:fluxdo_render/src/editor/input/editor_key_handler.dart';

EditorState _makeState(
  List<EditorBlock> blocks, {
  List<FluxdoEditorExtension> extensions = const [],
  EditorDocumentBinding? documentBinding,
}) {
  final state = EditorState(
    blocks: blocks,
    extensions: extensions,
    documentBinding: documentBinding,
  );
  addTearDown(state.dispose);
  return state;
}

TextBlock _tb(
  String id,
  String text, {
  TextBlockKind kind = TextBlockKind.paragraph,
  int headingLevel = 1,
  bool ordered = false,
  int depth = 0,
  List<ContainerFrame> containers = const [],
  List<MarkSpan> marks = const [],
}) => TextBlock(
  id: id,
  content: EditableTextContent(text: text, marks: marks),
  kind: kind,
  headingLevel: headingLevel,
  ordered: ordered,
  depth: depth,
  containers: containers,
);

List<String> _ids(EditorState s) => [for (final b in s.blocks) b.id];

List<String> _texts(EditorState s) => [
  for (final b in s.blocks)
    if (b is TextBlock) b.content.text else '<island:${b.id}>',
];

class _RejectMoveBinding implements EditorDocumentBinding, EditorDocumentIntentBinding {
  @override
  Object prepare(Object? previousState, List<EditorBlock> normalizedBlocks) {
    return normalizedBlocks;
  }

  @override
  Object prepareWithIntent(
    Object? previousState,
    List<EditorBlock> normalizedBlocks,
    EditorStructureIntent intent,
  ) {
    if (intent.command == 'moveBlock') {
      throw const EditorDocumentRejection(
        '测试门禁拒绝重排',
        code: 'semantic_unsupported',
      );
    }
    return normalizedBlocks;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  tearDown(() {
    debugResetModifierState();
  });

  group('FluxdoEditorExtension 扩展点协议', () {
    test('注册表按优先级降序与注册先后稳定排序，支持覆盖与注销', () {
      final state = _makeState(
        [_tb('e_0', 'hello')],
        extensions: const [
          FluxdoEditorExtension(id: 'low', priority: -5),
          FluxdoEditorExtension(id: 'midA', priority: 0),
          FluxdoEditorExtension(id: 'high', priority: 20),
          FluxdoEditorExtension(id: 'midB', priority: 0),
        ],
      );
      expect(
        state.extensions.all.map((e) => e.id).toList(),
        ['high', 'midA', 'midB', 'low'],
      );
      expect(state.extensions.contains('high'), isTrue);
      expect(state.extensions.byId('low')?.priority, -5);

      // 同 id 覆盖提升优先级
      state.registerExtension(
        const FluxdoEditorExtension(id: 'low', priority: 100),
      );
      expect(
        state.extensions.all.map((e) => e.id).toList(),
        ['low', 'high', 'midA', 'midB'],
      );

      // 注销
      expect(state.unregisterExtension('high'), isTrue);
      expect(state.unregisterExtension('nonexistent'), isFalse);
      expect(state.extensions.all.map((e) => e.id).toList(), [
        'low',
        'midA',
        'midB',
      ]);

      // 空注册表零开关
      state.extensions.clear();
      expect(state.extensions.isEmpty, isTrue);
      expect(state.extensions.hasKeyHandlers, isFalse);
      expect(state.extensions.hasTransactionGuards, isFalse);
      expect(state.extensions.hasInputRules, isFalse);
      expect(state.extensions.hasPasteHandlers, isFalse);
      expect(state.extensions.hasCommands, isFalse);
    });

    testWidgets('keyHandlers 按优先级拦截与透传，composing 时不抢占', (tester) async {
      final trace = <String>[];
      var editedCount = 0;

      final extLow = FluxdoEditorExtension(
        id: 'low',
        priority: 1,
        keyHandlers: [
          (state, event, onEdited) {
            trace.add('low:${event.logicalKey.keyLabel}');
            if (event.logicalKey == LogicalKeyboardKey.f2) {
              state.insertText('LOW');
              onEdited();
              return KeyEventResult.handled;
            }
            return KeyEventResult.ignored;
          },
        ],
      );
      final extHigh = FluxdoEditorExtension(
        id: 'high',
        priority: 10,
        keyHandlers: [
          (state, event, onEdited) {
            trace.add('high:${event.logicalKey.keyLabel}');
            if (event.logicalKey == LogicalKeyboardKey.f3) {
              state.insertText('HIGH');
              onEdited();
              return KeyEventResult.handled;
            }
            // F2 返回 ignored 透传给低优先级扩展
            return KeyEventResult.ignored;
          },
        ],
      );

      final state = _makeState(
        [_tb('e_0', '')],
        extensions: [extLow, extHigh],
      );
      state.updateSelection(
        const EditorSelection.collapsed(EditorPosition(blockId: 'e_0', offset: 0)),
      );

      // 1. 高优先级拦截 F3，低优先级不执行
      final r1 = handleEditorKeyEvent(
        state,
        const KeyDownEvent(
          physicalKey: PhysicalKeyboardKey.f3,
          logicalKey: LogicalKeyboardKey.f3,
          timeStamp: Duration.zero,
        ),
        onEdited: () => editedCount++,
      );
      expect(r1, KeyEventResult.handled);
      expect(editedCount, 1);
      expect((state.blocks.first as TextBlock).content.text, 'HIGH');
      expect(trace, ['high:F3']);

      // 2. 高优先级透传 F2 给低优先级拦截
      trace.clear();
      final r2 = handleEditorKeyEvent(
        state,
        const KeyDownEvent(
          physicalKey: PhysicalKeyboardKey.f2,
          logicalKey: LogicalKeyboardKey.f2,
          timeStamp: Duration.zero,
        ),
        onEdited: () => editedCount++,
      );
      expect(r2, KeyEventResult.handled);
      expect(editedCount, 2);
      expect((state.blocks.first as TextBlock).content.text, 'HIGHLOW');
      expect(trace, ['high:F2', 'low:F2']);

      // 3. 均返回 ignored 时透传至既有默认快捷键（Enter 分块）
      trace.clear();
      final r3 = handleEditorKeyEvent(
        state,
        const KeyDownEvent(
          physicalKey: PhysicalKeyboardKey.enter,
          logicalKey: LogicalKeyboardKey.enter,
          timeStamp: Duration.zero,
        ),
        onEdited: () => editedCount++,
      );
      expect(r3, KeyEventResult.handled);
      expect(state.blocks.length, 2);
      expect(trace, ['high:Enter', 'low:Enter']);

      // 4. KeyUpEvent 不触发扩展 keyHandlers
      trace.clear();
      final rUp = handleEditorKeyEvent(
        state,
        const KeyUpEvent(
          physicalKey: PhysicalKeyboardKey.f3,
          logicalKey: LogicalKeyboardKey.f3,
          timeStamp: Duration.zero,
        ),
        onEdited: () => editedCount++,
      );
      expect(rUp, KeyEventResult.ignored);
      expect(trace, isEmpty);

      // 5. composing 期间直接让路 IME，不调用扩展 keyHandlers
      trace.clear();
      state.imeReplace(
        state.blocks.first.id,
        0,
        0,
        'ni',
        caretOffset: 2,
        composing: const TextRange(start: 0, end: 2),
      );
      final rComp = handleEditorKeyEvent(
        state,
        const KeyDownEvent(
          physicalKey: PhysicalKeyboardKey.f3,
          logicalKey: LogicalKeyboardKey.f3,
          timeStamp: Duration.zero,
        ),
        onEdited: () => editedCount++,
      );
      expect(rComp, KeyEventResult.skipRemainingHandlers);
      expect(trace, isEmpty);
    });

    test('transactionGuards 按优先级执行后置规范化、合并为单步撤销且防止无限递归', () {
      // 1. 正常后置规范化：输入含 "foo" 自动规范为 "bar"，再由低优先级 guard 转为大写
      final passTrace = <String>[];
      final extA = FluxdoEditorExtension(
        id: 'norm-foo',
        priority: 10,
        transactionGuards: [
          (state, ctx) {
            passTrace.add('A:${ctx.pass}');
            final first = state.blocks.first as TextBlock;
            if (first.content.text.contains('foo')) {
              final replaced = first.content.text.replaceAll('foo', 'bar');
              state.replaceBlockRange(
                0,
                0,
                [first.copyWith(content: EditableTextContent(text: replaced))],
                selection: EditorSelection.collapsed(
                  EditorPosition(blockId: first.id, offset: replaced.length),
                ),
              );
            }
          },
        ],
      );
      final extB = FluxdoEditorExtension(
        id: 'upper-bar',
        priority: 1,
        transactionGuards: [
          (state, ctx) {
            passTrace.add('B:${ctx.pass}');
            final first = state.blocks.first as TextBlock;
            if (first.content.text == 'bar') {
              state.replaceBlockRange(
                0,
                0,
                [first.copyWith(content: EditableTextContent(text: 'BAR'))],
                selection: EditorSelection.collapsed(
                  EditorPosition(blockId: first.id, offset: 3),
                ),
              );
            }
          },
        ],
      );

      final state = _makeState([_tb('e_0', '')], extensions: [extB, extA]);
      state.updateSelection(
        const EditorSelection.collapsed(EditorPosition(blockId: 'e_0', offset: 0)),
      );
      var notifyCount = 0;
      state.addListener(() => notifyCount++);

      state.insertText('foo');
      expect((state.blocks.first as TextBlock).content.text, 'BAR');
      expect(notifyCount, 1, reason: '原事务与多轮守卫收敛仅触发单次通知');
      // 第 0 轮 A -> B 依次改写，第 1 轮均无修改收敛退出
      expect(passTrace, ['A:0', 'B:0', 'A:1', 'B:1']);

      // 单步 undo 直接回到空文本
      state.undo();
      expect((state.blocks.first as TextBlock).content.text, '');
      expect(state.canUndo, isFalse);

      // 2. 恶性无限递归守卫：达到 kMaxTransactionGuardPasses 上限强制停止
      var loopCount = 0;
      final badState = _makeState(
        [_tb('e_0', '')],
        extensions: [
          FluxdoEditorExtension(
            id: 'infinite-loop',
            transactionGuards: [
              (s, ctx) {
                loopCount++;
                s.insertText('!');
              },
            ],
          ),
        ],
      );
      badState.updateSelection(
        const EditorSelection.collapsed(EditorPosition(blockId: 'e_0', offset: 0)),
      );
      badState.insertText('x');
      expect(loopCount, kMaxTransactionGuardPasses);
      expect(
        (badState.blocks.first as TextBlock).content.text,
        'x${'!' * kMaxTransactionGuardPasses}',
      );
    });

    test('commands / inputRules / pasteHandlers 按优先级分发与覆盖', () {
      final state = _makeState(
        [_tb('e_0', 'init')],
        extensions: [
          FluxdoEditorExtension(
            id: 'low',
            priority: 1,
            commands: {
              'echo': (s, [args]) => 'low:$args',
              'onlyLow': (s, [args]) => 42,
            },
            inputRules: [
              (s, blockId, ch) => ch == '!',
            ],
            pasteHandlers: [
              (s, ctx) => ctx.plainText == 'LOW_PASTE',
            ],
          ),
          FluxdoEditorExtension(
            id: 'high',
            priority: 10,
            commands: {
              'echo': (s, [args]) => 'high:$args',
              'append': (s, [args]) {
                s.insertText(args as String);
                return (s.blocks.first as TextBlock).content.text;
              },
            },
            inputRules: [
              (s, blockId, ch) => ch == '@',
            ],
            pasteHandlers: [
              (s, ctx) => ctx.plainText == 'HIGH_PASTE',
            ],
          ),
        ],
      );
      state.updateSelection(
        const EditorSelection.collapsed(EditorPosition(blockId: 'e_0', offset: 4)),
      );

      expect(state.hasExtensionCommand('echo'), isTrue);
      expect(state.hasExtensionCommand('missing'), isFalse);
      expect(state.runExtensionCommand('echo', 'ok'), 'high:ok');
      expect(state.runExtensionCommand('onlyLow'), 42);
      expect(state.runExtensionCommand('missing'), isNull);
      expect(state.runExtensionCommand('append', '_ext'), 'init_ext');

      expect(state.extensions.dispatchInputRules(state, 'e_0', '@'), isTrue);
      expect(state.extensions.dispatchInputRules(state, 'e_0', '!'), isTrue);
      expect(state.extensions.dispatchInputRules(state, 'e_0', 'x'), isFalse);

      expect(
        state.extensions.dispatchPasteHandlers(
          state,
          const EditorPasteContext(plainText: 'HIGH_PASTE'),
        ),
        isTrue,
      );
      expect(
        state.extensions.dispatchPasteHandlers(
          state,
          const EditorPasteContext(plainText: 'LOW_PASTE'),
        ),
        isTrue,
      );
      expect(
        state.extensions.dispatchPasteHandlers(
          state,
          const EditorPasteContext(plainText: 'OTHER'),
        ),
        isFalse,
      );
    });
  });

  group('块级重排 moveCurrentBlock / moveBlockById / canMoveBlockById', () {
    test('普通段落、标题与孤岛块（代码块/表格/图片）上下重排、边界判定与单步 undo/redo', () {
      final codeIsland = IslandBlock(
        id: 'e_code',
        node: const CodeBlockNode(id: 'n_code', code: 'print(1)', language: 'dart'),
      );
      final tableIsland = IslandBlock(
        id: 'e_table',
        node: const TableNode(
          id: 'n_table',
          columnCount: 2,
          hasHeader: true,
          rows: [
            [
              TableCellData(
                isHeader: true,
                children: [ParagraphNode(id: 'c0', inlines: [TextRun('A')])],
              ),
              TableCellData(
                isHeader: true,
                children: [ParagraphNode(id: 'c1', inlines: [TextRun('B')])],
              ),
            ],
            [
              TableCellData(
                children: [ParagraphNode(id: 'c2', inlines: [TextRun('1')])],
              ),
              TableCellData(
                children: [ParagraphNode(id: 'c3', inlines: [TextRun('2')])],
              ),
            ],
          ],
        ),
      );
      final imageIsland = IslandBlock(
        id: 'e_grid',
        node: const ImageGridNode(
          id: 'n_grid',
          images: [
            ImageRun(src: 'https://example.com/1.png', alt: '1'),
            ImageRun(src: 'https://example.com/2.png', alt: '2'),
          ],
        ),
      );
      final state = _makeState([
        _tb('e_h1', '标题', kind: TextBlockKind.heading, headingLevel: 1),
        _tb('e_p1', '段落一'),
        codeIsland,
        tableIsland,
        imageIsland,
      ]);

      // 边界与非法参数检查
      expect(state.canMoveBlockById('e_h1', delta: -1), isFalse);
      expect(state.canMoveBlockById('e_h1', delta: 1), isTrue);
      expect(state.canMoveBlockById('e_grid', delta: 1), isFalse);
      expect(state.canMoveBlockById('e_grid', delta: -1), isTrue);
      expect(state.canMoveBlockById('e_p1', delta: 0), isFalse);
      expect(state.canMoveBlockById('unknown', delta: 1), isFalse);
      expect(state.moveBlockById('e_h1', delta: -1), isFalse);
      expect(state.moveBlockById('e_grid', delta: 1), isFalse);
      expect(state.moveBlockById('e_p1', delta: 0), isFalse);
      expect(state.moveCurrentBlock(delta: 1), isFalse, reason: '无选区返回 false');

      // 光标在段落一内部 offset=2，上移与标题互换，光标精确跟随
      state.updateSelection(
        const EditorSelection.collapsed(EditorPosition(blockId: 'e_p1', offset: 2)),
      );
      expect(state.moveCurrentBlock(delta: -1), isTrue);
      expect(_ids(state), ['e_p1', 'e_h1', 'e_code', 'e_table', 'e_grid']);
      expect(
        state.selection,
        const EditorSelection.collapsed(EditorPosition(blockId: 'e_p1', offset: 2)),
      );

      // 单选孤岛块（代码块），用 moveCurrentBlock 下移并与表格互换，保持孤岛整选态
      state.updateSelection(
        const EditorSelection(
          base: EditorPosition(blockId: 'e_code', offset: 0),
          extent: EditorPosition(blockId: 'e_code', offset: 1),
        ),
      );
      expect(state.moveCurrentBlock(delta: 1), isTrue);
      expect(_ids(state), ['e_p1', 'e_h1', 'e_table', 'e_code', 'e_grid']);
      expect(
        state.selection,
        const EditorSelection(
          base: EditorPosition(blockId: 'e_code', offset: 0),
          extent: EditorPosition(blockId: 'e_code', offset: 1),
        ),
      );

      // 图片网格孤岛上移
      expect(state.moveBlockById('e_grid', delta: -1), isTrue);
      expect(_ids(state), ['e_p1', 'e_h1', 'e_table', 'e_grid', 'e_code']);

      // 跨块选区不支持 moveCurrentBlock
      state.updateSelection(
        const EditorSelection(
          base: EditorPosition(blockId: 'e_p1', offset: 0),
          extent: EditorPosition(blockId: 'e_h1', offset: 1),
        ),
      );
      expect(state.moveCurrentBlock(delta: 1), isFalse);

      // 连续 3 次单步 undo 精准回退至初始态，redo 复原
      state.undo();
      expect(_ids(state), ['e_p1', 'e_h1', 'e_table', 'e_code', 'e_grid']);
      state.undo();
      expect(_ids(state), ['e_p1', 'e_h1', 'e_code', 'e_table', 'e_grid']);
      state.undo();
      expect(_ids(state), ['e_h1', 'e_p1', 'e_code', 'e_table', 'e_grid']);
      state.redo();
      expect(_ids(state), ['e_p1', 'e_h1', 'e_code', 'e_table', 'e_grid']);
    });

    test('顶层容器整组、容器内部子块与嵌套容器重排不劈裂容器', () {
      const q1 = QuoteFrame(groupId: 'q_1');
      const d1 = DetailsFrame(groupId: 'd_1', summary: '展开详情');
      const sp1 = SpoilerFrame(groupId: 'sp_1');

      final state = _makeState([
        _tb('p0', '顶段0'),
        _tb('q_a', '引用A', containers: const [q1]),
        _tb('q_b', '引用B', containers: const [q1]),
        _tb('d_a', '详情A', containers: const [d1]),
        _tb('sp_a', '剧透1', containers: const [d1, sp1]),
        _tb('sp_b', '剧透2', containers: const [d1, sp1]),
        _tb('p_end', '末段'),
      ]);

      // 1. 容器内相邻子块互换：q_b 上移到 q_a 前
      expect(state.moveBlockById('q_b', delta: -1), isTrue);
      expect(_ids(state), ['p0', 'q_b', 'q_a', 'd_a', 'sp_a', 'sp_b', 'p_end']);
      expect(state.blockById('q_b')!.containers, const [q1]);
      expect(state.blockById('q_a')!.containers, const [q1]);

      // 2. 容器首块继续上移：自动冒泡移动整个 Quote 容器组到 p0 前
      expect(state.moveBlockById('q_b', delta: -1), isTrue);
      expect(_ids(state), ['q_b', 'q_a', 'p0', 'd_a', 'sp_a', 'sp_b', 'p_end']);
      expect(state.canMoveBlockById('q_b', delta: -1), isFalse);

      // 3. 顶层段落 p0 下移：整体跨过 Details 容器组（含嵌套 Spoiler）
      expect(state.moveBlockById('p0', delta: 1), isTrue);
      expect(_ids(state), ['q_b', 'q_a', 'd_a', 'sp_a', 'sp_b', 'p0', 'p_end']);

      // 4. 嵌套容器内子块互换：sp_b 上移到 sp_a 前
      expect(state.moveBlockById('sp_b', delta: -1), isTrue);
      expect(_ids(state), ['q_b', 'q_a', 'd_a', 'sp_b', 'sp_a', 'p0', 'p_end']);
      expect(state.blockById('sp_b')!.containers, const [d1, sp1]);

      // 5. 嵌套容器首块继续上移：冒泡为整个 Spoiler 组在 Details 内与 d_a 互换
      expect(state.moveBlockById('sp_b', delta: -1), isTrue);
      expect(_ids(state), ['q_b', 'q_a', 'sp_b', 'sp_a', 'd_a', 'p0', 'p_end']);
      expect(state.blockById('sp_b')!.containers, const [d1, sp1]);
      expect(state.blockById('d_a')!.containers, const [d1]);
    });

    test('指定 containerGroupId 时整组移动多块容器、不互换内部子块并精确校验文首/文末边界', () {
      const q1 = QuoteFrame(groupId: 'q_multi');
      const d1 = DetailsFrame(groupId: 'd_outer', summary: '外层详情');
      const sp1 = SpoilerFrame(groupId: 'sp_inner');

      // 1. 文首多块容器 [> A, > B, C]：传 containerGroupId 上移禁用，下移整组越过 C 到文末后下移禁用
      final state = _makeState([
        _tb('q_a', '引用A', containers: const [q1]),
        _tb('q_b', '引用B', containers: const [q1]),
        _tb('p_c', '段落C'),
      ]);

      expect(
        state.canMoveBlockById('q_a', delta: -1, containerGroupId: q1.groupId),
        isFalse,
        reason: '文首多块容器不可上移',
      );
      expect(
        state.canMoveBlockById('q_b', delta: -1, containerGroupId: q1.groupId),
        isFalse,
        reason: '即使从容器次块查询，指定外层 containerGroupId 也不应误判为可与前兄互换',
      );
      expect(
        state.canMoveBlockById('q_a', delta: 1, containerGroupId: q1.groupId),
        isTrue,
      );
      expect(
        state.canMoveBlockById('q_a', delta: 1, containerGroupId: 'not_found'),
        isFalse,
        reason: '未命中的 containerGroupId 返回 false',
      );
      expect(
        state.moveBlockById('q_a', delta: 1, containerGroupId: 'not_found'),
        isFalse,
      );

      // 从首块 q_a 触发整组下移：保持 A、B 内部顺序不变，整组移至 p_c 之后
      expect(
        state.moveBlockById('q_a', delta: 1, containerGroupId: q1.groupId),
        isTrue,
      );
      expect(_ids(state), ['p_c', 'q_a', 'q_b']);

      // 现已处于文末：无论从 q_a 还是 q_b 查下移均应为 false
      expect(
        state.canMoveBlockById('q_a', delta: 1, containerGroupId: q1.groupId),
        isFalse,
        reason: '文末多块容器不可下移（绝不误换内部 A/B）',
      );
      expect(
        state.moveBlockById('q_a', delta: 1, containerGroupId: q1.groupId),
        isFalse,
      );
      expect(_ids(state), ['p_c', 'q_a', 'q_b']);

      // 从 q_b 整组上移回到文首，再用单步 undo/redo 验证撤销栈
      expect(
        state.moveBlockById('q_b', delta: -1, containerGroupId: q1.groupId),
        isTrue,
      );
      expect(_ids(state), ['q_a', 'q_b', 'p_c']);
      state.undo();
      expect(_ids(state), ['p_c', 'q_a', 'q_b']);
      state.undo();
      expect(_ids(state), ['q_a', 'q_b', 'p_c']);
      state.redo();
      expect(_ids(state), ['p_c', 'q_a', 'q_b']);

      // 2. 容器含深层列表子项 + 嵌套容器：传外层/内层 containerGroupId 各自按指定层整组移动
      final nested = _makeState([
        _tb('top', '顶段'),
        _tb('d_l0', '父项', kind: TextBlockKind.listItem, depth: 0, containers: const [d1]),
        _tb('d_l1', '子项', kind: TextBlockKind.listItem, depth: 1, containers: const [d1]),
        _tb('sp_1', '剧透1', containers: const [d1, sp1]),
        _tb('sp_2', '剧透2', containers: const [d1, sp1]),
        _tb('bot', '底段'),
      ]);

      // 指定内层 sp1：整组在 Details 内上移越过列表子树 [d_l0, d_l1]，不互换 sp_1/sp_2
      expect(
        nested.canMoveBlockById('sp_1', delta: 1, containerGroupId: sp1.groupId),
        isFalse,
        reason: 'sp1 已在父容器 Details 底部，不可下移',
      );
      expect(
        nested.moveBlockById('sp_1', delta: -1, containerGroupId: sp1.groupId),
        isTrue,
      );
      expect(_ids(nested), ['top', 'sp_1', 'sp_2', 'd_l0', 'd_l1', 'bot']);
      expect(
        nested.canMoveBlockById('sp_1', delta: -1, containerGroupId: sp1.groupId),
        isFalse,
        reason: 'sp1 已在父容器 Details 顶部，不越级拖动外层 Details',
      );

      // 以深层列表子项 d_l1 传外层 Details groupId：跳过深层列表限制，整组下移越过 bot
      expect(
        nested.moveBlockById('d_l1', delta: 1, containerGroupId: d1.groupId),
        isTrue,
      );
      expect(_ids(nested), ['top', 'bot', 'sp_1', 'sp_2', 'd_l0', 'd_l1']);
      expect(
        nested.canMoveBlockById('d_l1', delta: 1, containerGroupId: d1.groupId),
        isFalse,
      );
    });

    test('SemanticEditorSession 下多块容器传 containerGroupId 整组重排与单步 undo 无损同步', () {
      final doc = SemanticNode(
        'doc',
        content: [
          SemanticNode(
            'blockquote',
            attrs: {'qMeta': 'multi'},
            content: [
              SemanticNode('paragraph', content: [SemanticNode('text', text: '第一句')]),
              SemanticNode('paragraph', content: [SemanticNode('text', text: '第二句')]),
            ],
          ),
          SemanticNode('paragraph', content: [SemanticNode('text', text: '尾部段落')]),
        ],
      );
      final session = SemanticEditorSession(doc);
      addTearDown(session.dispose);
      final editor = session.editor;
      final initialMd = editor.exportMarkdown();
      final quoteFirstId = editor.blocks.first.id;
      final groupId = editor.blocks.first.containers.first.groupId;

      expect(
        editor.canMoveBlockById(quoteFirstId, delta: -1, containerGroupId: groupId),
        isFalse,
      );
      expect(
        editor.moveBlockById(quoteFirstId, delta: 1, containerGroupId: groupId),
        isTrue,
      );
      expect(session.tree.content.map((n) => n.type).toList(), [
        'paragraph',
        'blockquote',
      ]);
      expect(
        session.tree.content[1].content.map((n) => n.textContent).toList(),
        ['第一句', '第二句'],
      );
      expect(session.tree.content[1].attrs, {'qMeta': 'multi'});
      expect(
        editor.canMoveBlockById(quoteFirstId, delta: 1, containerGroupId: groupId),
        isFalse,
      );

      editor.undo();
      expect(session.tree.toJson(), doc.toJson());
      expect(editor.exportMarkdown(), initialMd);
    });

    test('列表项携带子项子树整体移动，深层子项仅在同父兄弟间互换', () {
      final state = _makeState([
        _tb('l1', '项1', kind: TextBlockKind.listItem, depth: 0),
        _tb('l1a', '子1a', kind: TextBlockKind.listItem, depth: 1),
        _tb('l1b', '子1b', kind: TextBlockKind.listItem, depth: 1),
        _tb('l2', '项2', kind: TextBlockKind.listItem, depth: 0),
        _tb('p', '正文'),
      ]);

      // 深层子项 l1a 不可越过父项上移，但可与同深度兄弟 l1b 下移互换
      expect(state.canMoveBlockById('l1a', delta: -1), isFalse);
      expect(state.canMoveBlockById('l1a', delta: 1), isTrue);
      expect(state.moveBlockById('l1a', delta: 1), isTrue);
      expect(_ids(state), ['l1', 'l1b', 'l1a', 'l2', 'p']);

      // 顶层列表项 l1 携带子树 [l1, l1b, l1a] 整体与 l2 互换
      expect(state.moveBlockById('l1', delta: 1), isTrue);
      expect(_ids(state), ['l2', 'l1', 'l1b', 'l1a', 'p']);

      // 正文 p 上移跨过整个 [l1, l1b, l1a] 子树，不拆散父子项
      expect(state.moveBlockById('p', delta: -1), isTrue);
      expect(_ids(state), ['l2', 'p', 'l1', 'l1b', 'l1a']);
    });

    test('连续打字后紧接重排，单步 undo 仅撤回重排并保留打字内容', () {
      final state = _makeState([_tb('e_0', 'A'), _tb('e_1', 'B')]);
      state.updateSelection(
        const EditorSelection.collapsed(EditorPosition(blockId: 'e_0', offset: 1)),
      );
      state.insertText('1');
      state.insertText('2');
      expect(_texts(state), ['A12', 'B']);

      expect(state.moveCurrentBlock(delta: 1), isTrue);
      expect(_texts(state), ['B', 'A12']);

      state.undo();
      expect(_texts(state), ['A12', 'B'], reason: '单步 undo 仅复原重排顺序');
      state.undo();
      expect(_texts(state), ['A', 'B'], reason: '再 undo 才撤回前序连续打字');
    });

    test('IR 模式展开态与脏态自动 flush 后重排且单步 undo 无损复原', () {
      final state = _makeState([
        _tb(
          'e_0',
          '粗体',
          marks: const [MarkSpan(start: 0, end: 2, kind: MarkKind.strong)],
        ),
        _tb('e_1', '二段'),
      ]);
      state.mode = EditorMode.ir;
      state.updateSelection(
        const EditorSelection.collapsed(EditorPosition(blockId: 'e_0', offset: 1)),
      );
      // 模拟 IME composing 产生 IR 脏缓冲（L1 blocks 仍为旧文本）
      state.imeReplace(
        'e_0',
        3,
        3,
        '字',
        caretOffset: 4,
        composing: const TextRange(start: 3, end: 4),
      );
      expect(
        (state.blocks.first as TextBlock).content.text,
        '粗体',
        reason: 'composing 期间尚未落盘 L1',
      );
      expect(
        state.displayBlockFor(state.blocks.first as TextBlock).content.text,
        '**粗字体**',
      );

      // 重排自动先 flush IR 脏缓冲，再互换块顺序
      expect(state.moveCurrentBlock(delta: 1), isTrue);
      expect(_ids(state), ['e_1', 'e_0']);
      final moved = state.blockById('e_0') as TextBlock;
      expect(moved.content.text, '粗字体');
      expect(
        moved.content.marks,
        const [MarkSpan(start: 0, end: 3, kind: MarkKind.strong)],
      );
      expect(state.isIrActiveBlock('e_0'), isTrue);

      // 单步 undo 回到重排与脏改写前
      state.undo();
      expect(_ids(state), ['e_0', 'e_1']);
      expect((state.blocks.first as TextBlock).content.text, '粗体');
    });

    test('SemanticEditorSession 绑定下重排与单步 undo/redo 同步语义树且无损保留未知属性', () {
      final doc = SemanticNode(
        'doc',
        attrs: {'docMeta': 'root-keep'},
        content: [
          SemanticNode(
            'heading',
            attrs: {'level': 2, 'hMeta': 'h2'},
            content: [SemanticNode('text', text: '小节标题')],
          ),
          SemanticNode(
            'paragraph',
            attrs: {'pMeta': 1},
            content: [
              SemanticNode(
                'text',
                text: '重点',
                marks: [SemanticMark('strong', {'markup': '**'})],
              ),
            ],
          ),
          SemanticNode(
            'code_block',
            attrs: {'params': 'dart', 'codeMeta': true},
            content: [SemanticNode('text', text: 'void main() {}')],
          ),
          SemanticNode(
            'blockquote',
            attrs: {'qMeta': 'q'},
            content: [
              SemanticNode(
                'paragraph',
                content: [SemanticNode('text', text: '引用一')],
              ),
              SemanticNode(
                'paragraph',
                content: [SemanticNode('text', text: '引用二')],
              ),
            ],
          ),
        ],
      );

      final session = SemanticEditorSession(doc);
      addTearDown(session.dispose);
      final editor = session.editor;
      final initialMd = editor.exportMarkdown();
      final ids = _ids(editor);
      expect(ids.length, 5); // heading, para, code_block, quote p1, quote p2

      // 1. 段落与代码块互换
      expect(editor.moveBlockById(ids[1], delta: 1), isTrue);
      expect(_ids(editor), [ids[0], ids[2], ids[1], ids[3], ids[4]]);
      expect(session.tree.content.map((n) => n.type).toList(), [
        'heading',
        'code_block',
        'paragraph',
        'blockquote',
      ]);
      expect(session.tree.attrs, {'docMeta': 'root-keep'});
      expect(session.tree.content[1].attrs, {'params': 'dart', 'codeMeta': true});
      expect(session.tree.content[2].attrs, {'pMeta': 1});

      // 2. 引用容器内两段互换
      expect(editor.moveBlockById(ids[4], delta: -1), isTrue);
      expect(
        session.tree.content[3].content.map((n) => n.textContent).toList(),
        ['引用二', '引用一'],
      );
      expect(session.tree.content[3].attrs, {'qMeta': 'q'});

      // 3. 引用整组上移越过段落
      expect(editor.moveBlockById(ids[4], delta: -1), isTrue);
      expect(session.tree.content.map((n) => n.type).toList(), [
        'heading',
        'code_block',
        'blockquote',
        'paragraph',
      ]);
      final reorderedMd = editor.exportMarkdown();
      expect(reorderedMd, isNot(initialMd));
      expect(reorderedMd.indexOf('引用二'), lessThan(reorderedMd.indexOf('**重点**')));

      // 4. 三步 undo 完整恢复语义树与 Markdown
      editor.undo();
      editor.undo();
      editor.undo();
      expect(session.tree.toJson(), doc.toJson());
      expect(editor.exportMarkdown(), initialMd);

      // 5. redo 恢复重排结果
      editor.redo();
      editor.redo();
      editor.redo();
      expect(editor.exportMarkdown(), reorderedMd);
    });

    test('文档绑定门禁拒绝重排时安全回滚全部状态并返回 false', () {
      final state = _makeState(
        [_tb('e_0', '甲'), _tb('e_1', '乙')],
        documentBinding: _RejectMoveBinding(),
      );
      state.mode = EditorMode.ir;
      state.updateSelection(
        const EditorSelection.collapsed(EditorPosition(blockId: 'e_0', offset: 1)),
      );
      state.imeReplace(
        'e_0',
        1,
        1,
        '脏',
        caretOffset: 2,
        composing: const TextRange(start: 1, end: 2),
      );
      final revBefore = state.docRevision;
      final selBefore = state.selection;

      expect(state.moveCurrentBlock(delta: 1), isFalse);
      expect(_ids(state), ['e_0', 'e_1']);
      expect(state.docRevision, revBefore, reason: '门禁拒绝后修订号不递增');
      expect(state.selection, selBefore, reason: '选区完整回滚');
      expect(state.canUndo, isFalse, reason: '拒绝操作不污染撤销栈');
      expect(
        state.displayBlockFor(state.blocks.first as TextBlock).content.text,
        '甲脏',
        reason: 'IR 脏缓冲同样被 runAtomicEdit 完整回滚',
      );
    });

    test('SemanticEditorSession 全岛文档自动虚拟落点不可与孤岛非法互换且安全回滚', () {
      final onlyIslandDoc = SemanticNode(
        'doc',
        content: [
          SemanticNode('horizontal_rule'),
        ],
      );
      final session = SemanticEditorSession(onlyIslandDoc);
      addTearDown(session.dispose);
      final editor = session.editor;
      expect(editor.blocks.length, 2); // IslandBlock + virtual semantic_pad
      final idsBefore = _ids(editor);
      final revBefore = editor.docRevision;

      expect(editor.moveBlockById(idsBefore.first, delta: 1), isFalse);
      expect(_ids(editor), idsBefore);
      expect(editor.docRevision, revBefore);
      expect(session.tree.toJson(), onlyIslandDoc.toJson());
    });
  });

  group('Alt+↑ / Alt+↓ 快捷键与 macOS Alt 词级操作回归守卫', () {
    testWidgets(
      'Windows/Linux 下 Alt+↑ / Alt+↓ 触发块级重排与 onEdited，Shift/Primary 组合不误触',
      variant: TargetPlatformVariant.only(TargetPlatform.windows),
      (tester) async {
        attachModifierKeyObserver();
        addTearDown(detachModifierKeyObserver);

        final state = _makeState([
          _tb('e_0', '一'),
          _tb('e_1', '二'),
          _tb('e_2', '三'),
        ]);
        state.updateSelection(
          const EditorSelection.collapsed(EditorPosition(blockId: 'e_1', offset: 1)),
        );
        var editedCount = 0;

        await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);

        // Alt + ArrowUp：二上移至首位
        final upRes = handleEditorKeyEvent(
          state,
          const KeyDownEvent(
            physicalKey: PhysicalKeyboardKey.arrowUp,
            logicalKey: LogicalKeyboardKey.arrowUp,
            timeStamp: Duration.zero,
          ),
          onEdited: () => editedCount++,
        );
        expect(upRes, KeyEventResult.handled);
        expect(editedCount, 1);
        expect(_ids(state), ['e_1', 'e_0', 'e_2']);

        // 已在顶再按 Alt + ArrowUp：消费按键但不误触 onEdited
        final topRes = handleEditorKeyEvent(
          state,
          const KeyDownEvent(
            physicalKey: PhysicalKeyboardKey.arrowUp,
            logicalKey: LogicalKeyboardKey.arrowUp,
            timeStamp: Duration.zero,
          ),
          onEdited: () => editedCount++,
        );
        expect(topRes, KeyEventResult.handled);
        expect(editedCount, 1);
        expect(_ids(state), ['e_1', 'e_0', 'e_2']);

        // Alt + Shift + ArrowDown：不触发重排
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        final shiftRes = handleEditorKeyEvent(
          state,
          const KeyDownEvent(
            physicalKey: PhysicalKeyboardKey.arrowDown,
            logicalKey: LogicalKeyboardKey.arrowDown,
            timeStamp: Duration.zero,
          ),
          onEdited: () => editedCount++,
        );
        expect(shiftRes, KeyEventResult.ignored);
        expect(editedCount, 1);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);

        // Alt + ArrowDown：二下移回第二位
        final downRes = handleEditorKeyEvent(
          state,
          const KeyDownEvent(
            physicalKey: PhysicalKeyboardKey.arrowDown,
            logicalKey: LogicalKeyboardKey.arrowDown,
            timeStamp: Duration.zero,
          ),
          onEdited: () => editedCount++,
        );
        await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);

        expect(downRes, KeyEventResult.handled);
        expect(editedCount, 2);
        expect(_ids(state), ['e_0', 'e_1', 'e_2']);
      },
    );

    testWidgets(
      'macOS 下 Alt+↑/↓ 重排生效，同时 Alt+Left/Right 按词移动与 Alt+Backspace/Delete 按词删除零回归',
      variant: TargetPlatformVariant.only(TargetPlatform.macOS),
      (tester) async {
        attachModifierKeyObserver();
        addTearDown(detachModifierKeyObserver);

        final state = _makeState([
          _tb('e_0', 'hello world'),
          _tb('e_1', 'second line'),
        ]);
        state.updateSelection(
          const EditorSelection.collapsed(
            EditorPosition(blockId: 'e_0', offset: 11),
          ),
        );
        var editedCount = 0;

        await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);

        // 1. macOS Alt+Left 按词左移
        final leftRes = handleEditorKeyEvent(
          state,
          const KeyDownEvent(
            physicalKey: PhysicalKeyboardKey.arrowLeft,
            logicalKey: LogicalKeyboardKey.arrowLeft,
            timeStamp: Duration.zero,
          ),
          onEdited: () => editedCount++,
        );
        expect(leftRes, KeyEventResult.handled);
        expect(state.selection!.extent.offset, 6);

        // 2. macOS Alt+Right 按词右移
        final rightRes = handleEditorKeyEvent(
          state,
          const KeyDownEvent(
            physicalKey: PhysicalKeyboardKey.arrowRight,
            logicalKey: LogicalKeyboardKey.arrowRight,
            timeStamp: Duration.zero,
          ),
          onEdited: () => editedCount++,
        );
        expect(rightRes, KeyEventResult.handled);
        expect(state.selection!.extent.offset, 11);

        // 3. macOS Alt+Backspace 按词前删
        final bsRes = handleEditorKeyEvent(
          state,
          const KeyDownEvent(
            physicalKey: PhysicalKeyboardKey.backspace,
            logicalKey: LogicalKeyboardKey.backspace,
            timeStamp: Duration.zero,
          ),
          onEdited: () => editedCount++,
        );
        expect(bsRes, KeyEventResult.handled);
        expect((state.blocks.first as TextBlock).content.text, 'hello ');

        // 4. macOS Alt+Delete 按词后删（光标放句首）
        state.updateSelection(
          const EditorSelection.collapsed(
            EditorPosition(blockId: 'e_0', offset: 0),
          ),
        );
        final delRes = handleEditorKeyEvent(
          state,
          const KeyDownEvent(
            physicalKey: PhysicalKeyboardKey.delete,
            logicalKey: LogicalKeyboardKey.delete,
            timeStamp: Duration.zero,
          ),
          onEdited: () => editedCount++,
        );
        expect(delRes, KeyEventResult.handled);
        expect((state.blocks.first as TextBlock).content.text, ' ');

        // 5. macOS Alt+ArrowDown 触发块级下移
        final moveRes = handleEditorKeyEvent(
          state,
          const KeyDownEvent(
            physicalKey: PhysicalKeyboardKey.arrowDown,
            logicalKey: LogicalKeyboardKey.arrowDown,
            timeStamp: Duration.zero,
          ),
          onEdited: () => editedCount++,
        );
        await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);

        expect(moveRes, KeyEventResult.handled);
        expect(_ids(state), ['e_1', 'e_0']);
      },
    );
  });
}
