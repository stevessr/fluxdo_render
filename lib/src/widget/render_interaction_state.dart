import 'package:flutter/widgets.dart';

typedef _Address = (int, Object, RenderStateSlot<Object>);

/// 一份正文的交互快照。由当前帖子实例持有，同一帖的各分段共用。
/// 只在用户操作后分配条目，不持有组件、节点或控制器。
final class RenderInteractionState {
  Map<_Address, Object>? _values;

  void _write(_Address key, Object? value) {
    if (value == null) {
      _values?.remove(key);
    } else {
      (_values ??= {})[key] = value;
    }
  }
}

/// 每种交互声明一个 static final 槽。槽实例区分同一节点的不同字段，
/// 例如代码块的展开和换行。节点标识在当前分段内唯一即可。
///
/// 在 initState 读取，在用户操作时写入最终值。写入不通知其他组件，
/// 仍由发起操作的组件更新本地界面。没有正文作用域时沿用本地状态。
final class RenderStateSlot<T extends Object> {
  T? read(BuildContext context, Object nodeId) {
    final scope = context
        .getInheritedWidgetOfExactType<RenderInteractionScope>();
    return scope?.state?._values?[(scope.chunkIndex, nodeId, this)] as T?;
  }

  void write(BuildContext context, Object nodeId, T? value) {
    final scope = context
        .getInheritedWidgetOfExactType<RenderInteractionScope>();
    scope?.state?._write((scope.chunkIndex, nodeId, this), value);
  }
}

/// 每个方向独立声明一个偏移槽。控制器仍由调用方创建并释放。
extension RenderScrollOffset on RenderStateSlot<double> {
  ScrollController controller(BuildContext context, Object nodeId) {
    final scope = context
        .getInheritedWidgetOfExactType<RenderInteractionScope>();
    final state = scope?.state;
    if (scope == null || state == null) return ScrollController();
    return _NodeScrollController(state, (scope.chunkIndex, nodeId, this));
  }
}

/// 只在视口解绑时记账。此时元素可能已经失活，不能再向上查找作用域。
class _NodeScrollController extends ScrollController {
  _NodeScrollController(this.state, this.address)
    : super(keepScrollOffset: false);

  final RenderInteractionState state;
  final _Address address;

  @override
  double get initialScrollOffset => state._values?[address] as double? ?? 0;

  @override
  void detach(ScrollPosition position) {
    if (position.hasPixels && position.hasContentDimensions) {
      final offset = position.pixels.clamp(
        position.minScrollExtent,
        position.maxScrollExtent,
      );
      state._write(address, offset == 0 ? null : offset.toDouble());
    }
    super.detach(position);
  }
}

/// 正文或分段被替换时一起重建交互组件，避免原位置的 State 串到新内容。
class RenderInteractionScope extends InheritedWidget {
  RenderInteractionScope({
    required this.state,
    this.chunkIndex = 0,
    required super.child,
  }) : super(key: ValueKey((state, chunkIndex)));

  final RenderInteractionState? state;
  final int chunkIndex;

  @override
  bool updateShouldNotify(RenderInteractionScope oldWidget) => false;
}
