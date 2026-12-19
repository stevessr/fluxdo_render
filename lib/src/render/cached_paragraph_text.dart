/// 段落布局缓存 + 直绘 widget —— 正文版 TopicCardLayout 的文本层。
///
/// ## 模型(对齐 TopicCardLayout 的全局 LRU + ensureWidth)
///
/// [ParagraphLayoutCache]:(纯排版数据, 环境样式, 宽度约束) → 已
/// layout 的 ui.Paragraph。文字、样式和占位尺寸按值比较，缓存不持有
/// FlattenResult；手势、回调和内嵌组件留在各自的显示实例中。
///
/// [CachedParagraphText]:直绘 widget。layout 阶段从缓存取(或建)
/// ui.Paragraph → performLayout 查表报尺寸;paint = drawParagraph。
/// **sliver 回收重进 = 缓存命中 = 零排版零测量**,笔3 收益主体。
///
/// ## RenderParagraph 布局语义对齐(golden 像素级验证)
///
/// 直绘必须是 Text.rich 的 drop-in,四个关键语义逐一复刻:
/// 1. **DefaultTextStyle 外层合并**:Text.rich 实际渲染的根 span 是
///    `TextSpan(style: DefaultTextStyle.of(ctx).style, children: [我们的
///    span])`,ParagraphStyle 也从这个外层 style 派生 —— 直绘同构;
/// 2. **宽度收缩**(TextWidthBasis.parent):layout(maxWidth) 后
///    contentWidth = clamp(maxIntrinsicWidth, minWidth, maxWidth),
///    与约束宽不同则按 contentWidth 重排(短文本不占满整列,否则
///    居中/对齐全部失真);
/// 3. **内在尺寸**:表格 IntrinsicColumnWidth 靠子树 min/maxIntrinsicWidth,
///    不实现列宽直接坍塌;
/// 4. **基线**:列表 marker 对齐读 alphabeticBaseline。
///
/// ## 适用面(分路判据,由 InlineSpanText 把关)
///
/// 文字及占位尺寸已知的段落可缓存排版，其他段落走 RichText。
/// 链接命中和岛组件始终取自当前实例，预热只留下无行为的布局数据。
///
/// ## 链接命中
///
/// 与 RenderParagraph 一样，把字形下的 TextSpan 加入命中路径，
/// 让悬停光标和点击手势落在同一个目标上。
///
/// ## 选区 / 语义
///
/// 实现 [BlockTextGeometry](ui.Paragraph 原语)接入现有选区;semantics
/// 上报整段纯文本 label(a11y 朗读;粒度粗于 RenderParagraph 的逐 span,
/// 阅读态足够)。
library;

import 'dart:collection';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../flatten/inline_flattener.dart';
import '../flatten/paragraph_layout_data.dart';
import '../selection/block_text_geometry.dart';
import 'paragraph_warmup.dart';

/// 直绘环境:除 FlattenResult 外影响排版结果的全部输入。
@immutable
class ParagraphEnv {
  factory ParagraphEnv.of(BuildContext context, {TextAlign? textAlign}) {
    final defaults = DefaultTextStyle.of(context);
    return ParagraphEnv(
      rootStyle: defaults.style,
      textAlign: textAlign ?? defaults.textAlign ?? TextAlign.start,
      textDirection: Directionality.of(context),
      textScaler: MediaQuery.textScalerOf(context),
    );
  }

  const ParagraphEnv({
    required this.rootStyle,
    required this.textAlign,
    required this.textDirection,
    required this.textScaler,
  });

  /// DefaultTextStyle.of(ctx).style —— Text.rich 的外层合并语义(见库注释)。
  final TextStyle rootStyle;
  final TextAlign textAlign;
  final TextDirection textDirection;
  final TextScaler textScaler;

  @override
  bool operator ==(Object other) =>
      other is ParagraphEnv &&
      other.rootStyle == rootStyle &&
      other.textAlign == textAlign &&
      other.textDirection == textDirection &&
      other.textScaler == textScaler;

  @override
  int get hashCode =>
      Object.hash(rootStyle, textAlign, textDirection, textScaler);
}

/// 已排版段落的缓存条目。
class ParagraphLayoutEntry {
  ParagraphLayoutEntry({required this.paragraph, required this.size});

  final ui.Paragraph paragraph;

  /// 内容尺寸(宽 = contentWidth 收缩结果,高 = paragraph.height),
  /// performLayout 直接 constrain,零测量。
  final Size size;

  /// 在屏 RenderObject 的持有计数。
  ///
  /// [RenderCachedParagraph._entry] 会跨 layout/paint 持有本条目,而 LRU 淘汰
  /// 与 evictAll 随时可能发生 —— 直接 dispose 会让仍在屏的 RenderObject 在
  /// paint 时 drawParagraph 到已释放的 native Paragraph,SIGSEGV(线上
  /// `_NativeParagraph.__paint` / `__dispose` 两个崩溃即此)。
  ///
  /// 计数 > 0 时释放请求只打标,等最后一个持有者 [release] 时才真正 dispose。
  int _refCount = 0;

  /// 已被缓存逐出,等引用归零即释放。
  bool _pendingDispose = false;

  /// 已释放:防重复 dispose(native 侧重复释放同样是 SIGSEGV/SIGABRT)。
  bool _disposed = false;

  bool get isDisposed => _disposed;

  /// RenderObject 开始持有(performLayout 取到条目时调用)。
  void retain() {
    _refCount++;
  }

  /// RenderObject 释放持有(换条目 / detach / dispose 时调用)。
  void release() {
    if (_refCount > 0) _refCount--;
    _disposeIfIdle();
  }

  /// 缓存侧请求释放(LRU 淘汰 / evictAll)。仍被持有时延后。
  void requestDispose() {
    _pendingDispose = true;
    _disposeIfIdle();
  }

  void _disposeIfIdle() {
    if (_disposed || !_pendingDispose || _refCount > 0) return;
    _disposed = true;
    paragraph.dispose();
  }
}

/// 段落的内在宽度度量(表格列宽用;按 env 缓存,与具体约束宽无关)。
class ParagraphIntrinsics {
  const ParagraphIntrinsics({
    required this.minIntrinsicWidth,
    required this.maxIntrinsicWidth,
  });

  final double minIntrinsicWidth;
  final double maxIntrinsicWidth;
}

/// (纯排版数据, env, 宽度约束) → ParagraphLayoutEntry 的全局 LRU。
class ParagraphLayoutCache {
  ParagraphLayoutCache._();

  /// 条目上限。单条 = 一个已排版 ui.Paragraph(行盒 + 字形定位,数 KB~
  /// 数十 KB),512 条覆盖数个长帖的纯文字段落。
  static const int _cap = 512;

  static final LinkedHashMap<_LayoutKey, ParagraphLayoutEntry> _entries =
      LinkedHashMap();

  /// 内在度量缓存(与宽度无关,条目远少于布局缓存,跟随 evictAll 清)。
  static final Map<_MetricsKey, ParagraphIntrinsics> _metrics = {};

  static int hits = 0;
  static int misses = 0;
  static int get length => _entries.length;

  /// miss 时的排版计时上报钩子(主项目接 noteSpan;不设零成本)。
  static void Function(int micros)? profileHook;

  /// 取(或排)某段落在 [minWidth]..[maxWidth] 约束下的布局。
  /// 完整记录 min/max，避免不同约束误用同一段落的收缩尺寸或换行结果。
  static ParagraphLayoutEntry obtain(
    ParagraphLayoutData data,
    ParagraphEnv env,
    double minWidth,
    double maxWidth,
  ) {
    // 无界宽兜底:IntrinsicWidth/IntrinsicHeight 会以 infinity 询问内在尺寸,
    // 未约束的 Row / 横向 Scrollable 里布局也会给到无穷 maxWidth。退化成段落
    // 自身的内在宽度(语义 = 「有多宽排多宽」,由下方 _layout 的
    // maxIntrinsicWidth.clamp 收缩实现);不兜底的话 infinity 会直接进
    // ui.ParagraphConstraints,尺寸和换行都不成立,整棵内容子树布局失败 ——
    // 表现就是正文一个像素都画不出来。
    if (!maxWidth.isFinite) {
      maxWidth = 1000000;
    }
    // 内在尺寸询问可能两端都无穷:min 也要落回有限值,否则 _layout 里
    // clamp(minWidth, maxWidth) 下界大于上界会抛 ArgumentError。
    if (!minWidth.isFinite) {
      minWidth = 0;
    }
    final key = _LayoutKey(data, env, minWidth, maxWidth);
    final existing = _entries.remove(key);
    if (existing != null) {
      _entries[key] = existing; // LRU touch
      hits++;
      return existing;
    }
    misses++;
    final hook = profileHook;
    final sw = hook == null ? null : (Stopwatch()..start());
    final entry = _layout(data, env, minWidth, maxWidth);
    if (sw != null && hook != null) {
      sw.stop();
      hook(sw.elapsedMicroseconds);
    }
    _entries[key] = entry;
    while (_entries.length > _cap) {
      final oldest = _entries.keys.first;
      // 仍在屏的条目只打标,等最后一个 RenderObject 释放时才真 dispose。
      _entries.remove(oldest)!.requestDispose();
    }
    return entry;
  }

  /// 内在宽度度量(无限宽排一次,min/max 与约束无关;结果按 env 缓存)。
  static ParagraphIntrinsics intrinsics(
      ParagraphLayoutData data, ParagraphEnv env) {
    final key = _MetricsKey(data, env);
    final cached = _metrics[key];
    if (cached != null) return cached;
    final paragraph = _build(data, env)
      ..layout(const ui.ParagraphConstraints(width: double.infinity));
    final result = ParagraphIntrinsics(
      minIntrinsicWidth: paragraph.minIntrinsicWidth,
      maxIntrinsicWidth: paragraph.maxIntrinsicWidth,
    );
    paragraph.dispose();
    // 有界:与布局缓存保持同量级，避免度量结果无限增长。
    if (_metrics.length > _cap) _metrics.clear();
    _metrics[key] = result;
    return result;
  }

  /// 全清(hot reload / 字体注册等环境级失效)。
  ///
  /// 注意:[RenderCachedParagraph] 会通过 `_entry` 跨 layout/paint 持有条目,
  /// 所以这里不能直接 dispose —— 否则在屏段落下一帧 paint 就会用到已释放的
  /// native Paragraph。改为打标,由最后一个持有者释放时完成。
  static void evictAll() {
    for (final e in _entries.values) {
      e.requestDispose();
    }
    _entries.clear();
    _metrics.clear();
  }

  static ui.Paragraph _build(ParagraphLayoutData data, ParagraphEnv env) {
    // Text.rich 同构:外层 DefaultTextStyle,内层我们的 span。
    final builder = ui.ParagraphBuilder(
      env.rootStyle.getParagraphStyle(
        textAlign: env.textAlign,
        textDirection: env.textDirection,
        textScaler: env.textScaler,
      ),
    );
    builder.pushStyle(env.rootStyle.getTextStyle(textScaler: env.textScaler));
    data.build(
      builder,
      textScaler: env.textScaler,
      placeholderScale: islandScale(data, env),
    );
    builder.pop();
    return builder.build();
  }

  /// 岛的 textScaler 缩放因子(1.0 = 无系统字体缩放,绝对主流)。
  static double islandScale(ParagraphLayoutData data, ParagraphEnv env) {
    final fontSize =
        data.fontSize ?? env.rootStyle.fontSize ?? 14.0;
    if (fontSize == 0) return 0;
    return env.textScaler.scale(fontSize) / fontSize;
  }

  static ParagraphLayoutEntry _layout(
    ParagraphLayoutData data,
    ParagraphEnv env,
    double minWidth,
    double maxWidth,
  ) {
    final paragraph = _build(data, env)
      ..layout(ui.ParagraphConstraints(width: maxWidth));
    var contentWidth = maxWidth;
    if (minWidth != maxWidth) {
      // TextWidthBasis.parent 语义(TextPainter.layout 同款):
      // 收缩到内容宽,短文本不占满整列。
      contentWidth = paragraph.maxIntrinsicWidth
          .clamp(minWidth, maxWidth)
          .toDouble();
      if (contentWidth != paragraph.width) {
        paragraph.layout(ui.ParagraphConstraints(width: contentWidth));
      }
    }
    return ParagraphLayoutEntry(
      paragraph: paragraph,
      size: Size(contentWidth, paragraph.height),
    );
  }
}

class _LayoutKey {
  _LayoutKey(this.data, this.env, this.minWidth, this.maxWidth);
  final ParagraphLayoutData data;
  final ParagraphEnv env;
  final double minWidth;
  final double maxWidth;

  @override
  bool operator ==(Object other) =>
      other is _LayoutKey &&
      other.data == data &&
      other.env == env &&
      other.minWidth == minWidth &&
      other.maxWidth == maxWidth;

  @override
  int get hashCode =>
      Object.hash(data, env, minWidth, maxWidth);
}

class _MetricsKey {
  _MetricsKey(this.data, this.env);
  final ParagraphLayoutData data;
  final ParagraphEnv env;

  @override
  bool operator ==(Object other) =>
      other is _MetricsKey &&
      other.data == data &&
      other.env == env;

  @override
  int get hashCode => Object.hash(data, env);
}

/// 直绘段落 widget:缓存 ui.Paragraph 上屏 + 链接命中 + 选区几何 + 语义。
///
/// [FlattenResult.islands] 非空时(emoji 段落)为 MultiChild:children =
/// 各岛的真 widget(RichText 路径同一实例,加载/动图/兜底零分歧),
/// layout 后按 getBoxesForPlaceholders 摆进占位坑 —— 与 RenderParagraph
/// 处理 WidgetSpan 同款机制(同一渲染树/变换链,非 overlay 对齐)。
class CachedParagraphText extends MultiChildRenderObjectWidget {
  CachedParagraphText({
    super.key,
    required this.result,
    this.textAlign,
    this.warmupStyle,
  }) : super(
          children: [
            for (final island in result.islands)
              if (island != null) island.child,
          ],
        );

  final FlattenResult result;
  final TextAlign? textAlign;
  final ParagraphWarmupStyle? warmupStyle;

  ParagraphEnv _env(BuildContext context) =>
      ParagraphEnv.of(context, textAlign: textAlign);

  ParagraphWarmupTracker _tracker(BuildContext context) =>
      ParagraphWarmupScope.maybeOf(context) ??
      ParagraphWarmupProbe.globalTracker;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      RenderCachedParagraph(
        result: result,
        env: _env(context),
        warmupStyle: warmupStyle,
        warmupTracker: _tracker(context),
      );

  @override
  void updateRenderObject(
    BuildContext context,
    RenderCachedParagraph renderObject,
  ) {
    renderObject
      ..result = result
      ..env = _env(context)
      ..warmupStyle = warmupStyle
      ..warmupTracker = _tracker(context);
  }
}

/// 岛子节点的 parentData(占位坑偏移由 performLayout 回填)。
class _IslandParentData extends ContainerBoxParentData<RenderBox> {}

/// 直绘 RenderObject。布局 = 缓存查询 + 岛坑位回填;绘制 = drawParagraph
/// + 岛子节点;命中 = 岛子节点优先，再命中字形所在的 TextSpan;选区 =
/// BlockTextGeometry;语义 = 整段 label。
class RenderCachedParagraph extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _IslandParentData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _IslandParentData>,
        BlockTextGeometry {
  RenderCachedParagraph({
    required FlattenResult result,
    required ParagraphEnv env,
    ParagraphWarmupStyle? warmupStyle,
    ParagraphWarmupTracker? warmupTracker,
  })  : _result = result,
        _env = env,
        _warmupStyle = warmupStyle,
        _warmupTracker = warmupTracker;

  FlattenResult _result;
  FlattenResult get result => _result;
  set result(FlattenResult value) {
    if (identical(_result, value)) return;
    final layoutChanged = _result.layoutData != value.layoutData;
    _result = value;
    _cachedPlainText = null;
    if (layoutChanged) {
      _releaseEntry();
      markNeedsLayout();
    }
    markNeedsSemanticsUpdate();
  }

  ParagraphEnv _env;
  ParagraphEnv get env => _env;
  set env(ParagraphEnv value) {
    if (_env == value) return;
    _env = value;
    _releaseEntry();
    markNeedsLayout();
    markNeedsSemanticsUpdate();
  }

  ParagraphWarmupStyle? _warmupStyle;
  set warmupStyle(ParagraphWarmupStyle? value) {
    if (_warmupStyle == value) return;
    _warmupStyle = value;
    _syncWarmupContextIfLaidOut();
  }

  ParagraphWarmupTracker? _warmupTracker;
  set warmupTracker(ParagraphWarmupTracker? value) {
    if (identical(_warmupTracker, value)) return;
    _warmupTracker?.remove(this);
    _warmupTracker = value;
    final ctx = _lastWarmupContext;
    if (attached && ctx != null) {
      _warmupTracker?.put(this, ctx);
    }
  }

  ParagraphLayoutEntry? _entry;
  String? _cachedPlainText;
  WarmupContext? _lastWarmupContext;
  double? _lastLayoutMinWidth;
  double? _lastLayoutMaxWidth;

  void _syncWarmupContextIfLaidOut() {
    final style = _warmupStyle;
    final minW = _lastLayoutMinWidth;
    final maxW = _lastLayoutMaxWidth;
    if (style == null || minW == null || maxW == null) return;
    final ctx = WarmupContext(
      baseStyle: style.baseStyle,
      theme: style.theme,
      flattener: style.flattener,
      env: _env,
      minWidth: minW,
      maxWidth: maxW,
    );
    _lastWarmupContext = ctx;
    if (attached) {
      _warmupTracker?.put(this, ctx);
    }
  }

  /// 交还当前条目的持有权(换内容 / 换环境 / 本对象销毁)。
  void _releaseEntry() {
    _entry?.release();
    _entry = null;
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    final ctx = _lastWarmupContext;
    if (ctx != null) {
      _warmupTracker?.put(this, ctx);
    }
  }

  @override
  void detach() {
    _warmupTracker?.remove(this);
    super.detach();
  }

  @override
  void dispose() {
    // RenderObject 销毁时必须交还持有权,否则被逐出的条目永远等不到
    // 引用归零,native Paragraph 泄漏。
    _warmupTracker?.remove(this);
    _releaseEntry();
    super.dispose();
  }

  String get _plainText =>
      _cachedPlainText ??= _result.span.toPlainText(includePlaceholders: false);

  @override
  String get plainText => _result.span.toPlainText(includeSemanticsLabels: false);

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _IslandParentData) {
      child.parentData = _IslandParentData();
    }
  }

  // ---- RenderBox ----

  @override
  void performLayout() {
    final obtained = ParagraphLayoutCache.obtain(
      _result.layoutData!,
      _env,
      constraints.minWidth,
      constraints.maxWidth,
    );
    // 先 retain 新条目再 release 旧的:两者可能是同一条(约束未变时命中
    // 同一 key),先释放会让引用瞬间归零而被误 dispose。
    if (!identical(obtained, _entry)) {
      obtained.retain();
      _entry?.release();
      _entry = obtained;
    }
    final entry = obtained;
    // 预热探针:按活跃实例原子登记真实布局用的 (style, env, 约束宽),
    // 宽度/主题/字号变化时原地覆写，不保留过期历史宽度。
    _lastLayoutMinWidth = constraints.minWidth;
    _lastLayoutMaxWidth = constraints.maxWidth;
    final style = _warmupStyle;
    if (style != null) {
      final ctx = WarmupContext(
        baseStyle: style.baseStyle,
        theme: style.theme,
        flattener: style.flattener,
        env: _env,
        minWidth: constraints.minWidth,
        maxWidth: constraints.maxWidth,
      );
      _lastWarmupContext = ctx;
      _warmupTracker?.put(this, ctx);
    } else {
      ParagraphWarmupProbe.noteEnv(
          _env, constraints.minWidth, constraints.maxWidth);
    }
    size = constraints.constrain(entry.size);

    // 岛子节点:tight 约束到占位尺寸(与 addPlaceholder 一致;emoji
    // builder 契约本就按 size 出图),坑位来自段落布局的占位盒。
    var child = firstChild;
    if (child == null) return;
    final boxes = entry.paragraph.getBoxesForPlaceholders();
    final scale = ParagraphLayoutCache.islandScale(_result.layoutData!, _env);
    var boxIndex = 0;
    for (final island in _result.islands) {
      if (island == null) continue; // 直绘判据下不该出现,防御跳过
      if (child == null || boxIndex >= boxes.length) break;
      final box = boxes[boxIndex].toRect();
      child.layout(
        BoxConstraints.tight(Size(island.width * scale, island.height * scale)),
      );
      (child.parentData! as _IslandParentData).offset = box.topLeft;
      child = (child.parentData! as _IslandParentData).nextSibling;
      boxIndex++;
    }
  }

  @override
  double computeMinIntrinsicWidth(double height) =>
      ParagraphLayoutCache.intrinsics(_result.layoutData!, _env).minIntrinsicWidth;

  @override
  double computeMaxIntrinsicWidth(double height) =>
      ParagraphLayoutCache.intrinsics(_result.layoutData!, _env).maxIntrinsicWidth;

  @override
  double computeMinIntrinsicHeight(double width) => _heightAtWidth(width);

  @override
  double computeMaxIntrinsicHeight(double width) => _heightAtWidth(width);

  double _heightAtWidth(double width) =>
      ParagraphLayoutCache.obtain(_result.layoutData!, _env, 0, width).size.height;

  @override
  double? computeDistanceToActualBaseline(TextBaseline baseline) {
    final p = _entry?.paragraph;
    if (p == null) return null;
    return switch (baseline) {
      TextBaseline.alphabetic => p.alphabeticBaseline,
      TextBaseline.ideographic => p.ideographicBaseline,
    };
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final entry = _entry;
    if (entry == null) return;
    context.canvas.drawParagraph(entry.paragraph, offset);
    defaultPaint(context, offset); // 岛子节点(emoji)画在文字之上
  }

  // ---- 语义(a11y 朗读;整段 label,粒度粗于 RenderParagraph 逐 span) ----

  @override
  void describeSemanticsConfiguration(SemanticsConfiguration config) {
    super.describeSemanticsConfiguration(config);
    config
      ..label = _plainText
      ..textDirection = _env.textDirection;
  }

  // ---- 链接命中(RenderParagraph.hitTestChildren 的直绘等价物) ----

  @override
  bool hitTestSelf(Offset position) => true;

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    if (defaultHitTestChildren(result, position: position)) return true;
    if (!_result.hasInteractiveText) return false;
    final glyph = _entry?.paragraph.getClosestGlyphInfoForOffset(position);
    if (glyph == null || !glyph.graphemeClusterLayoutBounds.contains(position)) {
      return false;
    }
    final span = _result.span.getSpanForPosition(
      TextPosition(offset: glyph.graphemeClusterCodeUnitRange.start),
    );
    if (span is! TextSpan) return false;
    result.add(HitTestEntry(span));
    return true;
  }

  // ---- BlockTextGeometry ----

  @override
  RenderBox get renderBox => this;

  @override
  TextPosition getPositionForOffset(Offset local) {
    final p = _entry?.paragraph;
    if (p == null) return const TextPosition(offset: 0);
    return p.getPositionForOffset(local);
  }

  @override
  TextRange getWordBoundary(TextPosition position) {
    final p = _entry?.paragraph;
    if (p == null) return TextRange.collapsed(position.offset);
    return p.getWordBoundary(position);
  }

  @override
  List<TextBox> getBoxesForSelection(
    TextSelection selection, {
    ui.BoxHeightStyle boxHeightStyle = ui.BoxHeightStyle.tight,
  }) {
    final p = _entry?.paragraph;
    if (p == null) return const [];
    return p.getBoxesForRange(
      selection.start,
      selection.end,
      boxHeightStyle: boxHeightStyle,
    );
  }

  @override
  Rect caretRectAt(int offset) {
    // 行盒近似(阅读态托柄/放大镜够用;编辑光标不走直绘路径):
    // 取 offset 右侧字符盒左边线;末尾取左侧盒右边线;空段 Rect.zero。
    final p = _entry?.paragraph;
    if (p == null) return Rect.zero;
    final right = p.getBoxesForRange(offset, offset + 1);
    if (right.isNotEmpty) {
      final b = right.first;
      return Rect.fromLTWH(b.left, b.top, 0, b.bottom - b.top);
    }
    if (offset > 0) {
      final left = p.getBoxesForRange(offset - 1, offset);
      if (left.isNotEmpty) {
        final b = left.last;
        return Rect.fromLTWH(b.right, b.top, 0, b.bottom - b.top);
      }
    }
    return Rect.zero;
  }
}
