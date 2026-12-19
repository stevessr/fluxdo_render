/// 选区边缘自动滚的可视视口遮挡作用域 —— 用于宿主页面声明叠在滚动视图
/// 上方的自定义悬浮栏（如底栏、停靠编辑器）的遮挡边距。
///
/// 零重建开销：只通过 [getElementForInheritedWidgetOfExactType] 在拖拽滚屏时
/// 按需读取，避免底栏显隐触发子树 rebuild。
library;

import 'dart:math' as math;

import 'package:flutter/widgets.dart';

class SelectionViewportInsetsScope extends InheritedWidget {
  const SelectionViewportInsetsScope({
    super.key,
    required this.insetsBuilder,
    required super.child,
  });

  final EdgeInsets Function() insetsBuilder;

  /// 读取最近祖先声明的遮挡边距；未配置时返回 [EdgeInsets.zero]。
  static EdgeInsets readInsets(BuildContext context) {
    final element = context
        .getElementForInheritedWidgetOfExactType<
          SelectionViewportInsetsScope
        >();
    final widget = element?.widget;
    if (widget is SelectionViewportInsetsScope) {
      return widget.insetsBuilder();
    }
    return EdgeInsets.zero;
  }

  /// 推导滚动容器 [scrollableGlobalRect] 实际被遮挡的有效内边距：
  /// 1. 仅扣除系统安全区与软键盘真正侵入 [scrollableGlobalRect] 内部的部分，
  ///    不重复扣除已在 AppBar 等外层布局中让出的边距；
  /// 2. 与 [SelectionViewportInsetsScope] 声明的悬浮栏遮挡逐边取最大值，
  ///    避免底栏已含安全区时被重复扣减。
  static EdgeInsets resolveEffectiveInsets(
    BuildContext context,
    Rect scrollableGlobalRect,
  ) {
    final scope = readInsets(context);
    final mq = MediaQuery.maybeOf(context);
    if (mq == null) return scope;

    final screen = mq.size;
    final safeLeft = mq.padding.left;
    final safeTop = mq.padding.top;
    final safeRight = screen.width - mq.padding.right;
    final safeBottom =
        screen.height - math.max(mq.padding.bottom, mq.viewInsets.bottom);

    final overlapLeft = math.max(0.0, safeLeft - scrollableGlobalRect.left);
    final overlapTop = math.max(0.0, safeTop - scrollableGlobalRect.top);
    final overlapRight = math.max(0.0, scrollableGlobalRect.right - safeRight);
    final overlapBottom = math.max(
      0.0,
      scrollableGlobalRect.bottom - safeBottom,
    );

    return EdgeInsets.fromLTRB(
      math.max(overlapLeft, scope.left),
      math.max(overlapTop, scope.top),
      math.max(overlapRight, scope.right),
      math.max(overlapBottom, scope.bottom),
    );
  }

  @override
  bool updateShouldNotify(SelectionViewportInsetsScope oldWidget) => false;
}
