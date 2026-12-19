/// 长文视口级惰性虚拟化控制器与顶层渲染项占位封装。
///
/// 职责：
/// - 仅在顶层渲染项数量超过 [kViewportLazyThreshold] 时启用，短中文档零介入；
/// - 维护顶层渲染项的实测高度缓存与轻量估算高度，离屏卸载时以缓存高度占位防坍缩与跳动；
/// - 基于视口上下 [kViewportLazyBufferExtent] 预加载窗口与运行态强制常驻集合，
///   通过按项 [ValueListenable] 精准驱动单顶层项的挂载与卸载，避免整树重建。
library;

import 'dart:math' as math;

import 'package:flutter/foundation.dart'
    show ValueListenable, listEquals, setEquals, visibleForTesting;
import 'package:flutter/rendering.dart' show RenderProxyBox;
import 'package:flutter/widgets.dart';

import '../../config/typography_spec.dart';
import '../../node/node.dart'
    show CodeBlockNode, HorizontalRuleNode, ImageGridNode, ImageRun, TableNode;
import '../../render/block_text_styles.dart' show headingStyleFor;
import '../model/editor_block.dart';

/// 启用视口级惰性虚拟化的顶层渲染项默认数量阈值。
///
/// 顶层项（独立顶层块或顶层容器壳分组）数量小于等于该阈值时完全直通构建，
/// 保证短中帖与存量用例零额外开销、零行为变化。
const int kViewportLazyThreshold = 40;

/// 视口上下预加载缓冲区像素高度（±600px）。
const double kViewportLazyBufferExtent = 600.0;

/// 滚动通知触发视口窗口重算的位移节流阈值（px）。
const double kViewportLazyScrollThrottlePx = 48.0;

/// 顶层渲染项元数据（对应单个顶层块或单个顶层容器壳分组）。
@immutable
class ViewportTopLevelEntry {
  const ViewportTopLevelEntry({
    required this.itemKey,
    required this.startBlockIndex,
    required this.endBlockIndex,
    required this.blockIds,
    required this.estimatedHeight,
    this.topContainerGroupId,
  });

  /// 顶层项稳定身份键（与块 id 或顶层容器分组键对齐）。
  final String itemKey;

  /// 包含块在 `EditorState.blocks` 中的起始索引（含）。
  final int startBlockIndex;

  /// 包含块在 `EditorState.blocks` 中的结束索引（不含）。
  final int endBlockIndex;

  /// 本顶层项涵盖的全部块 id，用于动态强制常驻判定。
  final Set<String> blockIds;

  /// 首次未实测前的轻量估算高度。
  final double estimatedHeight;

  /// 若为顶层容器壳分组，记录最外层容器 `groupId`；独立块为 null。
  final String? topContainerGroupId;

  bool isPinnedBy(
    Set<String> pinnedBlockIds,
    Set<String> pinnedContainerGroupIds,
  ) {
    if (topContainerGroupId != null &&
        pinnedContainerGroupIds.contains(topContainerGroupId)) {
      return true;
    }
    if (pinnedBlockIds.isEmpty) return false;
    // 遍历较小集合降低大容器或大选区场景下的判定成本。
    if (blockIds.length <= pinnedBlockIds.length) {
      for (final id in blockIds) {
        if (pinnedBlockIds.contains(id)) return true;
      }
    } else {
      for (final id in pinnedBlockIds) {
        if (blockIds.contains(id)) return true;
      }
    }
    return false;
  }
}

/// 供单测观测 [buildViewportTopLevelEntries] 实际执行构建的次数。
@visibleForTesting
int debugViewportTopLevelEntriesBuildCount = 0;

/// 计算用于高度估算与顶层项缓存键的有效内容宽度：
/// 有限宽度时取 `max(160.0, viewportWidth - 24.0)`，否则回落 `360.0`。
double effectiveViewportContentWidth(double? viewportWidth) =>
    (viewportWidth != null && viewportWidth.isFinite)
    ? math.max(160.0, viewportWidth - 24.0)
    : 360.0;

/// 将 `blocks` 按顶层容器分组拆分为顶层渲染项列表，并计算初始轻量估算高度。
List<ViewportTopLevelEntry> buildViewportTopLevelEntries(
  List<EditorBlock> blocks, {
  required TextStyle baseStyle,
  FluxdoTypographySpec typographySpec = FluxdoTypographySpec.compact,
  double? viewportWidth,
}) {
  assert(() {
    debugViewportTopLevelEntriesBuildCount++;
    return true;
  }());
  final out = <ViewportTopLevelEntry>[];
  var i = 0;
  while (i < blocks.length) {
    final first = blocks[i];
    if (first.containers.isNotEmpty) {
      final frame = first.containers.first;
      final runStart = i;
      final ids = <String>{first.id};
      i++;
      while (i < blocks.length) {
        final next = blocks[i];
        if (next.containers.isNotEmpty && next.containers.first == frame) {
          ids.add(next.id);
          i++;
        } else {
          break;
        }
      }
      out.add(
        ViewportTopLevelEntry(
          itemKey: 'shell_${frame.groupId}_${first.id}_0',
          startBlockIndex: runStart,
          endBlockIndex: i,
          blockIds: ids,
          topContainerGroupId: frame.groupId,
          estimatedHeight: estimateTopLevelEntryHeight(
            blocks,
            runStart,
            i,
            baseStyle: baseStyle,
            typographySpec: typographySpec,
            viewportWidth: viewportWidth,
          ),
        ),
      );
      continue;
    }
    out.add(
      ViewportTopLevelEntry(
        itemKey: 'blk_${first.id}',
        startBlockIndex: i,
        endBlockIndex: i + 1,
        blockIds: {first.id},
        estimatedHeight: estimateTopLevelEntryHeight(
          blocks,
          i,
          i + 1,
          baseStyle: baseStyle,
          typographySpec: typographySpec,
          viewportWidth: viewportWidth,
        ),
      ),
    );
    i++;
  }
  return out;
}

/// 按块类型、文本长度与换行数轻量估算顶层渲染项高度，用于首次实测前占位。
double estimateTopLevelEntryHeight(
  List<EditorBlock> blocks,
  int start,
  int end, {
  required TextStyle baseStyle,
  FluxdoTypographySpec typographySpec = FluxdoTypographySpec.compact,
  double? viewportWidth,
}) {
  final effectiveWidth = effectiveViewportContentWidth(viewportWidth);
  var total = 0.0;
  for (var i = start; i < end; i++) {
    total += _estimateSingleBlockHeight(
      blocks[i],
      baseStyle: baseStyle,
      typographySpec: typographySpec,
      textBlockMargins: editorTextBlockMargins(
        blocks,
        i,
        baseStyle.fontSize ?? typographySpec.baseFontSize,
      ),
      contentWidth: effectiveWidth,
    );
  }
  if (start < end && blocks[start].containers.isNotEmpty) {
    final frame = blocks[start].containers.first;
    final shellOverhead = switch (frame) {
      DetailsFrame() || CalloutFrame() => 48.0,
      _ => 24.0,
    };
    total += shellOverhead;
  }
  return math.max(24.0, total);
}

/// 视口占位、实际编辑区和空段落提示共用块边距。
EdgeInsets? editorTextBlockMargins(
  List<EditorBlock> blocks,
  int index,
  double em,
) {
  final block = blocks[index];
  if (block is! TextBlock) return null;
  EditorBlock? siblingAt(int i) {
    if (i < 0 || i >= blocks.length) return null;
    final sibling = blocks[i];
    return listEquals(sibling.containers, block.containers) ? sibling : null;
  }

  final previous = siblingAt(index - 1);
  final next = siblingAt(index + 1);
  if (!block.isHeading) {
    return EdgeInsets.only(
      top: previous is TextBlock && previous.isHeading ? 0 : 4,
      bottom: next is TextBlock && next.isHeading ? 0 : 4,
    );
  }
  final level = block.headingLevel - 1;
  final inContainer = block.containers.isNotEmpty;
  final top = switch (previous) {
    TextBlock(isHeading: true) =>
      FluxdoTypographySpec.consecutiveHeadingTopMarginEm,
    null when inContainer => 0.0,
    _ => FluxdoTypographySpec.headingTopMarginEm[level],
  };
  final bottom = switch (next) {
    TextBlock(isHeading: true) => 0.0,
    null when inContainer => 0.0,
    _ => FluxdoTypographySpec.headingBottomMarginEm[level],
  };
  return EdgeInsets.only(top: top * em, bottom: bottom * em);
}

double _estimateSingleBlockHeight(
  EditorBlock block, {
  required TextStyle baseStyle,
  required FluxdoTypographySpec typographySpec,
  required EdgeInsets? textBlockMargins,
  required double contentWidth,
}) {
  if (block is TextBlock) {
    final style = block.isHeading
        ? headingStyleFor(
            baseStyle,
            block.headingLevel,
            typographySpec: typographySpec,
          )
        : baseStyle;
    final fontSize = style.fontSize ?? typographySpec.baseFontSize;
    final lineHeight =
        fontSize * (style.height ?? typographySpec.bodyLineHeight);
    final indent = block.isListItem
        ? fontSize * typographySpec.cumulativeListIndentEm(block.depth)
        : 0.0;
    final availWidth = math.max(120.0, contentWidth - indent);
    // 兼顾中英文混排宽度的保守估算每行字符数。
    final charsPerLine = math.max(8, (availWidth / (fontSize * 0.65)).floor());
    final text = block.content.text;
    var lines = 0;
    if (text.isEmpty) {
      lines = 1;
    } else {
      for (final segment in text.split('\n')) {
        lines += math.max(1, (segment.length / charsPerLine).ceil());
      }
    }
    var imageExtra = 0.0;
    for (final atom in block.content.atoms.values) {
      if (atom is ImageRun) {
        imageExtra += 180.0;
      }
    }
    return lines * lineHeight +
        imageExtra +
        (textBlockMargins?.vertical ?? 8.0);
  }
  if (block is IslandBlock) {
    final node = block.node;
    if (node is TableNode) {
      final rowCount = math.max(1, node.rows.length);
      return rowCount * 40.0 + 36.0;
    }
    if (node is CodeBlockNode) {
      final codeLines = ('\n'.allMatches(node.code).length + 1).clamp(1, 24);
      return codeLines * 20.0 + 48.0;
    }
    if (node is ImageGridNode) {
      return 220.0;
    }
    if (node is HorizontalRuleNode) {
      return 24.0;
    }
    return 120.0;
  }
  return 32.0;
}

/// 顶层项挂载状态通知器：支持父 build 周期静默同步，不触发构建期通知异常。
class _LazyMountNotifier extends ChangeNotifier
    implements ValueListenable<bool> {
  _LazyMountNotifier(this._value);

  bool _value;

  @override
  bool get value => _value;

  void update(bool next, {required bool notify}) {
    if (_value == next) return;
    _value = next;
    if (notify) notifyListeners();
  }

  /// 当顶层项保持离屏占位态（`!_value`）但有效占位高度变更时，
  /// 仅通知当前这一项的 `ValueListenableBuilder<bool>` 刷新占位 `SizedBox`。
  void notifyPlaceholderHeightChanged() {
    if (!_value) notifyListeners();
  }
}

/// 长文视口惰性虚拟化状态控制器。
///
/// 负责维护：
/// - 顶层渲染项列表与按项挂载开关（`ValueListenable<bool>`）；
/// - 实测高度缓存（滚出视口后保持精确占位高度，避免坍缩与回滚跳动）；
/// - 滚动窗口与外层头部偏移校准，以及动态强制常驻集合同步。
class EditorViewportVirtualizer {
  EditorViewportVirtualizer({
    this.bufferExtent = kViewportLazyBufferExtent,
    this.scrollThrottlePx = kViewportLazyScrollThrottlePx,
  });

  final double bufferExtent;
  final double scrollThrottlePx;

  List<ViewportTopLevelEntry> _entries = const [];
  final Map<String, int> _entryIndexByBlockId = {};
  final Map<String, double> _estimatedHeights = {};
  final Map<String, double> _measuredHeights = {};
  final Map<String, _LazyMountNotifier> _notifiers = {};

  Set<String> _pinnedBlockIds = const {};
  Set<String> _pinnedContainerGroupIds = const {};

  double _windowTop = -kViewportLazyBufferExtent;
  double _windowBottom = 800.0 + kViewportLazyBufferExtent;
  bool _hasViewportMetrics = false;

  /// 编辑器顶部相对外层滚动起点的偏移量（用于滚动瞬间零延迟推算局部视口区间）。
  double _editorOffsetInScroll = 0.0;
  bool _hasScrollCalibration = false;
  double? _lastWindowScrollPixels;

  double _pendingMeasuredDelta = 0.0;
  bool _disposed = false;

  /// 当前是否处于长文虚拟化激活态。
  bool get isActive => _entries.isNotEmpty;

  /// 当前顶层渲染项总数。
  int get entryCount => _entries.length;

  /// 当前处于真实挂载态的顶层项数量（调试与测试观测用）。
  int get mountedCount {
    var count = 0;
    for (final entry in _entries) {
      if (_notifiers[entry.itemKey]?.value == true) count++;
    }
    return count;
  }

  /// 查询某顶层项最近一次实测高度；尚未测量返回 null。
  double? measuredHeightFor(String itemKey) => _measuredHeights[itemKey];

  /// 查询某顶层项当前有效占位高度（实测高度优先，否则估算高度）。
  double heightFor(String itemKey, {double fallback = 32.0}) =>
      _measuredHeights[itemKey] ?? _estimatedHeights[itemKey] ?? fallback;

  /// 取得某顶层项对应的挂载状态监听对象。
  ValueListenable<bool> mountListenableFor(String itemKey) =>
      _notifiers.putIfAbsent(itemKey, () => _LazyMountNotifier(false));

  /// 退出长文虚拟化模式（如文档缩减至阈值以内），释放全量按项监听与缓存。
  void deactivate() {
    if (_entries.isEmpty &&
        _notifiers.isEmpty &&
        _measuredHeights.isEmpty &&
        _estimatedHeights.isEmpty) {
      return;
    }
    reset();
  }

  /// 在父级构建周期同步顶层项列表与强制常驻集合。
  ///
  /// 父级 `build` 期间必须传 `notify: false`，仅静默收敛内部状态。
  void syncEntries({
    required List<ViewportTopLevelEntry> entries,
    required Set<String> pinnedBlockIds,
    required Set<String> pinnedContainerGroupIds,
    required double fallbackViewportHeight,
    required double currentScrollPixels,
    Set<String> invalidatedBlockIds = const {},
    required bool notify,
  }) {
    if (_disposed) return;
    final prevBlockIdsByKey = <String, Set<String>>{
      for (final entry in _entries) entry.itemKey: entry.blockIds,
    };
    _entries = entries;
    _pinnedBlockIds = pinnedBlockIds;
    _pinnedContainerGroupIds = pinnedContainerGroupIds;

    final liveKeys = <String>{};
    final dirtyKeys = <String>{};
    _estimatedHeights.clear();
    _entryIndexByBlockId.clear();
    for (var i = 0; i < entries.length; i++) {
      final entry = entries[i];
      liveKeys.add(entry.itemKey);
      _estimatedHeights[entry.itemKey] = entry.estimatedHeight;
      var invalidated = false;
      for (final blockId in entry.blockIds) {
        _entryIndexByBlockId[blockId] = i;
        if (!invalidated &&
            invalidatedBlockIds.isNotEmpty &&
            invalidatedBlockIds.contains(blockId)) {
          invalidated = true;
        }
      }
      final prevBlockIds = prevBlockIdsByKey[entry.itemKey];
      if (invalidated ||
          (prevBlockIds != null && !setEquals(prevBlockIds, entry.blockIds))) {
        dirtyKeys.add(entry.itemKey);
      }
    }

    // 清理已移除顶层项的缓存与通知器，防止长会话编辑产生内存泄漏。
    final staleKeys = _notifiers.keys
        .where((key) => !liveKeys.contains(key))
        .toList();
    for (final key in staleKeys) {
      _notifiers.remove(key)?.dispose();
      _measuredHeights.remove(key);
    }
    _measuredHeights.removeWhere((key, _) => !liveKeys.contains(key));

    if (!_hasViewportMetrics) {
      final baseTop = _hasScrollCalibration
          ? currentScrollPixels - _editorOffsetInScroll
          : currentScrollPixels;
      _windowTop = baseTop - bufferExtent;
      _windowBottom = baseTop + fallbackViewportHeight + bufferExtent;
      _lastWindowScrollPixels = currentScrollPixels;
      _hasViewportMetrics = true;
    }

    _recomputeMountStates(notify: notify, dirtyKeys: dirtyKeys);
  }

  /// 切片同步路径增量刷新内容已变的顶层项：
  /// - 更新受影响顶层项的估算高度，并可原子合入最新的强制常驻集合；
  /// - 仅对本次同步后处于离屏占位态（含同事务中由强制挂载切换为离屏占位态）的变更项
  ///   删除过期 `_measuredHeights` 并按新估高刷新占位；
  /// - 对持续保持挂载在屏的项保留原有 `_measuredHeights`（如固定高度 transient 组件未重排时
  ///   不丢失实测高度；若真实子树布局高度变化，`_MeasuredHeightBox` 会实时覆盖）。
  ///
  /// 返回是否有任意离屏项有效占位高度变更或挂载窗口切换。
  bool refreshModifiedBlocks({
    required List<EditorBlock> blocks,
    required Set<String> modifiedBlockIds,
    required TextStyle baseStyle,
    FluxdoTypographySpec typographySpec = FluxdoTypographySpec.compact,
    double? viewportWidth,
    Set<String>? pinnedBlockIds,
    Set<String>? pinnedContainerGroupIds,
    required bool notify,
  }) {
    if (_disposed || _entries.isEmpty || modifiedBlockIds.isEmpty) {
      return false;
    }
    var pinnedChanged = false;
    if (pinnedBlockIds != null && !setEquals(_pinnedBlockIds, pinnedBlockIds)) {
      _pinnedBlockIds = pinnedBlockIds;
      pinnedChanged = true;
    }
    if (pinnedContainerGroupIds != null &&
        !setEquals(_pinnedContainerGroupIds, pinnedContainerGroupIds)) {
      _pinnedContainerGroupIds = pinnedContainerGroupIds;
      pinnedChanged = true;
    }

    final affectedIndices = <int>{};
    for (final blockId in modifiedBlockIds) {
      final idx = _entryIndexByBlockId[blockId];
      if (idx != null) affectedIndices.add(idx);
    }
    if (affectedIndices.isEmpty) {
      return pinnedChanged ? _recomputeMountStates(notify: notify) : false;
    }

    var anyUnmountedHeightChanged = false;
    var hasUnmountedAffected = false;
    List<ViewportTopLevelEntry>? updatedEntries;
    final dirtyKeys = <String>{};
    final placeholderNotifiers = <_LazyMountNotifier>[];

    for (final idx in affectedIndices) {
      final entry = _entries[idx];
      if (entry.endBlockIndex > blocks.length) continue;

      final notifier = _notifiers[entry.itemKey];
      final isMounted = notifier?.value == true;
      final prevHeight = heightFor(
        entry.itemKey,
        fallback: entry.estimatedHeight,
      );
      final nextEstimated = estimateTopLevelEntryHeight(
        blocks,
        entry.startBlockIndex,
        entry.endBlockIndex,
        baseStyle: baseStyle,
        typographySpec: typographySpec,
        viewportWidth: viewportWidth,
      );
      dirtyKeys.add(entry.itemKey);
      _estimatedHeights[entry.itemKey] = nextEstimated;
      if ((entry.estimatedHeight - nextEstimated).abs() >= 0.5) {
        updatedEntries ??= List<ViewportTopLevelEntry>.of(_entries);
        updatedEntries[idx] = ViewportTopLevelEntry(
          itemKey: entry.itemKey,
          startBlockIndex: entry.startBlockIndex,
          endBlockIndex: entry.endBlockIndex,
          blockIds: entry.blockIds,
          estimatedHeight: nextEstimated,
          topContainerGroupId: entry.topContainerGroupId,
        );
      }
      if (!isMounted) {
        hasUnmountedAffected = true;
        if ((nextEstimated - prevHeight).abs() >= 0.5) {
          anyUnmountedHeightChanged = true;
          if (notify && notifier != null) {
            placeholderNotifiers.add(notifier);
          }
        }
      }
    }

    if (updatedEntries != null) {
      _entries = updatedEntries;
    }
    if (!hasUnmountedAffected && !pinnedChanged) {
      return false;
    }

    final mountChanged = _recomputeMountStates(
      notify: notify,
      dirtyKeys: dirtyKeys,
    );
    if (notify) {
      for (final notifier in placeholderNotifiers) {
        notifier.notifyPlaceholderHeightChanged();
      }
    }
    return anyUnmountedHeightChanged || mountChanged;
  }

  /// 动态更新强制常驻集合（如光标跨离屏块跳转、孤岛进入编辑态或对象选中变化）。
  ///
  /// 返回是否有任意顶层项发生挂载/卸载状态切换。
  bool updatePinned({
    required Set<String> pinnedBlockIds,
    required Set<String> pinnedContainerGroupIds,
    required bool notify,
  }) {
    if (_disposed || _entries.isEmpty) return false;
    if (setEquals(_pinnedBlockIds, pinnedBlockIds) &&
        setEquals(_pinnedContainerGroupIds, pinnedContainerGroupIds)) {
      return false;
    }
    _pinnedBlockIds = pinnedBlockIds;
    _pinnedContainerGroupIds = pinnedContainerGroupIds;
    return _recomputeMountStates(notify: notify);
  }

  /// 响应外层纵向滚动位置变化，按节流阈值更新视口预加载窗口。
  ///
  /// 返回是否有任意顶层项发生挂载/卸载状态切换。
  bool updateFromScroll({
    required double pixels,
    required double viewportDimension,
    required bool notify,
    bool force = false,
  }) {
    if (_disposed || _entries.isEmpty) return false;
    if (!force &&
        _lastWindowScrollPixels != null &&
        (pixels - _lastWindowScrollPixels!).abs() < scrollThrottlePx) {
      return false;
    }
    final localTop = _hasScrollCalibration
        ? pixels - _editorOffsetInScroll
        : pixels;
    _windowTop = localTop - bufferExtent;
    _windowBottom = localTop + viewportDimension + bufferExtent;
    _lastWindowScrollPixels = pixels;
    _hasViewportMetrics = true;
    return _recomputeMountStates(notify: notify);
  }

  /// 帧后用真实渲染几何校准编辑器局部视口范围与滚动基准偏移。
  ///
  /// 返回是否有任意顶层项发生挂载/卸载状态切换。
  bool calibrateFromLayout({
    required double visibleTopInEditor,
    required double visibleBottomInEditor,
    double? currentScrollPixels,
    required bool notify,
  }) {
    if (_disposed || _entries.isEmpty) return false;
    if (!visibleTopInEditor.isFinite || !visibleBottomInEditor.isFinite) {
      return false;
    }
    if (currentScrollPixels != null && currentScrollPixels.isFinite) {
      _editorOffsetInScroll = currentScrollPixels - visibleTopInEditor;
      _hasScrollCalibration = true;
      _lastWindowScrollPixels = currentScrollPixels;
    }
    _windowTop = visibleTopInEditor - bufferExtent;
    _windowBottom = visibleBottomInEditor + bufferExtent;
    _hasViewportMetrics = true;
    _pendingMeasuredDelta = 0.0;
    return _recomputeMountStates(notify: notify);
  }

  /// 记录已挂载顶层项的最新实测高度。
  ///
  /// 当累计高度变化超过阈值时返回 true，提示宿主在帧后重新校准视口窗口。
  bool recordMeasuredHeight(String itemKey, double height) {
    if (_disposed || !height.isFinite || height <= 0) return false;
    final previous = _measuredHeights[itemKey] ?? _estimatedHeights[itemKey];
    _measuredHeights[itemKey] = height;
    if (previous == null || (height - previous).abs() < 0.5) {
      return false;
    }
    _pendingMeasuredDelta += (height - previous).abs();
    if (_pendingMeasuredDelta >= 16.0) {
      _pendingMeasuredDelta = 0.0;
      return true;
    }
    return false;
  }

  bool _recomputeMountStates({
    required bool notify,
    Set<String> dirtyKeys = const {},
  }) {
    var changed = false;
    var cursorY = 0.0;
    for (final entry in _entries) {
      final key = entry.itemKey;
      final existing = _notifiers[key];
      final wasMounted = existing?.value == true;
      final isDirty = dirtyKeys.isNotEmpty && dirtyKeys.contains(key);
      if (isDirty && !wasMounted) {
        _measuredHeights.remove(key);
      }
      final itemHeight = heightFor(key, fallback: entry.estimatedHeight);
      final top = cursorY;
      final bottom = cursorY + itemHeight;

      final inWindow = bottom >= _windowTop && top <= _windowBottom;
      final pinned = entry.isPinnedBy(
        _pinnedBlockIds,
        _pinnedContainerGroupIds,
      );
      var shouldMount = inWindow || pinned;

      if (isDirty && wasMounted && !shouldMount) {
        // 本次同步按旧实测判定离屏：先失效过期实测并按新估高推进游标，
        // 再按新底边复核可见窗口，避免视口上方短块变长延入窗口时误闪一帧空占位。
        _measuredHeights.remove(key);
        final nextBottom = top + entry.estimatedHeight;
        cursorY = nextBottom;
        shouldMount = nextBottom >= _windowTop && top <= _windowBottom;
      } else {
        cursorY = bottom;
      }

      if (existing == null) {
        _notifiers[key] = _LazyMountNotifier(shouldMount);
      } else if (existing.value != shouldMount) {
        existing.update(shouldMount, notify: notify);
        changed = true;
      }
    }
    return changed;
  }

  /// 清空状态与缓存（切换文档实例或退出虚拟化模式时调用）。
  void reset() {
    for (final notifier in _notifiers.values) {
      notifier.dispose();
    }
    _notifiers.clear();
    _entries = const [];
    _entryIndexByBlockId.clear();
    _estimatedHeights.clear();
    _measuredHeights.clear();
    _pinnedBlockIds = const {};
    _pinnedContainerGroupIds = const {};
    _hasViewportMetrics = false;
    _editorOffsetInScroll = 0.0;
    _hasScrollCalibration = false;
    _lastWindowScrollPixels = null;
    _pendingMeasuredDelta = 0.0;
  }

  /// 彻底释放资源。
  void dispose() {
    _disposed = true;
    reset();
  }
}

/// 顶层渲染项惰性虚拟化外壳：在屏或强制常驻时挂载真实子树并测量高度，
/// 离屏时卸载子树并渲染缓存高度的透明占位。
class EditorViewportLazyItem extends StatelessWidget {
  const EditorViewportLazyItem({
    super.key,
    required this.itemKey,
    required this.mountListenable,
    required this.placeholderHeight,
    required this.onMeasuredHeight,
    required this.builder,
  });

  final String itemKey;
  final ValueListenable<bool> mountListenable;
  final double Function() placeholderHeight;
  final void Function(String itemKey, double height) onMeasuredHeight;
  final WidgetBuilder builder;

  @override
  Widget build(BuildContext context) {
    // 使用 ListenableBuilder 而非 ValueListenableBuilder：父 build 周期静默调用
    // syncEntries(notify: false) 变更 mountListenable.value 时，同帧 rebuild 也能
    // 直接读取最新挂载态，避免 ValueListenableBuilder 内部旧值缓存滞后一帧。
    return ListenableBuilder(
      listenable: mountListenable,
      builder: (context, _) {
        if (!mountListenable.value) {
          return SizedBox(
            key: ValueKey('lazy_placeholder_$itemKey'),
            height: placeholderHeight(),
          );
        }
        return _MeasuredHeightBox(
          onHeightMeasured: (height) => onMeasuredHeight(itemKey, height),
          child: builder(context),
        );
      },
    );
  }
}

class _MeasuredHeightBox extends SingleChildRenderObjectWidget {
  const _MeasuredHeightBox({
    required this.onHeightMeasured,
    required super.child,
  });

  final ValueChanged<double> onHeightMeasured;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderMeasuredHeightBox(onHeightMeasured);

  @override
  void updateRenderObject(
    BuildContext context,
    covariant _RenderMeasuredHeightBox renderObject,
  ) {
    renderObject.onHeightMeasured = onHeightMeasured;
  }
}

class _RenderMeasuredHeightBox extends RenderProxyBox {
  _RenderMeasuredHeightBox(this.onHeightMeasured);

  ValueChanged<double> onHeightMeasured;

  @override
  void performLayout() {
    super.performLayout();
    final h = size.height;
    if (h.isFinite && h > 0) {
      onHeightMeasured(h);
    }
  }
}
