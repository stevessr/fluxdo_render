/// 把全局 [DocumentSelection] 拆成「每个块的渲染偏移区间」。
///
/// 高亮(各块画自己的 box)和复制(各块投影自己的文本)都要用。归一化:
/// 按文档/视觉序 `(chunkIndex, docOrder)` 定 start/end,端点块截 renderOffset,
/// 中间块整段。**纯逻辑序 + 逻辑块表 projection**:中间/端点块即使滚出视口被
/// 回收,也能算出区间与文本(对齐 Flutter SelectionArea / CodeMirror state.doc)。
library;

import 'projection.dart';
import 'selection_geometry.dart';
import 'selection_registry.dart';

/// 单块的渲染偏移区间 `[start, end)`。
///
/// 持 [id] + [projection] 逻辑快照(非 live handle)→ 回收块照样能复制;
/// 需要几何(高亮/锚点)时调用方按 [id] 向 registry 取 live handle(可能为 null)。
class BlockRange {
  const BlockRange(this.id, this.projection, this.start, this.end);
  final SelectableBlockId id;
  final RenderTextProjection projection;
  final int start;
  final int end;
  bool get isEmpty => start >= end;
}

/// 计算单个块 [id] 在 [selection] 中的渲染偏移区间 `[start, end)`（O(1) 无排序）。
///
/// 语义与从 [expandSelection] 结果中查找该块完全一致：
/// - 先验证两个端点与本块 [id] 均已登记在逻辑块表（允许端点块已滚出视口回收）；
/// - 按 `(chunkIndex, docOrder)`（同块再按 renderOffset）规范化起止端点；
/// - 首末块截断、中间块整段 `[0, renderLength)`、单块同时应用两端边界；
/// - 统一按本块逻辑 `projection.renderLength` clamp，空区间返回 null。
BlockRange? blockRangeInSelection(
  SelectionRegistry registry,
  DocumentSelection selection,
  SelectableBlockId id,
) {
  final block = registry.logicalById(id);
  if (block == null) return null;
  if (registry.logicalById(selection.base.blockId) == null ||
      registry.logicalById(selection.extent.blockId) == null) {
    return null;
  }

  final baseId = selection.base.blockId;
  final extentId = selection.extent.blockId;
  final baseVsExtent = baseId.compareTo(extentId);
  final baseFirst =
      baseVsExtent < 0 ||
      (baseVsExtent == 0 &&
          selection.base.renderOffset <= selection.extent.renderOffset);

  final SelectableBlockId startId;
  final int startOffset;
  final SelectableBlockId endId;
  final int endOffset;
  if (baseFirst) {
    startId = baseId;
    startOffset = selection.base.renderOffset;
    endId = extentId;
    endOffset = selection.extent.renderOffset;
  } else {
    startId = extentId;
    startOffset = selection.extent.renderOffset;
    endId = baseId;
    endOffset = selection.base.renderOffset;
  }

  final cmpStart = id.compareTo(startId);
  if (cmpStart < 0) return null;
  final cmpEnd = id.compareTo(endId);
  if (cmpEnd > 0) return null;

  final len = block.projection.renderLength;
  final s = cmpStart == 0 ? startOffset : 0;
  final e = cmpEnd == 0 ? endOffset : len;
  final cs = s.clamp(0, len);
  final ce = e.clamp(0, len);
  if (cs >= ce) return null;
  return BlockRange(block.id, block.projection, cs, ce);
}

int _binarySearchLogicalBlock(List<LogicalBlock> order, SelectableBlockId id) {
  var low = 0;
  var high = order.length - 1;
  while (low <= high) {
    final mid = (low + high) >>> 1;
    final cmp = order[mid].id.compareTo(id);
    if (cmp == 0) return mid;
    if (cmp < 0) {
      low = mid + 1;
    } else {
      high = mid - 1;
    }
  }
  return -1;
}

/// 按文档/视觉序展开 selection,返回涉及的每个块及其渲染偏移区间。
///
/// 单块选区:返回该块一段(start/end 按 renderOffset 排序)。
/// 跨块选区:首块 [startOffset, len)、中间块整段、末块 [0, endOffset)。
/// 端点块不在逻辑块表(从未注册过)时返回空列表。
List<BlockRange> expandSelection(
  SelectionRegistry registry,
  DocumentSelection selection,
) {
  if (registry.logicalById(selection.base.blockId) == null ||
      registry.logicalById(selection.extent.blockId) == null) {
    return const [];
  }
  final order = registry.orderedBlocks();
  if (order.isEmpty) return const [];

  final baseIdx = _binarySearchLogicalBlock(order, selection.base.blockId);
  final extentIdx = _binarySearchLogicalBlock(order, selection.extent.blockId);
  if (baseIdx < 0 || extentIdx < 0) return const [];

  // 归一化:确定文档序上的 (startIdx, startOffset) → (endIdx, endOffset)
  late int startIdx, endIdx, startOffset, endOffset;
  if (baseIdx < extentIdx ||
      (baseIdx == extentIdx &&
          selection.base.renderOffset <= selection.extent.renderOffset)) {
    startIdx = baseIdx;
    startOffset = selection.base.renderOffset;
    endIdx = extentIdx;
    endOffset = selection.extent.renderOffset;
  } else {
    startIdx = extentIdx;
    startOffset = selection.extent.renderOffset;
    endIdx = baseIdx;
    endOffset = selection.base.renderOffset;
  }

  final result = <BlockRange>[];
  for (var i = startIdx; i <= endIdx; i++) {
    final b = order[i];
    final len = b.projection.renderLength;
    final s = (i == startIdx) ? startOffset : 0;
    final e = (i == endIdx) ? endOffset : len;
    final cs = s.clamp(0, len);
    final ce = e.clamp(0, len);
    if (cs < ce) result.add(BlockRange(b.id, b.projection, cs, ce));
  }
  return result;
}
