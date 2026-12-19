import 'package:flutter/widgets.dart';

/// 按网格内部的纵向坐标判断加载范围。每个网格只读一次相对视口的位置，
/// 只有进出范围的瓦片需要更新，列高和整帖滚动范围始终保持不变。
class ImageGridViewport extends StatefulWidget {
  const ImageGridViewport({
    super.key,
    required this.ranges,
    required this.child,
  });

  final List<(double, double)> ranges;
  final Widget child;

  static bool deferLoading(BuildContext context, int? index) {
    if (index == null) return false;
    // 使用稳定的序号订阅。窗口缩放时像素坐标会不断变化，不能拿它做订阅键。
    final window = context.dependOnInheritedWidgetOfExactType<_GridWindow>(
      aspect: index,
    );
    return window != null && !window.contains(index);
  }

  @override
  State<ImageGridViewport> createState() => _ImageGridViewportState();
}

class _ImageGridViewportState extends State<ImageGridViewport> {
  ScrollableState? _scrollable;
  ScrollPosition? _position;
  ScrollNotificationObserverState? _observer;
  bool _scheduled = false;
  double? _top;
  double _extent = 0;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _scrollable = Scrollable.maybeOf(context, axis: Axis.vertical);
    final position = _scrollable?.position;
    if (_position != position) {
      _position?.removeListener(_scheduleMeasure);
      _position = position;
      _position?.addListener(_scheduleMeasure);
    }
    final observer = ScrollNotificationObserver.maybeOf(context);
    if (_observer != observer) {
      _observer?.removeListener(_onMetricsChanged);
      _observer = observer;
      _observer?.addListener(_onMetricsChanged);
    }
    _scheduleMeasure();
  }

  // 上方图片加载、折叠等也会移动网格，但滚动偏移可能没变。Scaffold
  // 的观察器会把尺寸变化转发成不带 scrollDelta 的更新。
  void _onMetricsChanged(ScrollNotification notification) {
    if (notification is ScrollUpdateNotification &&
        notification.scrollDelta == null &&
        notification.context == _scrollable?.notificationContext) {
      _scheduleMeasure();
    }
  }

  @override
  void didUpdateWidget(ImageGridViewport oldWidget) {
    super.didUpdateWidget(oldWidget);
    _scheduleMeasure();
  }

  void _scheduleMeasure() {
    if (_scheduled || _position == null) return;
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      if (!mounted || _position == null) return;
      final viewport = _scrollable?.context.findRenderObject();
      final grid = context.findRenderObject();
      if (viewport is! RenderBox ||
          !viewport.attached ||
          !viewport.hasSize ||
          grid is! RenderBox ||
          !grid.attached ||
          !grid.hasSize) {
        return;
      }
      final top = -grid.localToGlobal(Offset.zero, ancestor: viewport).dy;
      final extent = viewport.size.height;
      if (!top.isFinite || extent <= 0) return;
      // 两侧各预留半屏，移动四分之一屏后才更新一次范围。
      if (_top != null &&
          _extent == extent &&
          (top - _top!).abs() < extent / 4) {
        return;
      }
      setState(() {
        _top = top;
        _extent = extent;
      });
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  @override
  void dispose() {
    _position?.removeListener(_scheduleMeasure);
    _observer?.removeListener(_onMetricsChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_position == null) return widget.child;
    final top = _top;
    return _GridWindow(
      ranges: widget.ranges,
      start: top == null ? 0 : top - _extent / 2,
      end: top == null ? 0 : top + _extent * 1.5,
      child: widget.child,
    );
  }
}

class _GridWindow extends InheritedModel<int> {
  const _GridWindow({
    required this.ranges,
    required this.start,
    required this.end,
    required super.child,
  });

  final List<(double, double)> ranges;
  final double start;
  final double end;

  bool contains(int index) {
    final (top, bottom) = ranges[index];
    return top < end && bottom > start;
  }

  @override
  bool updateShouldNotify(_GridWindow oldWidget) =>
      oldWidget.ranges != ranges ||
      oldWidget.start != start ||
      oldWidget.end != end;

  @override
  bool updateShouldNotifyDependent(
    _GridWindow oldWidget,
    Set<int> dependencies,
  ) =>
      oldWidget.ranges != ranges ||
      dependencies.any((index) => contains(index) != oldWidget.contains(index));
}
