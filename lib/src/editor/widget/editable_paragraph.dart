/// 可编辑段落视图。
///
/// 渲染链路与阅读端同源:EditableTextContent → toInlines() →
/// InlineFlattener → Text.rich —— 编辑态与帖子渲染视觉零差异
/// (行内代码 NBSP 灰底、样式精调全部复用)。
///
/// 外层用 [SelectableTextBox] 包装 → 注册进编辑器自己的 SelectionRegistry:
/// 命中(hit_tester)/选区高亮/逻辑块表(projection 坐标换算)全部走现有
/// 选区基建。
///
/// composing 下划线:foregroundPainter 按 [composing](**编辑文本坐标**)
/// 经 projection 转渲染坐标后,在 RenderParagraph 的 selection boxes 底边画线。
library;

import 'dart:math' as math;
import 'dart:ui' as ui show BoxHeightStyle, LineMetrics;

import 'package:flutter/foundation.dart'
    show kDebugMode, listEquals, visibleForTesting;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';

import '../../flatten/inline_flattener.dart';
import '../../flatten/flatten_cache.dart';
import '../../node/inline_node.dart' show ChecklistRun, ImageRun;
import '../../render/block_text_styles.dart';
import '../../render/emoji_handler.dart' show EmojiImageBuilder;
import '../../render/image_handler.dart' show ImageContentBuilder;
import '../../render/list_item_layout.dart';
import '../../render/selectable_text_box.dart';
import '../../selection/projection.dart';
import '../model/editable_text_content.dart'
    show EditableTextContent, MarkKind, MarkSpan;
import '../model/editor_state.dart';
import '../model/inline_spin.dart' show InlineSyntaxHit, scanInlineSyntax;
import '../../config/render_shapes.dart';
import '../../config/render_style.dart';
import '../../config/typography_spec.dart';

/// 供单测观测 [EditableParagraph] 实际执行 `InlineFlattener.flatten` 的次数。
@visibleForTesting
int debugEditableParagraphFlattenCount = 0;

class EditableParagraph extends StatefulWidget {
  const EditableParagraph({
    super.key,
    required this.block,
    required this.documentOrder,
    required this.baseStyle,
    this.typographySpec = FluxdoTypographySpec.compact,
    this.headingMargins,
    this.composing = TextRange.empty,
    this.revealMarkdownAt,
    this.syntaxHighlight = false,
    this.irActiveBlock = false,
    this.showIrHeadingPrefix = true,
    this.hideUnrevealedDelimiters = false,
    this.listMarkerOrdinal = 1,
    this.selectedImageOffset,
    this.imageContentBuilder,
    this.emojiImageBuilder,
  });

  final TextBlock block;

  /// 在编辑器文档中的序号(= blocks index;SelectableBlockId.docOrder)。
  final int documentOrder;

  final TextStyle baseStyle;
  final FluxdoTypographySpec typographySpec;
  final EdgeInsets? headingMargins;

  /// 行内图片原子(裸图)渲染 builder(FluxdoEditor 透传 NodeFactory 的
  /// imageContentBuilder,与岛内图同一管线);null 用子包默认。
  final ImageContentBuilder? imageContentBuilder;

  /// emoji 原子渲染 builder(宿主的 CDN 重写 + 缓存池;null 用子包默认
  /// —— 默认 builder 对相对 URL(`/images/emoji/…`,编辑已有帖的
  /// 客户端 cook 形态)加载失败,显示 `:name:` 占位胶囊)。
  final EmojiImageBuilder? emojiImageBuilder;

  /// 本段的 IME composing 区间(编辑文本坐标);非本段/无 composing 传 empty。
  final TextRange composing;

  /// 定界符显形位置(内容偏移):光标命中的 mark 两端渲染淡色字面
  /// 定界符(`**`/`[u]` 等,零逻辑宽投影)。null = 只渲染格式不显形。
  final int? revealMarkdownAt;

  /// 即时渲染字面语法着色：块内完整字面标记对内容段按语法上样式、
  /// 定界符段淡色。纯展示，坐标零改动。WYSIWYG 恒为 false。
  final bool syntaxHighlight;

  /// 当前块是否为即时渲染模式下的光标活跃块（控制标题 `#` 与列表 `-` 等块前缀显形）。
  final bool irActiveBlock;

  /// 是否在即时渲染活跃标题左侧悬挂 `#` 前缀。宿主桌面端左侧已有块类型胶囊时可设为 false 避免重叠。
  final bool showIrHeadingPrefix;

  /// 即时渲染活跃块源视图模式：未命中 [revealMarkdownAt] 的定界符以零宽隐藏语法投影输出。
  final bool hideUnrevealedDelimiters;

  /// 有序列表项显示序号(派生渲染态,FluxdoEditor 按连续 run 扫描计算)。
  final int listMarkerOrdinal;

  /// 当前单选中的行内图片原子内容偏移（null 表示无单图原子选中）。
  final int? selectedImageOffset;

  @override
  State<EditableParagraph> createState() => _EditableParagraphState();
}

class _EditableParagraphState extends State<EditableParagraph> {
  static const _flattener = InlineFlattener(
    canToggleChecklist: true,
    editFootnotes: true,
  );

  final GlobalKey _textKey = GlobalKey();
  final GlobalKey _trimClipKey = GlobalKey();
  FlattenResult? _result;
  double? _headingLeftInset;
  bool _headingInsetMeasureScheduled = false;

  FlattenResult _ensureResult() {
    // block.content 不可变 → 引用相等即缓存有效(linkColor 变化走
    // didChangeDependencies 失效)。
    final cached = _result;
    if (cached != null) return cached;
    assert(() {
      debugEditableParagraphFlattenCount++;
      return true;
    }());
    final sw = kDebugMode ? (Stopwatch()..start()) : null;
    final r = _result = _flattener.flatten(
      // forEditing:spoiler=淡底纹(内容可见)、link=主题色下划线纯文本
      // (真 SpoilerRun 的粒子 WidgetSpan / LinkRun 的 recognizer 都会
      // 破坏编辑手势与光标)。
      widget.block.content.toInlines(
        forEditing: true,
        editingLinkColor: _linkColor,
        editingDelimiterColor: _delimiterColor,
        revealMarkdownAt: widget.revealMarkdownAt,
        syntaxHighlight: widget.syntaxHighlight,
        hideUnrevealedDelimiters: widget.hideUnrevealedDelimiters,
      ),
      _effectiveStyle,
      // 行内图片原子(裸图):走宿主图片管线(upload 解析/解码上限),
      // 但包 AbsorbPointer 冻结图自身交互(查看器 tap/Hero/右键菜单都
      // 会抢编辑手势 —— 岛同原则)。点图 = 编辑器落光标。
      imageContentBuilder: widget.imageContentBuilder == null
          ? null
          : (ctx, img, total) => AbsorbPointer(
                child: widget.imageContentBuilder!(ctx, img, total),
              ),
      // emoji 原子走宿主管线(CDN 重写 + 缓存池):此前编辑段落没接,
      // 子包默认 builder 对相对 URL(编辑已有帖的 :name: cook 形态)
      // 加载失败 → 满屏 :face_savoring_food: 占位胶囊。
      emojiImageBuilder: widget.emojiImageBuilder,
      typographyTheme: Theme.of(context),
    );
    if (sw != null && sw.elapsedMilliseconds > 4) {
      debugPrint('[EditorPerf] flatten ${sw.elapsedMilliseconds}ms '
          '(${widget.block.content.length} chars)');
    }
    return r;
  }

  Color? _linkColor;
  Color? _delimiterColor;
  FlattenThemeKey? _flattenThemeKey;
  TextStyle? _themeTextStyle;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final nextStyle = _effectiveStyle;
    final key = FlattenThemeKey.fromTheme(theme);
    if (key != _flattenThemeKey ||
        scheme.outline != _delimiterColor ||
        nextStyle != _themeTextStyle) {
      _linkColor = scheme.primary;
      _delimiterColor = scheme.outline;
      _flattenThemeKey = key;
      _themeTextStyle = nextStyle;
      _disposeResult();
    }
  }

  @override
  void didUpdateWidget(covariant EditableParagraph oldWidget) {
    super.didUpdateWidget(oldWidget);
    // kind/headingLevel 变了 → 有效样式变 → flatten 缓存失效
    final contentOrStyleChanged =
        oldWidget.block.content != widget.block.content ||
        oldWidget.block.kind != widget.block.kind ||
        oldWidget.block.headingLevel != widget.block.headingLevel ||
        oldWidget.baseStyle != widget.baseStyle ||
        oldWidget.typographySpec != widget.typographySpec ||
        oldWidget.syntaxHighlight != widget.syntaxHighlight ||
        oldWidget.hideUnrevealedDelimiters != widget.hideUnrevealedDelimiters;
    // 源视图隐藏定界符模式下，显隐签名由命中光标的全部 InlineSyntaxHit（clamp 后闭区间）
    // 与 revealableMarksAt（排除 bare link）共同构成；两者均等价时复用 flatten 结果。
    final revealChanged = !contentOrStyleChanged &&
        oldWidget.revealMarkdownAt != widget.revealMarkdownAt &&
        _didRevealSignatureChange(oldWidget, widget);
    if (contentOrStyleChanged || revealChanged) {
      _disposeResult();
    }
    if (oldWidget.irActiveBlock != widget.irActiveBlock ||
        oldWidget.block.kind != widget.block.kind ||
        oldWidget.block.headingLevel != widget.block.headingLevel) {
      _headingLeftInset = null;
    }
  }

  /// 测量当前标题块左缘到最近裁剪边界（滚动视口/圆角容器/屏幕左缘）的可用横向留白，
  /// 确保悬挂 `#` 前缀在左侧空间不足时自动贴边防裁切，同时不改变正文 X 坐标。
  void _scheduleMeasureHeadingLeftInset() {
    if (_headingInsetMeasureScheduled) return;
    _headingInsetMeasureScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _headingInsetMeasureScheduled = false;
      if (!mounted) return;
      final ro = context.findRenderObject();
      if (ro is! RenderBox || !ro.attached || !ro.hasSize) return;
      final myLeft = ro.localToGlobal(Offset.zero).dx;
      if (!myLeft.isFinite) return;

      double clipLeft = 0.0;
      final scrollableRo = Scrollable.maybeOf(context)?.context.findRenderObject();
      if (scrollableRo is RenderBox &&
          scrollableRo.attached &&
          scrollableRo.hasSize) {
        final vpLeft = scrollableRo.localToGlobal(Offset.zero).dx;
        if (vpLeft.isFinite && vpLeft > clipLeft) {
          clipLeft = vpLeft;
        }
      }
      RenderObject? ancestor = ro.parent;
      while (ancestor != null) {
        if ((ancestor is RenderClipRect ||
                ancestor is RenderClipRRect ||
                ancestor is RenderClipRSuperellipse ||
                ancestor is RenderClipPath) &&
            ancestor is RenderBox &&
            ancestor.attached &&
            ancestor.hasSize) {
          final aLeft = ancestor.localToGlobal(Offset.zero).dx;
          if (aLeft.isFinite && aLeft > clipLeft) {
            clipLeft = aLeft;
          }
          break;
        }
        ancestor = ancestor.parent;
      }

      final available = math.max(0.0, myLeft - clipLeft);
      if (_headingLeftInset == null ||
          (available - _headingLeftInset!).abs() > 0.5) {
        setState(() => _headingLeftInset = available);
      }
    });
  }

  static double _measurePrefixWidth(String text, TextStyle style, TextDirection dir) {
    final painter = TextPainter(
      text: TextSpan(text: text, style: style),
      textDirection: dir,
      maxLines: 1,
    )..layout();
    final width = painter.width;
    painter.dispose();
    return width;
  }

  static List<MarkSpan> _revealedMarks(TextBlock block, int? offset) =>
      offset == null
          ? const []
          : block.content.revealableMarksAt(offset);

  static List<InlineSyntaxHit> _revealedSyntaxHits(
    EditableTextContent content,
    int? offset,
  ) {
    if (offset == null) return const [];
    final hits = scanInlineSyntax(content);
    if (hits.isEmpty) return const [];
    final caret = offset.clamp(0, content.length);
    return [
      for (final h in hits)
        if (h.start <= caret &&
            caret <= h.start + h.openLen + h.contentLen + h.closeLen)
          h,
    ];
  }

  static bool _didRevealSignatureChange(
    EditableParagraph oldWidget,
    EditableParagraph newWidget,
  ) {
    if (!listEquals(
      _revealedMarks(oldWidget.block, oldWidget.revealMarkdownAt),
      _revealedMarks(newWidget.block, newWidget.revealMarkdownAt),
    )) {
      return true;
    }
    if (newWidget.hideUnrevealedDelimiters) {
      return !listEquals(
        _revealedSyntaxHits(oldWidget.block.content, oldWidget.revealMarkdownAt),
        _revealedSyntaxHits(newWidget.block.content, newWidget.revealMarkdownAt),
      );
    }
    return false;
  }

  void _disposeResult() {
    final r = _result;
    if (r != null) {
      r.mount.detach(context);
      for (final rec in r.recognizers) {
        rec.dispose();
      }
    }
    _result = null;
  }

  @override
  void dispose() {
    _disposeResult();
    super.dispose();
  }

  RenderParagraph? _findParagraph() {
    final ro = _textKey.currentContext?.findRenderObject();
    return ro == null ? null : _firstParagraph(ro);
  }

  static RenderParagraph? _firstParagraph(RenderObject node) {
    if (node is RenderParagraph) return node;
    RenderParagraph? found;
    node.visitChildren((child) {
      found ??= _firstParagraph(child);
    });
    return found;
  }

  /// 块有效字体样式(heading 缩放/加粗;FluxdoEditor 的 caret 行高与此
  /// 同源 —— 见其 _ensureCaretLineHeight 的 per-kind 缓存)。
  TextStyle get _effectiveStyle {
    final theme = Theme.of(context);
    return widget.block.isHeading
        ? FluxdoRenderStyle.of(theme).applyHeading(
            headingStyleFor(
              widget.baseStyle,
              widget.block.headingLevel,
              typographySpec: widget.typographySpec,
              colorScheme: theme.colorScheme,
            ),
          )
        : FluxdoRenderStyle.of(theme).applyFontWeight(widget.baseStyle);
  }

  @override
  Widget build(BuildContext context) {
    final result = _ensureResult();
    // 挂载登记:flatten 契约的点击闭包经 mount 现取活 context。
    // (编辑态 link/mention 不产 recognizer,登记只为契约完整。)
    result.mount.attach(context);
    final block = widget.block;
    final style = _effectiveStyle;
    final em = widget.baseStyle.fontSize ?? 14;

    // forceStrutHeight 是**双向钳制**(探针实锤:153px WidgetSpan 的行
    // 被压到 26px,图片溢出绘制盖到邻块)—— 含图片原子的段落必须放开
    // (行高由图撑,输入文字不改行高,caret 走 editingCaretRectIn 的
    // 行盒校正);无图段落维持强制(M1 光标稳定性:空段=满段=恒定行高,
    // emoji/mention/date 原子都不超行高,不受影响)。
    //
    // [size] 大字号同理要放开:钳成裸字体高度后,放大字号的实际渲染高度
    // 超出行盒但没被布局撑开,首行会顶穿到宿主标题栏(真机复现:
    // [size=300] 起首字压住"回复话题"标题)。只要段内有 size mark(scale
    // != 1)就放开,不区分放大/缩小 —— 缩小时同理不该被强制拉到裸字体高。
    final hasImageAtom =
        block.content.atoms.values.any((a) => a is ImageRun);
    // 大表情行(只有 ≤3 个 emoji)同理要放开:32dp + 上下 0.5em 外边距
    // 远超裸行高,钳住就等于"放大效果没了"。
    final hasOnlyEmojiLine = block.content.hasOnlyEmojiLine;
    final hasSizedText = block.content.marks.any((m) {
      if (m.kind != MarkKind.size) return false;
      final scale = EditableTextContent.parsePct(m.attr);
      return scale != null && scale != 1.0;
    });

    final needsFlexibleLineHeight =
        hasImageAtom || hasSizedText || hasOnlyEmojiLine;

    Widget text = KeyedSubtree(
      key: _textKey,
      // forceStrutHeight 关键(探针实测):默认布局下空段落只有裸字体高度
      // (20px)、段末 caret 度量下坠(top 3.71 vs 行内 0.4)—— 输入前后
      // 光标/段高都在跳。强制 strut 后:空段=满段=26px,caret top/height
      // 处处一致,光标稳定性由布局构造保证(EditableText 同思路)。
      child: Text.rich(
        result.span,
        strutStyle: StrutStyle.fromTextStyle(
          style,
          forceStrutHeight: !needsFlexibleLineHeight,
        ),
      ),
    );

    if (widget.composing.isValid && !widget.composing.isCollapsed) {
      text = CustomPaint(
        foregroundPainter: _ComposingUnderlinePainter(
          paragraphGetter: _findParagraph,
          projectionGetter: () => _result?.projection,
          composing: widget.composing,
          color: style.color ?? Theme.of(context).colorScheme.onSurface,
        ),
        child: text,
      );
    }

    if (widget.selectedImageOffset != null) {
      final scheme = Theme.of(context).colorScheme;
      text = CustomPaint(
        foregroundPainter: _ImageAtomSelectionPainter(
          paragraphGetter: _findParagraph,
          projectionGetter: () => _result?.projection,
          imageOffset: widget.selectedImageOffset!,
          borderColor: scheme.primary,
          borderRadius: context.renderShapes.radius(8),
        ),
        child: text,
      );
    }

    // 行内剧透编辑态标识:底纹 + 虚线框(阅读端是粒子遮罩;编辑态要
    // "看得出是剧透"而非"遮住"——对齐官方 blurred decoration 意图)。
    // 物化字面态(光标驻留,mark 已摘除)从语法扫描补:`[spoiler]x[/…]`
    // 字面的**内容段**同样上框 —— 否则光标一进内容样式全消失,出来
    // 又回来(闪变)。框只罩内容不罩标签字面(样式只属于内容)。
    final spoilerSpans = [
      for (final m in block.content.marks)
        if (m.kind == MarkKind.spoilerInline) TextRange(start: m.start, end: m.end),
      if (widget.syntaxHighlight)
        for (final h in scanInlineSyntax(block.content))
          if (h.kind == MarkKind.spoilerInline)
            TextRange(
              start: h.start + h.openLen,
              end: h.start + h.openLen + h.contentLen,
            ),
    ];
    if (spoilerSpans.isNotEmpty) {
      final scheme = Theme.of(context).colorScheme;
      text = CustomPaint(
        painter: _SpoilerDecorPainter(
          paragraphGetter: _findParagraph,
          projectionGetter: () => _result?.projection,
          ranges: spoilerSpans,
          fillColor: scheme.onSurface.withValues(alpha: 0.08),
          borderColor: scheme.onSurfaceVariant.withValues(alpha: 0.55),
        ),
        child: text,
      );
    }

    // 极小字号([size=0] 等)编辑态标识:实线描边框,提示"这段内容被
    // 缩到隐藏了"——光标不在区间内时容易忽略过去,补一个视觉标记。
    // 判定与 _applySizeMark 同口径:严格小于阈值([size=15] 是合法 15%,
    // 不算隐藏)。
    final hiddenSizeSpans = [
      for (final m in block.content.marks)
        if (m.kind == MarkKind.size &&
            (EditableTextContent.parsePct(m.attr) ?? 1.0) <
                EditableTextContent.hiddenSizeThreshold)
          TextRange(start: m.start, end: m.end),
    ];
    if (hiddenSizeSpans.isNotEmpty) {
      final scheme = Theme.of(context).colorScheme;
      text = CustomPaint(
        painter: _SpoilerDecorPainter(
          paragraphGetter: _findParagraph,
          projectionGetter: () => _result?.projection,
          ranges: hiddenSizeSpans,
          fillColor: scheme.errorContainer.withValues(alpha: 0.18),
          borderColor: scheme.error.withValues(alpha: 0.6),
          dashed: false,
        ),
        child: text,
      );
    }

    // 始终挂在固定槽位避免插图/删图时子树 reparent 及同帧 GlobalKey inactive;
    // 仅在放开 forceStrutHeight(含图/大字/大表情)的块启用虚高裁剪,其余直通。
    double trailingLineHeight = 0.0;
    if (needsFlexibleLineHeight) {
      final resolvedStyle = DefaultTextStyle.of(context).style.merge(style);
      final fontSize = resolvedStyle.fontSize ?? em;
      final scaledFontSize = MediaQuery.textScalerOf(context).scale(fontSize);
      trailingLineHeight = scaledFontSize * (resolvedStyle.height ?? 1.2);
    }
    text = _TrailingEmptyLineTrimBox(
      key: _trimClipKey,
      enabled: needsFlexibleLineHeight,
      lineHeight: trailingLineHeight,
      child: text,
    );

    Widget boxed = SelectableTextBox(
      projectionGetter: () => _ensureResult().projection,
      documentOrder: widget.documentOrder,
      clipBoundsKey: _trimClipKey,
      debugLabel: 'edit:${block.id}',
      child: text,
    );

    // 列表项:marker 悬挂布局(阅读端 HtmlListItem 同款;marker 不在
    // RenderParagraph 内,投影/命中不受扰)。
    // 缩进必须是 (depth+1) 而非 depth:marker 画在 content **左侧负偏移**
    // 区,第 0 层不留 padding 的话 marker 悬挂到编辑器 Stack 外被
    // hardEdge 裁掉(症状:圆点消失)。阅读端 buildList 每层都有
    // padding-left,同理。
    if (block.isListItem) {
      final scheme = Theme.of(context).colorScheme;
      final irActiveList = widget.syntaxHighlight && widget.irActiveBlock;
      final markerColor = irActiveList
          ? scheme.outline
          : (style.color ?? scheme.onSurface);
      final markerStyle = style.copyWith(
        color: markerColor,
        fontFeatures: const [FontFeature.tabularFigures()],
      );
      boxed = Padding(
        padding: EdgeInsetsDirectional.only(
          start: em * widget.typographySpec.cumulativeListIndentEm(block.depth),
        ),
        child: HtmlListItem(
          textDirection: Directionality.of(context),
          markerGap: em * widget.typographySpec.listMarkerGapEm,
          marker: block.ordered
              ? Text(
                  '${widget.listMarkerOrdinal}.',
                  key: irActiveList ? const ValueKey('ir-list-marker') : null,
                  style: markerStyle,
                  maxLines: 1,
                  softWrap: false,
                )
              : block.content.atoms[0] is ChecklistRun
                  ? null
                  : irActiveList
                  ? _ListDashMarkerSlot(
                      referenceStyle: markerStyle,
                      child: Text(
                        '-',
                        key: const ValueKey('ir-list-marker'),
                        style: markerStyle.copyWith(
                          color:
                              Color.lerp(
                                scheme.outline,
                                scheme.onSurfaceVariant,
                                0.35,
                              ) ??
                              markerColor,
                          fontWeight: FontWeight.w600,
                          height: 1.0,
                        ),
                        maxLines: 1,
                        softWrap: false,
                      ),
                    )
                  : ListMarkerDot(
                      depth: block.depth,
                      color: markerColor,
                      textStyle: markerStyle,
                    ),
          child: boxed,
        ),
      );
    }

    // heading 上下 margin(阅读端 buildHeading 同款)。
    if (block.isHeading) {
      final level = block.headingLevel - 1;
      if (widget.syntaxHighlight &&
          widget.irActiveBlock &&
          widget.showIrHeadingPrefix) {
        _scheduleMeasureHeadingLeftInset();
        final scheme = Theme.of(context).colorScheme;
        final dir = Directionality.of(context);
        final prefixText = '#' * block.headingLevel;
        final prefixFontSize = math.min(12.0, (style.fontSize ?? em) * 0.65);
        final prefixStyle = TextStyle(
          fontSize: prefixFontSize,
          fontWeight: FontWeight.w600,
          height: 1.0,
          letterSpacing: -0.4,
          color: scheme.outline,
          fontFeatures: const [FontFeature.tabularFigures()],
        );
        final prefixWidth = _measurePrefixWidth(prefixText, prefixStyle, dir);
        const gap = 3.0;
        const minLeadingEdgeMargin = 4.0;
        final desiredLeft = prefixWidth + gap;
        final inset = _headingLeftInset;
        final fitsGutter =
            inset == null || inset >= desiredLeft + minLeadingEdgeMargin;
        final leftOffset = fitsGutter ? -desiredLeft : 0.0;
        final headingFontHeight = (style.fontSize ?? em) * (style.height ?? 1.2);
        // 左侧留白满足安全边距时贴齐标题首行垂直中线；空间不足时稳定上浮至标题上方对齐正文左缘，
        // 避免贴死屏幕左缘或遮挡/推移标题正文（正文 X 坐标严格 0px 偏移）。
        final topOffset = fitsGutter
            ? math.max(0.0, (headingFontHeight - prefixFontSize) * 0.5)
            : -(prefixFontSize + 2.0);
        boxed = Stack(
          clipBehavior: Clip.none,
          children: [
            boxed,
            Positioned(
              left: leftOffset,
              top: topOffset,
              child: IgnorePointer(
                child: Text(
                  prefixText,
                  key: const ValueKey('ir-heading-prefix'),
                  style: prefixStyle,
                  maxLines: 1,
                  softWrap: false,
                ),
              ),
            ),
          ],
        );
      }
      boxed = Padding(
        padding:
            widget.headingMargins ??
            EdgeInsets.only(
              top: em * FluxdoTypographySpec.headingTopMarginEm[level],
              bottom: em * FluxdoTypographySpec.headingBottomMarginEm[level],
            ),
        child: boxed,
      );
    }

    // 容器装饰(quote 竖条/spoiler 底纹/details 框…)不在本 widget:
    // 由 FluxdoEditor 按相邻块容器栈分组统一画壳(M5-B),块本体只管
    // 文本渲染。

    return boxed;
  }
}

/// IME 预编辑下划线(2px,画在 composing 渲染区间每个 box 的底边)。
class _ComposingUnderlinePainter extends CustomPainter {
  _ComposingUnderlinePainter({
    required this.paragraphGetter,
    required this.projectionGetter,
    required this.composing,
    required this.color,
  });

  final RenderParagraph? Function() paragraphGetter;
  final RenderTextProjection? Function() projectionGetter;

  /// 编辑文本坐标(== 逻辑投影坐标)。
  final TextRange composing;

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (!composing.isValid || composing.isCollapsed) return;
    final p = paragraphGetter();
    final proj = projectionGetter();
    if (p == null || proj == null || !p.attached || !p.hasSize) return;

    final rs = proj.renderOffsetForContent(composing.start);
    final re = proj.renderOffsetForContent(composing.end);
    if (rs >= re) return;

    final boxes = p.getBoxesForSelection(
      TextSelection(baseOffset: rs, extentOffset: re),
    );
    final paint = Paint()
      ..color = color.withValues(alpha: 0.8)
      ..strokeWidth = 2;
    for (final box in boxes) {
      final y = box.bottom - 1;
      canvas.drawLine(Offset(box.left, y), Offset(box.right, y), paint);
    }
  }

  @override
  bool shouldRepaint(covariant _ComposingUnderlinePainter oldDelegate) =>
      oldDelegate.composing != composing || oldDelegate.color != color;
}

/// 行内剧透编辑态装饰:每个 spoiler mark 区间画圆角底纹 + 虚线边框
/// (背景层 painter —— 画在文字下面)。
class _SpoilerDecorPainter extends CustomPainter {
  _SpoilerDecorPainter({
    required this.paragraphGetter,
    required this.projectionGetter,
    required this.ranges,
    required this.fillColor,
    required this.borderColor,
    this.dashed = true,
  });

  final RenderParagraph? Function() paragraphGetter;
  final RenderTextProjection? Function() projectionGetter;

  /// 编辑文本坐标区间集。
  final List<TextRange> ranges;

  final Color fillColor;
  final Color borderColor;

  /// false = 实线框(用于极小字号标记,与剧透虚线框区分语义)。
  final bool dashed;

  @override
  void paint(Canvas canvas, Size size) {
    final p = paragraphGetter();
    final proj = projectionGetter();
    if (p == null || proj == null || !p.attached || !p.hasSize) return;

    final fill = Paint()..color = fillColor;
    final border = Paint()
      ..color = borderColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1;

    for (final r in ranges) {
      final rs = proj.renderOffsetForContent(r.start);
      // 右界用末端语义:光标口径的延迟归属会跳过 mark.end 处的零内容
      // entry(显形虚拟定界符/codePad),把紧随其后的 `[/spoiler]` 字面
      // 一并框进装饰 —— 开定界符在框外、闭定界符在框内,不对称。
      final re = proj.renderEndForContent(r.end);
      if (rs >= re) continue;
      final boxes = p.getBoxesForSelection(
        TextSelection(baseOffset: rs, extentOffset: re),
      );
      for (final box in boxes) {
        final rect = RSuperellipse.fromLTRBR(
          box.left - 1,
          box.top,
          box.right + 1,
          box.bottom,
          FluxdoRenderShapes.current.radius(3),
        );
        canvas.drawRSuperellipse(rect, fill);
        if (dashed) {
          _drawDashedRRect(canvas, rect, border);
        } else {
          canvas.drawRSuperellipse(rect, border);
        }
      }
    }
  }

  /// 简易虚线圆角框:上下边画 dash(左右短边省略 —— 视觉足够)。
  void _drawDashedRRect(Canvas canvas, RSuperellipse rect, Paint paint) {
    const dash = 4.0;
    const gap = 3.0;
    for (final y in [rect.top + 0.5, rect.bottom - 0.5]) {
      var x = rect.left + 2;
      while (x < rect.right - 2) {
        final end = (x + dash).clamp(0, rect.right - 2).toDouble();
        canvas.drawLine(Offset(x, y), Offset(end, y), paint);
        x += dash + gap;
      }
    }
  }

  @override
  bool shouldRepaint(covariant _SpoilerDecorPainter oldDelegate) =>
      !listEquals(oldDelegate.ranges, ranges) ||
      oldDelegate.fillColor != fillColor ||
      oldDelegate.borderColor != borderColor ||
      oldDelegate.dashed != dashed;
}

/// 行内图片原子选中态描边：在单图渲染盒外绘清晰的 2px 主题主色圆角边框。
class _ImageAtomSelectionPainter extends CustomPainter {
  _ImageAtomSelectionPainter({
    required this.paragraphGetter,
    required this.projectionGetter,
    required this.imageOffset,
    required this.borderColor,
    required this.borderRadius,
  });

  final RenderParagraph? Function() paragraphGetter;
  final RenderTextProjection? Function() projectionGetter;
  final int imageOffset;
  final Color borderColor;
  final Radius borderRadius;

  @override
  void paint(Canvas canvas, Size size) {
    if (imageOffset < 0) return;
    final p = paragraphGetter();
    final proj = projectionGetter();
    if (p == null || proj == null || !p.attached || !p.hasSize) return;

    final rs = proj.renderOffsetForContent(imageOffset);
    final re = proj.renderOffsetForContent(imageOffset + 1);
    if (rs >= re) return;

    final boxes = p.getBoxesForSelection(
      TextSelection(baseOffset: rs, extentOffset: re),
      boxHeightStyle: ui.BoxHeightStyle.tight,
    );
    Rect? rect;
    for (final b in boxes) {
      final r = b.toRect();
      if (r.isEmpty) continue;
      rect = rect == null ? r : rect.expandToInclude(r);
    }
    if (rect == null || rect.width <= 2 || rect.height <= 2) return;

    final stroke = Paint()
      ..color = borderColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.0;
    canvas.drawRSuperellipse(
      RSuperellipse.fromRectAndRadius(rect.deflate(1.0), borderRadius),
      stroke,
    );
  }

  @override
  bool shouldRepaint(covariant _ImageAtomSelectionPainter oldDelegate) =>
      oldDelegate.imageOffset != imageOffset ||
      oldDelegate.borderColor != borderColor ||
      oldDelegate.borderRadius != borderRadius;
}

/// IR 激活态无序列表 `-` 基线对齐槽：复用与 [ListMarkerDot] 相同的基线与圆心度量，
/// 将 `-` 视觉中线精确对准静默态圆点圆心，消除光标进出列表项时的垂直跳动。
class _ListDashMarkerSlot extends SingleChildRenderObjectWidget {
  const _ListDashMarkerSlot({
    required this.referenceStyle,
    required super.child,
  });

  final TextStyle referenceStyle;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _ListDashMarkerSlotRender(referenceStyle);

  @override
  void updateRenderObject(
    BuildContext context,
    covariant _ListDashMarkerSlotRender renderObject,
  ) {
    renderObject.referenceStyle = referenceStyle;
  }
}

class _ListDashMarkerSlotRender extends RenderShiftedBox {
  _ListDashMarkerSlotRender(this._referenceStyle) : super(null);

  static const double _minSlotWidth = 6.0;

  TextStyle _referenceStyle;
  set referenceStyle(TextStyle value) {
    if (_referenceStyle == value) return;
    _referenceStyle = value;
    _refPainter?.dispose();
    _refPainter = null;
    markNeedsLayout();
  }

  TextPainter? _refPainter;
  final _lineMetrics = <ui.LineMetrics>[];

  TextPainter get _painter {
    final existing = _refPainter;
    if (existing != null) return existing;
    final painter = _refPainter = TextPainter(
      text: TextSpan(style: _referenceStyle, text: '1.'),
      textDirection: TextDirection.ltr,
    )..layout();
    _lineMetrics
      ..clear()
      ..addAll(painter.computeLineMetrics());
    return painter;
  }

  double get _dotCenterY {
    final p = _painter;
    final m = _lineMetrics.isNotEmpty ? _lineMetrics.first : null;
    if (m != null && m.descent.isFinite && m.unscaledAscent.isFinite) {
      return p.height - m.descent - m.unscaledAscent + m.unscaledAscent * 0.7;
    }
    return p.height / 2;
  }

  @override
  double computeDistanceToActualBaseline(TextBaseline baseline) =>
      _painter.computeDistanceToActualBaseline(baseline);

  @override
  Size computeDryLayout(BoxConstraints constraints) {
    final childSize = child?.getDryLayout(constraints.loosen()) ?? Size.zero;
    return constraints.constrain(
      Size(math.max(_minSlotWidth, childSize.width), _painter.height),
    );
  }

  @override
  void performLayout() {
    final p = _painter;
    final c = child;
    if (c == null) {
      size = constraints.constrain(Size(_minSlotWidth, p.height));
      return;
    }
    c.layout(constraints.loosen(), parentUsesSize: true);
    size = constraints.constrain(
      Size(math.max(_minSlotWidth, c.size.width), p.height),
    );
    final childParentData = c.parentData! as BoxParentData;
    childParentData.offset = Offset(
      (size.width - c.size.width) / 2,
      _dotCenterY - c.size.height * 0.52,
    );
  }

  @override
  void dispose() {
    _refPainter?.dispose();
    _refPainter = null;
    super.dispose();
  }
}

/// 裁剪编辑态段尾孤立 `\n` 继承上一行(图片/大字/大表情)造成的空尾行虚高。
///
/// 不改动 TextSpan 与选区投影，只在布局阶段将超出 `prevLineBottom + lineHeight`
/// 的纯空白尾部裁回标准单行高，同时借助 [RenderProxyBox] 的边界收紧命中区，
/// 配合 `SelectableTextBox.clipBoundsKey` 防止命中矩形与下方块重叠。
class _TrailingEmptyLineTrimBox extends SingleChildRenderObjectWidget {
  const _TrailingEmptyLineTrimBox({
    super.key,
    required this.enabled,
    required this.lineHeight,
    required super.child,
  });

  final bool enabled;
  final double lineHeight;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderTrailingEmptyLineTrimBox(enabled: enabled, lineHeight: lineHeight);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderTrailingEmptyLineTrimBox renderObject,
  ) {
    renderObject
      ..enabled = enabled
      ..lineHeight = lineHeight;
  }
}

class _RenderTrailingEmptyLineTrimBox extends RenderProxyBox {
  _RenderTrailingEmptyLineTrimBox({
    required bool enabled,
    required double lineHeight,
  }) : _enabled = enabled,
       _lineHeight = lineHeight;

  bool _enabled;
  set enabled(bool value) {
    if (_enabled == value) return;
    _enabled = value;
    markNeedsLayout();
  }

  double _lineHeight;
  set lineHeight(double value) {
    if (_lineHeight == value) return;
    _lineHeight = value;
    if (_enabled) markNeedsLayout();
  }

  bool _isTrimmed = false;
  final LayerHandle<ClipRectLayer> _clipRectLayer =
      LayerHandle<ClipRectLayer>();

  static RenderParagraph? _findParagraph(RenderObject? node) {
    if (node == null) return null;
    if (node is RenderParagraph) return node;
    RenderParagraph? found;
    node.visitChildren((child) {
      found ??= _findParagraph(child);
    });
    return found;
  }

  @override
  void performLayout() {
    _isTrimmed = false;
    final c = child;
    if (c == null) {
      size = constraints.smallest;
      return;
    }
    if (!_enabled) {
      c.layout(constraints, parentUsesSize: true);
      size = c.size;
      return;
    }
    c.layout(
      constraints.copyWith(maxHeight: double.infinity),
      parentUsesSize: true,
    );
    var height = c.size.height;
    final p = _findParagraph(c);
    if (p != null) {
      final plain = p.text.toPlainText(
        includeSemanticsLabels: false,
        includePlaceholders: true,
      );
      if (plain.isNotEmpty && plain.codeUnitAt(plain.length - 1) == 0x0A) {
        final boxes = p.getBoxesForSelection(
          TextSelection(
            baseOffset: plain.length - 1,
            extentOffset: plain.length,
          ),
          boxHeightStyle: ui.BoxHeightStyle.max,
        );
        if (boxes.isNotEmpty) {
          final prevBottom = boxes.last.bottom;
          if (height - prevBottom > _lineHeight + 1.0) {
            height = prevBottom + _lineHeight;
            _isTrimmed = true;
          }
        }
      }
    }
    size = constraints.constrain(Size(c.size.width, height));
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    final c = child;
    if (c == null) return;
    if (!_isTrimmed) {
      _clipRectLayer.layer = null;
      context.paintChild(c, offset);
      return;
    }
    _clipRectLayer.layer = context.pushClipRect(
      needsCompositing,
      offset,
      Offset.zero & size,
      (ctx, off) => ctx.paintChild(c, off),
      oldLayer: _clipRectLayer.layer,
    );
  }

  @override
  void dispose() {
    _clipRectLayer.layer = null;
    super.dispose();
  }
}
