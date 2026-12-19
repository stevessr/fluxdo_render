/// 选区边缘自动滚 —— 拖选/拖托柄时,统一驱动「外层页面 Scrollable + 拖拽点
/// 所在块的内部滚动器」(代码块横滚/限高纵滚等)的边缘自动滚动。
///
/// 对齐 Flutter SDK 的分层语义:SDK 里每个 Scrollable 都自带
/// _ScrollableSelectionContainerDelegate,选区端点拖出自己视口时**各自**
/// 自动滚自己的轴。自研选区的手势/托柄在顶层统一处理,故由本类扫描
/// 拖拽点命中的块,把它注册的内部滚动器(SelectableBlockHandle
/// .interiorScrollablesGetter)一并纳入边缘自动滚;每次滚动后通过
/// [onScrolled] 让调用方按钉住的指针位置 re-extend(滚动扩选)。
library;

import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import 'selection_registry.dart';

class SelectionEdgeAutoScroller {
  SelectionEdgeAutoScroller({
    required this.registry,
    this.outerScrollable,
    this.outerViewportInsetsGetter,
    this.outerEdgeExtent = 64.0,
    this.interiorEdgeExtent = 30.0,
    this.onScrolled,
    this.velocityScalar = 30,
  });

  final SelectionRegistry registry;

  /// 外层(页面级)Scrollable;可为 null(无滚动容器的场景,如用户卡 bio)。
  /// 祖先变化时由调用方更新。
  ScrollableState? outerScrollable;

  /// 可选的外层滚动容器遮挡内边距推导(扣除悬浮底栏/系统安全区/软键盘)。
  final EdgeInsets Function(Rect viewportGlobalRect)? outerViewportInsetsGetter;

  /// 外层滚动容器单侧边缘自动滚触发带宽度。
  final double outerEdgeExtent;

  /// 块内滚动器(如代码块横滚)单侧边缘自动滚触发带宽度。
  final double interiorEdgeExtent;

  /// 任一滚动器滚动一步后回调 —— 调用方在此按钉住的指针位置重新命中/扩选。
  final VoidCallback? onScrolled;

  final double velocityScalar;

  final Map<ScrollableState, EdgeDraggingAutoScroller> _scrollers = {};

  /// 最近一次 [update] 的拖拽点。滚动一步后用它续滚(见 [_onScrolledInternal]);
  /// [stop] 置 null 作为续滚回路的闸门。
  Offset? _lastGlobal;

  /// 拖拽点移动时每帧调:驱动外层 + 拖拽点所在块的内部滚动器。
  void update(Offset global) {
    _lastGlobal = global;
    final driven = <ScrollableState>{};
    final outer = outerScrollable;
    if (outer != null && outer.mounted) {
      _drive(outer, global, isOuter: true);
      driven.add(outer);
    }
    // 内部滚动器:仅拖拽点落在(或贴近)该块可视区时驱动。inflate 24:
    // 托柄拖拽点/手指略出块边缘时仍能触发。
    for (final h in registry.liveHandles) {
      final getter = h.interiorScrollablesGetter;
      if (getter == null) continue;
      final rect = h.clipBoundsGetter?.call() ?? h.globalRect();
      if (rect == null || !rect.inflate(24).contains(global)) continue;
      for (final s in getter()) {
        if (!s.mounted || driven.contains(s)) continue;
        _drive(s, global, isOuter: false);
        driven.add(s);
      }
    }
    // 本轮未驱动的(指针已离开其块):立即停 —— EdgeDraggingAutoScroller
    // 的内部循环会按最后一次 dragTarget 一直滚到头,不停会「惯性滚到底」。
    _scrollers.removeWhere((s, scroller) {
      if (driven.contains(s)) return false;
      scroller.stopAutoScroll();
      return true;
    });
  }

  /// 滚动一步后:先让调用方 re-extend,再用最新拖拽点**续滚**。
  ///
  /// EdgeDraggingAutoScroller 的 dragTarget 锚定在 scroll-origin 坐标系,
  /// 内容滚过一步(≤20px)后指针相对内容不再贴边 → 内部循环自停;指针物理
  /// 静止在边缘时不会再有 move 事件重新触发。SDK ReorderableList 同款回路:
  /// onScrollViewScrolled → 再次 startAutoScrollIfNecessary,持续滚到头。
  void _onScrolledInternal() {
    if (_lastGlobal == null) return; // 已 stop,不再续滚(防 stop 后回调重启滚动)
    onScrolled?.call();
    final next = _lastGlobal;
    if (next == null) return;
    update(next);
  }

  /// 当滚动方向已露出本选区作用域的首/末内容时，在外层视口边缘保留的呼吸留白。
  /// 保证首/末行文字完整露在顶栏/底栏之外后再停滚，且绝不越界滚进相邻楼层。
  static const double _kScopeEdgePadding = 12.0;

  /// 计算本选区作用域当前已挂载可见块在纵轴的边界与分块范围。
  /// 返回 null 表示当前无任何有效可见块（如整帖已离开视口）。
  ({
    int minChunkIndex,
    int maxChunkIndex,
    double headTop,
    double tailBottom,
  })? _verticalScopeBounds() {
    int? minChunk;
    int? maxChunk;
    double headTop = double.infinity;
    double tailBottom = double.negativeInfinity;

    for (final handle in registry.liveHandles) {
      final rect = handle.globalRect();
      if (rect == null || rect.isEmpty) continue;
      final ci = handle.id.chunkIndex;
      if (minChunk == null || ci < minChunk) {
        minChunk = ci;
        headTop = rect.top;
      } else if (ci == minChunk && rect.top < headTop) {
        headTop = rect.top;
      }
      if (maxChunk == null || ci > maxChunk) {
        maxChunk = ci;
        tailBottom = rect.bottom;
      } else if (ci == maxChunk && rect.bottom > tailBottom) {
        tailBottom = rect.bottom;
      }
    }

    if (minChunk == null || maxChunk == null) return null;
    return (
      minChunkIndex: minChunk,
      maxChunkIndex: maxChunk,
      headTop: headTop,
      tailBottom: tailBottom,
    );
  }

  /// 按当前选区作用域的真实纵轴内容边界限位，防止本帖已完全滚进视口后
  /// 仍继续向下/向上滚动到相邻楼层。返回 <= 0 表示已到头应停止滚动。
  double _clampOverByVerticalScope({
    required double over,
    required bool towardStart,
    required double effectiveStart,
    required double effectiveEnd,
  }) {
    final bounds = _verticalScopeBounds();
    if (bounds == null) return 0.0;
    final padding = math.min(
      _kScopeEdgePadding,
      math.max(0.0, (effectiveEnd - effectiveStart) / 4.0),
    );

    if (towardStart) {
      if (bounds.minChunkIndex > 0) {
        return bounds.headTop > effectiveEnd ? 0.0 : over;
      }
      final remaining = (effectiveStart + padding) - bounds.headTop;
      if (remaining <= 0.0) return 0.0;
      return math.min(over, remaining);
    } else {
      final totalChunks = registry.chunkCount;
      final hasMoreTailChunks =
          totalChunks != null && bounds.maxChunkIndex < totalChunks - 1;
      if (hasMoreTailChunks) {
        return bounds.tailBottom < effectiveStart ? 0.0 : over;
      }
      final remaining = bounds.tailBottom - (effectiveEnd - padding);
      if (remaining <= 0.0) return 0.0;
      return math.min(over, remaining);
    }
  }

  void _drive(ScrollableState s, Offset global, {required bool isOuter}) {
    final box = s.context.findRenderObject();
    if (box is! RenderBox || !box.attached || !box.hasSize) {
      _scrollers[s]?.stopAutoScroll();
      return;
    }
    final globalRect = MatrixUtils.transformRect(
      box.getTransformTo(null),
      Offset.zero & box.size,
    );
    if (globalRect.width < 1.0 || globalRect.height < 1.0) {
      _scrollers[s]?.stopAutoScroll();
      return;
    }

    final insets = isOuter
        ? (outerViewportInsetsGetter?.call(globalRect) ?? EdgeInsets.zero)
        : EdgeInsets.zero;
    final axis = axisDirectionToAxis(s.axisDirection);
    final effectiveStart = axis == Axis.horizontal
        ? globalRect.left + insets.left
        : globalRect.top + insets.top;
    final effectiveEnd = axis == Axis.horizontal
        ? globalRect.right - insets.right
        : globalRect.bottom - insets.bottom;
    final visibleSpan = effectiveEnd - effectiveStart;
    if (visibleSpan <= 2.0) {
      _scrollers[s]?.stopAutoScroll();
      return;
    }

    final edgeExtent = isOuter ? outerEdgeExtent : interiorEdgeExtent;
    final zone = math.min(edgeExtent, (visibleSpan - 2.0) / 2.0);
    final startTrigger = effectiveStart + zone;
    final endTrigger = effectiveEnd - zone;
    final coord = axis == Axis.horizontal ? global.dx : global.dy;

    // 按非对称有效视口推导单侧穿透深度,构造 1×1 目标矩形喂给
    // EdgeDraggingAutoScroller:既精准扣除悬浮底栏/安全区,又保证目标尺寸
    // 恒小于滚动视口(不会触发 EdgeDraggingAutoScroller 的尺寸断言)。
    Rect? target;
    if (coord < startTrigger) {
      var over = startTrigger - coord;
      if (isOuter && axis == Axis.vertical) {
        over = _clampOverByVerticalScope(
          over: over,
          towardStart: true,
          effectiveStart: effectiveStart,
          effectiveEnd: effectiveEnd,
        );
      }
      if (over > 0.0) {
        target = axis == Axis.horizontal
            ? Rect.fromLTWH(globalRect.left - over, globalRect.center.dy, 1, 1)
            : Rect.fromLTWH(globalRect.center.dx, globalRect.top - over, 1, 1);
      }
    } else if (coord > endTrigger) {
      var over = coord - endTrigger;
      if (isOuter && axis == Axis.vertical) {
        over = _clampOverByVerticalScope(
          over: over,
          towardStart: false,
          effectiveStart: effectiveStart,
          effectiveEnd: effectiveEnd,
        );
      }
      if (over > 0.0) {
        target = axis == Axis.horizontal
            ? Rect.fromLTWH(
                globalRect.right + over - 1,
                globalRect.center.dy,
                1,
                1,
              )
            : Rect.fromLTWH(
                globalRect.center.dx,
                globalRect.bottom + over - 1,
                1,
                1,
              );
      }
    }

    if (target == null) {
      _scrollers[s]?.stopAutoScroll();
      return;
    }

    final scroller = _scrollers.putIfAbsent(
      s,
      () => EdgeDraggingAutoScroller(
        s,
        onScrollViewScrolled: _onScrolledInternal,
        velocityScalar: velocityScalar,
      ),
    );
    scroller.startAutoScrollIfNecessary(target);
  }

  /// 松手/取消:停掉全部自动滚。
  void stop() {
    _lastGlobal = null; // 关续滚闸门(in-flight 的 onScrollViewScrolled 不再重启)
    for (final scroller in _scrollers.values) {
      scroller.stopAutoScroll();
    }
    _scrollers.clear();
  }
}
