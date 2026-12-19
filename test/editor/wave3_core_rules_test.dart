/// 波次 3（E3 + E7 + I5 + EditorBlock.containers）核心状态机、输入规则、
/// 容器孤岛与行内粘贴解析回归测试。
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/editor.dart';
import 'package:fluxdo_render/fluxdo_render.dart'
    show
        CalloutKind,
        CodeBlockNode,
        EmojiRun,
        HorizontalRuleNode,
        ImageRun,
        InlineNode,
        LinkRun;
import 'package:fluxdo_render/semantic_editor.dart';
import 'package:fluxdo_render/src/editor/input/input_rules.dart';
import 'package:fluxdo_render/src/editor/model/inline_markdown_parser.dart';

EditorState makeState(List<EditorBlock> blocks) {
  final s = EditorState(blocks: blocks);
  addTearDown(s.dispose);
  return s;
}

TextBlock tb(
  String id,
  String text, {
  List<MarkSpan> marks = const [],
  Map<int, InlineNode> atoms = const {},
  TextBlockKind kind = TextBlockKind.paragraph,
  int headingLevel = 1,
  bool ordered = false,
  int depth = 0,
  int listStart = 1,
  bool listLoose = false,
  List<ContainerFrame> containers = const [],
}) =>
    TextBlock(
      id: id,
      content: EditableTextContent(text: text, marks: marks, atoms: atoms),
      kind: kind,
      headingLevel: headingLevel,
      ordered: ordered,
      depth: depth,
      listStart: listStart,
      listLoose: listLoose,
      containers: containers,
    );

IslandBlock hrIsland(
  String id, {
  List<ContainerFrame> containers = const [],
}) =>
    IslandBlock(
      id: id,
      node: HorizontalRuleNode(id: 'n_$id'),
      containers: containers,
    );

IslandBlock codeIsland(
  String id, {
  String code = 'print(1)',
  List<ContainerFrame> containers = const [],
}) =>
    IslandBlock(
      id: id,
      node: CodeBlockNode(id: 'n_$id', code: code, language: 'dart'),
      containers: containers,
    );

InputRuleOutcome typeAndRule(EditorState s, String text) {
  s.insertText(text);
  final blockId = s.selection!.extent.blockId;
  return tryApplyInputRules(s, blockId, typedChar: text[text.length - 1]);
}

void main() {
  group('EditorBlock.containers 基类与协作接口', () {
    test('全部 5 类 ContainerFrame.withGroupId 保留原属性仅换 groupId', () {
      const frames = <ContainerFrame>[
        QuoteFrame(groupId: 'g0', aiGenerated: true),
        QuoteCardFrame(
          groupId: 'g1',
          username: 'alice',
          displayName: 'Alice',
          postNumber: 2,
          topicId: 99,
          full: true,
          aiGenerated: true,
        ),
        SpoilerFrame(groupId: 'g2'),
        DetailsFrame(
          groupId: 'g3',
          summary: '展开详情',
          open: true,
          aiGenerated: true,
        ),
        CalloutFrame(
          groupId: 'g4',
          kind: CalloutKind.warning,
          typeRaw: 'warning',
          title: '注意',
          foldable: true,
        ),
      ];
      for (final f in frames) {
        final next = f.withGroupId('${f.groupId}_new');
        expect(next.groupId, '${f.groupId}_new');
        expect(next.runtimeType, f.runtimeType);
        expect(next.withGroupId(f.groupId), f);
      }
    });

    test('IslandBlock.containers、copyWith、updateIslandNode 与 replaceBlockRange(intent)', () {
      const q = QuoteFrame(groupId: 'gq');
      final isl = codeIsland('e_1', code: 'v1', containers: const [q]);
      expect(isl.containers, const [q]);
      expect(isl.copyWith(id: 'e_9').containers, const [q]);
      expect(isl.copyWith(containers: const []).containers, isEmpty);

      final s = makeState([tb('e_0', 'a'), isl, tb('e_2', 'b')]);
      s.updateIslandNode(
        'e_1',
        const CodeBlockNode(id: 'n_e_1', code: 'v2', language: 'dart'),
      );
      final updated = s.blocks[1] as IslandBlock;
      expect((updated.node as CodeBlockNode).code, 'v2');
      expect(updated.containers, const [q], reason: 'updateIslandNode 保留容器栈');

      // replaceBlockRange 支持透传自定义 intent 且保持行为兼容
      s.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_0', offset: 1),
      ));
      s.replaceBlockRange(
        1,
        1,
        [hrIsland('e_hr', containers: const [q])],
        intent: const EditorStructureIntent('customIntent'),
      );
      expect((s.blocks[1] as IslandBlock).node, isA<HorizontalRuleNode>());
    });
  });

  group('P1-09: 删岛与删块后光标落最近邻可编辑块', () {
    test('长文档中部删除单岛/双岛：优先落回上一文本块末尾，无前邻时落后邻段首而非飞到文尾', () {
      final s = makeState([
        tb('e_0', '首段'),
        hrIsland('e_1'),
        hrIsland('e_2'),
        tb('e_3', '中段'),
        tb('e_4', '尾段很长很长'),
      ]);
      // 整选 e_1 删除 -> 光标应落回上一文本块 e_0 末尾
      s.updateSelection(const EditorSelection(
        base: EditorPosition(blockId: 'e_1', offset: 0),
        extent: EditorPosition(blockId: 'e_1', offset: 1),
      ));
      s.deleteSelection();
      expect(s.selection,
          const EditorSelection.collapsed(EditorPosition(blockId: 'e_0', offset: 2)));

      // 文档首块为岛、无前邻文本块时：删岛后落到紧随后邻 e_1@0
      final sHead = makeState([
        hrIsland('e_0'),
        tb('e_1', '次段'),
        tb('e_2', '尾段'),
      ]);
      sHead.updateSelection(const EditorSelection(
        base: EditorPosition(blockId: 'e_0', offset: 0),
        extent: EditorPosition(blockId: 'e_0', offset: 1),
      ));
      sHead.deleteSelection();
      expect(
        sHead.selection,
        const EditorSelection.collapsed(EditorPosition(blockId: 'e_1', offset: 0)),
      );

      // 删掉 e_2 与紧随 e_3 的岛-岛场景：落回前邻 e_1 尾
      final s2 = makeState([
        tb('e_0', '首段'),
        tb('e_1', '中段'),
        hrIsland('e_2'),
        hrIsland('e_3'),
      ]);
      s2.updateSelection(const EditorSelection(
        base: EditorPosition(blockId: 'e_2', offset: 0),
        extent: EditorPosition(blockId: 'e_3', offset: 1),
      ));
      s2.deleteSelection();
      expect(
        s2.selection,
        const EditorSelection.collapsed(EditorPosition(blockId: 'e_1', offset: 2)),
      );
    });

    test('replaceBlockRange 与 replaceIsland(空片段) 删当前块后优先落回前邻段尾', () {
      final s = makeState([
        tb('e_0', '首段'),
        hrIsland('e_1'),
        tb('e_2', '次段'),
        tb('e_3', '末段'),
      ]);
      s.updateSelection(const EditorSelection(
        base: EditorPosition(blockId: 'e_1', offset: 0),
        extent: EditorPosition(blockId: 'e_1', offset: 1),
      ));
      s.replaceBlockRange(1, 1, const []);
      expect(
        s.selection,
        const EditorSelection.collapsed(EditorPosition(blockId: 'e_0', offset: 2)),
      );

      final s2 = makeState([
        tb('e_0', '首段'),
        hrIsland('e_1'),
        tb('e_2', '次段'),
        tb('e_3', '末段'),
      ]);
      s2.replaceIsland('e_1', const []);
      expect(
        s2.selection,
        const EditorSelection.collapsed(EditorPosition(blockId: 'e_0', offset: 2)),
      );
    });
  });

  group('P1-10: 相邻双孤岛逐个导航与零内容跨岛不死锁', () {
    test('相邻双孤岛左右逐个整选不跳过，Shift 扩选逐个包含', () {
      final s = makeState([
        tb('e_0', 'ab'),
        hrIsland('e_1'),
        hrIsland('e_2'),
        tb('e_3', 'cd'),
      ]);
      s.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_0', offset: 2),
      ));
      // 向右逐个整选 e_1 -> e_2 -> e_3@0
      s.moveCaretHorizontal(1);
      expect(
        s.selection,
        const EditorSelection(
          base: EditorPosition(blockId: 'e_1', offset: 0),
          extent: EditorPosition(blockId: 'e_1', offset: 1),
        ),
      );
      s.moveCaretHorizontal(1);
      expect(
        s.selection,
        const EditorSelection(
          base: EditorPosition(blockId: 'e_2', offset: 0),
          extent: EditorPosition(blockId: 'e_2', offset: 1),
        ),
      );
      s.moveCaretHorizontal(1);
      expect(
        s.selection,
        const EditorSelection.collapsed(EditorPosition(blockId: 'e_3', offset: 0)),
      );
      // 向左反向逐个整选 e_2 -> e_1 -> e_0@2
      s.moveCaretHorizontal(-1);
      expect(s.selection!.base.blockId, 'e_2');
      s.moveCaretHorizontal(-1);
      expect(s.selection!.base.blockId, 'e_1');
      s.moveCaretHorizontal(-1);
      expect(
        s.selection,
        const EditorSelection.collapsed(EditorPosition(blockId: 'e_0', offset: 2)),
      );

      // Shift+→ 逐个将 e_1、e_2 纳入选区
      s.moveCaretHorizontal(1, extend: true);
      expect(s.selection!.extent, const EditorPosition(blockId: 'e_1', offset: 1));
      s.moveCaretHorizontal(1, extend: true);
      expect(s.selection!.extent, const EditorPosition(blockId: 'e_2', offset: 1));
      s.moveCaretHorizontal(1, extend: true);
      expect(s.selection!.extent, const EditorPosition(blockId: 'e_3', offset: 0));
    });

    test('零内容跨岛选区 (I1@1 -> I2@0)：deleteSelection 折叠且 insertText 建段插文不死锁', () {
      final s = makeState([
        tb('e_0', 'a'),
        hrIsland('e_1'),
        hrIsland('e_2'),
        tb('e_3', 'b'),
      ]);
      s.updateSelection(const EditorSelection(
        base: EditorPosition(blockId: 'e_1', offset: 1),
        extent: EditorPosition(blockId: 'e_2', offset: 0),
      ));
      s.deleteSelection();
      expect(s.selection!.isCollapsed, isTrue);
      expect(s.blocks[s.indexOfBlock(s.selection!.extent.blockId)], isA<TextBlock>());

      final s2 = makeState([
        tb('e_0', 'a'),
        hrIsland('e_1'),
        hrIsland('e_2'),
        tb('e_3', 'b'),
      ]);
      s2.updateSelection(const EditorSelection(
        base: EditorPosition(blockId: 'e_1', offset: 1),
        extent: EditorPosition(blockId: 'e_2', offset: 0),
      ));
      s2.insertText('新文字');
      expect(s2.blocks, hasLength(5));
      expect((s2.blocks[2] as TextBlock).content.text, '新文字');
      expect(s2.selection!.extent.blockId, s2.blocks[2].id);
      expect(s2.selection!.extent.offset, 3);
    });
  });

  group('P1-11: 容器与列表内多段纯文本粘贴继承宿主归属', () {
    test('引用容器内粘贴多段纯文本不劈裂容器', () {
      const q = QuoteFrame(groupId: 'gq');
      final s = makeState([
        tb('e_0', '头尾', containers: const [q]),
      ]);
      s.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_0', offset: 1),
      ));
      s.pastePlainText('一\n\n二\n\n三');
      expect(s.blocks, hasLength(3));
      for (final b in s.blocks.whereType<TextBlock>()) {
        expect(b.containers, const [q]);
      }
      expect((s.blocks[0] as TextBlock).content.text, '头一');
      expect((s.blocks[1] as TextBlock).content.text, '二');
      expect((s.blocks[2] as TextBlock).content.text, '三尾');
    });

    test('嵌套列表项内粘贴多段纯文本继承列表属性与 depth', () {
      const q = QuoteFrame(groupId: 'gq');
      final s = makeState([
        tb('e_0', '甲乙',
            kind: TextBlockKind.listItem,
            ordered: true,
            depth: 1,
            containers: const [q]),
      ]);
      s.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_0', offset: 1),
      ));
      s.pastePlainText('A\n\nB\n\nC');
      expect(s.blocks, hasLength(3));
      for (final b in s.blocks.whereType<TextBlock>()) {
        expect(b.isListItem, isTrue);
        expect(b.ordered, isTrue);
        expect(b.depth, 1);
        expect(b.containers, const [q]);
      }
    });
  });

  group('P1-12 + 修补#8b: 不连续容器自动重发 groupId 且容器内嵌 IslandBlock 不断开', () {
    test('容器被中间段退壳劈成两段后自动分号，updateContainerFrame 互不串改', () {
      const det = DetailsFrame(groupId: 'gd', summary: '原标题');
      final s = makeState([
        tb('e_0', '一', containers: const [det]),
        tb('e_1', '二', containers: const [det]),
        tb('e_2', '三', containers: const [det]),
      ]);
      // 通过替换将中间块迁出容器，使同一 groupId 被劈成前后两段不连续 run
      s.replaceBlockRange(1, 1, [tb('e_1', '')]);

      final topGroup = s.blocks[0].containers.single.groupId;
      final bottomGroup = s.blocks[2].containers.single.groupId;
      expect(s.blocks[1].containers, isEmpty);
      expect(bottomGroup, isNot(topGroup), reason: '被劈开的后段容器必须重发独立 groupId');

      s.updateContainerFrame(
        topGroup,
        DetailsFrame(groupId: topGroup, summary: '新标题'),
      );
      expect((s.blocks[0].containers.single as DetailsFrame).summary, '新标题');
      expect((s.blocks[2].containers.single as DetailsFrame).summary, '原标题');
    });

    test('修补#8b: 容器内嵌同组 IslandBlock 保持单 run 不断开，updateContainerFrame 同步更新岛', () {
      const det = DetailsFrame(groupId: 'gd', summary: '旧标题');
      final s = makeState([
        tb('e_0', '前段', containers: const [det]),
        codeIsland('e_1', containers: const [det]),
        tb('e_2', '后段', containers: const [det]),
      ]);
      s.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_0', offset: 2),
      ));
      s.insertText('!');
      // 提交后三块仍共享同一 groupId，不被 IslandBlock 劈断
      expect(s.blocks[0].containers.single.groupId, 'gd');
      expect(s.blocks[1].containers.single.groupId, 'gd');
      expect(s.blocks[2].containers.single.groupId, 'gd');

      s.updateContainerFrame(
        'gd',
        const DetailsFrame(groupId: 'gd', summary: '新标题'),
        anchorBlockId: 'e_1',
      );
      for (final b in s.blocks) {
        expect((b.containers.single as DetailsFrame).summary, '新标题');
      }
    });
  });

  group('P1-13: applyBlockInputRule 单软行三段隔离', () {
    test('首行/中行/尾行与 hrRequest 均只转换当前软行且一步 undo 还原', () {
      // 中行 "# "
      final s = makeState([tb('e_0', '第一行\n# 中间行\n第三行')]);
      s.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_0', offset: 6),
      ));
      expect(tryApplyInputRules(s, 'e_0', typedChar: ' '), InputRuleOutcome.applied);
      expect(s.blocks, hasLength(3));
      expect((s.blocks[0] as TextBlock).content.text, '第一行');
      expect((s.blocks[0] as TextBlock).isParagraph, isTrue);
      expect((s.blocks[1] as TextBlock).content.text, '中间行');
      expect((s.blocks[1] as TextBlock).isHeading, isTrue);
      expect((s.blocks[2] as TextBlock).content.text, '第三行');
      expect((s.blocks[2] as TextBlock).isParagraph, isTrue);

      s.undo();
      expect(s.blocks, hasLength(1));
      expect((s.blocks[0] as TextBlock).content.text, '第一行\n# 中间行\n第三行');

      // 首行 "## "
      final s2 = makeState([tb('e_0', '## 首行\n次行')]);
      s2.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_0', offset: 3),
      ));
      expect(tryApplyInputRules(s2, 'e_0', typedChar: ' '), InputRuleOutcome.applied);
      expect(s2.blocks, hasLength(2));
      expect((s2.blocks[0] as TextBlock).headingLevel, 2);
      expect((s2.blocks[0] as TextBlock).content.text, '首行');
      expect((s2.blocks[1] as TextBlock).isParagraph, isTrue);
      expect((s2.blocks[1] as TextBlock).content.text, '次行');

      // 中行 "--- " 保留前后行
      final s3 = makeState([tb('e_0', '上行\n--- \n下行')]);
      s3.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_0', offset: 7),
      ));
      expect(tryApplyInputRules(s3, 'e_0', typedChar: ' '), InputRuleOutcome.hrRequest);
      expect(s3.blocks, hasLength(3));
      expect((s3.blocks[0] as TextBlock).content.text, '上行');
      expect((s3.blocks[1] as TextBlock).content.text, '');
      expect((s3.blocks[2] as TextBlock).content.text, '下行');
    });
  });

  group('P1-14 + Discourse: 列表深度保留、跨容器缩进禁令与父项降级子树提升', () {
    test('toggleList 切换有序/无序保留 depth；indentListItem 禁止跨容器挂接', () {
      const q = QuoteFrame(groupId: 'gq');
      final s = makeState([
        tb('e_0', '外项', kind: TextBlockKind.listItem, ordered: false, depth: 0),
        tb('e_1', '子项', kind: TextBlockKind.listItem, ordered: false, depth: 1),
        tb('e_2', '引用首项',
            kind: TextBlockKind.listItem,
            ordered: false,
            depth: 0,
            containers: const [q]),
      ]);
      // 选 e_0..e_1 切换为有序列表，保留 depth 0 / 1
      s.updateSelection(const EditorSelection(
        base: EditorPosition(blockId: 'e_0', offset: 0),
        extent: EditorPosition(blockId: 'e_1', offset: 2),
      ));
      s.toggleList(ordered: true);
      expect((s.blocks[0] as TextBlock).ordered, isTrue);
      expect((s.blocks[0] as TextBlock).depth, 0);
      expect((s.blocks[1] as TextBlock).ordered, isTrue);
      expect((s.blocks[1] as TextBlock).depth, 1);

      // e_2 虽紧邻 e_1(depth 1)，但容器不同，禁止缩进
      s.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_2', offset: 0),
      ));
      s.indentListItem();
      expect((s.blocks[2] as TextBlock).depth, 0);
    });

    test('父列表项退格/反缩进/空项回车/toggleList 退出同步提升紧随连续子项', () {
      // 1. 段首 Backspace 退出父项 -> 子项 depth 1/2 同步降为 0/1，单步可撤销
      final s = makeState([
        tb('e_0', '父项', kind: TextBlockKind.listItem, depth: 0),
        tb('e_1', '子项1', kind: TextBlockKind.listItem, depth: 1),
        tb('e_2', '孙项', kind: TextBlockKind.listItem, depth: 2),
        tb('e_3', '同级项', kind: TextBlockKind.listItem, depth: 0),
      ]);
      s.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_0', offset: 0),
      ));
      s.backspace();
      expect((s.blocks[0] as TextBlock).isParagraph, isTrue);
      expect((s.blocks[1] as TextBlock).depth, 0);
      expect((s.blocks[2] as TextBlock).depth, 1);
      expect((s.blocks[3] as TextBlock).depth, 0);
      s.undo();
      expect((s.blocks[0] as TextBlock).isListItem, isTrue);
      expect((s.blocks[1] as TextBlock).depth, 1);
      expect((s.blocks[2] as TextBlock).depth, 2);

      // 2. outdentListItem 降一级同步提升其子树
      s.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_1', offset: 0),
      ));
      s.outdentListItem();
      expect((s.blocks[1] as TextBlock).depth, 0);
      expect((s.blocks[2] as TextBlock).depth, 1);

      // 3. toggleList 退出选中子项同步归一后续更深子项
      final s2 = makeState([
        tb('e_0', '父', kind: TextBlockKind.listItem, depth: 0),
        tb('e_1', '中', kind: TextBlockKind.listItem, depth: 1),
        tb('e_2', '深', kind: TextBlockKind.listItem, depth: 2),
      ]);
      s2.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_1', offset: 1),
      ));
      s2.toggleList(ordered: false);
      expect((s2.blocks[1] as TextBlock).isParagraph, isTrue);
      expect((s2.blocks[2] as TextBlock).depth, 0, reason: '段落后的列表首项不得悬空');
    });
  });

  group('容器内非首段退格优先合并 & 选中图片打字保护', () {
    test('容器内非首段（含删空后空段）段首 Backspace 优先合并回上一段；仅首段弹出容器', () {
      const q = QuoteFrame(groupId: 'gq');
      final s = makeState([
        tb('e_0', '第一段', containers: const [q]),
        tb('e_1', '第二段', containers: const [q]),
      ]);
      s.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_1', offset: 0),
      ));
      s.backspace();
      expect(s.blocks, hasLength(1));
      expect((s.blocks[0] as TextBlock).content.text, '第一段第二段');
      expect(s.blocks[0].containers, const [q]);
      expect(
        s.selection,
        const EditorSelection.collapsed(EditorPosition(blockId: 'e_0', offset: 3)),
      );

      // 非首段删完文字变空后再按 Backspace：合并回同容器上一段末尾，不弹出容器掉到下一行
      final s2 = makeState([
        tb('e_0', '第一段', containers: const [q]),
        tb('e_1', '', containers: const [q]),
        tb('e_2', '第三段', containers: const [q]),
      ]);
      s2.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_1', offset: 0),
      ));
      s2.backspace();
      expect(s2.blocks, hasLength(2));
      expect((s2.blocks[0] as TextBlock).content.text, '第一段');
      expect(s2.blocks[0].containers, const [q]);
      expect(s2.blocks[1].containers, const [q]);
      expect(
        s2.selection,
        const EditorSelection.collapsed(EditorPosition(blockId: 'e_0', offset: 3)),
      );

      // 容器首段在段首按 Backspace：弹出最内层容器
      s2.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_0', offset: 0),
      ));
      s2.backspace();
      expect(s2.blocks[0].containers, isEmpty);
      expect(
        s2.selection,
        const EditorSelection.collapsed(EditorPosition(blockId: 'e_0', offset: 0)),
      );
    });

    test('选中单张行内 ImageRun 直接打字/IME 输入落图旁不删图，仅退格删图', () {
      const img = ImageRun(src: 'https://example.com/a.png', alt: '图');
      final s = makeState([
        tb('e_0', '前$kAtomChar后', atoms: const {1: img}),
      ]);
      s.updateSelection(const EditorSelection(
        base: EditorPosition(blockId: 'e_0', offset: 1),
        extent: EditorPosition(blockId: 'e_0', offset: 2),
      ));
      s.insertText('说明');
      var c = (s.blocks[0] as TextBlock).content;
      expect(c.text, '前$kAtomChar说明后');
      expect(c.atoms[1], img);
      expect(s.selection!.extent.offset, 4);

      // IME 路径同样保护图片
      s.updateSelection(const EditorSelection(
        base: EditorPosition(blockId: 'e_0', offset: 1),
        extent: EditorPosition(blockId: 'e_0', offset: 2),
      ));
      s.imeReplace('e_0', 1, 2, '补充', caretOffset: 3);
      c = (s.blocks[0] as TextBlock).content;
      expect(c.text, '前$kAtomChar补充说明后');
      expect(c.atoms[1], img);

      // Backspace 正常删除图片
      s.updateSelection(const EditorSelection(
        base: EditorPosition(blockId: 'e_0', offset: 1),
        extent: EditorPosition(blockId: 'e_0', offset: 2),
      ));
      s.backspace();
      c = (s.blocks[0] as TextBlock).content;
      expect(c.atoms, isEmpty);
      expect(c.text, '前补充说明后');
    });
  });

  group('P1-15: 无绑定单步 Undo、选区替换延续样式与跨块替换 IR 折叠', () {
    test('无绑定下单块非折叠选区 insertText/insertAtom/splitBlock 均单步撤销并延续样式', () {
      final s = makeState([
        tb('e_0', '粗体字', marks: const [
          MarkSpan(start: 0, end: 3, kind: MarkKind.strong),
        ]),
      ]);
      s.selectAll();
      s.insertText('新');
      var c = (s.blocks[0] as TextBlock).content;
      expect(c.text, '新');
      expect(c.marks.single, const MarkSpan(start: 0, end: 1, kind: MarkKind.strong));
      s.undo();
      expect((s.blocks[0] as TextBlock).content.text, '粗体字');

      // insertAtom 替换选区一步 undo
      s.selectAll();
      s.insertAtom(const EmojiRun(name: 'smile', url: 'u'));
      expect((s.blocks[0] as TextBlock).content.atoms, hasLength(1));
      s.undo();
      expect((s.blocks[0] as TextBlock).content.text, '粗体字');

      // splitBlock 替换选区一步 undo
      s.updateSelection(const EditorSelection(
        base: EditorPosition(blockId: 'e_0', offset: 1),
        extent: EditorPosition(blockId: 'e_0', offset: 2),
      ));
      s.splitBlock();
      expect(s.blocks, hasLength(2));
      s.undo();
      expect(s.blocks, hasLength(1));
      expect((s.blocks[0] as TextBlock).content.text, '粗体字');
    });

    test('IR 模式下 replaceCrossBlockSelection 触发 _maybeSpin 折叠非驻留字面对', () {
      final s = makeState([
        tb('e_0', '**粗**前'),
        tb('e_1', '后'),
      ])
        ..mode = EditorMode.ir;
      s.updateSelection(const EditorSelection(
        base: EditorPosition(blockId: 'e_0', offset: 5),
        extent: EditorPosition(blockId: 'e_1', offset: 1),
      ));
      s.insertText('尾');
      final c = (s.blocks[0] as TextBlock).content;
      expect(c.text, '粗尾');
      expect(c.marks.single, const MarkSpan(start: 0, end: 1, kind: MarkKind.strong));
    });
  });

  group('P2-01 / P2-02 / P2-04②③ / P1-35 细节对齐', () {
    test('P2-01: 软换行模式下跨标题+段落选区 insertNewline 走 splitBlock 不往标题塞 \\n', () {
      final s = makeState([
        tb('e_0', '标题', kind: TextBlockKind.heading, headingLevel: 2),
        tb('e_1', '正文'),
      ])
        ..enterInsertsSoftBreak = true;
      // 正向：base=标题@1 -> extent=正文@1（旧代码误读 extent 块为普通段）
      s.updateSelection(const EditorSelection(
        base: EditorPosition(blockId: 'e_0', offset: 1),
        extent: EditorPosition(blockId: 'e_1', offset: 1),
      ));
      s.insertNewline();
      expect(s.blocks, hasLength(2));
      expect((s.blocks[0] as TextBlock).content.text, isNot(contains('\n')));
    });

    test('P2-02: 容器内含空软行切标题不误退容器；setHeading 无变更不拆软行', () {
      const q = QuoteFrame(groupId: 'gq');
      final s = makeState([
        tb('e_0', '\n内容', containers: const [q]),
      ]);
      s.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_0', offset: 2),
      ));
      s.setHeading(2);
      expect(s.blocks, hasLength(2));
      expect(s.blocks[0].containers, const [q], reason: '首空软行不得误退容器');
      expect(s.blocks[1].containers, const [q]);
      expect((s.blocks[1] as TextBlock).headingLevel, 2);

      // 普通段落含软换行调 setHeading(null) 早退不拆块
      final s2 = makeState([tb('e_0', '行1\n行2')]);
      s2.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_0', offset: 1),
      ));
      final revBefore = s2.docRevision;
      s2.setHeading(null);
      expect(s2.blocks, hasLength(1));
      expect(s2.docRevision, revBefore);
      expect(s2.canUndo, isFalse);
    });

    test('P2-04②: endsWithBlankLine 仅顶层普通段落为 true，文末空容器可逃出', () {
      const q = QuoteFrame(groupId: 'gq');
      final s = makeState([tb('e_0', '', containers: const [q])]);
      expect(s.endsWithBlankLine, isFalse);
      s.continueAfterDocument();
      expect(s.blocks, hasLength(2));
      expect(s.blocks.last.containers, isEmpty);

      final sHeading = makeState([
        tb('e_0', '', kind: TextBlockKind.heading, headingLevel: 1),
      ]);
      expect(sHeading.endsWithBlankLine, isFalse);
      final sList = makeState([
        tb('e_0', '', kind: TextBlockKind.listItem),
      ]);
      expect(sList.endsWithBlankLine, isFalse);
    });

    test('P2-04③: pastePlainText 连续/多层嵌套引用按层共享 QuoteFrame', () {
      final s = makeState([tb('e_0', '')]);
      s.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_0', offset: 0),
      ));
      s.pastePlainText('> 外一\n> > 内一\n> > 内二\n> 外二\n\n> 独立引用');
      final quoted = s.blocks
          .whereType<TextBlock>()
          .where((b) => b.containers.isNotEmpty)
          .toList();
      expect(quoted, hasLength(5));
      final outerId = quoted[0].containers[0].groupId;
      final innerId = quoted[1].containers[1].groupId;
      expect(quoted[1].containers[0].groupId, outerId);
      expect(quoted[2].containers[0].groupId, outerId);
      expect(quoted[2].containers[1].groupId, innerId);
      expect(quoted[3].containers.single.groupId, outerId);
      expect(quoted[4].containers.single.groupId, isNot(outerId));
    });

    test('P1-35: placeCaretBesideObject 校验 containers 不跨容器跳入/跳出', () {
      const q = QuoteFrame(groupId: 'gq');
      final s = makeState([
        tb('e_0', '顶层前段'),
        codeIsland('e_1', containers: const [q]),
        tb('e_2', '顶层后段'),
      ]);
      s.placeCaretBesideObject('e_1', after: true);
      // e_2 是顶层块，不应跳出容器，应在容器内新建空段
      expect(s.blocks, hasLength(4));
      expect(s.blocks[2].containers, const [q]);
      expect(s.selection!.extent.blockId, s.blocks[2].id);
    });
  });

  group('P1-22 + 修补#4: CommonMark Unicode 下划线词边界', () {
    test('单词内与中文粘连下划线不触发，独立下划线正常触发', () {
      for (final raw in const [
        'foo_bar_baz',
        'foo__bar__baz',
        '中文_斜体_测试',
        '中文__粗体__测试',
      ]) {
        final s = makeState([tb('e_0', '')]);
        s.updateSelection(const EditorSelection.collapsed(
          EditorPosition(blockId: 'e_0', offset: 0),
        ));
        for (var i = 0; i < raw.length; i++) {
          final ch = raw[i];
          expect(typeAndRule(s, ch), InputRuleOutcome.none,
              reason: '$raw 在第 $i 位不该误触发');
        }
        expect((s.blocks[0] as TextBlock).content.text, raw);
        expect((s.blocks[0] as TextBlock).content.marks, isEmpty);
      }

      // 独立词边界（空格/标点/段首）正常触发
      final ok = makeState([tb('e_0', '')]);
      ok.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_0', offset: 0),
      ));
      expect(typeAndRule(ok, '中文 _斜体_'), InputRuleOutcome.applied);
      expect((ok.blocks[0] as TextBlock).content.text, '中文 斜体');
      expect((ok.blocks[0] as TextBlock).content.marks.single.kind, MarkKind.em);

      // 补打开定界符同样受词边界约束
      final openBlocked = makeState([tb('e_0', 'foo_bar_baz')]);
      openBlocked.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_0', offset: 4),
      ));
      expect(
        tryApplyInputRules(openBlocked, 'e_0', typedChar: '_'),
        InputRuleOutcome.none,
      );
    });
  });

  group('P1-23 + Discourse: 行内代码定界符延伸、段尾逃逸与收尾回正文', () {
    test('inlineCode 末端输入 my_var / arr[0] / List<T> 均不掉出代码框（WYSIWYG & IR）', () {
      for (final mode in const [EditorMode.wysiwyg, EditorMode.ir]) {
        final s = makeState([
          tb('e_0', 'a', marks: const [
            MarkSpan(start: 0, end: 1, kind: MarkKind.inlineCode),
          ]),
        ])
          ..mode = mode;
        s.updateSelection(const EditorSelection.collapsed(
          EditorPosition(blockId: 'e_0', offset: 1),
        ));
        if (mode == EditorMode.ir) {
          // 混合路线 B' 下 inlineCode 展开为 `` `a` ``：
          // 移入闭反引号内侧（offset 2）继续输入符号不得掉出代码框，Tab 可一键跃出。
          expect(
            s.displayBlockFor(s.blocks[0] as TextBlock).content.text,
            '`a`',
          );
          s.updateSelection(const EditorSelection.collapsed(
            EditorPosition(blockId: 'e_0', offset: 2),
          ));
        }
        s.insertText('_var[0]<T>');
        final c = (s.blocks[0] as TextBlock).content;
        expect(c.text, 'a_var[0]<T>');
        expect(
          c.marks.single,
          MarkSpan(start: 0, end: c.length, kind: MarkKind.inlineCode),
          reason: '$mode 下代码内输入符号不得掉出 inlineCode',
        );
        if (mode == EditorMode.ir) {
          expect(s.jumpOutOfIrClosingDelimiter(), isTrue);
          s.insertText('x');
          final escaped = (s.blocks[0] as TextBlock).content;
          expect(escaped.text, 'a_var[0]<T>x');
          expect(
            escaped.marks.single,
            const MarkSpan(start: 0, end: 11, kind: MarkKind.inlineCode),
          );
        }
      }
    });

    test('[color=#f00][/color] 填内容连续延伸；**粗** 收尾回正文；`code` 末续打并支持 → 逃逸', () {
      // 1. [color=#f00][/color] 回中间连续输入多字，全部保留 color
      final s1 = makeState([tb('e_0', '[color=#f00][/color]')]);
      s1.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_0', offset: 12),
      ));
      expect(typeAndRule(s1, '红'), InputRuleOutcome.applied);
      s1.insertText('色文字');
      final c1 = (s1.blocks[0] as TextBlock).content;
      expect(c1.text, '红色文字');
      expect(
        c1.marks.single,
        const MarkSpan(start: 0, end: 4, kind: MarkKind.textColor, attr: '#f00'),
      );

      // 2. **粗** 收尾后直接打字回到正文
      final s2 = makeState([tb('e_0', '')]);
      s2.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_0', offset: 0),
      ));
      expect(typeAndRule(s2, '**粗**'), InputRuleOutcome.applied);
      s2.insertText('正文');
      final c2 = (s2.blocks[0] as TextBlock).content;
      expect(c2.text, '粗正文');
      expect(
        c2.marks.single,
        const MarkSpan(start: 0, end: 1, kind: MarkKind.strong),
      );

      // 3. `code` 末尾续打留在代码框内，段尾按 → 逃逸出代码框
      final s3 = makeState([tb('e_0', '')]);
      s3.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_0', offset: 0),
      ));
      expect(typeAndRule(s3, '`code`'), InputRuleOutcome.applied);
      s3.insertText('_1');
      expect((s3.blocks[0] as TextBlock).content.marks.single.end, 6);
      expect(s3.effectiveMarksAtCaret(), contains(MarkKind.inlineCode));

      s3.moveCaretHorizontal(1);
      expect(s3.effectiveMarksAtCaret(), isNot(contains(MarkKind.inlineCode)));
      s3.insertText('外面');
      final c3 = (s3.blocks[0] as TextBlock).content;
      expect(c3.text, 'code_1外面');
      expect(
        c3.marks.single,
        const MarkSpan(start: 0, end: 6, kind: MarkKind.inlineCode),
      );

      // 4. 多段文档中非末段段尾按一次 `→` 原地逃逸不跳段，二次 `→` 才跨入下一段
      final s4 = makeState([
        tb('e_0', 'foo', marks: const [
          MarkSpan(start: 0, end: 3, kind: MarkKind.inlineCode),
        ]),
        tb('e_1', '下一段'),
      ]);
      s4.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_0', offset: 3),
      ));
      expect(s4.effectiveMarksAtCaret(), contains(MarkKind.inlineCode));
      // 首次 `→`：停在 e_0@3 原地逃逸
      s4.moveCaretHorizontal(1);
      expect(
        s4.selection,
        const EditorSelection.collapsed(EditorPosition(blockId: 'e_0', offset: 3)),
      );
      expect(s4.effectiveMarksAtCaret(), isNot(contains(MarkKind.inlineCode)));
      // 二次 `→`：已逃逸，正常跨入 e_1@0
      s4.moveCaretHorizontal(1);
      expect(
        s4.selection,
        const EditorSelection.collapsed(EditorPosition(blockId: 'e_1', offset: 0)),
      );
      // 回到 e_0@3，逃逸后直接在本段续打回到正文
      s4.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_0', offset: 3),
      ));
      s4.moveCaretHorizontal(1);
      s4.insertText('正文');
      final c4 = (s4.blocks[0] as TextBlock).content;
      expect(c4.text, 'foo正文');
      expect(
        c4.marks.single,
        const MarkSpan(start: 0, end: 3, kind: MarkKind.inlineCode),
      );
    });
  });

  group('P3-01①② + Discourse 行内规则与链接自动化', () {
    test('P3-01①②: 触发符未命中降级 insidePair；禁空 URL 与危险协议', () {
      // **|** 内敲 ] 命中 strong
      final s1 = makeState([tb('e_0', '****')]);
      s1.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_0', offset: 2),
      ));
      expect(typeAndRule(s1, ']'), InputRuleOutcome.applied);
      expect((s1.blocks[0] as TextBlock).content.text, ']');
      expect((s1.blocks[0] as TextBlock).content.marks.single.kind, MarkKind.strong);

      // `|` 内敲 * 命中 inlineCode
      final s2 = makeState([tb('e_0', '``')]);
      s2.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_0', offset: 1),
      ));
      expect(typeAndRule(s2, '*'), InputRuleOutcome.applied);
      expect((s2.blocks[0] as TextBlock).content.text, '*');
      expect(
          (s2.blocks[0] as TextBlock).content.marks.single.kind, MarkKind.inlineCode);

      // 空 URL 与危险协议拒绝
      final s3 = makeState([tb('e_0', '')]);
      s3.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_0', offset: 0),
      ));
      expect(typeAndRule(s3, '[空]()'), InputRuleOutcome.none);
      expect(typeAndRule(s3, ' ![]()'), InputRuleOutcome.none);
      expect(typeAndRule(s3, ' [坏](javascript:alert(1))'), InputRuleOutcome.none);
      expect((s3.blocks[0] as TextBlock).content.marks, isEmpty);
      expect((s3.blocks[0] as TextBlock).content.atoms, isEmpty);
    });

    test('前导反引号双守卫：`*x* 不触发斜体，粗体包裹完整 inlineCode 放行', () {
      final s1 = makeState([tb('e_0', '')]);
      s1.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_0', offset: 0),
      ));
      expect(typeAndRule(s1, '`*x*'), InputRuleOutcome.none);
      expect((s1.blocks[0] as TextBlock).content.marks, isEmpty);

      // 粗体包裹已有 inlineCode：开闭定界符在代码区外，允许触发
      final s2 = makeState([
        tb('e_0', '**code**', marks: const [
          MarkSpan(start: 2, end: 6, kind: MarkKind.inlineCode),
        ]),
      ]);
      s2.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_0', offset: 8),
      ));
      expect(tryApplyInputRules(s2, 'e_0', typedChar: '*'), InputRuleOutcome.applied);
      final c2 = (s2.blocks[0] as TextBlock).content;
      expect(c2.text, 'code');
      expect(c2.marks.map((m) => m.kind), containsAll([MarkKind.inlineCode, MarkKind.strong]));
    });

    test('<url> 尖括号自动链接与 [text](url "title") 实时规则（含 IR 与 SemanticEditorSession）', () {
      // 1. WYSIWYG + IR 下 <https://example.com> 与 <user@example.com>
      for (final mode in const [EditorMode.wysiwyg, EditorMode.ir]) {
        final s = makeState([tb('e_0', '')])..mode = mode;
        s.updateSelection(const EditorSelection.collapsed(
          EditorPosition(blockId: 'e_0', offset: 0),
        ));
        expect(typeAndRule(s, '<https://example.com>'), InputRuleOutcome.applied);
        final atom = (s.blocks[0] as TextBlock).content.atoms[0] as LinkRun;
        expect(atom.href, 'https://example.com');
        expect(atom.editorAngleLink, isTrue);
        expect(s.exportMarkdown(), '<https://example.com>');
        s.undo();
        expect((s.blocks[0] as TextBlock).content.text, '<https://example.com>');
      }

      // 2. SemanticEditorSession 下 <https://example.com> 与 [文档](https://a.com "标题")
      final source = SemanticNode('doc', content: [
        SemanticNode('paragraph', content: const []),
      ]);
      final session = SemanticEditorSession(source);
      addTearDown(session.dispose);
      final editor = session.editor;
      editor.updateSelection(EditorSelection.collapsed(
        EditorPosition(blockId: editor.blocks.first.id, offset: 0),
      ));
      expect(
        typeAndRule(editor, '[文档](https://a.com "提示标题")'),
        InputRuleOutcome.applied,
      );
      final linkAtom =
          (editor.blocks.first as TextBlock).content.atoms[0] as LinkRun;
      expect(linkAtom.href, 'https://a.com');
      expect(linkAtom.editorLinkTitle, '提示标题');
      expect(editor.exportMarkdown(), '[文档](https://a.com "提示标题")');

      editor.insertText(' ');
      expect(
        typeAndRule(editor, '<user@example.com>'),
        InputRuleOutcome.applied,
      );
      expect(
        editor.exportMarkdown(),
        '[文档](https://a.com "提示标题") <user@example.com>',
      );
    });

    test('空格/回车实时 Auto-Linkify 与 tryPasteUrlOverSelection（paste-to-link）', () {
      final s = makeState([tb('e_0', '')]);
      s.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_0', offset: 0),
      ));
      // 空格触发（带平衡括号 Wikipedia URL + 尾部句号剥离）
      s.insertText('看 https://en.wikipedia.org/wiki/Foo_(bar).');
      expect(typeAndRule(s, ' '), InputRuleOutcome.applied);
      var c = (s.blocks[0] as TextBlock).content;
      expect(c.marks.single.kind, MarkKind.link);
      expect(c.marks.single.attr, 'https://en.wikipedia.org/wiki/Foo_(bar)');
      expect(c.marks.single.isAutoLink, isTrue);

      // 空格触发 www. 与邮箱（www. 按 linkify-it 口径补 http://，导出保持裸链且破坏后褪链）
      s.insertText('www.example.com');
      expect(typeAndRule(s, ' '), InputRuleOutcome.applied);
      s.insertText('hi@example.com');
      s.splitBlock(); // 硬换行回车自动链接化
      final firstMarks = (s.blocks[0] as TextBlock).content.marks;
      expect(firstMarks.map((m) => m.attr), [
        'https://en.wikipedia.org/wiki/Foo_(bar)',
        'http://www.example.com',
        'mailto:hi@example.com',
      ]);

      // 验证裸 www. 导出仍为裸文本且编辑破坏为非 URL 后自动褪链
      final sWww = makeState([tb('e_0', '')]);
      sWww.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_0', offset: 0),
      ));
      sWww.insertText('www.example.com');
      expect(typeAndRule(sWww, ' '), InputRuleOutcome.applied);
      expect(sWww.exportMarkdown(), 'www.example.com ');
      sWww.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_0', offset: 7),
      ));
      sWww.insertText(' ');
      expect(
        (sWww.blocks[0] as TextBlock)
            .content
            .marks
            .where((m) => m.kind == MarkKind.link),
        isEmpty,
        reason: '裸 www. 插入空格破坏后必须自动褪链',
      );

      // 前导反引号跳过不误触发
      final sGuard = makeState([tb('e_0', '`https://example.com')]);
      sGuard.updateSelection(const EditorSelection.collapsed(
        EditorPosition(blockId: 'e_0', offset: 20),
      ));
      expect(typeAndRule(sGuard, ' '), InputRuleOutcome.none);

      // paste-to-link: 选中文字贴安全 URL 套链接，危险协议/代码区/多词拒绝
      final sPaste = makeState([tb('e_0', '点击这里看代码')]);
      sPaste.updateSelection(const EditorSelection(
        base: EditorPosition(blockId: 'e_0', offset: 0),
        extent: EditorPosition(blockId: 'e_0', offset: 4),
      ));
      expect(sPaste.tryPasteUrlOverSelection('javascript:alert(1)'), isFalse);
      expect(sPaste.tryPasteUrlOverSelection('not a url'), isFalse);
      expect(sPaste.tryPasteUrlOverSelection('  https://linux.do/t/1  '), isTrue);
      final pastedMark = (sPaste.blocks[0] as TextBlock).content.marks.single;
      expect(pastedMark, const MarkSpan(
        start: 0,
        end: 4,
        kind: MarkKind.link,
        attr: 'https://linux.do/t/1',
        isAutoLink: false,
      ));
    });
  });

  group('I5 (P1-48 + 修补#C5): parseInlineMarkdown 三阶段线性 O(N) 解析', () {
    test('多反引号保护区后继续解析强调，不提前 break，并过滤危险协议', () {
      final content = parseInlineMarkdown(
        '`` **not bold** ` `` 和 **真粗** 与 _斜_ 以及 foo_bar_baz '
        '[安全](https://a.com) [危险](javascript:alert(1)) [空]()',
      );
      expect(content.text, contains('**not bold** `'));
      expect(content.text, contains('foo_bar_baz'));
      expect(
        content.marks.any((m) =>
            m.kind == MarkKind.inlineCode &&
            content.text.substring(m.start, m.end) == '**not bold** `'),
        isTrue,
      );
      expect(
        content.marks.any((m) =>
            m.kind == MarkKind.strong &&
            content.text.substring(m.start, m.end) == '真粗'),
        isTrue,
      );
      expect(
        content.marks.any((m) =>
            m.kind == MarkKind.em &&
            content.text.substring(m.start, m.end) == '斜'),
        isTrue,
      );
      expect(
        content.marks.where((m) => m.kind == MarkKind.link).map((m) => m.attr),
        ['https://a.com'],
      );
    });

    test('大规模未闭合反引号与星号严格线性时间（防 ReDoS）', () {
      final hostile = '${'`' * 2000} ${'` ' * 1000}**正常**';
      final sw = Stopwatch()..start();
      final res = parseInlineMarkdown(hostile);
      sw.stop();
      expect(sw.elapsedMilliseconds, lessThan(500));
      expect(
        res.marks.any((m) =>
            m.kind == MarkKind.strong &&
            res.text.substring(m.start, m.end) == '正常'),
        isTrue,
      );
    });
  });
}
