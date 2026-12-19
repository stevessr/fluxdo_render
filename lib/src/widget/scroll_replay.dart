import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import '../node/node.dart';
import '../render/table_background_scope.dart';
import '../render/table_scroll_link.dart';
import '../selection/selection_registry.dart';

/// 单个纵向列表的离屏绘制缓存。只接管触摸拖动结束后的快速惯性阶段。
/// 真实组件仍由列表决定何时回收，未进入过屏幕的块没有可重放的图层。
class ScrollReplayScope extends StatefulWidget {
  const ScrollReplayScope({super.key, required this.child});

  final Widget child;

  @override
  State<ScrollReplayScope> createState() => _ScrollReplayScopeState();
}

class _ScrollReplayScopeState extends State<ScrollReplayScope>
    with WidgetsBindingObserver {
  final _cache = _ReplayCache();
  bool _touch = false;
  bool _dragged = false;
  Duration? _lastUpdate;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    SemanticsBinding.instance.addSemanticsEnabledListener(_semanticsChanged);
  }

  void _semanticsChanged() {
    if (SemanticsBinding.instance.semanticsEnabled) _cache.clear();
  }

  @override
  void didHaveMemoryPressure() => _cache.clear();

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    SemanticsBinding.instance.removeSemanticsEnabledListener(_semanticsChanged);
    _cache.clear();
    super.dispose();
  }

  void _stop() {
    _lastUpdate = null;
    _dragged = false;
    _cache.stop();
  }

  bool _scroll(ScrollNotification event) {
    if (event.depth != 0 || event.metrics.axis != Axis.vertical) return false;
    if (event is ScrollEndNotification || event is OverscrollNotification) {
      _stop();
    } else if (event is ScrollUpdateNotification && _touch) {
      if (event.dragDetails != null) {
        _dragged = true;
        return false;
      }
      if (event.metrics.outOfRange) {
        _stop();
        return false;
      }
      if (!_dragged) return false;
      final now = SchedulerBinding.instance.currentFrameTimeStamp;
      final previous = _lastUpdate;
      _lastUpdate = now;
      if (previous == null || previous == now) return false;
      final dt =
          (now - previous).inMicroseconds / Duration.microsecondsPerSecond;
      final delta = (event.scrollDelta ?? 0).abs();
      final viewport = event.metrics.viewportDimension;
      // 每秒经过的屏数。提前在减速阶段逐帧恢复，避免停止时集中重建。
      final speed = dt > 0 && viewport > 0 ? delta / (dt * viewport) : 0;
      final remaining = (event.scrollDelta ?? 0) > 0
          ? event.metrics.extentAfter
          : event.metrics.extentBefore;
      // 恢复时仍允许新进窗口的块命中缓存，避免同一帧既挂载新块又恢复旧块。
      // 高速直达边缘时，按距边缘的预计时间提前开始。
      _cache.fast = speed >= (_cache.fast ? 1.5 : 3) && remaining > 0;
      if (speed < 3.5 || remaining < speed * viewport * 0.16) {
        _cache.restoreOne();
      }
    }
    return false;
  }

  @override
  Widget build(BuildContext context) => _ReplayHost(
    cache: _cache,
    child: Listener(
      onPointerDown: (event) {
        _stop();
        _touch = event.kind == PointerDeviceKind.touch;
      },
      onPointerSignal: (_) => _stop(),
      onPointerPanZoomStart: (_) => _stop(),
      child: NotificationListener<ScrollNotification>(
        onNotification: _scroll,
        child: widget.child,
      ),
    ),
  );
}

class _ReplayHost extends InheritedWidget {
  const _ReplayHost({required this.cache, required super.child});
  final _ReplayCache cache;

  @override
  bool updateShouldNotify(_ReplayHost oldWidget) => cache != oldWidget.cache;
}

/// 只持有图层及值类型的排版条件，不保留已卸载的组件、选区或帖子控制器。
class _Entry {
  _Entry(OffsetLayer layer, this.size, this.constraints, this.environment)
    : handle = LayerHandle(layer),
      bytes = _estimate(layer);

  final LayerHandle<OffsetLayer> handle;
  final Size size;
  final BoxConstraints constraints;
  final Object environment;
  final int bytes;

  // 引擎报告的是绘制指令的近似大小，不能覆盖所有原生分配，另限条目数。
  static int _estimate(Layer layer) {
    if (layer is PictureLayer) return layer.picture?.approximateBytesUsed ?? 0;
    var result = 0;
    if (layer is ContainerLayer) {
      for (var c = layer.firstChild; c != null; c = c.nextSibling) {
        result += _estimate(c);
      }
    }
    return result;
  }

  void release() => handle.layer = null;
}

class _ReplayCache {
  static const _maxBytes = 4 * 1024 * 1024;
  final _entries = <Object, _Entry>{};
  final _playing = <_BlockState>{};
  int _bytes = 0;
  bool fast = false;
  int generation = 0;

  _Entry? take(Object key) {
    final entry = _entries.remove(key);
    if (entry != null) _bytes -= entry.bytes;
    return entry;
  }

  void save(Object key, _Entry entry) {
    take(key)?.release();
    if (entry.bytes > _maxBytes || entry.bytes == 0) {
      entry.release();
      return;
    }
    _entries[key] = entry;
    _bytes += entry.bytes;
    while (_entries.length > 24 || _bytes > _maxBytes) {
      take(_entries.keys.first)!.release();
    }
  }

  void restoreOne() {
    if (_playing.isNotEmpty) _playing.last.restore();
  }

  void stop() {
    fast = false;
    for (final block in _playing.toList()) {
      block.restore();
    }
  }

  void clear() {
    generation++;
    stop();
    for (final entry in _entries.values) {
      entry.release();
    }
    _entries.clear();
    _bytes = 0;
  }
}

// 递归检查节点的绘制依赖。含图片、平台视图、异步高亮或可展开内容时，
// 整块继续走原组件。未知节点默认也保留实时渲染。
bool _staticInline(InlineNode run) => switch (run) {
  TextRun() || LineBreakRun() || InlineCodeRun() => true,
  MentionRun(:final statusEmoji) => statusEmoji == null,
  StrongRun(:final children) ||
  EmRun(:final children) ||
  ColoredRun(:final children) ||
  SizedRun(:final children) ||
  StyledRun(:final children) ||
  LinkRun(:final children) => children.every(_staticInline),
  _ => false,
};

bool _staticBlock(BlockNode node) => switch (node) {
  ParagraphNode(:final inlines) => inlines.every(_staticInline),
  BlockquoteNode(:final children) => children.every(_staticBlock),
  ListNode(:final items) => items.every(
    (item) =>
        item.inlines.every(_staticInline) &&
        (item.children?.every(_staticBlock) ?? true) &&
        (item.blocks?.every(_staticBlock) ?? true),
  ),
  HorizontalRuleNode() || BlankLineNode() => true,
  _ => false,
};

final _tokens = Expando<Object>();
Object _token(Object owner) => _tokens[owner] ??= Object();

/// 随原有正文挂载，只替换选区手势层内的绘制子树。共享 registry 仍持有
/// 首次挂载时写入的逻辑投影，换过 registry 的块必须重新挂载。
Widget wrapScrollReplay(
  BuildContext context, {
  required List<BlockNode> nodes,
  Object? document,
  required SelectionController selection,
  required int chunk,
  required Object style,
  required Widget child,
}) {
  final host = context.dependOnInheritedWidgetOfExactType<_ReplayHost>();
  if (host == null) return child;
  // 与 TableScrollLink.of 使用同一归属。没有独立正文实例时由纵向列表隔离，
  // 并通过下方的选区控制器和解析节点区分不同正文。
  document ??= Scrollable.maybeOf(context, axis: Axis.vertical);
  if (document == null) return child;
  TableScrollLink? link;
  Color? tableBackground;
  if (nodes.length == 1 && nodes.first is TableSliceNode) {
    final slice = nodes.first as TableSliceNode;
    if (!slice.rows.every(
      (row) => row.every((cell) => cell.children.every(_staticBlock)),
    )) {
      return child;
    }
    link = TableScrollLink.forDocument(document, slice);
    tableBackground = TableBackgroundScope.opaqueColorOf(context, slice);
  } else if (!nodes.every(_staticBlock)) {
    return child;
  }

  final id = (_token(document), _token(selection), chunk, _token(nodes));
  return _Block(
    key: ValueKey(id),
    cache: host.cache,
    selection: selection,
    link: link,
    environment: (
      style,
      tableBackground,
      DefaultTextStyle.of(context).style,
      MediaQuery.maybeTextScalerOf(context),
      MediaQuery.maybeDevicePixelRatioOf(context),
      MediaQuery.maybeBoldTextOf(context),
      Localizations.maybeLocaleOf(context),
    ),
    child: child,
  );
}

class _Block extends StatefulWidget {
  const _Block({
    required ValueKey<Object> super.key,
    required this.cache,
    required this.selection,
    required this.link,
    required this.environment,
    required this.child,
  });

  final _ReplayCache cache;
  final SelectionController selection;
  final TableScrollLink? link;
  final Object environment;
  final Widget child;

  bool get eligible =>
      selection.selection == null &&
      !SemanticsBinding.instance.semanticsEnabled &&
      (link?.pristine ?? true);

  @override
  State<_Block> createState() => _BlockState();
}

class _BlockState extends State<_Block> {
  _Entry? _entry;
  late final _cache = widget.cache;
  late final _generation = _cache.generation;

  @override
  void initState() {
    super.initState();
    final entry = _cache.take(widget.key!);
    if (entry == null) return;
    if (!_cache.fast ||
        !widget.eligible ||
        entry.environment != widget.environment) {
      entry.release();
      return;
    }
    _entry = entry;
    _cache._playing.add(this);
    widget.selection.addListener(restore);
  }

  void _leave() {
    _cache._playing.remove(this);
    widget.selection.removeListener(restore);
    _entry = null;
  }

  void restore() {
    if (_entry == null) return;
    _entry!.release();
    _leave();
    // 布局期也可能收到边界修正或滚动结束通知。
    if (SchedulerBinding.instance.schedulerPhase ==
        SchedulerPhase.persistentCallbacks) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) setState(() {});
      });
      WidgetsBinding.instance.ensureVisualUpdate();
    } else {
      setState(() {});
    }
  }

  @override
  void dispose() {
    final entry = _entry;
    if (entry != null) {
      _leave();
      if (_cache.generation == _generation && widget.eligible) {
        _cache.save(widget.key!, entry);
      } else {
        entry.release();
      }
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final entry = _entry;
    final live = _Boundary(owner: this, child: widget.child);
    if (entry == null) return live;
    return LayoutBuilder(
      builder: (context, constraints) {
        if (_entry == null ||
            !widget.eligible ||
            entry.environment != widget.environment ||
            constraints != entry.constraints) {
          if (_entry != null) {
            entry.release();
            _leave();
          }
          return live;
        }
        return _Replay(entry);
      },
    );
  }
}

class _Boundary extends SingleChildRenderObjectWidget {
  const _Boundary({required this.owner, required super.child});
  final _BlockState owner;

  @override
  RenderObject createRenderObject(BuildContext context) => _Recorder(owner);
}

class _Recorder extends RenderRepaintBoundary {
  _Recorder(this.block);
  final _BlockState block;
  Object? _painted;
  Size? _size;
  BoxConstraints? _constraints;
  int? _generation;

  @override
  void paint(PaintingContext context, Offset offset) {
    super.paint(context, offset);
    final widget = block.widget;
    _painted =
        widget.eligible &&
            constraints.hasBoundedWidth &&
            !constraints.hasBoundedHeight
        ? widget.environment
        : null;
    _size = Size(size.width, size.height);
    _constraints = constraints;
    _generation = widget.cache.generation;
  }

  @override
  void dispose() {
    final saved = layer;
    final widget = block.widget;
    if (_painted != null &&
        _generation == widget.cache.generation &&
        widget.eligible &&
        saved is OffsetLayer &&
        saved.hasChildren) {
      widget.cache.save(
        widget.key!,
        _Entry(saved, _size!, _constraints!, _painted!),
      );
    }
    super.dispose();
  }
}

class _Replay extends LeafRenderObjectWidget {
  const _Replay(this.entry);
  final _Entry entry;

  @override
  RenderObject createRenderObject(BuildContext context) => _Player(entry);
}

class _Player extends RenderBox {
  _Player(_Entry entry)
    : _layer = LayerHandle(entry.handle.layer!),
      _size = entry.size;

  final LayerHandle<OffsetLayer> _layer;
  final Size _size;

  @override
  bool get alwaysNeedsCompositing => true;

  @override
  void performLayout() => size = _size;

  @override
  void paint(PaintingContext context, Offset offset) {
    final saved = _layer.layer!..offset = offset;
    context.addLayer(saved);
  }

  @override
  void dispose() {
    _layer.layer = null;
    super.dispose();
  }
}
