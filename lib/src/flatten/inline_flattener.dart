/// 把 `List<InlineNode>` 压平成 Flutter 的 InlineSpan 树。
///
/// 阶段 1 范围:Text / Em / Strong / LineBreak / Link / InlineCode / Emoji /
/// Mention / Image 九种 + 嵌套样式合并。后续阶段会加更多 inline 节点。
///
/// 设计:
/// - 输出 InlineSpan 树而不是 widget list — 让一个段落的所有文字共享一个
///   RichText,文本布局/选区/换行才能正常工作。
/// - Em/Strong 用 TextStyle 合并(`merge`)而不是嵌套 WidgetSpan,
///   性能 + 选区表现更好。
/// - LineBreak 渲染为 `\n` 文本字符。
/// - LinkRun 产出带 TapGestureRecognizer 的 TextSpan,recognizer 是
///   stateful 资源,通过 [FlattenResult.recognizers] 暴露给调用方,
///   由 widget dispose 时统一 dispose。
/// - InlineCodeRun 输出 `[NBSP][monospace code][NBSP]`(粘性内边距,见
///   [_buildInlineCodeSpan]);灰底由 InlineCodeBackgroundPainter 下层自绘。
/// - EmojiRun 走 WidgetSpan(图片不是文字),由 [EmojiImageBuilder] 注入,
///   尺寸跟随父字号(only-emoji 32dp)。
///
/// 不处理 whitespace 折叠 — 阶段 1.1 输入是 Discourse cooked HTML,
/// 已经是规整 markdown 输出,标签间空白由 paragraph 边界自然分隔。
/// 阶段 1.2(加 inline_code)再视情况引入 fwfh 的 whitespace 折叠。

library;

import 'dart:math' show Random;
import 'dart:ui' as ui show FragmentShader, PlaceholderAlignment;

import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';

import '../config/typography_spec.dart';
import '../node/inline_node.dart';
import '../render/content_tap_target.dart';
import 'keycap.dart';
import 'paragraph_layout_data.dart';
import 'soft_break.dart';
import '../render/emoji_handler.dart';
import '../render/footnote_handler.dart';
import '../render/hashtag_icons.dart';
import '../render/image_handler.dart';
import '../render/link_handler.dart';
import '../render/local_date_handler.dart';
import '../render/math_handler.dart';
import '../render/mention_handler.dart';
import '../render/spoiler_effect.dart';
import '../selection/projection.dart';
import '../selection/projection_builder.dart';
import '../config/render_palette.dart';
import '../config/render_shapes.dart';
import '../config/render_style.dart';

/// 挂载上下文宿主:flatten 产物与当前挂载点(State)之间的活 context 桥。
///
/// recognizer 的 onTap 闭包经 [context] 取得仍挂载的 context，
/// 不捕获 flatten 时的 context。包含交互的产物由显示实例独占，
/// 同文多处显示必须各自 flatten，不能靠最近挂载的 context 分发点击。
class SpanMountContext {
  final List<BuildContext> _contexts = [];

  /// 最近挂载且仍在树上的 context;全部卸载时返回 null。
  BuildContext? get context {
    for (var i = _contexts.length - 1; i >= 0; i--) {
      final c = _contexts[i];
      if (c.mounted) return c;
      _contexts.removeAt(i); // 顺手清死引用
    }
    return null;
  }

  /// 挂载方(承载 span 树的 widget)在 build 时登记自己的 context。
  void attach(BuildContext context) {
    _contexts.remove(context);
    _contexts.add(context);
  }

  /// 挂载方 dispose 时注销(只摘自己,不影响其他挂载点)。
  void detach(BuildContext context) {
    _contexts.remove(context);
  }
}

/// 直绘「岛」:占位尺寸**不依赖 widget 布局即可确定**的 WidgetSpan 原子。
/// emoji 和附件图标的尺寸可从字号推导，这是它们
/// 能进直绘路径(CachedParagraphText)的根本前提 —— 图片/公式/chip 的
/// 占位尺寸都要先布局 widget 才知道,进不了。
class SpanIsland {
  const SpanIsland({
    required this.child,
    required this.width,
    required this.height,
    required this.alignment,
  });

  /// 与 RichText 路径同一实例(WidgetSpan.child:Padding + Builder +
  /// emojiBuilder),直绘岛直接挂它 —— 加载/动图/兜底行为零分歧。
  final Widget child;

  /// 占位尺寸(含 margin;= RichText 路径下该 child 的布局尺寸)。
  /// 注:emoji 加载失败的 `:name:` 胶囊可能宽于此值,RichText 会撑大
  /// 占位而直绘 tight 压缩 —— 异常兜底形态的可接受差异。
  final double width;
  final double height;

  final ui.PlaceholderAlignment alignment;
}

/// 压平结果 — InlineSpan 树 + 需要 dispose 的 recognizers + 选区映射表。
class FlattenResult {
  FlattenResult({
    required this.span,
    required this.recognizers,
    required this.projection,
    required this.mount,
    required this.islands,
  });

  final TextSpan span;

  /// 纯文本段落直接使用块的选取光标，悬停时可以跳过字形定位。
  late final bool hasInteractiveText = !span.visitChildren(
    (run) =>
        run is! TextSpan ||
        (run.recognizer == null &&
            run.mouseCursor == MouseCursor.defer &&
            run.onEnter == null &&
            run.onExit == null),
  );

  /// 只有纯文字排版可以跨挂载共享。内嵌组件可能捕获宿主 builder，
  /// 手势及悬停回调则依赖所在页面，均须由当前显示实例持有。
  /// 根据实际产物判断，嵌套样式里的交互也不能进入全局缓存。
  late final bool canShare =
      recognizers.isEmpty && !hasPlaceholders && _canShareSpan(span);

  static bool _canShareSpan(InlineSpan span) =>
      span is TextSpan &&
      span.recognizer == null &&
      span.mouseCursor == MouseCursor.defer &&
      span.onEnter == null &&
      span.onExit == null &&
      span.visitDirectChildren(_canShareSpan);

  /// 只复制排版值，不把当前实例的交互或组件带进全局布局缓存。
  /// null 表示有未知占位尺寸，必须使用 RichText 测量。
  late final ParagraphLayoutData? layoutData = ParagraphLayoutData.fromSpan(
    span,
    [
      for (final island in islands)
        island == null
            ? null
            : PlaceholderDimensions(
                size: Size(island.width, island.height),
                alignment: island.alignment,
              ),
    ],
  );

  /// 这次 flatten 创建的所有 GestureRecognizer,调用方必须在 widget
  /// dispose 时遍历 `recognizer.dispose()`。
  final List<GestureRecognizer> recognizers;

  /// 渲染偏移 ↔ 逻辑投影 映射表(自研选区复制/引用用)。
  /// 与 [span] 同源(同一份 inlines),渲染偏移坐标系一致。
  final RenderTextProjection projection;

  /// 挂载上下文桥:recognizer 点击时经它取活 context(不捕获 flatten 时
  /// 的 context)。承载 span 的 widget 须在 build 时 [SpanMountContext.attach]、
  /// dispose 时 detach;未挂载时点击 no-op。
  final SpanMountContext mount;

  /// span 树全部 PlaceholderSpan 的**按序**清单(顺序 = builder
  /// placeholderCount 序 = getBoxesForPlaceholders 序):emoji 记
  /// [SpanIsland],其他 WidgetSpan(图/chip/公式/spoiler/上下标等)记
  /// null。构建时一次性收集,分路判据零遍历成本。
  final List<SpanIsland?> islands;

  /// span 树里是否含 PlaceholderSpan。
  bool get hasPlaceholders => islands.isNotEmpty;

  /// 全部占位都是岛(emoji)→ 段落可进直绘(占位岛模式)。
  bool get allPlaceholdersAreIslands =>
      islands.isNotEmpty && !islands.contains(null);
}

/// 单次 flatten 的参数包:handlers/尺寸/上下文 + recognizer 累计列表。
/// 一次 flatten 一个实例,替代原先逐方法透传的 13 个位置参数。
class _FlattenPass {
  _FlattenPass({
    required this.handler,
    required this.emojiBuilder,
    required this.mentionHandler,
    required this.imageBuilder,
    required this.footnoteHandler,
    required this.localDateBuilder,
    required this.mathInlineBuilder,
    required this.onDownloadAttachment,
    required this.emojiBaseSize,
    required this.documentOrder,
    required this.baseFontFamily,
    required this.totalImagesInPost,
    required this.context,
    required this.typographyTheme,
    required this.mount,
  });

  final LinkActionHandler handler;
  final EmojiImageBuilder emojiBuilder;
  final MentionTapHandler mentionHandler;
  final ImageContentBuilder imageBuilder;
  final FootnoteTapHandler footnoteHandler;
  final LocalDateBuilder? localDateBuilder;
  final MathInlineBuilder? mathInlineBuilder;
  final AttachmentDownloadHandler? onDownloadAttachment;
  final double emojiBaseSize;
  final int documentOrder;
  int spoilerIndex = 0;
  final String? baseFontFamily;
  final int totalImagesInPost;

  /// flatten 期间同步读主题色 + 判定"是否创建 recognizer"用;
  /// **不进任何点击闭包**(那边走 [mount])。
  final BuildContext? context;
  final ThemeData? typographyTheme;
  late final renderStyle = typographyTheme == null
      ? FluxdoRenderStyle.standard
      : FluxdoRenderStyle.of(typographyTheme!);
  late final useHeadingWeightAxis =
      renderStyle.headingFontFamily != null &&
      baseFontFamily == renderStyle.headingFontFamily;

  /// 点击闭包经它现取挂载方活 context(见 [SpanMountContext])。
  final SpanMountContext mount;

  /// 本次 flatten 创建的 recognizer 累计表(随 FlattenResult 返回)。
  final List<GestureRecognizer> recognizers = [];

  /// WidgetSpan → 岛 登记表(_buildEmojiSpan 写入,_collectIslands 按
  /// 遍历序对齐输出;identity map,flatten 内一次性)。
  final Map<PlaceholderSpan, SpanIsland> islandBySpan = {};
}

class InlineFlattener {
  const InlineFlattener({
    this.canToggleChecklist = false,
    this.editFootnotes = false,
  });

  /// 在编辑器中，脚注由外层文本手势接管，避免和阅读弹窗争抢点击。
  final bool editFootnotes;

  /// 仅编辑器接管复选框点击，正文和预览保持只读。
  final bool canToggleChecklist;

  /// 把 inline 节点列表压平,根 span 用 baseStyle 作 fallback。
  ///
  /// [linkHandler]:点击链接时执行的回调(主项目注入)。null 时用
  /// [defaultLinkHandler](仅 debugPrint)。
  /// [emojiImageBuilder]:emoji 图片渲染 builder(主项目注入)。null 时用
  /// [defaultEmojiImageBuilder](Image.network 兜底)。
  /// [mentionTapHandler]:点击 mention chip 跳用户卡的回调(主项目注入)。
  /// null 时用 [defaultMentionTapHandler](仅 debugPrint)。
  /// [imageContentBuilder]:内容图片(非 emoji)渲染 builder。null 时用
  /// [defaultImageContentBuilder](Image.network 兜底)。
  /// [totalImagesInPost]:当前 post 内 ImageRun 总数,透传给 imageBuilder
  /// 用作 gallery viewer 的 totalCount(主项目 Hero / 大图浏览用)。
  /// [typographyTheme] 允许编辑器使用同一套排版色，同时保留自己的交互。
  /// [context]:仅两个用途 —— ① flatten 期间同步读主题色(link 主色 /
  /// 行内代码字色 / mention 主色,共 3 处,产物带色所以调用方缓存 key 须含
  /// ColorScheme);② 作"交互开关":null 时不创建 recognizer(纯 unit test
  /// 场景)。**点击回调不捕获它**——tap 时经 [FlattenResult.mount] 现取
  /// 挂载方登记的活 context；交互产物仍须由当前显示实例独占。
  FlattenResult flatten(
    List<InlineNode> inlines,
    TextStyle baseStyle, {
    LinkActionHandler? linkHandler,
    EmojiImageBuilder? emojiImageBuilder,
    MentionTapHandler? mentionTapHandler,
    ImageContentBuilder? imageContentBuilder,
    FootnoteTapHandler? footnoteTapHandler,
    LocalDateBuilder? localDateBuilder,
    MathInlineBuilder? mathInlineBuilder,
    AttachmentDownloadHandler? onDownloadAttachment,
    int totalImagesInPost = 0,
    int documentOrder = 0,
    BuildContext? context,
    ThemeData? typographyTheme,
  }) {
    final pass = _FlattenPass(
      handler: linkHandler ?? defaultLinkHandler,
      emojiBuilder: emojiImageBuilder ?? defaultEmojiImageBuilder,
      mentionHandler: mentionTapHandler ?? defaultMentionTapHandler,
      imageBuilder: imageContentBuilder ?? defaultImageContentBuilder,
      footnoteHandler: footnoteTapHandler ?? defaultFootnoteTapHandler,
      localDateBuilder: localDateBuilder,
      mathInlineBuilder: mathInlineBuilder,
      onDownloadAttachment: onDownloadAttachment,
      emojiBaseSize: baseStyle.fontSize ?? 14,
      documentOrder: documentOrder,
      baseFontFamily: baseStyle.fontFamily,
      totalImagesInPost: totalImagesInPost,
      context: context,
      typographyTheme: typographyTheme ?? (context == null ? null : Theme.of(context)),
      mount: SpanMountContext(),
    );
    final children = <InlineSpan>[
      for (final node in inlines)
        if (node is! HiddenSyntaxRun) _toSpan(node, pass),
    ];
    final rootSpan = TextSpan(
      style: pass.renderStyle.applyFontWeight(baseStyle),
      children: children,
    );
    return FlattenResult(
      span: rootSpan,
      recognizers: pass.recognizers,
      projection: buildInlineProjection(inlines),
      mount: pass.mount,
      // 按 span 树遍历序收集全部 PlaceholderSpan(顺序 = builder 的
      // placeholderCount 序):emoji 在 _buildEmojiSpan 已登记 SpanIsland,
      // 其余 WidgetSpan 登记 null(非岛,段落进不了直绘)。
      islands: _collectIslands(rootSpan, pass),
    );
  }

  /// 按遍历序对齐 placeholder ↔ 岛:_buildEmojiSpan 把 (WidgetSpan → 岛)
  /// 写进 pass.islandBySpan,这里 visitChildren(与 ParagraphBuilder 的
  /// build 同序)逐个查表输出;非 emoji 的 PlaceholderSpan 查不到 → null。
  static List<SpanIsland?> _collectIslands(TextSpan root, _FlattenPass pass) {
    final result = <SpanIsland?>[];
    root.visitChildren((s) {
      if (s is PlaceholderSpan) {
        result.add(pass.islandBySpan[s]);
      }
      return true;
    });
    return result;
  }

  List<InlineSpan> _build(
    List<InlineNode> nodes,
    _FlattenPass p, {
    GestureRecognizer? inheritedRecognizer,
    Color? inheritedColor,
    bool italicTrailFix = false,
  }) {
    final visible = [
      for (final n in nodes)
        if (n is! HiddenSyntaxRun) n,
    ];
    return [
      for (var i = 0; i < visible.length; i++)
        _toSpan(
          visible[i],
          p,
          inheritedRecognizer: inheritedRecognizer,
          inheritedColor: inheritedColor,
          italicTrailFix: italicTrailFix && i == visible.length - 1,
        ),
    ];
  }

  /// 合成斜体尾字校正量(em 倍数)。MiSans 等 CJK 字体无斜体字形,
  /// FontStyle.italic 走引擎合成斜切:字形墨迹向右倾出 advance(实测
  /// 尾字形墨迹超出 ~0.05em),与紧随的正体字形重叠。修法 = 排版学
  /// 「italic correction」:斜体 run 的最后一个字形加尾部 letterSpacing
  /// —— 不插字符(投影/选区坐标零影响),只在斜→正边界补出倾斜量。
  static const double _kItalicTrailFixEm = 0.08;

  /// 斜体 run 尾字校正:把 [text](软换行处理后)的最后一个 grapheme 拆
  /// 成独立子 span 加尾部 letterSpacing。文本内容零改动(render text 与
  /// projection 的一致性铁律不受扰),只是末字形 advance 变宽,把合成
  /// 斜切倾出的墨迹让出来。
  InlineSpan _italicTrailFixedSpan(
    String text,
    _FlattenPass p,
    GestureRecognizer? recognizer,
  ) {
    final sb = insertSoftBreaks(text);
    if (sb.isEmpty) {
      return TextSpan(text: sb, recognizer: recognizer);
    }
    final last = sb.characters.last;
    final head = sb.substring(0, sb.length - last.length);
    return TextSpan(children: [
      if (head.isNotEmpty) TextSpan(text: head, recognizer: recognizer),
      TextSpan(
        text: last,
        style: TextStyle(
          letterSpacing: p.emojiBaseSize * _kItalicTrailFixEm,
        ),
        recognizer: recognizer,
      ),
    ]);
  }

  InlineSpan _toSpan(
    InlineNode node,
    _FlattenPass p, {
    GestureRecognizer? inheritedRecognizer,
    Color? inheritedColor,
    bool italicTrailFix = false,
  }) {
    return switch (node) {
      // 必须排在 TextRun 之前(子类,switch 按序匹配)。IR 隐藏定界符绝不产出
      // 任何可见字符(正常路径已在 flatten/_build 跳过，此处仅作穷尽兜底)。
      HiddenSyntaxRun() => const TextSpan(),
      // 连接符本身宽度为零，正好点在两字之间时无法命中链接。
      KeycapPad(:final text) => TextSpan(
        text: text,
        style: node == kKeycapJoiner
            ? const TextStyle(letterSpacing: 0.5)
            : null,
        recognizer: inheritedRecognizer,
      ),
      // 淡色字面定界符:
      // 清 fontWeight/fontStyle(定界符本身不吃 mark 样式 —— `**` 不加粗、
      // `*` 不斜),颜色用 toInlines 传入的 delimiter color(主题 outline)。
      // 不 insertSoftBreaks:定界符是短字面量,注入 ZWSP 会让渲染长度
      // 与 projection entry 的 text.length 失配。
      EditingDelimiterRun(:final text, :final color) => TextSpan(
        text: text,
        style: p.renderStyle.applyFontWeight(
          TextStyle(
            color: color,
            fontWeight: FontWeight.normal,
            fontStyle: FontStyle.normal,
          ),
          useHeadingAxis: p.useHeadingWeightAxis,
        ),
        recognizer: inheritedRecognizer,
      ),
      TextRun(:final text) =>
        italicTrailFix
            ? _italicTrailFixedSpan(text, p, inheritedRecognizer)
            : TextSpan(
                text: insertSoftBreaks(text),
                recognizer: inheritedRecognizer,
              ),
      EmRun(:final children) => TextSpan(
        style: const TextStyle(fontStyle: FontStyle.italic),
        // 斜体 run 的最后一个文字字形吃尾字校正(见 _kItalicTrailFixEm)
        children: _build(
          children,
          p,
          inheritedRecognizer: inheritedRecognizer,
          inheritedColor: inheritedColor,
          italicTrailFix: true,
        ),
      ),
      StrongRun(:final children) => TextSpan(
        style: p.renderStyle.applyFontWeight(
          const TextStyle(fontWeight: FluxdoTypographySpec.emphasisWeight),
          useHeadingAxis: p.useHeadingWeightAxis,
        ),
        children: _build(
          children,
          p,
          inheritedRecognizer: inheritedRecognizer,
          inheritedColor: inheritedColor,
          italicTrailFix: italicTrailFix,
        ),
      ),
      StyledRun(:final kind, :final children) => _buildStyledSpan(
        kind,
        children,
        p,
        inheritedRecognizer: inheritedRecognizer,
        inheritedColor: inheritedColor,
      ),
      // 行内 CSS 着色:字色/背景色应用到 TextSpan(随文换行、可选区);color
      // 为 null 时不覆盖父级色(继承),background 为 null 时无底色。
      ColoredRun(:final color, :final background, :final children) => TextSpan(
        style: TextStyle(color: color, backgroundColor: background),
        children: _build(
          children,
          p,
          inheritedRecognizer: inheritedRecognizer,
          inheritedColor: color ?? inheritedColor,
          italicTrailFix: italicTrailFix,
        ),
      ),
      // 字号缩放(`[size=N]` → `font-size:N%`):用 fontSize 的**相对倍数**
      // 表达,对齐网页端 —— 0 倍即视觉隐藏,不夹上下限。
      SizedRun(:final scale, :final children) => TextSpan(
          // 基准取块的实际基础字号(emojiBaseSize 即 baseStyle.fontSize),
          // 比 DefaultTextStyle 准;嵌套 size 以块基准计算,属可接受边界。
          style: TextStyle(fontSize: p.emojiBaseSize * scale),
          children: _build(
            children,
            p,
            inheritedRecognizer: inheritedRecognizer,
            inheritedColor: inheritedColor,
            italicTrailFix: italicTrailFix,
          ),
        ),
      LineBreakRun() => TextSpan(
          text: '\n',
          recognizer: inheritedRecognizer,
        ),
      LinkRun(
        :final href,
        :final children,
        :final isAttachment,
        :final filename,
        :final hashtagRef,
        :final hashtagIcon,
      ) =>
        hashtagRef == null
            ? _buildLinkSpan(
                href,
                children,
                p,
                isAttachment: isAttachment,
                filename: filename,
              )
            // hashtag → 图标+名称药丸(对齐网页端);ref/label 一并交给
            // 宿主的点击回调,标签真名靠 ref 才推得出来。
            : _buildHashtagSpan(
                href,
                children,
                p,
                iconName: hashtagIcon,
                ref: hashtagRef,
              ),
      InlineCodeRun(:final text) => _buildInlineCodeSpan(
        text,
        p,
        inheritedColor: inheritedColor,
        inheritedRecognizer: inheritedRecognizer,
      ),
      EmojiRun() => _buildEmojiSpan(
        node,
        p,
        inheritedRecognizer: inheritedRecognizer,
      ),
      MentionRun() =>
        node.statusEmoji == null
            ? _buildMentionTextSpan(node, p)
            : _buildMentionSpan(node, p),
      ImageRun() => _buildImageSpan(
        node,
        p,
        inheritedRecognizer: inheritedRecognizer,
      ),
      SpoilerRun(:final children) => _buildSpoilerSpan(
        children,
        p,
        inheritedColor,
      ),
      FootnoteRefRun() => _buildFootnoteRefSpan(
        node,
        p.footnoteHandler,
        p.emojiBaseSize,
      ),
      ChecklistRun() => _buildChecklistSpan(node, p),
      LocalDateRun() => _buildLocalDateSpan(
        node,
        p.localDateBuilder,
        p.emojiBaseSize,
      ),
      ClickCountRun() => _buildClickCountSpan(node),
      MathInlineRun() => _buildMathInlineSpan(node, p.mathInlineBuilder),
    };
  }

  WidgetSpan _buildChecklistSpan(ChecklistRun node, _FlattenPass p) {
    final icon = Semantics(
      checked: node.checked,
      child: Icon(
        node.checked
            ? Icons.check_box_rounded
            : Icons.check_box_outline_blank_rounded,
        size: p.emojiBaseSize * 1.2,
        color: node.checked && !node.permanent
            ? p.typographyTheme?.colorScheme.primary
            : p.typographyTheme?.colorScheme.onSurfaceVariant,
      ),
    );
    return WidgetSpan(
      alignment: PlaceholderAlignment.middle,
      child: canToggleChecklist && !node.permanent
          ? MouseRegion(cursor: SystemMouseCursors.click, child: icon)
          : icon,
    );
  }

  /// hashtag 药丸:图标 + 名称,外面包一层圆角底(对齐网页端 cooked 的
  /// `a.hashtag-cooked` 视觉)。图标名由宿主注入的 [hashtagIconResolver]
  /// 解析(子包不依赖具体图标库),认不出来按分类/标签兜底。
  WidgetSpan _buildHashtagSpan(
    String href,
    List<InlineNode> children,
    _FlattenPass p, {
    String? iconName,
    String? ref,
  }) {
    final label = _hashtagLabel(children);
    final isTag = RegExp(r'/tags?/').hasMatch(href);
    final resolver = hashtagIconResolver;
    final handler = p.handler;
    final fontSize = p.emojiBaseSize * 0.93;
    // context == null 是本 flattener 的「交互开关」(见 flatten 文档):
    // 编辑态和纯 unit test 都不传,此时不能挂手势 —— 药丸吃掉点击会让
    // 编辑器落不了光标(同图片原子 AbsorbPointer 的原则)。
    final interactive = p.context != null;
    return WidgetSpan(
      alignment: PlaceholderAlignment.baseline,
      baseline: TextBaseline.alphabetic,
      child: Builder(
        builder: (ctx) {
          final scheme = Theme.of(ctx).colorScheme;
          // 图标解析放在 build 里:宿主要拿 context 去查分类表(cooked 给
          // 的默认图标是个色块,分类自己配的图标才是想要的那个)。
          final icon = resolver?.call(ctx, iconName, href);
          return ContentTapTarget(
            behavior: HitTestBehavior.opaque,
            onTap: interactive
                ? () {
                    if (hashtagTapHandler?.call(ctx, href, ref, label) == true) {
                      return;
                    }
                    handler(ctx, href);
                  }
                : null,
            child: Container(
              // 底色包住文字和内边距，相邻两行的空隙由正文行高决定。
              padding: EdgeInsets.symmetric(
                horizontal: fontSize * 0.34,
                vertical: fontSize * 0.2,
              ),
              decoration: ShapeDecoration(
                color: scheme.surfaceContainerHigh,
                shape: RoundedSuperellipseBorder(
                  borderRadius: FluxdoRenderShapes.current.borderRadius(6),
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  // 行内基线跟随名称，避免不同图标字体影响文字对齐。
                  IgnoreBaseline(
                    child: Icon(
                      icon ??
                          (isTag ? Icons.sell_outlined : Icons.folder_outlined),
                      size: fontSize * 0.93,
                      applyTextScaling: false,
                      color: scheme.primary,
                    ),
                  ),
                  const SizedBox(width: 3),
                  Text(
                    label,
                    // WidgetSpan 已按正文字号缩放整枚标签。
                    textScaler: TextScaler.noScaling,
                    style: TextStyle(
                      color: scheme.primary,
                      fontSize: fontSize,
                      height: 1.0,
                    ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  /// 图标已标明类型，显示名称时只去掉开头的井号，保留 C# 等名称里的井号。
  String _hashtagLabel(List<InlineNode> children) {
    final buf = StringBuffer();
    void walk(List<InlineNode> nodes) {
      for (final n in nodes) {
        switch (n) {
          case HiddenSyntaxRun():
            break;
          case TextRun(:final text):
            buf.write(text);
          case InlineCodeRun(:final text):
            buf.write(text);
          case EmRun(:final children):
            walk(children);
          case StrongRun(:final children):
            walk(children);
          case StyledRun(:final children):
            walk(children);
          case ColoredRun(:final children):
            walk(children);
          case SizedRun(:final children):
            walk(children);
          case LinkRun(:final children):
            walk(children);
          default:
            break;
        }
      }
    }

    walk(children);
    final text = buf.toString().trim();
    return text.startsWith('#') ? text.substring(1) : text;
  }

  TextSpan _buildLinkSpan(
    String href,
    List<InlineNode> children,
    _FlattenPass p, {
    bool isAttachment = false,
    String filename = '',
  }) {
    final ctx = p.context;
    final mount = p.mount;
    final handler = p.handler;
    final onDownloadAttachment = p.onDownloadAttachment;
    // 附件:优先走主项目注入的附件下载回调(带 filename);未注入则降级到
    // 普通 link handler(主项目 launchContentLink 内部按 /uploads/ 路径仍能
    // 识别附件并下载/外开)。普通链接:走 link handler。
    //
    // onTap 闭包只捕获 mount(不捕获 flatten 时的 ctx):点击时现取挂载方
    // 登记的活 context;未挂载时 no-op。交互产物不跨挂载共享。
    final recognizer = ctx == null
        ? null
        : (TapGestureRecognizer(allowedButtonsFilter: (buttons) {
            if (buttons == kPrimaryButton) return true;
            final live = mount.context;
            if (isAttachment || live == null) return false;
            final scope = AlternateLinkScope.read(live);
            return buttons == kTertiaryButton && scope != null ||
                buttons == kSecondaryButton && scope?.onMenu != null;
          })
          ..onTap = () {
            final live = mount.context;
            if (live == null) return;
            if (isAttachment && onDownloadAttachment != null) {
              onDownloadAttachment(live, href, filename);
            } else {
              handler(live, href);
            }
          });
    if (recognizer != null) {
      if (!isAttachment) {
        recognizer.onTertiaryTapUp = (_) {
          final live = mount.context;
          if (live != null) AlternateLinkScope.read(live)?.onOpen(live, href);
        };
        recognizer.onSecondaryTapUp = (details) {
          final live = mount.context;
          if (live != null) {
            AlternateLinkScope.read(live)?.onMenu?.call(
              live, href, details.globalPosition,
            );
          }
        };
      }
      p.recognizers.add(recognizer);
    }

    // 样式对齐 legacy(DiscourseHtmlContentWidget customStylesBuilder):
    //   `{color: theme.colorScheme.primary, text-decoration: none}`
    // 没有下划线,只用主题主色区分。
    final linkColor = p.typographyTheme?.colorScheme.primary;

    // Flutter `TextSpan.recognizer` 不会从父 span 传播到 child:
    // hit test 只对 span 本身的 `text` 字段生效。所以 link 子树里的
    // 所有叶子 span(TextRun / InlineCodeRun / LineBreakRun)都得把
    // 同一个 recognizer 挂上,才能在任意位置 tap 都触发 onTap。
    final linkChildren = _build(
      children,
      p,
      inheritedRecognizer: recognizer,
      inheritedColor: linkColor,
    );

    // 附件:在文件名前加一个下载图标(WidgetSpan)。图标本体用
    // 图标自行处理点击(WidgetSpan 不吃 TextSpan.recognizer):
    // 优先 onDownloadAttachment,否则降级 handler。图标用自己的活
    // iconCtx(Theme/onTap 都不依赖 flatten context)。
    //
    // **字形**:save_alt = 实心箭头落托盘,与网页端 Discourse 的 FA
    // download 图标同形;墨迹在字盒内对称居中(64..448/512),比
    // download_rounded(箭头+悬空横线,墨迹偏上)对齐观感稳得多。
    //
    // **垂直对齐**:middle 锚的是字体 ascent/descent 中线,在拉丁行里
    // 比文字视觉中心(x-height 中点)高(诊断同 _buildEmojiSpan 注释);
    // 附件文件名几乎恒为拉丁字符 → 下移 0.1em 补偿(截图逐像素实测
    // 校准)。Transform 只动 paint 不动占位盒,不影响行高。
    //
    // **岛登记**:占位尺寸确定(0.95em 方盒 + 右 2px padding,尺寸口径
    // 同 emoji 的 emojiBaseSize,不依赖 widget 布局)→ 登记 SpanIsland,
    // 附件段落可进直绘缓存路径(此前因这个 WidgetSpan 被踢回 RichText)。
    if (isAttachment) {
      final interactive = ctx != null;
      final iconSize = p.emojiBaseSize * 0.95;
      final child = Padding(
        padding: const EdgeInsets.only(right: 2),
        child: Transform.translate(
          offset: Offset(0, p.emojiBaseSize * 0.1),
          child: Builder(
            builder: (iconCtx) {
              final icon = Icon(
                Icons.save_alt,
                size: iconSize,
                color: Theme.of(iconCtx).colorScheme.primary,
              );
              if (!interactive) return icon;
              return ContentTapTarget(
                behavior: HitTestBehavior.opaque,
                onTap: () {
                  if (onDownloadAttachment != null) {
                    onDownloadAttachment(iconCtx, href, filename);
                  } else {
                    handler(iconCtx, href);
                  }
                },
                child: icon,
              );
            },
          ),
        ),
      );
      final iconSpan = WidgetSpan(
        alignment: PlaceholderAlignment.middle,
        child: child,
      );
      p.islandBySpan[iconSpan] = SpanIsland(
        child: child,
        width: iconSize + 2,
        height: iconSize,
        alignment: ui.PlaceholderAlignment.middle,
      );
      return TextSpan(
        style: TextStyle(color: linkColor),
        children: [iconSpan, ...linkChildren],
      );
    }

    return TextSpan(
      style: TextStyle(color: linkColor),
      // 父 span 没有 text,recognizer 设了也不响应;但 children 里的
      // 叶子会带同一个 recognizer
      children: linkChildren,
    );
  }

  /// 行内样式标签渲染。
  /// - TextSpan 类(underline/lineThrough/small/big/mark/monospace/kbd):随文换行、
  ///   可选区,用 `TextStyle` 合并。
  /// - WidgetSpan 类(superscript/subscript):小字号 + `Transform` 垂直偏移,
  ///   占 1 ￼(projection 原子,见 projection_builder)。
  ///
  /// 字号倍率基于段落基准字号 [emojiBaseSize](= baseStyle.fontSize)取绝对值,
  /// 同 inline code 的处理(嵌套多层 small 罕见,够用)。
  InlineSpan _buildStyledSpan(
    InlineStyleKind kind,
    List<InlineNode> children,
    _FlattenPass p, {
    GestureRecognizer? inheritedRecognizer,
    Color? inheritedColor,
  }) {
    final emojiBaseSize = p.emojiBaseSize;
    List<InlineSpan> buildChildren([List<InlineNode>? content]) => _build(
      content ?? children,
      p,
      inheritedRecognizer: inheritedRecognizer,
      inheritedColor: inheritedColor,
    );

    // 按键保留原来的文字和手势，底色与边框按排版后的区间绘制。
    if (kind == InlineStyleKind.kbd) {
      final content = keycapInlines(children);
      return TextSpan(
        style: content == null
            ? null
            : TextStyle(fontSize: emojiBaseSize * 0.875),
        children: buildChildren(content),
      );
    }

    // 上/下标:小字号 + 垂直偏移(WidgetSpan)。对齐 fwfh:0.833x + super/sub。
    if (kind == InlineStyleKind.superscript ||
        kind == InlineStyleKind.subscript) {
      final isSup = kind == InlineStyleKind.superscript;
      final dy = isSup ? -emojiBaseSize * 0.33 : emojiBaseSize * 0.16;
      return WidgetSpan(
        alignment: PlaceholderAlignment.middle,
        child: Transform.translate(
          offset: Offset(0, dy),
          child: Text.rich(TextSpan(
            style: TextStyle(fontSize: emojiBaseSize * 0.833),
            children: buildChildren(),
          )),
        ),
      );
    }

    // TextSpan 类:按 kind 出样式。
    final style = switch (kind) {
      InlineStyleKind.underline =>
        const TextStyle(decoration: TextDecoration.underline),
      InlineStyleKind.lineThrough =>
        const TextStyle(decoration: TextDecoration.lineThrough),
      InlineStyleKind.small => TextStyle(fontSize: emojiBaseSize * 0.833),
      InlineStyleKind.big => TextStyle(fontSize: emojiBaseSize * 1.2),
      InlineStyleKind.mark => TextStyle(
        backgroundColor: p.typographyTheme?.brightness == Brightness.dark
            ? const Color(0x40FACC15)
            : const Color(0x55FACC15),
      ),
      InlineStyleKind.monospace => const TextStyle(
          fontFamily: 'FiraCode',
          fontFamilyFallback: ['monospace', 'Menlo', 'Courier'],
        ),
      // 按键和上下标已在上面处理。
      InlineStyleKind.kbd ||
      InlineStyleKind.superscript ||
      InlineStyleKind.subscript =>
        const TextStyle(),
    };
    return TextSpan(style: style, children: buildChildren());
  }


  /// 行内代码渲染:NBSP 粘性内边距 + monospace 小字 TextSpan。
  ///
  /// 结构 = `[NBSP][code 文本][NBSP]`(对齐 legacy 预处理
  /// ` <code>…</code> `):NBSP 用**父级普通字体**渲染(宽度可控)、
  /// 不可换行(和 code 粘死不孤行),给 [InlineCodeBackgroundPainter] 的水平
  /// padding(3.5px)留出空白 —— 没有它,code 紧贴相邻文字时灰底会画到文字
  /// 底下(真机溢出问题的根因)。painter 的灰底区间只含 code 文本本身
  /// (projection 里 NBSP 是独立 codePad 条目,不进 inlineCode 区间)。
  ///
  /// **一致性**:projection_builder 对 InlineCodeRun 同步产出
  /// codePad(1) + inlineCode(n) + codePad(1),两侧偏移模型必须一致;
  /// codePad 逻辑投影为空串,复制/引用文本不含 NBSP。
  ///
  /// 颜色策略:**派生自 ColorScheme**,跟主题统一(legacy 用了固定 hex,
  /// 我们在子包内主动升级 — 任何品牌色 / 自定义 seed 都自动适配):
  /// - 字色 ← `colorScheme.onSurfaceVariant`(中性次要文本)
  /// - 底色 ← `colorScheme.surfaceContainerHighest`(M3 灰底容器),由
  ///   [InlineCodeBackgroundPainter] 在文字**下层**自绘:圆角 + 跨行 RRect 合并 +
  ///   行内 padding(对齐 legacy InlineCodePainter)。这里只出字色/字号,**不**用
  ///   `TextStyle.background`(那只能画直角、跨行裂块、无圆角)。
  ///
  /// 等宽代码字号取所在块字号的 0.88 倍。
  TextSpan _buildInlineCodeSpan(
    String text,
    _FlattenPass p, {
    GestureRecognizer? inheritedRecognizer,
    Color? inheritedColor,
  }) {
    final fgColor =
        inheritedColor ?? p.typographyTheme?.colorScheme.onSurfaceVariant;
    return TextSpan(
      // recognizer 不从父 span 传播,pad 与 code 叶子都得挂(link 内可点)。
      children: [
        TextSpan(text: kInlineCodePadChar, recognizer: inheritedRecognizer),
        TextSpan(
          text: insertSoftBreaks(text),
          recognizer: inheritedRecognizer,
          style: TextStyle(
            fontFamily: 'FiraCode',
            fontFamilyFallback: const ['monospace', 'Menlo', 'Courier'],
            fontSize: p.emojiBaseSize * 0.88,
            color: fgColor,
          ),
        ),
        TextSpan(text: kInlineCodePadChar, recognizer: inheritedRecognizer),
      ],
    );
  }

  /// Emoji 渲染:WidgetSpan 嵌入图片,尺寸跟随父字号(only-emoji 32dp)。
  ///
  /// 对齐 Discourse CSS:
  /// - `img.emoji`:`width: 1em; height: 1em; vertical-align: middle`
  /// - `img.emoji.only-emoji`:`width: 32px; height: 32px`
  ///
  /// 子包不加载图片,实际渲染由 [EmojiImageBuilder] 注入;**约定 builder
  /// 自行用 size 约束尺寸**,这里不外包 SizedBox(否则 fallback 文本
  /// 会被裁剪)。
  ///
  /// **垂直对齐**:用 [PlaceholderAlignment.middle] 让 widget 中点对齐
  /// 字号高度的中线 + 减半行 leading 微调。
  ///
  /// 之前用 baseline + alphabetic 在含中文行里会偏低(中文 visual baseline
  /// 比 alphabetic 高);middle 在纯拉丁行里会偏高(拉丁 x-height 在
  /// 行中线下方)。两者都不完美,中文场景 middle 视觉接受度更高
  /// (Discourse 也是 vertical-align: middle)。
  ///
  /// 选区注意:WidgetSpan 默认不参与选区文本,实际选区文本由 SelectionArea
  /// 自处理(阶段 5 自研选区时通过 EmojiRun.name 提供 ":heart:" 作选区文本)。
  ///
  /// 链接中的 emoji 由占位组件承接链接的点击回调和光标。
  WidgetSpan _buildEmojiSpan(
    EmojiRun emoji,
    _FlattenPass p, {
    GestureRecognizer? inheritedRecognizer,
  }) {
    final emojiBaseSize = p.emojiBaseSize;
    final size = emoji.isOnlyEmoji ? 32.0 : emojiBaseSize;
    // legacy 对齐:普通 emoji 左右各 2px;only-emoji 左右 1px + 上下 0.5em
    final margin = emoji.isOnlyEmoji
        ? EdgeInsets.symmetric(horizontal: 1.0, vertical: emojiBaseSize * 0.5)
        : const EdgeInsets.symmetric(horizontal: 2.0);
    // 选区文本由自研选区的映射表(buildInlineProjection)统一投影成 `:name:`,
    // 不在此处用 SelectableAdapter(那是已废弃的 SelectionArea 方案)。
    // builder 用挂载处的活 Builder ctx，组件由当前显示实例独占。
    Widget child = Padding(
      padding: margin,
      child: Builder(
        builder: (ctx) {
          return p.emojiBuilder(ctx, emoji, size);
        },
      ),
    );
    if (inheritedRecognizer is TapGestureRecognizer) {
      child = ContentTapTarget(
        onTap: inheritedRecognizer.onTap,
        behavior: HitTestBehavior.opaque,
        child: child,
      );
    }
    final span = WidgetSpan(
      alignment: PlaceholderAlignment.middle,
      child: child,
    );
    // 岛登记:emoji 的占位尺寸不依赖 widget 布局(size + margin 均为
    // 确定值)—— 直绘路径据此 addPlaceholder,与 RichText 布局同构
    // (emojiBuilder 契约:自行用 size 约束尺寸)。
    p.islandBySpan[span] = SpanIsland(
      child: child,
      width: size + margin.horizontal,
      height: size + margin.vertical,
      alignment: ui.PlaceholderAlignment.middle,
    );
    return span;
  }

  /// Mention 渲染:chip 样式(灰底圆角 + primary 字 + 0.82em),
  /// 可选状态 emoji 跟在用户名右侧。点击跳用户卡(MentionTapHandler 注入)。
  ///
  /// 样式对齐 legacy `mention_builder.dart::buildMention`:
  ///   font-size: baseStyle.fontSize * 0.82
  ///   padding: horizontal 6, vertical 1
  ///   border-radius: 10
  ///   color: theme.colorScheme.primary
  ///   background: ColorScheme.surfaceContainerHigh(派生升级,legacy 是 hex)
  ///   status emoji: 字号 * 1.2 跟在用户名右
  ///
  /// 用 WidgetSpan 而非 TextSpan 因为是个有内部 padding/border 的整体
  /// chip,不参与文字 baseline 对齐(legacy 同样走 InlineCustomWidget)。
  /// 无状态 emoji 的 mention:纯 TextSpan 路径(行内代码三件套同款)。
  ///
  /// WidgetSpan 版([_buildMentionSpan])每个 mention 是 5 层子树
  /// (Builder→GestureDetector→Container→Row→Text)+ RenderParagraph
  /// 占位布局,@密集帖一帖几十上百节点只为 mention。本路径降为
  /// NBSP 粘性内边距 + `@username` 文本 span:药丸底色由
  /// InlineCodeBackgroundPainter 按 mentionText 投影区间自绘,点击走
  /// recognizer(链接同款,经 [FlattenResult.recognizers] 释放)。
  /// 带状态 emoji 的 mention 需嵌图,保留 WidgetSpan 路径。
  TextSpan _buildMentionTextSpan(MentionRun mention, _FlattenPass p) {
    final ctx = p.context;
    final mount = p.mount;
    final mentionHandler = p.mentionHandler;
    final scheme = ctx == null ? null : Theme.of(ctx).colorScheme;
    // onTap 只捕获 mount,点击时现取活 context(链接同款,不悬空)。
    final recognizer = ctx == null
        ? null
        : (TapGestureRecognizer()
          ..onTapDown = (d) {
            lastInlineTapGlobalPosition = d.globalPosition;
          }
          ..onTap = () {
            final live = mount.context;
            if (live == null) return;
            mentionHandler(live, mention.username, mention.href);
          });
    if (recognizer != null) p.recognizers.add(recognizer);
    return TextSpan(
      // recognizer 不从父 span 传播,pad 与文本叶子都得挂(整个药丸可点)
      children: [
        TextSpan(text: kInlineCodePadChar, recognizer: recognizer),
        TextSpan(
          text: '@${mention.username}',
          recognizer: recognizer,
          style: TextStyle(
            color: scheme?.primary,
            // 与 WidgetSpan 版一致:小一号(0.82em)
            fontSize: p.emojiBaseSize * 0.82,
          ),
        ),
        TextSpan(text: kInlineCodePadChar, recognizer: recognizer),
      ],
    );
  }

  WidgetSpan _buildMentionSpan(MentionRun mention, _FlattenPass p) {
    final emojiBuilder = p.emojiBuilder;
    final mentionHandler = p.mentionHandler;
    final emojiBaseSize = p.emojiBaseSize;
    return WidgetSpan(
      alignment: PlaceholderAlignment.middle,
      child: Builder(
        builder: (ctx) {
          // 全部用挂载处活 ctx:Theme 随挂载点、onTap 不悬空,产物可跨挂载复用。
          final scheme = Theme.of(ctx).colorScheme;
          final fontSize = emojiBaseSize * 0.82;
          final statusEmojiSize = fontSize * 1.2;
          // chip 高度锁定 = 正文行高(主项目正文统一 height:1.5),让 chip
          // 填满整行、不矮浮也不撑高;小一号文字在内部垂直居中。
          final lineHeight = emojiBaseSize * 1.5;
          return ContentTapTarget(
            // 与 TextSpan 版同源:全局坐标给宿主锚浮层。漏掉的话点带
            // 状态 emoji 的 mention 会读到上一次点击的陈旧坐标。
            onTapDown: (d) {
              lastInlineTapGlobalPosition = d.globalPosition;
            },
            onTap: () => mentionHandler(
              ctx,
              mention.username,
              mention.href,
            ),
            child: Container(
              height: lineHeight,
              padding: const EdgeInsets.symmetric(horizontal: 6),
              decoration: ShapeDecoration(color: scheme.surfaceContainerHigh,shape: RoundedSuperellipseBorder(borderRadius: FluxdoRenderShapes.current.borderRadius(10), ),),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Text(
                    '@${mention.username}',
                    style: TextStyle(
                      color: scheme.primary,
                      fontSize: fontSize,
                      height: 1.0,
                    ),
                  ),
                  if (mention.statusEmoji != null) ...[
                    const SizedBox(width: 2),
                    emojiBuilder(
                      ctx,
                      mention.statusEmoji!,
                      statusEmojiSize,
                    ),
                  ],
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  /// 内容图片渲染:WidgetSpan 嵌入图片,大小完全由 builder 决定。
  ///
  /// 跟 EmojiRun 不同:emoji 是 1em / 32dp 固定尺寸,这里不限制 ——
  /// `<img width=600 height=400>` 应该撑满 600x400,但段宽不够时
  /// builder 自己处理(主项目通常用 BoxFit.contain + 外层 Stack 截宽)。
  ///
  /// 对齐 [PlaceholderAlignment.middle](跟 emoji 一致,避免基线偏移)。
  ///
  /// [totalImagesInPost] 透传给 builder,主项目用它构造 gallery viewer 的
  /// totalCount(配合 [ImageRun.indexInPost] 算 Hero tag + currentIndex)。
  WidgetSpan _buildImageSpan(
    ImageRun image,
    _FlattenPass p, {
    GestureRecognizer? inheritedRecognizer,
  }) {
    // lightbox 图(典型形态:Discourse cooked 上传图)单独成行,
    // 加上下小 margin 区隔相邻图片 / 文字。普通 inline <img> 不加。
    // builder 用挂载处活 ctx(编辑器路径一直如此),产物可跨挂载复用。
    final isLightbox = image.lightboxUrl != null;
    final imageBuilder = p.imageBuilder;
    final totalImagesInPost = p.totalImagesInPost;
    Widget child = MouseRegion(
      cursor: SystemMouseCursors.basic,
      hitTestBehavior: HitTestBehavior.deferToChild,
      child: Builder(
        builder: (ctx) => imageBuilder(ctx, image, totalImagesInPost),
      ),
    );
    // 链接内图片(`<a href><img></a>`):WidgetSpan 不吃 TextSpan 的
    // recognizer,链接点击经 ImageLinkScope 递给图片 widget 自行处理。
    // inheritedRecognizer 只来自 _buildLinkSpan(编辑态 context 为 null
    // 时不创建,自然不挂)。
    var linkTap = inheritedRecognizer is TapGestureRecognizer
        ? inheritedRecognizer.onTap
        : null;
    final href = image.linkHref;
    if (linkTap == null && p.context != null && href != null && href.isNotEmpty) {
      // figure / picture 拆壳后没有 LinkRun，仍经当前挂载点调用链接处理器。
      final mount = p.mount;
      final handler = p.handler;
      linkTap = () {
        final context = mount.context;
        if (context != null) handler(context, href);
      };
    }
    if (linkTap != null) {
      child = ImageLinkScope(onTap: linkTap, child: child);
    }
    return WidgetSpan(
      // bottom(≈ CSS img 默认 vertical-align:baseline):图底边贴文字
      // 底部。middle 会让大图行的文字挂在图片垂直中点(浏览器/官方
      // composer 里文字都在图底部)—— 行内大图进编辑器后这个偏差被
      // 放大成明显 bug;小图两种对齐只差几 px。
      alignment: PlaceholderAlignment.bottom,
      child: isLightbox
          ? Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: child,
            )
          : child,
    );
  }

  /// 行内 spoiler 渲染:WidgetSpan + _SpoilerInlineWidget。
  ///
  /// 未揭示时显示同色色块(看起来一片黑/灰),点击展开后内部子节点
  /// 走 InlineFlattener 重新 flatten 渲染。
  ///
  /// 注意:flatten 期间无法用 const InlineFlattener() 套子节点(因为
  /// 需要透传 handlers),所以 spoiler 子树用 Text.rich + _build 再展平,
  /// recognizer 仍累计到外层 recognizers 列表里(由 InlineSpanText 统一
  /// dispose)。
  WidgetSpan _buildSpoilerSpan(
    List<InlineNode> children,
    _FlattenPass p,
    Color? inheritedColor,
  ) {
    // 子节点提前 flatten 成 InlineSpan list,避免 _SpoilerInlineWidget
    // 内部还要依赖 InlineFlattener
    // 同一段中相同文案的剧透也要独立，嵌套时按源码先后分配序号。
    final nodeId = (p.documentOrder, p.spoilerIndex++);
    final spans = _build(children, p, inheritedColor: inheritedColor);
    return WidgetSpan(
      alignment: PlaceholderAlignment.middle,
      child: _SpoilerInlineWidget(nodeId: nodeId, spans: spans),
    );
  }

  /// 脚注引用渲染:`[N]` 蓝色上标 + 点击调主项目 [footnoteTapHandler]
  /// 弹 popover(子包不依赖 popover 包)。
  ///
  /// 脚注编号只保留横向留白，在行内上移绘制。
  WidgetSpan _buildFootnoteRefSpan(
    FootnoteRefRun node,
    FootnoteTapHandler footnoteHandler,
    double baseSize,
  ) {
    return WidgetSpan(
      alignment: PlaceholderAlignment.middle,
      child: _FootnoteRefWidget(
        node: node,
        handler: editFootnotes ? null : footnoteHandler,
        fontSize: baseSize * 0.75,
      ),
    );
  }
}

/// 行内脚注引用 widget。
class _FootnoteRefWidget extends StatelessWidget {
  const _FootnoteRefWidget({
    required this.node,
    required this.handler,
    required this.fontSize,
  });
  final FootnoteRefRun node;
  final FootnoteTapHandler? handler;
  final double fontSize;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final label = Padding(
        padding: const EdgeInsets.symmetric(horizontal: 2),
        child: Transform.translate(
          offset: const Offset(0, -3),
          child: Text(
            '[${node.number}]',
            style: FluxdoRenderStyle.of(Theme.of(context)).applyFontWeight(
              TextStyle(
                color: scheme.primary,
                fontSize: fontSize,
                fontWeight: FluxdoTypographySpec.emphasisWeight,
                height: 1,
              ),
            ),
          ),
        ),
      );
    final onTap = handler;
    if (onTap == null) {
      return MouseRegion(cursor: SystemMouseCursors.click, child: label);
    }
    return ContentTapTarget(
      onTap: () => onTap(context, node.fnId, node.contentHtml),
      behavior: HitTestBehavior.opaque,
      child: label,
    );
  }
}

/// 行内 spoiler 揭示交互 widget。
class _SpoilerInlineWidget extends StatefulWidget {
  const _SpoilerInlineWidget({required this.nodeId, required this.spans});
  final (int, int) nodeId;
  final List<InlineSpan> spans;

  @override
  State<_SpoilerInlineWidget> createState() => _SpoilerInlineWidgetState();
}

class _SpoilerInlineWidgetState extends State<_SpoilerInlineWidget>
    with SingleTickerProviderStateMixin, SpoilerTickerGate {
  final double _seed = Random().nextDouble() * 100;
  ui.FragmentShader? _shader;

  @override
  void initState() {
    super.initState();
    initSpoilerTicker(widget.nodeId);
    if (!spoilerRevealed) _initShader();
  }

  void _initShader() {
    if (SpoilerShader.program != null) {
      _shader = SpoilerShader.program!.fragmentShader();
      return;
    }
    SpoilerShader.ensureLoaded().then((_) {
      if (!mounted || SpoilerShader.program == null) return;
      setState(() => _shader = SpoilerShader.program!.fragmentShader());
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    syncSpoilerDeps();
  }

  /// 点击处坐标 —— 揭开涟漪的圆心(onTapDown 采集,onTap 时启动动画)。
  Offset _tapDownPosition = Offset.zero;

  void _onTap() =>
      revealSpoiler(_tapDownPosition, context.size ?? Size.zero);
  @override
  void dispose() {
    disposeSpoilerTicker();
    _shader?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final richText = Text.rich(TextSpan(children: widget.spans));
    if (spoilerRevealed) {
      // 揭示后**不再回遮**(二次点击隐藏已移除)—— 方便选中/复制文本。
      // 揭示态与遮蔽态**同尺寸**(都只内容,无额外 padding/decoration)→ 不抖动。
      return richText;
    }
    // 遮蔽态:文字占布局(Opacity 0)+ 上层遮罩(shader 粒子云 / reduce-motion
    // 静态块)。点击触发涟漪揭开动画(Telegram 同款:圆形裁剪自点击处扩散,
    // 内容随圆扩大显形,遮罩同步淡出),动画结束才进入揭示态。
    final isDark = theme.brightness == Brightness.dark;
    // 遮罩必须不透明：页面有自定义背景时页面底色是透明的，取它会露出剧透内容
    final bg = theme.colorScheme.surface;
    final Widget mask = spoilerReduceMotion
        ? DecoratedBox(
            decoration: ShapeDecoration(color: scheme.surfaceContainerHighest,shape: RoundedSuperellipseBorder(borderRadius: context.renderShapes.borderRadius(3), ),),
          )
        : RepaintBoundary(
            child: CustomPaint(
              painter: SpoilerEffectPainter(
                time: spoilerTime,
                seed: _seed,
                shader: _shader,
                isDark: isDark,
                backgroundColor: bg,
                borderRadius: 3,
              ),
            ),
          );
    return ContentTapTarget(
      behavior: HitTestBehavior.opaque,
      onTapDown: (d) => _tapDownPosition = d.localPosition,
      onTap: _onTap,
      child: Stack(
        children: [
          // 内容层:遮蔽时透明占布局;揭开动画中随圆形裁剪逐步显形。
          if (spoilerRevealing)
            ValueListenableBuilder<double>(
              valueListenable: spoilerRevealProgress,
              builder: (context, progress, child) => ClipPath(
                clipper: SpoilerRevealClipper(
                  origin: spoilerRevealOrigin ?? Offset.zero,
                  progress: progress,
                ),
                child: child,
              ),
              child: richText,
            )
          else
            Opacity(opacity: 0.0, child: richText),
          // 遮罩层:揭开动画中整体淡出。
          Positioned.fill(
            child: spoilerRevealing
                ? ValueListenableBuilder<double>(
                    valueListenable: spoilerRevealProgress,
                    builder: (context, progress, child) =>
                        Opacity(opacity: 1.0 - progress, child: child),
                    child: mask,
                  )
                : mask,
          ),
        ],
      ),
    );
  }
}

extension on InlineFlattener {
  /// 本地日期渲染:优先调主项目注入的 [localDateBuilder](带时区换算 +
  /// popover);fallback 显示 fallbackText(服务端预渲染)+ 时钟图标。
  ///
  /// 子包不绑 `timezone` / `flutter_timezone` / `popover` 等重依赖。
  WidgetSpan _buildLocalDateSpan(
    LocalDateRun node,
    LocalDateBuilder? localDateBuilder,
    double baseSize,
  ) {
    return WidgetSpan(
      alignment: PlaceholderAlignment.middle,
      child: DefaultTextStyle.merge(
        style: TextStyle(fontSize: baseSize),
        child: Builder(
          builder: (context) {
            final custom = localDateBuilder?.call(context, node);
            if (custom != null) return custom;
            return _LocalDateFallbackWidget(node: node);
          },
        ),
      ),
    );
  }
}

/// 子包内置本地日期 fallback widget — 直接显示服务端预渲染文本 +
/// 时钟图标(无时区换算 / 无 popover)。主项目接入 LocalDateBuilder 后
/// 会被替换。
class _LocalDateFallbackWidget extends StatelessWidget {
  const _LocalDateFallbackWidget({required this.node});
  final LocalDateRun node;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final fontSize = theme.textTheme.bodyMedium?.fontSize ?? 14;
    final text = node.fallbackText.isNotEmpty
        ? node.fallbackText
        : (node.time == null ? node.date : '${node.date} ${node.time}');
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Icon(
            node.countdown ? Icons.schedule_rounded : Icons.public_rounded,
            size: fontSize * 0.95,
            color: scheme.primary,
          ),
          const SizedBox(width: 3),
          Text(
            text,
            style: TextStyle(color: scheme.primary, fontSize: fontSize),
          ),
        ],
      ),
    );
  }
}

extension on InlineFlattener {
  /// 链接点击数 chip 渲染(对齐 legacy `buildClickCountWidget`)。
  /// 小灰底圆角(radius 10),h5/v1 padding,10px 字号。
  WidgetSpan _buildClickCountSpan(ClickCountRun node) {
    // click-count 是主项目 preprocess 注入的,原始 post.cooked 没有这段文本。
    // 自研选区的映射表(buildInlineProjection)已把 ClickCountRun 投影成空串
    // 排除出选区,这里无需任何选区特殊处理。
    return WidgetSpan(
      alignment: PlaceholderAlignment.middle,
      child: _ClickCountWidget(count: node.count),
    );
  }
}

/// 链接点击数 chip widget(纯展示,无 callback)。
class _ClickCountWidget extends StatelessWidget {
  const _ClickCountWidget({required this.count});
  final String count;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final palette = FluxdoRenderPalette.of(theme);
    final bgColor = palette.clickCountBackground ??
        (isDark ? const Color(0xFF3A3D47) : const Color(0xFFE8EBEF));
    final textColor = palette.clickCountForeground ??
        (isDark ? const Color(0xFF9CA3AF) : const Color(0xFF6B7280));
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: ShapeDecoration(color: bgColor,shape: RoundedSuperellipseBorder(borderRadius: context.renderShapes.borderRadius(10), ),),
      child: Text(
        count,
        style: TextStyle(color: textColor, fontSize: 10),
      ),
    );
  }
}

extension on InlineFlattener {
  /// 行内数学公式渲染 — 优先调主项目 [mathInlineBuilder](接 flutter_math_fork);
  /// fallback 用 monospace `$latex$` 原文(对齐 legacy onErrorFallback)。
  WidgetSpan _buildMathInlineSpan(
    MathInlineRun node,
    MathInlineBuilder? mathInlineBuilder,
  ) {
    return WidgetSpan(
      alignment: PlaceholderAlignment.middle,
      child: Builder(
        builder: (context) {
          final custom = mathInlineBuilder?.call(context, node);
          if (custom != null) return custom;
          return _MathInlineFallbackWidget(node: node);
        },
      ),
    );
  }
}

/// 行内数学公式 fallback widget — monospace `$latex$` 原文(主项目接
/// mathInlineBuilder 后替换)。
class _MathInlineFallbackWidget extends StatelessWidget {
  const _MathInlineFallbackWidget({required this.node});
  final MathInlineRun node;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final fontSize = theme.textTheme.bodyMedium?.fontSize ?? 14;
    return Text(
      r'$' + node.latex + r'$',
      style: TextStyle(
        fontFamily: 'FiraCode',
        fontFamilyFallback: const ['monospace', 'Menlo', 'Courier'],
        fontSize: fontSize,
        color: theme.colorScheme.onSurface.withValues(alpha: 0.7),
      ),
    );
  }
}
