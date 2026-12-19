/// IR 活跃块单点源缓冲（混合路线 B' 的 L2 瞬态层）。
///
/// 职责边界：
/// - 仅在 `EditorMode.ir` 且光标落入单个 [TextBlock] 时派生，绝不改写 L1 权威
///   `EditorState.blocks`、不递增 `docRevision`、不触碰文档绑定与撤销栈；
/// - 将块内全部可安全往返的 mark（含 `MarkKind.inlineCode` 与非裸非含原子的
///   `MarkKind.link`）展开为源语法字面，同时完整保留 `U+FFFC` 原子、`softBreaks`
///   与不可往返的排除区 mark；
/// - 维护 `dirty` 标志（如 IME composing 期间的局部源缓冲修改）与冻结揭示偏移
///   （composing、点击冻结窗与展开态扩选期间冻结展开集仅平移区间）；
/// - 提供源坐标 ↔ L1 折叠坐标双向折算、展开态工具栏样式探测、`Tab` 跃闭符目标
///   定位以及无损折叠回写入口。
library;

import 'package:flutter/foundation.dart' show mapEquals, setEquals;

import 'editable_text_content.dart';
import 'editor_block.dart';
import 'inline_spin.dart';

/// IR 模式下单个活跃文本块的瞬态源视图缓冲。
class IrActiveBlockBuffer {
  IrActiveBlockBuffer._({
    required this.blockId,
    required this.baseContent,
    required this.sourceContent,
    required this.dirty,
    required this.frozenRevealOffset,
  });

  /// 活跃块 ID。
  final String blockId;

  /// 最近一次与 L1 权威块同步的内容快照。
  EditableTextContent baseContent;

  /// 当前活跃块源视图内容（可往返语法展开为字面，保留原子与排除区 mark）。
  EditableTextContent sourceContent;

  /// 是否存在尚未折叠回写到 L1 权威块与文档绑定的局部修改（如 composing 期间）。
  bool dirty;

  /// 冻结态（`hasComposing == true` / `freeze == true` / 展开态扩选）下维持的
  /// 源坐标揭示偏移；null 表示保持全折叠。
  int? frozenRevealOffset;

  TextBlock? _cachedInputBlock;
  TextBlock? _cachedDisplayBlock;

  /// 从 L1 权威 [block] 派生活跃源缓冲，并同步将 [foldedCarets]（L1 折叠坐标）
  /// 映射到源缓冲坐标。
  ///
  /// [boundaryOutside] 控制光标恰落于 mark 边界时的映射方向：
  /// - `true`（默认，点击/导航进入）：落在定界符外侧；
  /// - `false`（刚应用 pending 样式等连续编辑）：落在定界符内侧。
  static ({IrActiveBlockBuffer buffer, List<int> sourceCarets}) derive(
    TextBlock block, {
    List<int> foldedCarets = const [],
    bool boundaryOutside = true,
    bool freezeInitialReveal = false,
  }) {
    final base = block.content;
    final clamped = [for (final c in foldedCarets) c.clamp(0, base.length)];
    final toMaterialize = _selectSafeMaterializableMarks(base);

    final EditableTextContent source;
    final List<int> mappedCarets;
    if (toMaterialize.isEmpty) {
      source = base;
      mappedCarets = clamped;
    } else {
      final materialized = materializeMarksToLiteralMulti(
        base,
        toMaterialize,
        carets: clamped,
        boundaryOutside: boundaryOutside,
      );
      source = materialized.content;
      mappedCarets = materialized.carets;
    }

    final initialFrozen =
        freezeInitialReveal || mappedCarets.isEmpty ? null : mappedCarets.first;

    return (
      buffer: IrActiveBlockBuffer._(
        blockId: block.id,
        baseContent: base,
        sourceContent: source,
        dirty: false,
        frozenRevealOffset: initialFrozen,
      ),
      sourceCarets: mappedCarets,
    );
  }

  /// 从已同步的折叠 L1 内容与展开源内容直接构造活跃缓冲（如删除选区刚拼出完整语法对时）。
  factory IrActiveBlockBuffer.fromPair({
    required String blockId,
    required EditableTextContent baseContent,
    required EditableTextContent sourceContent,
    int? revealOffset,
  }) => IrActiveBlockBuffer._(
    blockId: blockId,
    baseContent: baseContent,
    sourceContent: sourceContent,
    dirty: false,
    frozenRevealOffset: revealOffset,
  );

  /// 复制当前状态快照，供 `EditorState.runAtomicEdit` 在异常时完整回滚。
  IrActiveBlockBuffer clone() => IrActiveBlockBuffer._(
    blockId: blockId,
    baseContent: baseContent,
    sourceContent: sourceContent,
    dirty: dirty,
    frozenRevealOffset: frozenRevealOffset,
  );

  /// 生成供视图层与 IME 消费的展示块（保留原块全部块级属性并按引用复用缓存）。
  TextBlock displayBlock(TextBlock raw) {
    assert(raw.id == blockId);
    final cached = _cachedDisplayBlock;
    if (cached != null &&
        identical(raw, _cachedInputBlock) &&
        identical(sourceContent, cached.content)) {
      return cached;
    }
    _cachedInputBlock = raw;
    _cachedDisplayBlock = identical(raw.content, sourceContent)
        ? raw
        : raw.copyWith(content: sourceContent);
    return _cachedDisplayBlock!;
  }

  /// 更新当前源视图内容并失效局部缓存。
  void updateSource(
    EditableTextContent nextSource, {
    EditableTextContent? syncedBase,
    required bool isDirty,
  }) {
    sourceContent = nextSource;
    if (syncedBase != null) {
      baseContent = syncedBase;
    }
    dirty = isDirty;
    _cachedDisplayBlock = null;
  }

  /// 当前源视图中的行内语法对列表（共享 [scanInlineSyntax] 不可变内容身份缓存，
  /// 与视图层 `EditableParagraph` / `toInlines` 零重复扫描）。
  List<InlineSyntaxHit> get syntaxHits => scanInlineSyntax(sourceContent);

  /// 判断源坐标 [sourceOffset] 当前是否命中任意可展开的行内语法或残留可显形 mark。
  bool hasRevealedSyntaxAt(int? sourceOffset) {
    if (sourceOffset == null) return false;
    final off = sourceOffset.clamp(0, sourceContent.length);
    for (final h in syntaxHits) {
      final hitEnd = h.start + h.openLen + h.contentLen + h.closeLen;
      if (h.start <= off && off <= hitEnd) return true;
    }
    return sourceContent.revealableMarksAt(off).isNotEmpty;
  }

  /// 计算 IR 模式 `Tab` 一键跃过展开态行内闭定界符的目标源偏移。
  ///
  /// 光标位于某个展开态行内语法对的内容尾或闭定界符内部
  /// （`contentEnd <= sourceOffset < hitEnd`）时，优先返回最内层闭定界符外侧偏移
  /// `hitEnd`；不满足条件返回 null。
  int? closingDelimiterJumpTarget(int sourceOffset) {
    final off = sourceOffset.clamp(0, sourceContent.length);
    int? bestEnd;
    for (final h in syntaxHits) {
      if (h.closeLen <= 0) continue;
      final contentEnd = h.start + h.openLen + h.contentLen;
      final hitEnd = contentEnd + h.closeLen;
      if (off >= contentEnd && off < hitEnd) {
        if (bestEnd == null || hitEnd < bestEnd) {
          bestEnd = hitEnd;
        }
      }
    }
    return bestEnd;
  }

  /// 探测源坐标 [sourceOffset] 处生效的无属性行内样式集合（供工具栏按钮高亮使用）。
  Set<MarkKind> marksAtSourceOffset(int sourceOffset) {
    final off = sourceOffset.clamp(0, sourceContent.length);
    final result = <MarkKind>{...sourceContent.marksAt(off)};
    for (final h in syntaxHits) {
      if (h.kind.requiresAttr) continue;
      final openEnd = h.start + h.openLen;
      final contentEnd = openEnd + h.contentLen;
      if (openEnd <= off && off <= contentEnd) {
        result.add(h.kind);
      }
    }
    return result;
  }

  /// 编辑发生在 `[editStart, oldEnd)` 并替换为长度 [insertedLen] 的文本时，
  /// 平移冻结偏移 [frozenRevealOffset]，避免 composing 期间展开集跳变。
  void shiftFrozenRevealForEdit(int editStart, int oldEnd, int insertedLen) {
    final off = frozenRevealOffset;
    if (off == null) return;
    final delta = insertedLen - (oldEnd - editStart);
    if (off >= oldEnd) {
      frozenRevealOffset = (off + delta).clamp(0, sourceContent.length);
    } else if (off > editStart) {
      frozenRevealOffset = (editStart + insertedLen).clamp(
        0,
        sourceContent.length,
      );
    } else {
      frozenRevealOffset = off.clamp(0, sourceContent.length);
    }
  }

  /// 将当前源视图无损折叠为 L1 权威内容，并同步折算 [carets]。
  SpinMultiResult fold({List<int> carets = const []}) =>
      foldInlineMarksForExport(sourceContent, carets: carets);

  /// 单个源偏移 → L1 折叠态偏移。
  int mapSourceOffsetToFolded(int sourceOffset) =>
      mapLiveOffsetToFolded(sourceContent, sourceOffset);

  /// 多个源偏移 → L1 折叠态偏移。
  List<int> mapSourceOffsetsToFolded(List<int> sourceOffsets) =>
      mapLiveOffsetsToFolded(sourceContent, sourceOffsets);

  /// 多个源偏移 → 当前 L1 权威块（[baseContent]）坐标。
  ///
  /// 当缓冲未脏且未物化任何 mark（`identical(sourceContent, baseContent)`）时，
  /// L1 本身可能含未折叠字面，直接按恒等映射回 L1 避免与外部折叠逻辑双重折算。
  List<int> mapSourceOffsetsToL1(List<int> sourceOffsets) {
    if (!dirty && identical(sourceContent, baseContent)) {
      final maxLen = baseContent.length;
      return [for (final o in sourceOffsets) o.clamp(0, maxLen)];
    }
    return mapSourceOffsetsToFolded(sourceOffsets);
  }

  /// 选出 [base] 中全部能够整簇安全往返的 mark 集合；无法无损往返的 mark
  /// 留在排除区，确保 `U+FFFC` atoms、`softBreaks` 与特殊语法来源零丢失。
  static Set<MarkSpan> _selectSafeMaterializableMarks(
    EditableTextContent base,
  ) {
    if (base.marks.isEmpty) return const {};
    final candidates = <MarkSpan>[
      for (final m in base.marks)
        if (isRefoldableMark(base, m)) m,
    ];
    if (candidates.isEmpty) return const {};

    // 按区间相交/相接划分为连通簇，逐簇验证整簇往返等价性。
    final visited = <MarkSpan>{};
    final acceptedClusters = <Set<MarkSpan>>[];
    for (final seed in candidates) {
      if (visited.contains(seed)) continue;
      final cluster = <MarkSpan>{seed};
      visited.add(seed);
      var grew = true;
      while (grew) {
        grew = false;
        for (final m in candidates) {
          if (visited.contains(m)) continue;
          final touches = cluster.any(
            (x) => m.start <= x.end && x.start <= m.end,
          );
          if (touches) {
            cluster.add(m);
            visited.add(m);
            grew = true;
          }
        }
      }
      if (_roundTripMatches(base, cluster)) {
        acceptedClusters.add(cluster);
      } else if (cluster.length > 1) {
        // 组合簇无法整体往返时，先按严格区间重叠拆分子簇（避免仅端点相接的相邻 mark 互相牵连），
        // 优先整子簇合入，仍失败的多 mark 子簇再降级逐个试探。
        final subVisited = <MarkSpan>{};
        final overlapGroups = <Set<MarkSpan>>[];
        for (final s in cluster) {
          if (subVisited.contains(s)) continue;
          final group = <MarkSpan>{s};
          subVisited.add(s);
          var subGrew = true;
          while (subGrew) {
            subGrew = false;
            for (final m in cluster) {
              if (subVisited.contains(m)) continue;
              if (group.any((x) => m.start < x.end && x.start < m.end)) {
                group.add(m);
                subVisited.add(m);
                subGrew = true;
              }
            }
          }
          overlapGroups.add(group);
        }
        final safeSubset = <MarkSpan>{};
        for (final group in overlapGroups) {
          final trialGroup = {...safeSubset, ...group};
          if (_roundTripMatches(base, trialGroup)) {
            safeSubset.addAll(group);
            continue;
          }
          for (final m in group) {
            final trial = {...safeSubset, m};
            if (_roundTripMatches(base, trial)) {
              safeSubset.add(m);
            }
          }
        }
        if (safeSubset.isNotEmpty) {
          acceptedClusters.add(safeSubset);
        }
      }
    }

    if (acceptedClusters.isEmpty) return const {};
    final combined = <MarkSpan>{
      for (final cluster in acceptedClusters) ...cluster,
    };
    if (acceptedClusters.length == 1 || _roundTripMatches(base, combined)) {
      return combined;
    }

    // 多簇并存发生意外跨簇干扰时，按顺序贪婪合入仍保持整体无损往返的簇。
    final safe = <MarkSpan>{};
    for (final cluster in acceptedClusters) {
      final trial = {...safe, ...cluster};
      if (_roundTripMatches(base, trial)) {
        safe.addAll(cluster);
      }
    }
    return safe;
  }

  /// 验证将 [subset] 物化后再全量折叠，是否与 [base] 在文本、marks、atoms、
  /// softBreaks 四维度完全等价。
  static bool _roundTripMatches(
    EditableTextContent base,
    Set<MarkSpan> subset,
  ) {
    if (subset.isEmpty) return true;
    final materialized = materializeMarksToLiteralMulti(
      base,
      subset,
      boundaryOutside: true,
    );
    final folded = foldInlineMarksForExport(materialized.content).content;
    return folded.text == base.text &&
        mapEquals(folded.atoms, base.atoms) &&
        setEquals(folded.softBreaks, base.softBreaks) &&
        _sameMarkSet(folded.marks, base.marks);
  }

  /// mark 多重集合等价比较（允许未声明 `isAutoLink` 的显式链接在往返后归一为 false）。
  static bool _sameMarkSet(List<MarkSpan> a, List<MarkSpan> b) {
    if (a.length != b.length) return false;
    final rest = [...b];
    for (final m in a) {
      if (rest.remove(m)) continue;
      final index = rest.indexWhere(
        (old) =>
            m.kind == MarkKind.link &&
            old.kind == m.kind &&
            m.isAutoLink == false &&
            old.isAutoLink == null &&
            old.start == m.start &&
            old.end == m.end &&
            old.attr == m.attr,
      );
      if (index < 0) return false;
      rest.removeAt(index);
    }
    return true;
  }
}
