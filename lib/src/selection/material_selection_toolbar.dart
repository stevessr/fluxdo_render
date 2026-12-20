import 'dart:math' as math;
import 'dart:ui' show lerpDouble;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:material_ui/material_ui.dart';

import '../config/render_shapes.dart';

const _entryDuration = Duration(milliseconds: 160);
const _mouseTarget = 40.0;
const _maxVisibleRows = 4.5;
const _buttonPadding = 12.0;
const _listPadding = 18.0;

/// 触摸和鼠标共用的 Material 划词菜单。展开时固定首排末端的上角或下角。
/// 滚动正文只更新坐标，菜单自身的动画和滚动位置继续保留。
class MaterialSelectionToolbar extends StatefulWidget {
  const MaterialSelectionToolbar({
    super.key,
    required this.selection,
    required this.viewportSize,
    required this.items,
    required this.fromTouch,
  });

  final Rect selection;
  final Size viewportSize;
  final List<ContextMenuButtonItem> items;
  final bool fromTouch;

  @override
  State<MaterialSelectionToolbar> createState() =>
      MaterialSelectionToolbarState();
}

class MaterialSelectionToolbarState extends State<MaterialSelectionToolbar>
    with SingleTickerProviderStateMixin {
  late final _expand = AnimationController(vsync: this);
  final _scroll = ScrollController(keepScrollOffset: false);
  _MenuMetrics? _metrics;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _metrics = null;
  }

  @override
  void dispose() {
    _expand.dispose();
    _scroll.dispose();
    super.dispose();
  }

  /// 只在「更多」展开时响应正文的 Esc，保留选区与正文焦点。
  bool collapse() {
    if (!_expand.isForwardOrCompleted || _metrics?.overflow == 0) return false;
    _toggle();
    return true;
  }

  bool get _reduceMotion =>
      MediaQuery.disableAnimationsOf(context) ||
      MediaQuery.reduceMotionOf(context);

  void _toggle() {
    final open = !_expand.isForwardOrCompleted;
    _expand.duration = Duration(milliseconds: widget.fromTouch ? 250 : 180);
    if (_reduceMotion) {
      _expand.value = open ? 1 : 0;
    } else if (open) {
      _expand.forward();
    } else {
      _expand.reverse();
    }
  }

  @override
  Widget build(BuildContext context) {
    final viewport = (Offset.zero & widget.viewportSize).deflate(8);
    if (viewport.isEmpty) return const SizedBox.shrink();
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final style = theme.textTheme.bodyMedium!.copyWith(
      color: colors.onSurface,
      fontWeight: MediaQuery.boldTextOf(context)
          ? FontWeight.bold
          : FontWeight.w400,
    );
    final rtl = Directionality.of(context) == TextDirection.rtl;
    final reduceMotion = _reduceMotion;
    final labels = [
      for (final item in widget.items)
        AdaptiveTextSelectionToolbar.getButtonLabel(context, item),
    ];
    // reposition 会重新创建带最新选区回调的 items，只有文字或排版变化才需要量字。
    final target = widget.fromTouch ? kMinInteractiveDimension : _mouseTarget;
    if (_metrics?.maxWidth != viewport.width ||
        _metrics?.target != target ||
        !listEquals(_metrics?.labels, labels)) {
      _metrics = _MenuMetrics(context, labels, style, viewport.width, target);
      if (_metrics!.overflow == 0 && _expand.value != 0) {
        _expand.reset();
      }
    }
    final metrics = _metrics!;
    final (:frame, :above, :opensUp) = metrics.place(
      widget.selection,
      viewport,
      fromTouch: widget.fromTouch,
      rtl: rtl,
    );
    final row = math.min(
      metrics.rowHeight,
      frame.height / (metrics.overflow == 0 ? 1 : 2),
    );

    Widget action(int i, {bool inList = false}) {
      final padding = inList ? _listPadding : _buttonPadding;
      return Semantics(
        button: true,
        child: InkWell(
          onTap: widget.items[i].onPressed,
          hoverColor: theme.hoverColor,
          child: Padding(
            padding: EdgeInsets.symmetric(horizontal: padding),
            child: Align(
              alignment: inList
                  ? AlignmentDirectional.centerStart
                  : Alignment.center,
              child: Text(
                labels[i],
                style: style,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ),
        ),
      );
    }

    final count = metrics.widths.length;
    final primary = Row(
      children: [
        for (var i = 0; i < count; i++)
          SizedBox(width: metrics.widths[i], child: action(i)),
      ],
    );

    final panel = metrics.overflow == 0
        ? SizedBox(height: row, width: metrics.width, child: primary)
        : _buildExpandablePanel(
            metrics: metrics,
            up: opensUp,
            height: frame.height,
            row: row,
            primary: primary,
            listItem: (_, i) => action(i + count, inList: true),
            rtl: rtl,
          );

    return Positioned.fromRect(
      rect: frame,
      child: Align(
        alignment: opensUp
            ? AlignmentDirectional.bottomEnd
            : AlignmentDirectional.topEnd,
        child: TweenAnimationBuilder<double>(
          tween: Tween(begin: reduceMotion ? 1.0 : 0.0, end: 1.0),
          duration: reduceMotion ? Duration.zero : _entryDuration,
          curve: Curves.easeOutCubic,
          builder: (_, value, child) => Opacity(
            opacity: value,
            child: Transform.translate(
              offset: Offset(0, (above ? 4 : -4) * (1 - value)),
              child: Transform.scale(
                alignment: above ? Alignment.bottomCenter : Alignment.topCenter,
                scale: 0.955 + 0.045 * value,
                child: child,
              ),
            ),
          ),
          child: Material(
            type: MaterialType.card,
            color: colors.surfaceContainerHigh,
            elevation: 3,
            shape: RoundedSuperellipseBorder(
              borderRadius: context.renderShapes.borderRadius(
                metrics.rowHeight / 2,
              ),
            ),
            clipBehavior: Clip.antiAlias,
            child: panel,
          ),
        ),
      ),
    );
  }

  Widget _buildExpandablePanel({
    required _MenuMetrics metrics,
    required bool up,
    required double height,
    required double row,
    required Widget primary,
    required IndexedWidgetBuilder listItem,
    required bool rtl,
  }) {
    final colors = Theme.of(context).colorScheme;
    final localizations = MaterialLocalizations.of(context);
    final divider = Divider.createBorderSide(context);
    // 列表维持展开后的尺寸，动画只裁切外壳，避免每帧改变滚动范围和文字布局。
    final list = DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(
        border: up ? Border(bottom: divider) : Border(top: divider),
      ),
      child: RawScrollbar(
        controller: _scroll,
        thumbVisibility: true,
        interactive: false,
        thickness: 4,
        radius: context.renderShapes.radius(2),
        padding: EdgeInsets.zero,
        thumbColor: colors.onSurface.withValues(alpha: 0.38),
        // 桌面默认的滚动行为会再叠一条滚动条，保留列表自己的指示器。
        child: ScrollConfiguration(
          behavior: ScrollConfiguration.of(context).copyWith(scrollbars: false),
          child: ListView.builder(
            controller: _scroll,
            padding: EdgeInsets.zero,
            itemCount: metrics.overflow,
            itemExtent: metrics.rowHeight,
            itemBuilder: listItem,
          ),
        ),
      ),
    );

    return AnimatedBuilder(
      animation: _expand,
      builder: (context, _) {
        final t = _expand.value;
        final progress = Curves.easeInOut.transform(t);
        final open = _expand.isForwardOrCompleted;
        final button = metrics.navigationWidth;
        final travel = (metrics.listWidth - button) * progress;
        return SizedBox(
          width: lerpDouble(metrics.width, metrics.listWidth, progress),
          height: lerpDouble(row, height, progress),
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              if (t > 0)
                PositionedDirectional(
                  end: 0,
                  top: up ? null : row,
                  bottom: up ? row : null,
                  width: metrics.listWidth,
                  height: height - row,
                  child: IgnorePointer(
                    ignoring: t < 1,
                    child: Opacity(
                      opacity: const Interval(0.08, 0.52).transform(t),
                      child: list,
                    ),
                  ),
                ),
              if (t < 1)
                PositionedDirectional(
                  key: const ValueKey('primary'),
                  // 首排随按钮一起平移，防止箭头穿过末项文字。
                  end: button + travel,
                  top: up ? null : 0,
                  bottom: up ? 0 : null,
                  width: metrics.width - button,
                  height: row,
                  child: IgnorePointer(
                    ignoring: t > 0,
                    child: Opacity(
                      opacity: 1 - const Interval(0, 0.55).transform(t),
                      child: primary,
                    ),
                  ),
                ),
              PositionedDirectional(
                end: travel,
                top: up ? null : 0,
                bottom: up ? 0 : null,
                width: button,
                height: row,
                child: IconButton(
                  key: open
                      ? StandardComponentType.backButton.key
                      : StandardComponentType.moreButton.key,
                  tooltip: open
                      ? localizations.backButtonTooltip
                      : localizations.moreButtonTooltip,
                  onPressed: _toggle,
                  icon: CustomPaint(
                    size: const Size.square(24),
                    painter: _MoreBackPainter(
                      const Interval(
                        0,
                        0.41,
                        curve: Curves.easeInOut,
                      ).transform(t),
                      colors.onSurface,
                      rtl,
                    ),
                  ),
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

/// 按本机字体和缩放测量。整排能放下时不为「更多」留空。
class _MenuMetrics {
  _MenuMetrics(
    BuildContext context,
    this.labels,
    TextStyle style,
    this.maxWidth,
    this.target,
  ) : rowHeight = target {
    final text = TextPainter(
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
      locale: Localizations.maybeLocaleOf(context),
      maxLines: 1,
    );
    final lengths = <double>[];
    for (final label in labels) {
      text.text = TextSpan(text: label, style: style);
      text.layout();
      lengths.add(text.width.ceilToDouble());
      rowHeight = math.max(rowHeight, text.height.ceilToDouble() + 12);
    }
    text.dispose();

    for (var i = 0; i < lengths.length; i++) {
      final reserve = i == lengths.length - 1 ? 0.0 : navigationWidth;
      final item = math.max(target, lengths[i] + 2 * _buttonPadding);
      final remaining = maxWidth - width - reserve;
      if (item > remaining && (i > 0 || remaining < target)) {
        break;
      }
      final used = math.min(item, remaining);
      widths.add(used);
      width += used;
    }
    if (overflow > 0) {
      width += navigationWidth;
      final longest = lengths.skip(widths.length).reduce(math.max);
      listWidth = math.min(width, math.max(128, longest + 2 * _listPadding));
    }
  }

  final List<String> labels;
  final double maxWidth;
  final widths = <double>[];
  final double target;
  double rowHeight;
  double width = 0;
  double listWidth = 0;

  int get overflow => labels.length - widths.length;
  double get navigationWidth => math.min(target, maxWidth);

  /// 首排相对选区的位置和列表展开方向分别计算，展开时首排所在的高度不变。
  ({Rect frame, bool above, bool opensUp}) place(
    Rect selection,
    Rect viewport, {
    required bool fromTouch,
    required bool rtl,
  }) {
    final left = (selection.center.dx - width / 2)
        .clamp(viewport.left, math.max(viewport.left, viewport.right - width))
        .toDouble();
    final handle = fromTouch ? TextSelectionToolbar.kHandleSize : 0.0;
    final aboveBottom = selection.top - 8;
    final belowTop = selection.bottom + math.max(8.0, handle + 4);
    final aboveRoom = aboveBottom - viewport.top;
    final belowRoom = viewport.bottom - belowTop;
    // 长列表优先露出两项和下一项的一半，短列表只需容纳实际条目。
    final preferredHeight = rowHeight * (1 + math.min(overflow, 2.5));

    // 列表收窄后贴着首排末端。若能从文字和手柄旁边经过，即使上方
    // 只够一行，也可将首排放在选区上方，点「更多」时原位向下展开。
    final clearance = rtl
        ? selection.left - (left + listWidth)
        : left + width - listWidth - selection.right;
    final above = aboveRoom >= rowHeight
        ? aboveRoom >= preferredHeight ||
              clearance >= handle ||
              belowRoom < preferredHeight
        : aboveRoom >= belowRoom;

    // 从首排的两条边重新量可用高度。两边都放得下就远离选区展开，
    // 否则选空间更大的一边。滚动越过临界位置时只需改变列表方向。
    final rowTop = above ? aboveBottom - rowHeight : belowTop;
    final upRoom = rowTop + rowHeight - viewport.top;
    final downRoom = viewport.bottom - rowTop;
    final opensUp = upRoom >= preferredHeight && downRoom >= preferredHeight
        ? above
        : upRoom >= downRoom;
    final room = opensUp ? upRoom : downRoom;
    // 超长选区占满视口时，至少留出一项和返回按钮，优先保证操作可达。
    final minHeight = rowHeight * (overflow == 0 ? 1 : 2);
    final maxHeight = rowHeight * (1 + math.min(overflow, _maxVisibleRows));
    final height = math.min(
      viewport.height,
      room.clamp(minHeight, maxHeight).toDouble(),
    );
    final top = (opensUp ? rowTop + rowHeight - height : rowTop)
        .clamp(viewport.top, math.max(viewport.top, viewport.bottom - height))
        .toDouble();
    return (
      frame: Rect.fromLTWH(left, top, width, height),
      above: above,
      opensUp: opensUp,
    );
  }
}

/// 三个圆点分别延伸成箭头的上斜线、横线和下斜线。
class _MoreBackPainter extends CustomPainter {
  const _MoreBackPainter(this.progress, this.color, this.rtl);
  final double progress;
  final Color color;
  final bool rtl;

  @override
  void paint(Canvas canvas, Size size) {
    if (rtl) {
      canvas.translate(size.width, 0);
      canvas.scale(-1, 1);
    }
    final paint = Paint()
      ..color = color
      ..strokeCap = StrokeCap.round
      ..strokeWidth = lerpDouble(3.75, 2, progress)!;
    void stroke(double y, Offset start, Offset end) {
      final dot = Offset(12, y);
      if (progress == 0) {
        canvas.drawCircle(dot, paint.strokeWidth / 2, paint);
      } else {
        canvas.drawLine(
          Offset.lerp(dot, start, progress)!,
          Offset.lerp(dot, end, progress)!,
          paint,
        );
      }
    }

    stroke(5.6, const Offset(11, 5), const Offset(4, 12));
    stroke(12, const Offset(4, 12), const Offset(20, 12));
    stroke(18.4, const Offset(11, 19), const Offset(4, 12));
  }

  @override
  bool shouldRepaint(_MoreBackPainter oldDelegate) =>
      oldDelegate.progress != progress ||
      oldDelegate.color != color ||
      oldDelegate.rtl != rtl;
}
