/// 把 BlockNode 渲染成 Flutter Widget。
///
/// 阶段 1 范围:Paragraph + Heading,行内含 Text/Em/Strong/LineBreak/Link/
/// InlineCode/Emoji。
/// 设计上预留 sub-class 扩展点 — 主项目场景里(用户卡 bio / 通知 / AI 分享卡
/// 等)可以继承 NodeFactory 在 build* 方法里加 wrapper(如:简化版不让点
/// 链接、AI 分享卡内禁用图片)。
///
/// 后续阶段加新 BlockNode 时,新增对应 buildXxx 并在 build dispatch 里
/// 加 case;sealed class 编译期保证不漏。

library;

import 'dart:math' show Random;
import 'dart:ui' as ui show FragmentShader;

import 'package:material_ui/material_ui.dart';

import 'package:flutter/rendering.dart'
    show PipelineOwner, RenderProxyBox, ShaderMaskLayer;
import 'package:flutter/services.dart';

import '../chunk/html_chunker.dart';
import '../flatten/inline_flattener.dart';
import '../node/node.dart';
import '../selection/projection.dart';
import '../widget/heading_anchor.dart';
import '../widget/render_interaction_state.dart';
import 'block_spacing.dart';
import 'block_text_styles.dart';
import 'cached_paragraph_text.dart' show ParagraphEnv;
import '../config/typography_spec.dart';
import 'ai_content_badge.dart';
import 'code_block_handler.dart';
import 'content_tap_target.dart';
import 'emoji_handler.dart';
import 'footnote_handler.dart';
import 'audio_handler.dart';
import 'iframe_handler.dart';
import 'image_grid_layout.dart';
import 'image_grid_viewport.dart';
import 'image_handler.dart';
import 'video_handler.dart';
import 'inline_span_text.dart';
import 'lazy_video_handler.dart';
import 'link_handler.dart';
import 'list_item_layout.dart';
import 'local_date_handler.dart';
import 'math_handler.dart';
import 'mention_handler.dart';
import 'onebox_handler.dart';
import 'paragraph_warmup.dart' show TableWarmupBoundary, WarmupContext;
import 'policy_handler.dart';
import 'chat_transcript_handler.dart';
import 'poll_handler.dart';
import 'quote_avatar_handler.dart';
import 'quote_card.dart';
import 'selectable_text_box.dart';
import 'selectable_object_block.dart';
import 'spoiler_effect.dart';
import 'svg_handler.dart';
import 'table_background_scope.dart';
import 'table_column_layout.dart';
import 'table_content_row.dart';
import 'table_scroll_link.dart';
import '../config/render_palette.dart';
import '../config/render_shapes.dart';
import '../config/render_style.dart';

export 'table_column_layout.dart' show extractTableCellPlainText;

/// 表格点击右上角全屏查看时的回调：交由宿主推入独立全屏表格页。
///
/// [cellFactory] 是已剥离嵌套全屏入口的 compact [NodeFactory]，完整保留宿主的
/// 链接、图片、Emoji、Mention 等渲染能力，供全屏页无损渲染富文本单元格。
typedef TableFullscreenHandler = void Function(
  BuildContext context,
  TableNode node,
  NodeFactory cellFactory,
);

/// 站点扩展的配置与数据由宿主展示。
typedef PluginBlockBuilder = Widget Function(BuildContext context, PluginBlockNode node);

class NodeFactory {
  NodeFactory({
    InlineFlattener? inlineFlattener,
    this.linkHandler,
    this.emojiImageBuilder,
    this.mentionTapHandler,
    this.imageContentBuilder,
    this.codeBlockHighlighter,
    this.codeBlockBuilder,
    this.pluginBlockBuilder,
    this.codeBlockCardBuilder,
    this.quoteAvatarBuilder,
    this.quoteCardBuilder,
    this.oneboxBuilder,
    this.imageGridBuilder,
    this.footnoteTapHandler,
    this.lazyVideoBuilder,
    this.iframeBuilder,
    this.videoBuilder,
    this.audioBuilder,
    this.localDateBuilder,
    this.policyBuilder,
    this.pollBuilder,
    this.chatTranscriptBuilder,
    this.mathBlockBuilder,
    this.mathInlineBuilder,
    this.svgBuilder,
    this.onDownloadAttachment,
    this.onOpenTableFullscreen,
    this.baseTextStyle,
    this.typographySpec = FluxdoTypographySpec.compact,
    this.totalImagesInPost = 0,
    this.compact = false,
    this.screenshotMode = false,
    this.chunkIndex = 0,
    Map<Object, int>? docOrders,
    Map<Object, int>? fallbackDocOrders,
  }) : _inlineFlattener = inlineFlattener ?? const InlineFlattener(),
       _docOrders = docOrders ?? const {},
       // identity:节点/ListItem 是值相等对象,重复内容不得共享兜底序号
       _fallbackDocOrders = fallbackDocOrders ?? Map<Object, int>.identity();

  final InlineFlattener _inlineFlattener;

  /// 正文基准文字样式。为 null 时回退 `Theme.textTheme.bodyMedium`。
  /// 主项目正文注入含 contentFontScale 的样式;非正文场景(用户卡 bio /
  /// AI 分享卡 等)各传自己的字号。影响段落 / 标题 / 列表 / 定义列表 /
  /// 脚注 / 空行 / 表格列宽等所有内容基样式(经 [_compactCopy] 传递到嵌套)。
  final TextStyle? baseTextStyle;
  final FluxdoTypographySpec typographySpec;

  TextStyle _bodyStyle(BuildContext context) => typographySpec
      .resolveThemedBodyStyle(Theme.of(context), baseStyle: baseTextStyle);

  /// 所属 chunk 的文档序号(长帖 sliver 分 chunk 时该 chunk 的位置;整帖渲染 0)。
  /// 与 [docOrderOf] 一起组成全局文档序 SelectableBlockId(chunkIndex, docOrder)。
  final int chunkIndex;

  /// parse 后算好的「节点/ListItem → 文档序」map(见 document_order.dart)。
  /// _compactCopy 共享同一份。直接构造 NodeFactory(用户卡等)不传时为空,
  /// 退化到 [_fallbackDocOrders] 按首见序兜底(同步内容仍正确)。
  final Map<Object, int> _docOrders;

  /// 兜底序号表(_docOrders 未命中时按首次访问递增分配,_compactCopy 共享)。
  final Map<Object, int> _fallbackDocOrders;

  /// 取某节点/ListItem 的文档序(优先 parse map,未命中走兜底首见序)。
  int docOrderOf(Object key) {
    final v = _docOrders[key];
    if (v != null) return v;
    return _fallbackDocOrders.putIfAbsent(key, () => _fallbackDocOrders.length);
  }

  /// 链接点击 callback,主项目注入。
  /// 不传时用 [defaultLinkHandler](仅 debugPrint)。
  final LinkActionHandler? linkHandler;

  VoidCallback? _linkTap(BuildContext context, String? href) {
    final handler = linkHandler;
    if (handler == null || href == null || href.isEmpty) return null;
    return () => handler(context, href);
  }

  /// Emoji 图片 builder,主项目注入。
  /// 不传时用 [defaultEmojiImageBuilder](Image.network 兜底,无缓存池)。
  final EmojiImageBuilder? emojiImageBuilder;

  /// Mention chip 点击跳用户卡 callback,主项目注入。
  /// 不传时用 [defaultMentionTapHandler](仅 debugPrint)。
  final MentionTapHandler? mentionTapHandler;

  /// 内容图片(非 emoji)builder,主项目注入。
  /// 不传时用 [defaultImageContentBuilder](Image.network + broken-image 占位)。
  final ImageContentBuilder? imageContentBuilder;

  /// 代码块高亮 builder,主项目注入(主项目用 HighlighterService + Mermaid)。
  /// 不传时用 [defaultCodeBlockHighlighter](纯 monospace 无高亮)。
  final CodeBlockHighlighter? codeBlockHighlighter;

  /// 代码块整块 override,主项目注入(mermaid 等语言整块换成图表容器)。
  /// 返回 null / 不传时走默认代码块外壳 + [codeBlockHighlighter]。
  final CodeBlockBuilder? codeBlockBuilder;
  final PluginBlockBuilder? pluginBlockBuilder;

  /// 代码块自定义卡片外壳(保留字符级选区),由宿主注入自定义顶栏/底色/交互。
  /// 返回 null / 不传时走子包默认代码块外壳。
  final CodeBlockCardBuilder? codeBlockCardBuilder;

  /// 引用卡头像 builder,主项目注入(主项目用 SmartAvatar 走鉴权 +
  /// CDN 重写)。不传时用 [defaultQuoteAvatarBuilder](首字母 chip)。
  final QuoteAvatarBuilder? quoteAvatarBuilder;
  final QuoteCardBuilder? quoteCardBuilder;

  /// Onebox 卡片 builder,主项目注入(根据 OneboxKind dispatch 到 6 种
  /// 子 builder:github / video / social / tech / user / default)。
  /// 返回 null 时子包用内置通用卡片(标题 + 描述 + 缩略图)。
  final OneboxBuilder? oneboxBuilder;

  /// 图片网格 carousel builder,主项目注入(接 legacy buildImageCarousel:
  /// 分页 / 计数器 / 预加载 / 画廊左右切)。仅 [ImageGridNode] 的 carousel
  /// 形态会调用;返回 null 时子包 fallback 单列大图。grid 形态不走此 builder。
  final ImageGridBuilder? imageGridBuilder;

  /// 脚注点击 callback,主项目注入弹 popover 显示 contentHtml。
  /// 不传时用 [defaultFootnoteTapHandler](仅 debugPrint)。
  final FootnoteTapHandler? footnoteTapHandler;

  /// 懒加载视频 builder,主项目注入 webview iframe 嵌入。
  /// 返回 null 时子包用内置缩略图卡片(点击 → linkHandler 跳浏览器)。
  final LazyVideoBuilder? lazyVideoBuilder;

  /// 嵌入 iframe builder,主项目注入 webview 真实渲染。
  /// 返回 null 时子包用内置占位卡(图标 + 域名 + 打开按钮)。
  final IframeBuilder? iframeBuilder;

  /// 原生上传视频 builder,主项目注入 chewie 真播放器。
  /// 返回 null 时子包用内置占位卡(封面/图标 + 点击降级 linkHandler)。
  final VideoBuilder? videoBuilder;

  /// 原生上传音频 builder,主项目注入 just_audio 音频条。
  /// 返回 null 时子包用内置占位卡(音乐图标 + 文件名 + 点击降级 linkHandler)。
  final AudioBuilder? audioBuilder;

  /// 本地日期 chip builder,主项目注入完整虚线下划线 + 时区换算 + popover。
  /// 返回 null 时子包用内置 fallback(直接显示服务端预渲染文本 + 时钟图标)。
  final LocalDateBuilder? localDateBuilder;

  /// Discourse policy builder,主项目注入完整交互(接受/撤销 + API + 已接受
  /// 用户列表)。返回 null 时子包 fallback 渲染 body + 静态 footer 占位。
  final PolicyBuilder? policyBuilder;

  /// 投票块 builder,主项目接 legacy buildPoll(选项/票数/投票交互 + API)。
  /// 返回 null 时子包 fallback 占位卡(标题 + 接入提示)。
  final PollBuilder? pollBuilder;

  /// 聊天记录 builder,主项目接 legacy buildChatTranscript。
  /// 返回 null 时子包 fallback 卡(头像 + 用户名 + 时间 + 消息纯文本)。
  final ChatTranscriptBuilder? chatTranscriptBuilder;

  /// 块级数学公式 builder,主项目接入 flutter_math_fork。
  /// 返回 null 时子包用 monospace `$latex$` 原文。
  final MathBlockBuilder? mathBlockBuilder;

  /// 行内数学公式 builder,主项目接入 flutter_math_fork。
  /// 返回 null 时子包用 monospace `$latex$` 原文。
  final MathInlineBuilder? mathInlineBuilder;

  /// 内容型 SVG builder —— 主项目接入 jovial_svg(ScalableImage.fromSvgString)。
  /// 返回 null 时子包 fallback 画占位框。
  final SvgBuilder? svgBuilder;

  /// 附件(a.attachment)下载 callback,主项目注入。带 href+filename。
  /// 不传时附件 tap 降级到 [linkHandler](launchContentLink 内部仍识别 /uploads/)。
  final AttachmentDownloadHandler? onDownloadAttachment;

  /// 表格点击全屏查看回调，主项目注入；为 null 或处于 [screenshotMode] 时不显示入口按钮。
  final TableFullscreenHandler? onOpenTableFullscreen;

  /// 当前 post 内 ImageRun 总数,由 FluxdoRender 在 parse 完成后算出
  /// 并传入。透传到 ImageContentBuilder,主项目用于构造 gallery viewer。
  ///
  /// 调用方手动构造 NodeFactory(给 user card / AI 分享卡 等场景)时,
  /// 若不需要 image 路由,保持默认 0 即可。
  final int totalImagesInPost;

  /// 紧凑模式移除块列表的首尾边距，并缩小段落之间的间距。
  final bool compact;

  /// 截图模式 —— 分享成图等离屏渲染场景。为 true 时关掉大表格行虚拟化
  /// (全渲染所有行,避免截断);mermaid 等主项目懒加载 builder 经
  /// [ScreenshotMode] InheritedWidget 感知,跳过 VisibilityDetector 立即加载。
  final bool screenshotMode;

  /// 派生一个保留全部宿主回调、仅覆盖 [baseTextStyle] 的紧凑副本（供全屏表格字号缩放使用）。
  NodeFactory withBaseTextStyle(TextStyle? baseTextStyle) => _compactCopy(
    baseTextStyle: baseTextStyle,
    disableTableFullscreen: true,
  );

  /// 派生一个"紧凑"版本(给 buildBlockquote / buildQuoteCard / 等
  /// 渲染子节点用)。所有 handlers / builders 完全相同,只是 [compact]
  /// 切到 true;支持按需覆盖 [baseTextStyle]。
  NodeFactory _compactCopy({
    TextStyle? baseTextStyle,
    bool disableTableFullscreen = false,
  }) {
    final nextStyle = baseTextStyle ?? this.baseTextStyle;
    final nextTableFullscreen =
        disableTableFullscreen ? null : onOpenTableFullscreen;
    if (compact &&
        nextStyle == this.baseTextStyle &&
        identical(nextTableFullscreen, onOpenTableFullscreen)) {
      return this;
    }
    return NodeFactory(
      inlineFlattener: _inlineFlattener,
      linkHandler: linkHandler,
      emojiImageBuilder: emojiImageBuilder,
      mentionTapHandler: mentionTapHandler,
      imageContentBuilder: imageContentBuilder,
      codeBlockHighlighter: codeBlockHighlighter,
      codeBlockBuilder: codeBlockBuilder,
      pluginBlockBuilder: pluginBlockBuilder,
      codeBlockCardBuilder: codeBlockCardBuilder,
      quoteAvatarBuilder: quoteAvatarBuilder,
      quoteCardBuilder: quoteCardBuilder,
      oneboxBuilder: oneboxBuilder,
      imageGridBuilder: imageGridBuilder,
      footnoteTapHandler: footnoteTapHandler,
      lazyVideoBuilder: lazyVideoBuilder,
      iframeBuilder: iframeBuilder,
      videoBuilder: videoBuilder,
      audioBuilder: audioBuilder,
      localDateBuilder: localDateBuilder,
      policyBuilder: policyBuilder,
      pollBuilder: pollBuilder,
      chatTranscriptBuilder: chatTranscriptBuilder,
      mathBlockBuilder: mathBlockBuilder,
      mathInlineBuilder: mathInlineBuilder,
      svgBuilder: svgBuilder,
      onDownloadAttachment: onDownloadAttachment,
      onOpenTableFullscreen: nextTableFullscreen,
      baseTextStyle: nextStyle,
      typographySpec: typographySpec,
      screenshotMode: screenshotMode,
      totalImagesInPost: totalImagesInPost,
      compact: true,
      chunkIndex: chunkIndex,
      docOrders: _docOrders,
      fallbackDocOrders: _fallbackDocOrders,
    );
  }

  /// 正文与容器共用块间折叠。分块时两侧各承担所需间距的一半。
  Widget buildBlockList(
    BuildContext context,
    List<BlockNode> nodes, {
    BlockNode? previousBlock,
    BlockNode? nextBlock,
    bool hasPreviousChunk = false,
    bool hasNextChunk = false,
    bool trimTop = false,
    bool trimBottom = false,
    CrossAxisAlignment crossAxisAlignment = CrossAxisAlignment.stretch,
    MainAxisSize mainAxisSize = MainAxisSize.min,
  }) {
    final visible = nodes.where(_isVisibleBlock).toList(growable: false);
    if (visible.isEmpty) return const SizedBox.shrink();
    final em = _bodyStyle(context).fontSize!;
    final first = visible.first;
    final last = visible.last;
    final top = trimTop
        ? 0.0
        : _edgeMarginEm(
            first,
            previousBlock,
            top: true,
            continuing: hasPreviousChunk,
          );
    final bottom = trimBottom
        ? 0.0
        : _edgeMarginEm(last, nextBlock, top: false, continuing: hasNextChunk);

    double gapBefore(int index) {
      if (index == 0) return top * em;
      final previous = visible[index - 1];
      final next = visible[index];
      return _continues(previous, next)
          ? 0
          : blockGapEm(previous, next, compact: compact) * em;
    }

    final children = <Widget>[];
    for (var i = 0; i < visible.length; i++) {
      final block = visible[i];
      final isLast = i == visible.length - 1;
      final previous = i == 0 ? previousBlock : visible[i - 1];
      final next = isLast ? nextBlock : visible[i + 1];
      final leading = i > 0 && previous is HorizontalRuleNode
          ? 0.0
          : gapBefore(i);
      final trailing = isLast ? bottom * em : 0.0;
      final child = _buildSpacedBlock(
        context,
        block,
        previous: previous,
        next: next,
        trimTop: i == 0 && trimTop,
        trimBottom: isLast && trimBottom,
      );
      if (block is HorizontalRuleNode) {
        // 分割线保留整块拖选命中区，间距仍只计入一次。
        final padding = EdgeInsets.only(
          top: leading,
          bottom: isLast ? trailing : gapBefore(i + 1),
        );
        children.add(
          child is SelectableObjectBlock
              ? child.withPadding(padding)
              : Padding(padding: padding, child: child),
        );
      } else {
        if (leading > 0) children.add(SizedBox(height: leading));
        children.add(child);
        if (trailing > 0) children.add(SizedBox(height: trailing));
      }
    }

    return Column(
      crossAxisAlignment: crossAxisAlignment,
      mainAxisSize: mainAxisSize,
      children: children,
    );
  }

  bool _isVisibleBlock(BlockNode block) => switch (block) {
    FootnotesSectionNode(:final entries) =>
      entries.isNotEmpty && (footnoteTapHandler == null || screenshotMode),
    ImageGridNode(:final images) => images.isNotEmpty,
    MathBlockNode(:final latex) => latex.isNotEmpty,
    SvgNode(:final svgSource) => svgSource.trim().isNotEmpty,
    _ => true,
  };

  double _edgeMarginEm(
    BlockNode block,
    BlockNode? other, {
    required bool top,
    required bool continuing,
  }) {
    if (top ? _continuesPrevious(block) : _continuesNext(block)) return 0;
    if (other != null && _isVisibleBlock(other)) {
      return (top
              ? blockGapEm(other, block, compact: compact)
              : blockGapEm(block, other, compact: compact)) /
          2;
    }
    if (continuing) {
      return fallbackBlockSeamEm(block, top: top, compact: compact);
    }
    return 0;
  }

  Widget _buildSpacedBlock(
    BuildContext context,
    BlockNode block, {
    required BlockNode? previous,
    required BlockNode? next,
    required bool trimTop,
    required bool trimBottom,
  }) {
    final continuesPrevious = _continues(previous, block);
    final continuesNext = _continues(block, next);
    final before = continuesPrevious
        ? _chunkChildren(previous).where(_isVisibleBlock).lastOrNull
        : null;
    final after = continuesNext
        ? _chunkChildren(next).where(_isVisibleBlock).firstOrNull
        : null;
    final trimInnerTop =
        (trimTop && _continuesPrevious(block)) ||
        (continuesPrevious && before == null);
    final trimInnerBottom =
        (trimBottom && _continuesNext(block)) ||
        (continuesNext && after == null);
    if (before != null || after != null || trimInnerTop || trimInnerBottom) {
      return switch (block) {
        BlockquoteNode() => buildBlockquote(
          context,
          block,
          previous: before,
          next: after,
          trimTop: trimInnerTop,
          trimBottom: trimInnerBottom,
        ),
        CalloutNode() => buildCallout(
          context,
          block,
          previous: before,
          next: after,
          trimTop: trimInnerTop,
          trimBottom: trimInnerBottom,
        ),
        _ => build(context, block, trimTop: trimTop, trimBottom: trimBottom),
      };
    }
    return build(context, block, trimTop: trimTop, trimBottom: trimBottom);
  }

  static List<BlockNode> _chunkChildren(BlockNode? block) => switch (block) {
    BlockquoteNode(:final children) || CalloutNode(:final children) => children,
    _ => const [],
  };

  static BlockquoteChunkPos? _chunkPosition(BlockNode? block) =>
      switch (block) {
        BlockquoteNode(:final chunkPos) ||
        CalloutNode(:final chunkPos) => chunkPos,
        _ => null,
      };

  static bool _continuesPrevious(BlockNode? block) =>
      switch (_chunkPosition(block)) {
        BlockquoteChunkPos.mid || BlockquoteChunkPos.last => true,
        _ => false,
      };

  static bool _continuesNext(BlockNode? block) =>
      switch (_chunkPosition(block)) {
        BlockquoteChunkPos.first || BlockquoteChunkPos.mid => true,
        _ => false,
      };

  static bool _continues(BlockNode? previous, BlockNode? next) =>
      previous.runtimeType == next.runtimeType &&
      _continuesNext(previous) &&
      _continuesPrevious(next);

  /// 入口 dispatch — sealed class exhaustive switch。
  ///
  /// 块间距由 [buildBlockList] 处理。裁边参数仍传给自定义段落和标题。
  Widget build(
    BuildContext context,
    BlockNode node, {
    bool trimTop = false,
    bool trimBottom = false,
  }) {
    final content = switch (node) {
      ParagraphNode() => buildParagraph(
        context,
        node,
        trimTop: trimTop,
        trimBottom: trimBottom,
      ),
      HeadingNode() => buildHeading(
        context,
        node,
        trimTop: trimTop,
        trimBottom: trimBottom,
      ),
      ListNode() => buildList(context, node),
      BlockquoteNode() => buildBlockquote(
        context,
        node,
        trimTop: trimTop && _continuesPrevious(node),
        trimBottom: trimBottom && _continuesNext(node),
      ),
      HorizontalRuleNode() => buildHorizontalRule(context, node),
      BlankLineNode() => buildBlankLine(context, node),
      PluginBlockNode() => pluginBlockBuilder?.call(context, node) ??
          Text(node.attributes['name'] ?? node.attributes['group'] ?? node.kind.name),
      CodeBlockNode() => buildCodeBlock(context, node),
      QuoteCardNode() => buildQuoteCard(context, node),
      SpoilerBlockNode() => buildSpoilerBlock(context, node),
      OneboxNode() => buildOnebox(context, node),
      DetailsNode() => buildDetails(context, node),
      CalloutNode() => buildCallout(
        context,
        node,
        trimTop: trimTop && _continuesPrevious(node),
        trimBottom: trimBottom && _continuesNext(node),
      ),
      ImageGridNode() => buildImageGrid(context, node),
      FootnotesSectionNode() => buildFootnotesSection(context, node),
      LazyVideoNode() => buildLazyVideo(context, node),
      IframeNode() => buildIframe(context, node),
      VideoNode() => buildVideo(context, node),
      AudioNode() => buildAudio(context, node),
      TableNode() => buildTable(context, node),
      PolicyNode() => buildPolicy(context, node),
      PollNode() => buildPoll(context, node),
      ChatTranscriptNode() => buildChatTranscript(context, node),
      MathBlockNode() => buildMathBlock(context, node),
      DefinitionListNode() => buildDefinitionList(context, node),
      SvgNode() => buildSvg(context, node),
    };
    final objectText = switch (node) {
      ImageGridNode(:final images) => (
        text: images.map((image) => image.alt).join('\n'),
        copy: images
            .map((image) => image.alt.isEmpty ? image.src : image.alt)
            .join('\n'),
      ),
      LazyVideoNode(:final url) => (text: '', copy: url),
      IframeNode(:final src) => (text: '', copy: src),
      VideoNode(:final src) => (text: '', copy: src),
      AudioNode(:final src) => (text: '', copy: src),
      OneboxNode(:final title, :final url) => (
        text: title ?? '',
        copy: title ?? url ?? '',
      ),
      MathBlockNode(:final latex) => (text: latex, copy: latex),
      SvgNode(:final svgSource) => (text: '', copy: svgSource),
      HorizontalRuleNode() => (text: '', copy: '---'),
      PollNode(:final title, :final pollName) => (
        text: title ?? pollName,
        copy: title ?? pollName,
      ),
      ChatTranscriptNode(:final messagesHtml) => (
        text: _ChatTranscriptFallbackCard._stripHtml(messagesHtml),
        copy: _ChatTranscriptFallbackCard._stripHtml(messagesHtml),
      ),
      _ => null,
    };
    return objectText == null
        ? content
        : SelectableObjectBlock(
            documentOrder: docOrderOf(node),
            chunkIndex: chunkIndex,
            text: objectText.text,
            copyText: objectText.copy,
            padding: node is HorizontalRuleNode
                ? EdgeInsets.symmetric(
                    vertical: _bodyStyle(context).fontSize! *
                        FluxdoTypographySpec.horizontalRuleSpacingEm,
                  )
                : EdgeInsets.zero,
            child: content,
          );
  }

  /// 段落渲染。外边距由 [buildBlockList] 统一处理。
  Widget buildParagraph(
    BuildContext context,
    ParagraphNode node, {
    bool trimTop = false,
    bool trimBottom = false,
  }) => _buildTextBlock(
    context,
    node,
    node.inlines,
    _bodyStyle(context),
    node.textAlign,
  );

  /// 标题渲染。外边距由 [buildBlockList] 统一处理。
  Widget buildHeading(
    BuildContext context,
    HeadingNode node, {
    bool trimTop = false,
    bool trimBottom = false,
  }) {
    final theme = Theme.of(context);
    final headingStyle = FluxdoRenderStyle.of(theme).applyHeading(
      headingStyleFor(
        _bodyStyle(context),
        node.level,
        typographySpec: typographySpec,
        colorScheme: theme.colorScheme,
      ),
    );
    return HeadingAnchorRegistrar(
      nodeId: node.id,
      chunkIndex: chunkIndex,
      child: _buildTextBlock(
        context,
        node,
        node.inlines,
        headingStyle,
        node.textAlign,
      ),
    );
  }

  Widget _buildTextBlock(
    BuildContext context,
    BlockNode node,
    List<InlineNode> inlines,
    TextStyle baseStyle,
    TextAlign? textAlign,
  ) => InlineSpanText(
    inlines: inlines,
    baseStyle: FluxdoRenderStyle.of(Theme.of(context)).applyFontWeight(baseStyle),
    documentOrder: docOrderOf(node),
    chunkIndex: chunkIndex,
    textAlign: textAlign,
    flattener: _inlineFlattener,
    linkHandler: linkHandler,
    onDownloadAttachment: onDownloadAttachment,
    emojiImageBuilder: emojiImageBuilder,
    mentionTapHandler: mentionTapHandler,
    imageContentBuilder: imageContentBuilder,
    footnoteTapHandler: footnoteTapHandler,
    localDateBuilder: localDateBuilder,
    mathInlineBuilder: mathInlineBuilder,
    totalImagesInPost: totalImagesInPost,
  );

  /// 列表渲染 — `<ul>` / `<ol>`,可递归嵌套子 list。
  ///
  /// 布局复刻浏览器 `list-style-position: outside`(经 [HtmlListItem],
  /// 移植自 fwfh):marker 悬挂在 content 左缘外、右缘对齐、基线对齐、
  /// 自然宽度永不换行 → `9.`/`10.`/`100.` 点号竖直对齐,位数多时向左延伸。
  ///
  /// 无序 marker 形状(按嵌套 depth,对齐浏览器 CSS list-style 级联):
  /// depth0 实心圆 disc / depth1 空心圆 circle / depth≥2 实心方块 square。
  /// **绘制**而非字体字形([ListMarkerDot],自带文本基线)→ 清晰、跨字体
  /// 一致、垂直对齐稳定。key 供测试辨识层级。
  static Key _ulMarkerKey(int depth) => switch (depth) {
    0 => const ValueKey('ul_marker_disc'),
    1 => const ValueKey('ul_marker_circle'),
    _ => const ValueKey('ul_marker_square'),
  };

  /// 构建悬挂 marker:有序 = 等宽数字 Text(nowrap,自然宽);无序 = 自绘形状。
  static Widget _buildMarker(
    ListNode list,
    int index,
    TextStyle textStyle,
    Color color,
  ) {
    if (list.ordered) {
      return Text(
        '${list.start + index}.',
        style: textStyle,
        maxLines: 1,
        softWrap: false,
      );
    }
    return ListMarkerDot(
      key: _ulMarkerKey(list.depth),
      depth: list.depth,
      color: color,
      textStyle: textStyle,
    );
  }

  /// 列表缩进与条目间距以当前正文 em 为基准。
  Widget buildList(BuildContext context, ListNode node) {
    final baseStyle = FluxdoRenderStyle.of(
      Theme.of(context),
    ).applyFontWeight(_bodyStyle(context));
    final em = baseStyle.fontSize!;
    final childFactory = _compactCopy();
    return Padding(
      padding: EdgeInsetsDirectional.only(
        start: em * typographySpec.listIndentEm(node.depth),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (var i = 0; i < node.items.length; i++) ...[
            if (i > 0)
              SizedBox(height: em * FluxdoTypographySpec.listItemSpacingEm),
            _buildListItem(context, node, i, baseStyle, childFactory),
          ],
        ],
      ),
    );
  }

  Widget _buildListItem(
    BuildContext context,
    ListNode list,
    int index,
    TextStyle baseStyle,
    NodeFactory childFactory,
  ) {
    final item = list.items[index];
    final markerStyle = baseStyle.copyWith(
      fontFeatures: list.ordered ? const [FontFeature.tabularFigures()] : null,
    );
    final markerColor =
        markerStyle.color ?? Theme.of(context).colorScheme.onSurface;
    final blocks = item.blocks;
    final children = item.children;
    final hasInline =
        blocks == null && (item.inlines.isNotEmpty || children == null);
    final content = switch ((blocks, hasInline)) {
      (final blocks?, _) => childFactory.buildBlockList(context, blocks),
      (_, true) => InlineSpanText(
        inlines: item.inlines,
        baseStyle: baseStyle,
        documentOrder: docOrderOf(item),
        chunkIndex: chunkIndex,
        textAlign: list.textAlign,
        flattener: _inlineFlattener,
        linkHandler: linkHandler,
        onDownloadAttachment: onDownloadAttachment,
        emojiImageBuilder: emojiImageBuilder,
        mentionTapHandler: mentionTapHandler,
        imageContentBuilder: imageContentBuilder,
        footnoteTapHandler: footnoteTapHandler,
        localDateBuilder: localDateBuilder,
        mathInlineBuilder: mathInlineBuilder,
        totalImagesInPost: totalImagesInPost,
      ),
      _ => childFactory.buildBlockList(
        context,
        children!,
        crossAxisAlignment: CrossAxisAlignment.start,
      ),
    };
    // 紧凑列表直接存行内内容，宽松列表则包在首段中。
    final firstBlock = (blocks ?? children)?.firstOrNull;
    final leading = hasInline
        ? item.inlines.firstOrNull
        : firstBlock is ParagraphNode
        ? firstBlock.inlines.firstOrNull
        : null;
    final marked = HtmlListItem(
      textDirection: Directionality.of(context),
      textAlign: hasInline ? list.textAlign : null,
      markerGap: baseStyle.fontSize! * typographySpec.listMarkerGapEm,
      marker: !list.ordered && leading is ChecklistRun
          ? null
          : _buildMarker(list, index, markerStyle, markerColor),
      child: content,
    );
    if (!hasInline || children == null) return marked;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        marked,
        childFactory.buildBlockList(
          context,
          children,
          crossAxisAlignment: CrossAxisAlignment.start,
        ),
      ],
    );
  }

  /// 定义列表使用半粗术语和缩进的释义，每条释义内部保留紧凑段距。
  Widget buildDefinitionList(BuildContext context, DefinitionListNode node) {
    final baseStyle = _bodyStyle(context);
    final em = baseStyle.fontSize!;
    final childFactory = _compactCopy();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < node.items.length; i++) ...[
          if (i > 0)
            SizedBox(height: em * FluxdoTypographySpec.listItemSpacingEm),
          if (node.items[i].term.isNotEmpty)
            InlineSpanText(
              inlines: node.items[i].term,
              baseStyle: FluxdoRenderStyle.of(Theme.of(context))
                  .applyFontWeight(
                    baseStyle.copyWith(
                      fontWeight: FluxdoTypographySpec.emphasisWeight,
                    ),
                  ),
              documentOrder: docOrderOf(node.items[i]),
              chunkIndex: chunkIndex,
              flattener: _inlineFlattener,
              linkHandler: linkHandler,
              onDownloadAttachment: onDownloadAttachment,
              emojiImageBuilder: emojiImageBuilder,
              mentionTapHandler: mentionTapHandler,
              imageContentBuilder: imageContentBuilder,
              footnoteTapHandler: footnoteTapHandler,
              localDateBuilder: localDateBuilder,
              mathInlineBuilder: mathInlineBuilder,
              totalImagesInPost: totalImagesInPost,
            ),
          for (final dd in node.items[i].definitions)
            Padding(
              padding: EdgeInsetsDirectional.only(start: em * 1.25),
              child: childFactory.buildBlockList(context, dd),
            ),
        ],
      ],
    );
  }

  /// 引用续片共用装饰，片间正文间距位于竖条及背景内。
  Widget buildBlockquote(
    BuildContext context,
    BlockquoteNode node, {
    BlockNode? previous,
    BlockNode? next,
    bool trimTop = false,
    bool trimBottom = false,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final renderStyle = FluxdoRenderStyle.of(theme);
    final isFirst = !_continuesPrevious(node);
    final isLast = !_continuesNext(node);
    final childFactory = _compactCopy(
      baseTextStyle: _bodyStyle(
        context,
      ).copyWith(color: scheme.onSurfaceVariant),
    );
    return ClipRSuperellipse(
      borderRadius: BorderRadius.only(
        topRight: isFirst ? FluxdoRenderShapes.current.radius(4) : Radius.zero,
        bottomRight: isLast
            ? FluxdoRenderShapes.current.radius(4)
            : Radius.zero,
      ),
      child: Container(
        padding: EdgeInsets.fromLTRB(14, isFirst ? 10 : 0, 14, isLast ? 10 : 0),
        decoration: BoxDecoration(
          color: renderStyle.quoteBackground
              ? scheme.surfaceContainerHighest.withValues(alpha: 0.3)
              : null,
          border: Border(
            left: BorderSide(
              color: scheme.outline,
              width: renderStyle.quoteBarWidth,
            ),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (isFirst && node.aiGenerated) const AiContentBadge(),
            childFactory.buildBlockList(
              context,
              node.children,
              previousBlock: previous,
              nextBlock: next,
              hasPreviousChunk: !isFirst,
              hasNextChunk: !isLast,
              trimTop: trimTop,
              trimBottom: trimBottom,
            ),
          ],
        ),
      ),
    );
  }

  /// 分割线的外边距由块列表统一处理。
  Widget buildHorizontalRule(BuildContext context, HorizontalRuleNode node) =>
      Container(
        height: 1,
        color: Theme.of(
          context,
        ).colorScheme.outlineVariant.withValues(alpha: 0.5),
      );

  /// 底部脚注区渲染 — `<section class="footnotes">`。
  ///
  /// 提供上标点击处理时，与 Discourse 行内脚注一致，隐藏文末重复列表。
  /// 截图无法点击，或宿主未接入弹层时，保留分隔线及编号列表供阅读。
  ///
  /// 样式(锚定 Discourse 网页 ol.footnotes-list 语义 + 子包既有 token):
  ///   分隔线使用与 buildHorizontalRule 相同的颜色
  ///   编号槽:宽 22(对齐 buildList ordered markerWidth),次要色 onSurfaceVariant
  ///   正文:InlineSpanText(bodyMedium，次要色，继承正文行高，小一号 0.92em)
  ///   条目间距:上下各 4(对齐 buildList li)
  ///
  /// entries 为空 → SizedBox.shrink()(退化为隐藏,行为同 legacy)。
  Widget buildFootnotesSection(
    BuildContext context,
    FootnotesSectionNode node,
  ) {
    if (node.entries.isEmpty ||
        (footnoteTapHandler != null && !screenshotMode)) {
      return const SizedBox.shrink();
    }
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final base = FluxdoRenderStyle.of(theme).applyFontWeight(_bodyStyle(context));
    // 脚注正文比正文小一号(对齐网页 footnotes 字号习惯),次要色。
    final bodyStyle = base.copyWith(
      fontSize: (base.fontSize ?? 14) * 0.92,
      color: scheme.onSurfaceVariant,
    );
    final numStyle = bodyStyle.copyWith(
      fontFeatures: const [FontFeature.tabularFigures()],
    );
    return Padding(
      padding: const EdgeInsets.only(top: 16, bottom: 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          // 顶部分隔线(对齐 buildHorizontalRule 配色)
          Container(
            height: 1,
            color: scheme.outlineVariant.withValues(alpha: 0.5),
          ),
          const SizedBox(height: 8),
          for (final entry in node.entries)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // 编号悬挂槽(右对齐 + 点号,对齐有序列表观感)
                  SizedBox(
                    width: 22,
                    child: Text(
                      '${entry.number}.',
                      textAlign: TextAlign.right,
                      style: numStyle,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: InlineSpanText(
                      inlines: entry.inlines,
                      baseStyle: bodyStyle,
                      documentOrder: docOrderOf(entry),
                      chunkIndex: chunkIndex,
                      flattener: _inlineFlattener,
                      linkHandler: linkHandler,
                      onDownloadAttachment: onDownloadAttachment,
                      emojiImageBuilder: emojiImageBuilder,
                      mentionTapHandler: mentionTapHandler,
                      imageContentBuilder: imageContentBuilder,
                      footnoteTapHandler: footnoteTapHandler,
                      localDateBuilder: localDateBuilder,
                      mathInlineBuilder: mathInlineBuilder,
                      totalImagesInPost: totalImagesInPost,
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  /// 空行渲染 — 作者留白空 `<p>`(`<p><em></em></p>` / `<p><br></p>`)的
  /// 垂直留白。
  ///
  /// 高度取一个 em(≈ 一个空 `<p>` 的 margin 贡献,实测对齐 fwfh:块间一个
  /// 空段落 ≈ +1em)。连续多个叠加成多行留白。纯 SizedBox,不参与选区。
  Widget buildBlankLine(BuildContext context, BlankLineNode node) {
    return SizedBox(height: _bodyStyle(context).fontSize);
  }

  /// 代码块渲染 — `<pre><code>`。
  ///
  /// 视觉对齐 legacy `code_block_builder.dart`(简化版,无行号/全屏/分享):
  ///   外:Container 灰底 surfaceContainer + 圆角 8
  ///   顶栏:Row(语言 chip(灰色文字 12px 左对齐)+ 复制按钮)
  ///   主体:横向 SingleChildScrollView + monospace 内容
  ///
  /// 高亮 / mermaid 由 [codeBlockHighlighter] callback 接管;不传时纯
  /// monospace 显示。
  Widget buildCodeBlock(BuildContext context, CodeBlockNode node) {
    // 整块 override:主项目按 node.language 决定是否整块接管(如 mermaid
    // 换成独立图表容器)。返回 null 走下面的默认代码块外壳。
    final custom = codeBlockBuilder?.call(context, node);
    if (custom != null) {
      return SelectableObjectBlock(
        documentOrder: docOrderOf(node),
        chunkIndex: chunkIndex,
        text: node.code,
        codeLanguage: node.language ?? '',
        child: node.aiGenerated
            ? Column(crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [const AiContentBadge(), custom])
            : custom,
      );
    }
    final highlighter = codeBlockHighlighter ?? defaultCodeBlockHighlighter;
    if (codeBlockCardBuilder != null) {
      final docOrder = docOrderOf(node);
      final card = codeBlockCardBuilder!(
        context,
        node,
        ({GlobalKey? clipBoundsKey, required Widget child}) =>
            SelectableTextBox(
              projectionGetter: () => RenderTextProjection([
                ProjectionEntry(
                  renderStart: 0,
                  renderLen: node.code.length,
                  logicalText: node.code,
                  kind: ProjectionKind.text,
                ),
              ]),
              documentOrder: docOrder,
              chunkIndex: chunkIndex,
              codeLanguage: node.language,
              clipBoundsKey: clipBoundsKey,
              debugLabel: 'codeBlock',
              child: child,
            ),
        highlighter,
      );
      if (card != null) return card;
    }
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final langLabel = (node.language ?? 'TEXT').toUpperCase();
    return Container(
      decoration: ShapeDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.5),
        shape: RoundedSuperellipseBorder(
          borderRadius: context.renderShapes.borderRadius(8),
          side: BorderSide(color: scheme.outlineVariant.withValues(alpha: 0.5)),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          // 顶栏:语言 + 复制按钮
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 6, 4, 6),
            child: Row(
              children: [
                Text(
                  langLabel,
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w500,
                    color: scheme.onSurfaceVariant,
                    letterSpacing: 0.5,
                  ),
                ),
                const Spacer(),
                if (node.aiGenerated) const AiContentBadge(),
                _CopyButton(code: node.code),
              ],
            ),
          ),
          // 分隔线
          Container(
            height: 1,
            color: scheme.outlineVariant.withValues(alpha: 0.3),
          ),
          // 主体:横向滚动 + highlighter widget。
          // 限高 400px 避免长代码撑爆 ListView(legacy 同套路);
          // 含行号列(legacy 同套路),保持基线对齐 + 选择 disabled。
          _CodeBlockBody(
            code: node.code,
            language: node.language,
            highlighter: highlighter,
            documentOrder: docOrderOf(node),
            chunkIndex: chunkIndex,
          ),
        ],
      ),
    );
  }

  Widget buildQuoteCard(BuildContext context, QuoteCardNode node) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final baseBody = _bodyStyle(context);
    final quoteBodyStyle = baseBody.copyWith(
      color: scheme.onSurfaceVariant,
      fontSize: baseBody.fontSize! * 0.93,
    );
    Widget layout({
      Widget? trailing,
      Widget? body,
      Widget? footer,
      VoidCallback? onOpen,
      Color? categoryColor,
      String? floorLabel,
      bool disableSource = false,
      bool isCrossTopic = false,
    }) {
      final disabled = disableSource || node.sourceMissing || screenshotMode;
      final open = disabled ? null : onOpen ?? _linkTap(context, node.titleHref);
      final titleStyle = baseBody.copyWith(
        color: scheme.onSurface,
        fontSize: baseBody.fontSize != null ? baseBody.fontSize! * 0.96 : 14,
        height: 1.35,
        fontWeight: FontWeight.w600,
      );
      final titleInlines = node.titleInlines;
      final titleLink = titleInlines.length == 1 ? titleInlines.first : null;
      Widget? title;
      if (titleInlines.isNotEmpty) {
        title = InlineSpanText(
          inlines: titleLink is LinkRun ? titleLink.children : titleInlines,
          baseStyle: titleStyle,
          documentOrder: docOrderOf(node),
          chunkIndex: chunkIndex,
          flattener: _inlineFlattener,
          emojiImageBuilder: emojiImageBuilder,
          imageContentBuilder: imageContentBuilder,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        );
      } else if (node.titleText != null) {
        title = Text(
          node.titleText!,
          style: titleStyle,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
        );
      }
      if (body == null && node.children.isNotEmpty) {
        final factory = _compactCopy(baseTextStyle: quoteBodyStyle);
        body = factory.buildBlockList(context, node.children);
      }
      return RenderQuoteCard(
        quote: node,
        title: title,
        body: body,
        footer: footer,
        trailing: trailing,
        floorLabel: floorLabel,
        onOpen: open,
        isCrossTopic: isCrossTopic,
        avatarBuilder: quoteAvatarBuilder ?? defaultQuoteAvatarBuilder,
        onCategory: disabled ? null : _linkTap(context, node.categoryHref),
        categoryColor: categoryColor ?? _hexColor(node.categoryColor),
      );
    }
    final custom = quoteCardBuilder;
    return custom == null || screenshotMode
        ? layout()
        : custom(context, node, layout, quoteBodyStyle);
  }

  /// 块级剧透。只恢复揭示结果，遮罩动画由当前组件管理。
  Widget buildSpoilerBlock(BuildContext context, SpoilerBlockNode node) {
    return _SpoilerBlockWidget(
      nodeId: node.id,
      child: _compactCopy().buildBlockList(context, node.children),
    );
  }

  /// Onebox 卡片渲染。优先走主项目注入的 [oneboxBuilder](dispatch 到
  /// 6 种子 builder);返回 null 时 fallback 到子包内置通用卡片(对齐
  /// legacy `default_onebox_builder`:favicon + 来源 + 标题 + 描述 +
  /// 缩略图)。
  Widget buildOnebox(BuildContext context, OneboxNode node) {
    final custom = oneboxBuilder?.call(context, node);
    if (custom != null) return custom;
    return _DefaultOneboxCard(
      node: node,
      onTap: _linkTap(context, node.url),
    );
  }

  /// 校验 [node] 及其全部后代需要文档序的节点是否均已在解析期 [_docOrders] 表中
  /// 预分配序号；仅在表完整时才可安全延迟构树而不打乱兄弟节点的兜底递增序。
  bool _hasPreassignedDocOrders(BlockNode node) {
    if (_docOrders.isEmpty || !_docOrders.containsKey(node)) return false;
    return switch (node) {
      ListNode(:final items) => items.every(
        (item) =>
            _docOrders.containsKey(item) &&
            (item.children?.every(_hasPreassignedDocOrders) ?? true) &&
            (item.blocks?.every(_hasPreassignedDocOrders) ?? true),
      ),
      BlockquoteNode(:final children) ||
      QuoteCardNode(:final children) ||
      SpoilerBlockNode(:final children) ||
      CalloutNode(:final children) ||
      DetailsNode(:final children) ||
      PolicyNode(:final children) => children.every(_hasPreassignedDocOrders),
      TableNode(:final rows) => rows.every(
        (row) => row.every(
          (cell) => cell.children.every(_hasPreassignedDocOrders),
        ),
      ),
      DefinitionListNode(:final items) => items.every(
        (item) =>
            _docOrders.containsKey(item) &&
            item.definitions.every(
              (dd) => dd.every(_hasPreassignedDocOrders),
            ),
      ),
      FootnotesSectionNode(:final entries) =>
        entries.isEmpty ||
            (footnoteTapHandler != null && !screenshotMode) ||
            entries.every(_docOrders.containsKey),
      _ => true,
    };
  }

  /// 折叠块渲染 — `<details>`。
  ///
  /// 视觉对齐 legacy `details_builder.dart`:
  ///   外:outline 边框 + 圆角 8
  ///   头:可点击灰底 + 旋转箭头(0 → 0.25 turns)+ summary 文本
  ///   体:具备解析期预分配 docOrder 表时折叠态惰性不构树；展开 heightFactor
  ///      0→1 动画 200ms easeInOut，反向到 dismissed 后卸载正文。
  ///      无预分配顺序表的自定义工厂保留原立即构树时序，避免打乱兄弟 docOrder。
  ///
  /// 简化:不做 legacy 的 HtmlChunker 渐进式分块(子包 parser 比 fwfh
  /// 快 10x,首屏不卡顿,无必要)。
  Widget buildDetails(BuildContext context, DetailsNode node) {
    if (_hasPreassignedDocOrders(node)) {
      return _DetailsWidget(
        nodeId: node.id,
        aiGenerated: node.aiGenerated,
        summary: node.summary,
        initiallyOpen: node.initiallyOpen,
        bodyBuilder: (bodyContext) =>
            _compactCopy().buildBlockList(bodyContext, node.children),
      );
    }

    // 无预分配 docOrder 表时同步构建正文，保持原文档序。
    final eagerBody = _compactCopy().buildBlockList(context, node.children);
    return _DetailsWidget(
      nodeId: node.id,
      aiGenerated: node.aiGenerated,
      summary: node.summary,
      initiallyOpen: node.initiallyOpen,
      bodyBuilder: (_) => eagerBody,
    );
  }

  /// Obsidian Callout 渲染 — `<blockquote>[!type]+title</blockquote>`。
  ///
  /// 视觉对齐 legacy `callout_builder.dart`:
  ///   主色 @ 10% 背景 + 左 3px 主色竖条 + 右上右下圆角 4
  ///   头:Row(icon 18 + 标题 titleSmall(主色)+ 可折叠箭头)
  ///   体:Padding(14, 8, 14, 12) + 次要正文色
  ///   可折叠:头部 InkWell + heightFactor 200ms easeIn + 箭头 0→0.5 turns
  ///
  /// 简化:不支持 titleHtml(legacy 几乎都是纯文本标题);[CalloutKind.unknown]
  /// 时用 typeRaw 首字母大写作为默认标题(对齐 legacy 兜底分支)。
  Widget buildCallout(
    BuildContext context,
    CalloutNode node, {
    BlockNode? previous,
    BlockNode? next,
    bool trimTop = false,
    bool trimBottom = false,
  }) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final config = _calloutConfigFor(
      node.kind,
      node.typeRaw,
      FluxdoRenderPalette.of(theme),
    );
    // 内容是否为空(空时不渲染 body,且头部不留 8px 底 padding)
    final hasBody = node.children.isNotEmpty;
    final foldable = node.foldable;

    final titleText = node.title?.isNotEmpty == true
        ? node.title!
        : config.defaultTitle;
    final titleStyle = theme.textTheme.titleSmall?.copyWith(
      fontWeight: FontWeight.w500,
      color: config.color,
    );

    // 标题 widget:有 inline(保留链接/格式)→ InlineSpanText(链接可点),复用
    // callout 自己那个**未被任何文本框占用**的 docOrder(容器本身不出文本框),
    // 避免选区 id 冲突;否则纯文本 Text(默认标题 / 无格式自定义标题)。
    final hasTitleInlines = node.titleInlines?.isNotEmpty == true;
    final Widget titleWidget = hasTitleInlines
        ? InlineSpanText(
            inlines: node.titleInlines!,
            baseStyle: titleStyle ?? const TextStyle(),
            documentOrder: docOrderOf(node),
            chunkIndex: chunkIndex,
            flattener: _inlineFlattener,
            linkHandler: linkHandler,
            onDownloadAttachment: onDownloadAttachment,
            emojiImageBuilder: emojiImageBuilder,
            mentionTapHandler: mentionTapHandler,
            imageContentBuilder: imageContentBuilder,
            footnoteTapHandler: footnoteTapHandler,
            localDateBuilder: localDateBuilder,
            mathInlineBuilder: mathInlineBuilder,
            totalImagesInPost: totalImagesInPost,
          )
        : Text(titleText, style: titleStyle);

    final isFirst = !_continuesPrevious(node);
    final isLast = !_continuesNext(node);
    Widget? bodyWidget;
    if (hasBody) {
      final childFactory = _compactCopy(
        baseTextStyle: _bodyStyle(
          context,
        ).copyWith(color: scheme.onSurfaceVariant),
      );
      bodyWidget = Padding(
        padding: EdgeInsets.fromLTRB(14, isFirst ? 8 : 0, 14, isLast ? 12 : 0),
        child: childFactory.buildBlockList(
          context,
          node.children,
          previousBlock: previous,
          nextBlock: next,
          hasPreviousChunk: !isFirst,
          hasNextChunk: !isLast,
          trimTop: trimTop,
          trimBottom: trimBottom,
        ),
      );
    }

    if (foldable != null && bodyWidget != null) {
      return _FoldableCalloutWidget(
        nodeId: node.id,
        config: config,
        titleWidget: titleWidget,
        body: bodyWidget,
        initiallyExpanded: foldable,
      );
    }

    // 不可折叠 / 无内容形态(支持装饰下放位置感知)
    return ClipRSuperellipse(
      borderRadius: BorderRadius.only(
        topRight: isFirst ? FluxdoRenderShapes.current.radius(4) : Radius.zero,
        bottomRight: isLast
            ? FluxdoRenderShapes.current.radius(4)
            : Radius.zero,
      ),
      child: Container(
        decoration: BoxDecoration(
          color: config.color.withValues(alpha: 0.1),
          border: Border(left: BorderSide(color: config.color, width: 3)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // 标题头只在首片(whole / first)出现。
            if (isFirst)
              Padding(
                padding: EdgeInsets.fromLTRB(12, 8, 12, hasBody ? 0 : 8),
                child: _CalloutTitleRow(
                  config: config,
                  titleWidget: titleWidget,
                  foldable: false,
                ),
              ),
            ?bodyWidget,
          ],
        ),
      ),
    );
  }

  /// 图片网格渲染 — `<div class="d-image-grid">`(对齐 legacy
  /// `image_grid_builder.dart`)。
  ///
  /// 视觉:
  ///   主体:LayoutBuilder + Wrap(spacing 6, runSpacing 6)
  ///     列宽 = (avail - (cols-1)*6) / cols
  ///     瓦片高 = 宽 * (h/w) clamp 80..300;无尺寸时 = 宽 * 0.75
  ///   瓦片:ClipRSuperellipse 圆角 4 + 走 imageContentBuilder(主项目同款渲染)
  ///
  /// **carousel 模式 fallback**:子包不实现真 carousel(legacy 含分页 /
  /// 计数器 / 预加载 / 手势 — 量大且依赖 visibility_detector)。降级为
  /// 单列大图垂直叠。主项目可通过自定义 NodeFactory 子类 override 实现。
  ///
  /// **lazy load**:子包不依赖 visibility_detector,瓦片不做 lazy load。
  /// 主项目 imageContentBuilder 内自管 LazyImage(主项目已实现)。
  Widget buildImageGrid(BuildContext context, ImageGridNode node) {
    if (node.images.isEmpty) return const SizedBox.shrink();
    final contentBuilder = imageContentBuilder ?? defaultImageContentBuilder;
    Widget builder(BuildContext context, ImageRun image, int total) {
      final href = image.linkHref;
      if (href == null || href.isEmpty) {
        return contentBuilder(context, image, total);
      }
      return ImageLinkScope(
        onTap: () => (linkHandler ?? defaultLinkHandler)(context, href),
        child: Builder(
          builder: (context) => contentBuilder(context, image, total),
        ),
      );
    }
    // carousel 形态:优先用主项目注入的真轮播(legacy buildImageCarousel —
    // 分页 / 计数器 / 预加载 / 画廊左右切);未注入或返回 null 时降级单列大图。
    if (node.mode == ImageGridMode.carousel) {
      final custom = imageGridBuilder?.call(context, node);
      if (custom != null) return custom;
      // fallback:单列 + 大图(子包不实现真 carousel,见类文档)。
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final img in node.images)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: ClipRSuperellipse(
                borderRadius: context.renderShapes.borderRadius(4),
                child: builder(context, img, totalImagesInPost),
              ),
            ),
        ],
      );
    }
    // 瀑布流(官方 columns.js + d-image-grid.scss 逐条对齐):
    // - <2 张不启用网格(官方 minCount=2 → data-disabled,退化普通图流);
    // - 列数:2/4 张图 2 列,其余 3 列(官方 count());cooked 带
    //   data-columns ≥3 时(web 运行时已分列的形态)尊重之;
    // - 分配:逐图放入**当前累计高度最短**的列(高度按宽高比累计);
    // - **列强制等高**(官方 flex-grow:1 + object-fit:cover):高度差
    //   平分给列内瓦片、cover 裁切吸收 —— 底边平齐是官方观感的关键,
    //   列尾错落的"纯瀑布"不是官方形态;
    // - 瓦片间距 6px(官方 $grid-column-gap)。
    if (node.images.length < 2) {
      return builder(context, node.images.single, totalImagesInPost);
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        const spacing = 6.0;
        final cols = gridColumnCount(
          node.images.length,
          node.columns,
          availableWidth: constraints.maxWidth,
        );
        final colWidth = (constraints.maxWidth - (cols - 1) * spacing) / cols;
        final columns = distributeGridImages(node.images, cols);
        final heights = gridEqualizedTileHeights(columns, colWidth, spacing);
        // 各列已经等高，直接复用布局结果，短网格和离屏截图无需监听。
        final height =
            heights.first.fold<double>(0, (a, b) => a + b) +
            (heights.first.length - 1) * spacing;
        final deferred =
            !screenshotMode &&
            height > (MediaQuery.maybeSizeOf(context)?.height ?? 0);
        final ranges = deferred
            ? List.filled(node.images.length, (0.0, 0.0))
            : null;

        List<Widget> buildColumn(int c) {
          var top = 0.0;
          final tiles = <Widget>[];
          for (var r = 0; r < columns[c].length; r++) {
            final height = heights[c][r];
            final (index, image) = columns[c][r];
            if (ranges != null) ranges[index] = (top, top + height);
            tiles.add(
              Padding(
                key: deferred ? ValueKey(index) : null,
                padding: EdgeInsets.only(
                  bottom: r == columns[c].length - 1 ? 0 : spacing,
                ),
                child: _GridTile(
                  image: image,
                  viewportIndex: deferred ? index : null,
                  tileHeight: height,
                  imageContentBuilder: builder,
                  totalImagesInPost: totalImagesInPost,
                ),
              ),
            );
            top += height + spacing;
          }
          return tiles;
        }

        final grid = Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            for (var c = 0; c < cols; c++) ...[
              if (c > 0) const SizedBox(width: spacing),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: buildColumn(c),
                ),
              ),
            ],
          ],
        );
        if (ranges == null) return grid;
        return ImageGridViewport(ranges: ranges, child: grid);
      },
    );
  }

  /// 懒加载视频渲染 — `<div class="lazy-video-container">`(对齐 legacy
  /// `lazy_video_builder.dart::_buildThumbnail`)。
  ///
  /// 视觉:
  ///   ClipRSuperellipse 圆角 8 + 黑底容器
  ///   主体:AspectRatio 16:9 缩略图 + 中央播放按钮(品牌色 60×42 圆角 8)
  ///   底部:标题栏(灰底 surfaceContainerHighest @ 0.5,可点跳 url)
  ///
  /// **优先调 [lazyVideoBuilder]**(主项目注入 webview iframe);
  /// 返回 null 时画内置缩略图卡片,点击通过 [linkHandler] 跳浏览器。
  Widget buildLazyVideo(BuildContext context, LazyVideoNode node) {
    final custom = lazyVideoBuilder?.call(context, node);
    // 平台 view(webview / video texture)在 macOS 桌面:鼠标 hover 经过时
    // Flutter MouseTracker 反复 hit-test + 重合成平台 view 导致闪烁
    // (flutter/flutter#53253 / #135999)。MouseRegion(opaque) 让 hover 在
    // Flutter 层被吸收、不反复穿透到平台 view;RepaintBoundary 隔离重绘。
    // 平台 view 的真实交互(播放控制 / webview)走 OS 层,不受影响。
    if (custom != null) {
      return RepaintBoundary(child: MouseRegion(opaque: true, child: custom));
    }
    return _LazyVideoThumbnailCard(
      node: node,
      onTap: _linkTap(context, node.url),
    );
  }

  /// iframe 渲染。优先调主项目 [iframeBuilder](注入真实 webview),
  /// 返回 null 时画内置占位卡(图标 + 域名 + "打开链接" 按钮,
  /// 点击通过 [linkHandler] 跳浏览器)。
  ///
  /// 子包不依赖 webview_flutter / flutter_inappwebview(平台插件量大)。
  Widget buildIframe(BuildContext context, IframeNode node) {
    final custom = iframeBuilder?.call(context, node);
    // 平台 view(webview / video texture)在 macOS 桌面:鼠标 hover 经过时
    // Flutter MouseTracker 反复 hit-test + 重合成平台 view 导致闪烁
    // (flutter/flutter#53253 / #135999)。MouseRegion(opaque) 让 hover 在
    // Flutter 层被吸收、不反复穿透到平台 view;RepaintBoundary 隔离重绘。
    // 平台 view 的真实交互(播放控制 / webview)走 OS 层,不受影响。
    if (custom != null) {
      return RepaintBoundary(child: MouseRegion(opaque: true, child: custom));
    }
    return _IframePlaceholderCard(
      node: node,
      onTap: _linkTap(context, node.src),
    );
  }

  /// 原生上传视频渲染。优先调主项目 [videoBuilder]（注入 chewie 真播放器），
  /// 返回 null 时画内置占位卡（封面/图标 + "播放视频"，点击通过 [linkHandler]
  /// 跳浏览器）。
  ///
  /// 子包不依赖 chewie/video_player（平台插件量大）。
  Widget buildVideo(BuildContext context, VideoNode node) {
    final custom = videoBuilder?.call(context, node);
    // 平台 view(webview / video texture)在 macOS 桌面:鼠标 hover 经过时
    // Flutter MouseTracker 反复 hit-test + 重合成平台 view 导致闪烁
    // (flutter/flutter#53253 / #135999)。MouseRegion(opaque) 让 hover 在
    // Flutter 层被吸收、不反复穿透到平台 view;RepaintBoundary 隔离重绘。
    // 平台 view 的真实交互(播放控制 / webview)走 OS 层,不受影响。
    if (custom != null) {
      return RepaintBoundary(child: MouseRegion(opaque: true, child: custom));
    }
    return _VideoPlaceholderCard(
      node: node,
      onTap: _linkTap(context, node.src),
    );
  }

  /// 原生上传音频渲染。优先调主项目 [audioBuilder]（注入 just_audio 音频条），
  /// 返回 null 时画内置占位卡（音乐图标 + 文件名,点击降级 [linkHandler]）。
  Widget buildAudio(BuildContext context, AudioNode node) {
    final custom = audioBuilder?.call(context, node);
    if (custom != null) return custom;
    return _AudioPlaceholderCard(
      node: node,
      onTap: _linkTap(context, node.src),
    );
  }

  /// 表格渲染 — `<table>`(对齐 legacy `table_builder.dart`)。
  ///
  /// 视觉:
  ///   外:Container outline 边框 + 圆角 8
  ///   水平 SingleChildScrollView(列宽超出屏幕宽时滚动)
  ///   表头:surfaceContainerHighest 灰底 + 加粗
  ///   每 cell:fixed 列宽(预算 60..200 clamp,前 10 行采样 TextPainter)
  ///   + 8px padding + 列右 1px 分隔线
  /// 表格渲染 — 极简横线风格 + 纯浏览器 `table-layout: auto` 列宽策略:
  ///   - 每列采样原生 `minIntrinsicWidth` (`min-content`) 与 `maxIntrinsicWidth` (`max-content`)
  ///   - `sum(max) <= W`:按自然宽紧凑展示; `sum(min) < W < sum(max)`:锁死视口宽按
  ///     `(max - min)` 比例分配并自动换行; `sum(min) >= W`:按 `min` 撑开并横向滚动
  ///   - 无外框、无列竖线、无表头灰底;表头保持正文色并加粗
  ///   - 分隔线统一 1px outlineVariant 挂在表体上(表体顶边 + 行间分隔,末行不封底);
  ///     仅含 thead 无 tbody 时天然无分隔线
  ///   - 首列左对齐正文、末列右贴齐,列间留白 16dp;横向可滚动方向边缘 16dp 柔渐隐
  ///   - 行数 > [HtmlChunker.tableScrollThreshold]:ListView.builder 行虚拟化 + 显示总行数
  ///
  /// cell 内子节点走 _compactCopy 渲染(消除嵌套 paragraph 多余 margin)。
  Widget buildTable(BuildContext context, TableNode node) {
    return _TableWidget(
      node: node,
      childFactory: _compactCopy(disableTableFullscreen: true),
      onOpenFullscreen: onOpenTableFullscreen,
    );
  }

  /// Discourse policy 渲染 — `<div class="policy">`(对齐 legacy
  /// `policy_builder.dart::_PolicyWidget`)。
  ///
  /// **优先 [policyBuilder]** — 主项目注入完整交互(接受/撤销按钮 +
  /// API 调用 + 已接受用户列表);返回 null 时画 fallback 卡片:
  ///   外:边框容器 + 圆角 8
  ///   body:子节点走 _compactCopy
  ///   footer:横分隔线 + 静态 acceptLabel 按钮(占位,无作用)
  Widget buildPolicy(BuildContext context, PolicyNode node) {
    final custom = policyBuilder?.call(context, node);
    if (custom != null) return custom;
    return _PolicyFallbackCard(node: node, childFactory: _compactCopy());
  }

  /// 投票块渲染 — `<div class="poll">`。
  ///
  /// **优先 [pollBuilder]** — 主项目接 legacy buildPoll(选项/票数/投票
  /// 交互 + API);返回 null 时画 fallback 占位卡(标题 + 接入提示)。
  Widget buildPoll(BuildContext context, PollNode node) {
    final custom = pollBuilder?.call(context, node);
    if (custom != null) return custom;
    return _PollFallbackCard(node: node);
  }

  /// 聊天记录渲染 — `<div class="chat-transcript">`。
  ///
  /// **优先 [chatTranscriptBuilder]** — 主项目接 legacy buildChatTranscript
  /// (头像/反应/线程/消息递归);返回 null 时画 fallback 卡。
  Widget buildChatTranscript(BuildContext context, ChatTranscriptNode node) {
    final custom = chatTranscriptBuilder?.call(context, node);
    if (custom != null) return custom;
    return _ChatTranscriptFallbackCard(node: node);
  }

  /// 块级数学公式渲染 — `<div class="math">`(对齐 legacy
  /// `math_builder.dart::buildMathBlock`)。
  ///
  /// 优先调主项目 [mathBlockBuilder](注入 flutter_math_fork.Math.tex);
  /// 返回 null 时画 fallback:Center + 水平 SingleChildScrollView
  /// + monospace `$latex$` 原文(对齐 legacy onErrorFallback)。
  Widget buildMathBlock(BuildContext context, MathBlockNode node) {
    if (node.latex.isEmpty) return const SizedBox.shrink();
    final custom = mathBlockBuilder?.call(context, node);
    if (custom != null) return custom;
    final theme = Theme.of(context);
    return Center(
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Text(
          r'$' + node.latex + r'$',
          style: TextStyle(
            fontFamily: 'FiraCode',
            fontFamilyFallback: const ['monospace', 'Menlo', 'Courier'],
            fontSize: 16,
            color: theme.colorScheme.onSurface.withValues(alpha: 0.7),
          ),
        ),
      ),
    );
  }

  /// 内容型 SVG 渲染 — `<svg viewBox>`(对齐 legacy `_buildInlineSvg`
  /// discourse_html_content_widget.dart:943)。
  ///
  /// 优先调主项目 [svgBuilder](注入 jovial_svg ScalableImage.fromSvgString +
  /// LayoutBuilder 等比铺满列宽);返回 null 时子包画 fallback 占位框
  /// (子包不绑 jovial_svg,无法真渲染矢量图)。
  Widget buildSvg(BuildContext context, SvgNode node) {
    if (node.svgSource.trim().isEmpty) return const SizedBox.shrink();
    final custom = svgBuilder?.call(context, node);
    if (custom != null) return custom;
    // 子包 fallback:不引 jovial_svg,只画占位(对齐 image/iframe fallback 风格)。
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Container(
      height: 96,
      alignment: Alignment.center,
      decoration: ShapeDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.3),
        shape: RoundedSuperellipseBorder(
          borderRadius: context.renderShapes.borderRadius(8),
          side: BorderSide(color: scheme.outlineVariant),
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.image_outlined, size: 28, color: scheme.onSurfaceVariant),
          const SizedBox(height: 4),
          Text(
            'SVG',
            style: theme.textTheme.labelSmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}

/// 懒加载视频品牌色(对齐 legacy `_LazyVideoAttributes.brandColor`)。
Color _brandColorFor(LazyVideoProvider p) => switch (p) {
  LazyVideoProvider.youtube => const Color(0xFFFF0000),
  LazyVideoProvider.vimeo => const Color(0xFF1AB7EA),
  LazyVideoProvider.tiktok => const Color(0xFF010101),
  LazyVideoProvider.other => const Color(0xFF666666),
};

/// 子包内置懒加载视频缩略图卡片(主项目不注入 lazyVideoBuilder 时的
/// fallback)。
class _LazyVideoThumbnailCard extends StatelessWidget {
  const _LazyVideoThumbnailCard({required this.node, required this.onTap});
  final LazyVideoNode node;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final brand = _brandColorFor(node.provider);
    return ClipRSuperellipse(
      borderRadius: context.renderShapes.borderRadius(8),
      child: Container(
        color: Colors.black,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            // 缩略图 + 中央播放按钮
            ContentTapTarget(
              onTap: onTap,
              child: Stack(
                alignment: Alignment.center,
                children: [
                  AspectRatio(
                    aspectRatio: 16 / 9,
                    child: node.thumbnailUrl.isNotEmpty
                        ? Image.network(
                            node.thumbnailUrl,
                            fit: BoxFit.cover,
                            errorBuilder: (_, _, _) =>
                                const _VideoPlaceholder(),
                          )
                        : const _VideoPlaceholder(),
                  ),
                  Container(
                    width: 60,
                    height: 42,
                    decoration: ShapeDecoration(
                      color: brand.withValues(alpha: 0.9),
                      shape: RoundedSuperellipseBorder(
                        borderRadius: context.renderShapes.borderRadius(8),
                      ),
                    ),
                    child: const Icon(
                      Icons.play_arrow_rounded,
                      color: Colors.white,
                      size: 32,
                    ),
                  ),
                ],
              ),
            ),
            if (node.title.isNotEmpty)
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
                color: scheme.surfaceContainerHighest.withValues(alpha: 0.5),
                child: Text(
                  node.title,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: node.url.isNotEmpty ? scheme.primary : null,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _VideoPlaceholder extends StatelessWidget {
  const _VideoPlaceholder();

  @override
  Widget build(BuildContext context) {
    return Container(
      color: Colors.black,
      child: const Center(
        child: Icon(
          Icons.video_library_outlined,
          size: 48,
          color: Colors.white54,
        ),
      ),
    );
  }
}

/// 网格中的单张图片瓦片 — 按 columnWidth 算高 + ClipRSuperellipse 圆角 + 内部
/// 走 imageContentBuilder。
class _GridTile extends StatelessWidget {
  const _GridTile({
    required this.image,
    required this.viewportIndex,
    required this.tileHeight,
    required this.imageContentBuilder,
    required this.totalImagesInPost,
  });

  final ImageRun image;
  final int? viewportIndex;

  /// 等高化后的瓦片高(gridEqualizedTileHeights 产出;与自然比例的差
  /// 由 cover 裁切吸收 —— 官方 flex-grow + object-fit:cover 同构)。
  final double tileHeight;

  final ImageContentBuilder imageContentBuilder;
  final int totalImagesInPost;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: tileHeight,
      child: ClipRSuperellipse(
        borderRadius: context.renderShapes.borderRadius(4),
        // 给 builder 产物 tight 瓦片约束(列 stretch 提供宽、SizedBox
        // 提供高),由主项目按 GridTileScope 标记以 BoxFit.cover 填满。
        // 不用 FittedBox(cover) 包自然尺寸图:那会让图内 Hero 量到
        // 「放大后未裁切的整图矩形」(溢出瓦片),开合飞行落点错误,
        // 落地瞬间瓦片 clip 显形 = 突然被裁切。
        child: GridTileScope(
          deferLoading: ImageGridViewport.deferLoading(context, viewportIndex),
          child: Builder(
            builder: (context) =>
                imageContentBuilder(context, image, totalImagesInPost),
          ),
        ),
      ),
    );
  }
}

/// 子包内置 Onebox 通用卡片(主项目不注入 builder 时的 fallback)。
///
/// 视觉对齐 legacy `default_onebox_builder.dart`:
///   外:Container 灰底 surfaceContainerHighest @ 0.5 + 圆角 8 + outline border
///   顶:来源行(favicon + sourceName)
///   主体:标题(titleMedium 加粗) + 描述(bodySmall onSurfaceVariant)
///     + 右侧缩略图 80x80(若有 thumbnailUrl)
class _DefaultOneboxCard extends StatelessWidget {
  const _DefaultOneboxCard({required this.node, required this.onTap});
  final OneboxNode node;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Container(
      decoration: ShapeDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.5),
        shape: RoundedSuperellipseBorder(
          borderRadius: context.renderShapes.borderRadius(8),
          side: BorderSide(color: scheme.outlineVariant, width: 1),
        ),
      ),
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: onTap,
          customBorder: RoundedSuperellipseBorder(borderRadius: context.renderShapes.borderRadius(8)),
          child: Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (node.sourceName != null || node.faviconUrl != null) ...[
                  _SourceRow(
                    faviconUrl: node.faviconUrl,
                    sourceName: node.sourceName,
                  ),
                  const SizedBox(height: 8),
                ],
                _Body(
                  title: node.title,
                  description: node.description,
                  thumbnailUrl: node.thumbnailUrl,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _SourceRow extends StatelessWidget {
  const _SourceRow({required this.faviconUrl, required this.sourceName});
  final String? faviconUrl;
  final String? sourceName;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Row(
      children: [
        if (faviconUrl != null && faviconUrl!.isNotEmpty) ...[
          // 子包不依赖任何 image provider,fallback 直接 Image.network
          // 主项目接入 oneboxBuilder 时会走 emojiImageProvider /
          // discourseImageProvider 体系,这里只是兜底
          SizedBox(
            width: 16,
            height: 16,
            child: Image.network(
              faviconUrl!,
              fit: BoxFit.contain,
              errorBuilder: (_, _, _) =>
                  Icon(Icons.public, size: 14, color: scheme.onSurfaceVariant),
            ),
          ),
          const SizedBox(width: 6),
        ],
        if (sourceName != null && sourceName!.isNotEmpty)
          Flexible(
            child: Text(
              sourceName!,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12, color: scheme.onSurfaceVariant),
            ),
          ),
      ],
    );
  }
}

class _Body extends StatelessWidget {
  const _Body({
    required this.title,
    required this.description,
    required this.thumbnailUrl,
  });
  final String? title;
  final String? description;
  final String? thumbnailUrl;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final hasThumb = thumbnailUrl != null && thumbnailUrl!.isNotEmpty;
    final textCol = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (title != null && title!.isNotEmpty) ...[
          Text(
            title!,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.w500,
            ),
          ),
          const SizedBox(height: 4),
        ],
        if (description != null && description!.isNotEmpty)
          Text(
            description!,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
      ],
    );
    if (!hasThumb) return textCol;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(child: textCol),
        const SizedBox(width: 12),
        ClipRSuperellipse(
          borderRadius: context.renderShapes.borderRadius(6),
          child: SizedBox(
            width: 80,
            height: 80,
            child: Image.network(
              thumbnailUrl!,
              fit: BoxFit.cover,
              errorBuilder: (_, _, _) => Container(
                color: theme.colorScheme.surfaceContainerHigh,
                alignment: Alignment.center,
                child: Icon(
                  Icons.broken_image_outlined,
                  size: 24,
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

///
/// 设计跟 legacy `_CodeBlockWidget.build` 对齐(简化版,无 mermaid /
/// 长按选择上下文):
/// - 行号列固定宽,与代码同步垂直滚动
/// - 代码区水平滚动,垂直 RawScrollbar
/// - 短代码自然撑开;超过 400px 高度后开始垂直滚
class _CodeBlockBody extends StatefulWidget {
  const _CodeBlockBody({
    required this.code,
    required this.language,
    required this.highlighter,
    required this.documentOrder,
    required this.chunkIndex,
  });

  final String code;
  final String? language;
  final CodeBlockHighlighter highlighter;
  final int documentOrder;
  final int chunkIndex;

  @override
  State<_CodeBlockBody> createState() => _CodeBlockBodyState();
}

class _CodeBlockBodyState extends State<_CodeBlockBody> {
  static final _vertical = RenderStateSlot<double>();
  static final _horizontal = RenderStateSlot<double>();
  late final ScrollController _vController;
  late final ScrollController _hController;
  late final _lineNumberVController = ScrollController(
    initialScrollOffset: _vController.initialScrollOffset,
    keepScrollOffset: false,
  );
  // 代码块可视外框(限高 SizedBox)的 key —— 给选区命中裁剪用(代码内容在
  // 内部滚动容器里,RenderParagraph 是完整内容尺寸,命中需裁到这个可视框)。
  final _viewportKey = GlobalKey();

  @override
  void initState() {
    super.initState();
    _vController = _vertical.controller(context, widget.documentOrder);
    _hController = _horizontal.controller(context, widget.documentOrder);
    _vController.addListener(_syncLineNumberScroll);
  }

  @override
  void dispose() {
    _vController.removeListener(_syncLineNumberScroll);
    _vController.dispose();
    _hController.dispose();
    _lineNumberVController.dispose();
    super.dispose();
  }

  void _syncLineNumberScroll() {
    if (_lineNumberVController.hasClients) {
      _lineNumberVController.jumpTo(_vController.offset);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final scheme = theme.colorScheme;

    final lines = widget.code.split('\n');
    final lineCount = lines.length;
    final padWidth = lineCount.toString().length;
    // 行号列宽 = 数字宽度(单字符 9px monospace 估算)+ 左右 padding 24
    final lineNumberWidth = padWidth * 9.0 + 24;

    // 估算高度:行高 13*1.5 = 19.5,+ 上下 padding 12*2
    const lineHeight = 13.0 * 1.5;
    const verticalPadding = 24.0;
    final contentHeight = lineCount * lineHeight + verticalPadding;
    final estimatedHeight = contentHeight.clamp(0.0, 400.0);

    final lineNumberStyle = TextStyle(
      fontFamily: 'FiraCode',
      fontFamilyFallback: const ['monospace', 'Menlo', 'Courier'],
      fontSize: 13,
      height: 1.5,
      color: isDark
          ? Colors.white.withValues(alpha: 0.35)
          : Colors.black.withValues(alpha: 0.35),
    );
    final borderColor = scheme.outlineVariant.withValues(alpha: 0.3);
    final thumbColor = (isDark ? Colors.white : Colors.black).withValues(
      alpha: 0.15,
    );

    return SizedBox(
      key: _viewportKey,
      height: estimatedHeight,
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 行号列(固定宽,跟随主体垂直滚)
          Container(
            width: lineNumberWidth,
            decoration: BoxDecoration(
              border: Border(right: BorderSide(color: borderColor)),
              color: isDark
                  ? Colors.white.withValues(alpha: 0.02)
                  : Colors.black.withValues(alpha: 0.02),
            ),
            child: SelectionContainer.disabled(
              child: ScrollConfiguration(
                behavior: ScrollConfiguration.of(
                  context,
                ).copyWith(scrollbars: false),
                child: SingleChildScrollView(
                  controller: _lineNumberVController,
                  physics: const NeverScrollableScrollPhysics(),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      vertical: 12,
                      horizontal: 8,
                    ),
                    child: Text(
                      List.generate(
                        lineCount,
                        (i) => (i + 1).toString().padLeft(padWidth),
                      ).join('\n'),
                      style: lineNumberStyle,
                      textAlign: TextAlign.right,
                    ),
                  ),
                ),
              ),
            ),
          ),
          // 代码内容(双向滚动:垂直主体 + 水平内嵌)
          Expanded(
            child: RawScrollbar(
              controller: _vController,
              thumbVisibility: false,
              thickness: 4,
              radius: FluxdoRenderShapes.current.radius(2),
              padding: const EdgeInsets.only(right: 2, top: 2, bottom: 2),
              thumbColor: thumbColor,
              child: SingleChildScrollView(
                controller: _vController,
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  controller: _hController,
                  padding: const EdgeInsets.all(12),
                  // 代码块选区:整块作为一个可选文本块注册,projection 是纯文本
                  // (code 原文),复制时带 language(```lang)。highlighter 输出
                  // 的 RichText plainText 应等于 code 原文 → 渲染偏移对齐。
                  child: SelectableTextBox(
                    projectionGetter: () => RenderTextProjection([
                      ProjectionEntry(
                        renderStart: 0,
                        renderLen: widget.code.length,
                        logicalText: widget.code,
                        kind: ProjectionKind.text,
                      ),
                    ]),
                    documentOrder: widget.documentOrder,
                    chunkIndex: widget.chunkIndex,
                    codeLanguage: widget.language,
                    clipBoundsKey: _viewportKey,
                    debugLabel: 'codeBlock',
                    child: widget.highlighter(
                      context,
                      widget.code,
                      widget.language,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 块级 spoiler 揭示交互 widget。
class _SpoilerBlockWidget extends StatefulWidget {
  const _SpoilerBlockWidget({required this.nodeId, required this.child});
  final String nodeId;
  final Widget child;

  @override
  State<_SpoilerBlockWidget> createState() => _SpoilerBlockWidgetState();
}

class _SpoilerBlockWidgetState extends State<_SpoilerBlockWidget>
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

  void _onTap() => revealSpoiler(_tapDownPosition, context.size ?? Size.zero);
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
    if (spoilerRevealed) {
      return widget.child;
    }
    // 未揭示:隐藏内容撑尺寸 + 上层遮罩(shader 粒子云 / reduce-motion 静态
    // 灰块)。点击触发涟漪揭开动画(Telegram 同款:圆形裁剪自点击处扩散,
    // 内容随圆扩大显形,遮罩同步淡出),动画结束才进入揭示态。
    final isDark = theme.brightness == Brightness.dark;
    // 遮罩必须不透明：页面有自定义背景时页面底色是透明的，取它会露出剧透内容
    final bg = theme.colorScheme.surface;
    final Widget mask = spoilerReduceMotion
        // reduce-motion:静态灰块遮罩(可见、隐内容,无动画)。
        ? DecoratedBox(
            decoration: ShapeDecoration(color: scheme.surfaceContainerHighest,shape: RoundedSuperellipseBorder(borderRadius: context.renderShapes.borderRadius(4), ),),
          )
        : RepaintBoundary(
            child: CustomPaint(
              painter: SpoilerEffectPainter(
                time: spoilerTime,
                seed: _seed,
                shader: _shader,
                isDark: isDark,
                backgroundColor: bg,
              ),
            ),
          );
    return ContentTapTarget(
      behavior: HitTestBehavior.opaque,
      onTapDown: (d) => _tapDownPosition = d.localPosition,
      onTap: _onTap,
      child: ClipRSuperellipse(
        borderRadius: context.renderShapes.borderRadius(4),
        child: Stack(
          fit: StackFit.passthrough,
          children: [
            // 内容层:遮蔽时不可见撑尺寸;揭开动画中随圆形裁剪逐步显形。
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
                child: widget.child,
              )
            else
              Visibility(
                visible: false,
                maintainSize: true,
                maintainAnimation: true,
                maintainState: true,
                child: widget.child,
              ),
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
      ),
    );
  }
}

Color? _hexColor(String? hex) {
  if (hex == null) return null;
  var h = hex.trim();
  if (h.startsWith('#')) h = h.substring(1);
  if (h.length == 3) {
    h = h.split('').map((c) => '$c$c').join(); // #RGB → RRGGBB
  }
  if (h.length == 6) h = 'ff$h'; // 补 alpha
  if (h.length != 8) return null;
  final v = int.tryParse(h, radix: 16);
  return v == null ? null : Color(v);
}

/// 代码块右上角的"复制"按钮,带 1.5s "已复制" 反馈。
class _CopyButton extends StatefulWidget {
  const _CopyButton({required this.code});
  final String code;

  @override
  State<_CopyButton> createState() => _CopyButtonState();
}

class _CopyButtonState extends State<_CopyButton> {
  bool _copied = false;

  Future<void> _copy() async {
    await Clipboard.setData(ClipboardData(text: widget.code));
    if (!mounted) return;
    setState(() => _copied = true);
    Future.delayed(const Duration(milliseconds: 1500), () {
      if (mounted) setState(() => _copied = false);
    });
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return TextButton.icon(
      onPressed: _copy,
      icon: Icon(_copied ? Icons.check_rounded : Icons.copy_rounded, size: 14),
      label: Text(
        _copied ? 'Copied' : 'Copy',
        style: const TextStyle(fontSize: 11),
      ),
      style: TextButton.styleFrom(
        foregroundColor: _copied ? scheme.primary : scheme.onSurfaceVariant,
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        minimumSize: const Size(0, 28),
        visualDensity: VisualDensity.compact,
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
    );
  }
}

/// 折叠块(details / callout)动画布局位移 hook。
///
/// 折叠展开是就地高度变化:在 forward 增长的 sliver 半场里头部天然钉住、
/// 内容向下展开;但在 center 双向列表的 **reverse 半场**里子项向远离
/// center 方向生长,展开会把头部顶出视口上方(视觉 = 点击后跳到内容
/// 底部)。子包不感知宿主的滚动结构,通过本 hook 把「动画正在改变高度
/// 的帧」通知宿主(每个动画帧的 build 期、布局前),由宿主武装自己的
/// 滚动锚定补偿把头部钉回原位;forward 半场位移为零,宿主补偿自动
/// no-op。不注入时为空操作,折叠行为不变。
abstract final class FoldShiftHook {
  /// 宿主注入的通知回调(如:武装滚动锚定哨兵)。
  static VoidCallback? onFrame;

  static void notify() => onFrame?.call();
}

/// 折叠块 stateful 交互 widget。
///
/// 折叠/展开:箭头旋转 0 → 0.25 turn + heightFactor 0 → 1,200ms easeInOut。
/// **懒构建**:折叠时不渲染 body widget(animation status = dismissed 时
/// 清掉 child),节省树深 + memory。
class _DetailsWidget extends StatefulWidget {
  const _DetailsWidget({
    required this.nodeId,
    required this.aiGenerated,
    required this.summary,
    required this.bodyBuilder,
    required this.initiallyOpen,
  });

  final String nodeId;
  final bool aiGenerated;
  final String summary;
  final WidgetBuilder bodyBuilder;
  final bool initiallyOpen;

  @override
  State<_DetailsWidget> createState() => _DetailsWidgetState();
}

class _DetailsWidgetState extends State<_DetailsWidget>
    with SingleTickerProviderStateMixin {
  static final _open = RenderStateSlot<bool>();
  late bool _isOpen;

  /// 是否构建 body widget(展开中或动画进行中为 true)
  late bool _buildBody;
  late AnimationController _controller;
  late Animation<double> _iconTurns;
  late Animation<double> _heightFactor;

  @override
  void initState() {
    super.initState();
    _isOpen = _open.read(context, widget.nodeId) ?? widget.initiallyOpen;
    _buildBody = _isOpen;
    _controller = AnimationController(
      value: _isOpen ? 1 : 0,
      duration: const Duration(milliseconds: 200),
      vsync: this,
    );
    _controller.addStatusListener(_handleAnimationStatus);
    // 每个动画帧通知宿主:高度即将在本帧布局中变化(reverse 半场钉头部用)
    _controller.addListener(FoldShiftHook.notify);
    _iconTurns = Tween<double>(
      begin: 0.0,
      end: 0.25,
    ).animate(CurvedAnimation(parent: _controller, curve: Curves.easeInOut));
    _heightFactor = CurvedAnimation(
      parent: _controller,
      curve: Curves.easeInOut,
    );
  }

  @override
  void dispose() {
    _controller.removeStatusListener(_handleAnimationStatus);
    _controller.removeListener(FoldShiftHook.notify);
    _controller.dispose();
    super.dispose();
  }

  void _handleAnimationStatus(AnimationStatus status) {
    if (status == AnimationStatus.dismissed) {
      setState(() => _buildBody = false);
    }
  }

  void _toggle() {
    setState(() {
      _isOpen = !_isOpen;
      _open.write(context, widget.nodeId, _isOpen);
      if (_isOpen) {
        _buildBody = true;
        _controller.forward();
      } else {
        _controller.reverse();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final borderColor = isDark
        ? scheme.outlineVariant.withValues(alpha: 0.5)
        : scheme.outline.withValues(alpha: 0.3);
    final headerBgColor = isDark
        ? scheme.surfaceContainerHigh
        : scheme.surfaceContainerLow;
    return Container(
      decoration: ShapeDecoration(
        shape: RoundedSuperellipseBorder(
          borderRadius: context.renderShapes.borderRadius(8),
          side: BorderSide(color: borderColor, width: 1),
        ),
      ),
      child: ClipRSuperellipse(
        borderRadius: context.renderShapes.borderRadius(7),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // 头:可点击 + 旋转箭头 + summary
            Material(
              color: headerBgColor,
              shape: RoundedSuperellipseBorder(borderRadius: BorderRadius.vertical(
                top: context.renderShapes.radius(7),
              )),
              child: InkWell(
                onTap: _toggle,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                  child: Row(
                    children: [
                      RotationTransition(
                        turns: _iconTurns,
                        child: Icon(
                          Icons.chevron_right,
                          size: 20,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(width: 4),
                      Expanded(
                        child: Text(
                          widget.summary.isEmpty ? 'Details' : widget.summary,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ),
                      if (widget.aiGenerated) const AiContentBadge(),
                    ],
                  ),
                ),
              ),
            ),
            // 体:折叠时不构建,展开动画
            if (_buildBody)
              ClipRect(
                child: AnimatedBuilder(
                  animation: _controller,
                  builder: (context, child) => Align(
                    alignment: Alignment.topLeft,
                    heightFactor: _heightFactor.value,
                    child: child,
                  ),
                  child: Container(
                    width: double.infinity,
                    decoration: BoxDecoration(
                      color: scheme.surface,
                      border: Border(
                        top: BorderSide(color: borderColor, width: 1),
                      ),
                    ),
                    padding: const EdgeInsets.all(12),
                    child: widget.bodyBuilder(context),
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

/// Callout 视觉配置 — 子包内置版本(13 大类 + unknown 兜底)。
///
/// 对齐 legacy `callout_config.dart::getCalloutConfig`,但:
/// - 不依赖 `app_icons`(子包零外部依赖原则),改用 Material `Icons.*`
/// - color 直接用 Material 命名色(与 legacy 同)
class _CalloutConfig {
  const _CalloutConfig({
    required this.color,
    required this.icon,
    required this.defaultTitle,
  });
  final Color color;
  final IconData icon;
  final String defaultTitle;
}

_CalloutConfig _calloutConfigFor(
  CalloutKind kind,
  String typeRaw,
  FluxdoRenderPalette palette,
) {
  switch (kind) {
    case CalloutKind.note:
      return _CalloutConfig(
        color: palette.blue,
        icon: Icons.edit_note_rounded,
        defaultTitle: 'Note',
      );
    case CalloutKind.summary:
      return _CalloutConfig(
        color: palette.cyan,
        icon: Icons.subject_rounded,
        defaultTitle: 'Summary',
      );
    case CalloutKind.info:
      return _CalloutConfig(
        color: palette.blue,
        icon: Icons.info_rounded,
        defaultTitle: 'Info',
      );
    case CalloutKind.todo:
      return _CalloutConfig(
        color: palette.blue,
        icon: Icons.check_circle_rounded,
        defaultTitle: 'Todo',
      );
    case CalloutKind.tip:
      return _CalloutConfig(
        color: palette.teal,
        icon: Icons.tips_and_updates_rounded,
        defaultTitle: 'Tip',
      );
    case CalloutKind.success:
      return _CalloutConfig(
        color: palette.green,
        icon: Icons.check_circle_rounded,
        defaultTitle: 'Success',
      );
    case CalloutKind.question:
      return _CalloutConfig(
        color: palette.orange,
        icon: Icons.help_rounded,
        defaultTitle: 'Question',
      );
    case CalloutKind.warning:
      return _CalloutConfig(
        color: palette.orange,
        icon: Icons.warning_amber_rounded,
        defaultTitle: 'Warning',
      );
    case CalloutKind.failure:
      return _CalloutConfig(
        color: palette.red,
        icon: Icons.close_rounded,
        defaultTitle: 'Failure',
      );
    case CalloutKind.danger:
      return _CalloutConfig(
        color: palette.red,
        icon: Icons.dangerous_rounded,
        defaultTitle: 'Danger',
      );
    case CalloutKind.bug:
      return _CalloutConfig(
        color: palette.red,
        icon: Icons.bug_report_rounded,
        defaultTitle: 'Bug',
      );
    case CalloutKind.example:
      return _CalloutConfig(
        color: palette.purple,
        icon: Icons.list_rounded,
        defaultTitle: 'Example',
      );
    case CalloutKind.quote:
      return _CalloutConfig(
        color: palette.grey,
        icon: Icons.format_quote_rounded,
        defaultTitle: 'Quote',
      );
    case CalloutKind.unknown:
      // 未知类型:typeRaw 首字母大写 + 灰色 + 引号图标
      final defaultTitle = typeRaw.isEmpty
          ? 'Note'
          : '${typeRaw[0].toUpperCase()}${typeRaw.substring(1)}';
      return _CalloutConfig(
        color: palette.grey,
        icon: Icons.format_quote_rounded,
        defaultTitle: defaultTitle,
      );
  }
}

/// Callout 标题行:icon + 标题 + 可选展开箭头 placeholder。
///
/// `foldable=true` 时由父 _FoldableCalloutWidget 替换为带旋转动画的箭头;
/// 这里只画静态版给"不可折叠"形态用。
class _CalloutTitleRow extends StatelessWidget {
  const _CalloutTitleRow({
    required this.config,
    required this.titleWidget,
    required this.foldable,
  });

  final _CalloutConfig config;
  final Widget titleWidget;

  /// 是否需要画展开箭头占位(不可折叠时 false,这里就不画)。
  /// 注意:可折叠形态有自己的 _FoldableCalloutWidget,这里 foldable=false。
  final bool foldable;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: [
        Icon(config.icon, size: 18, color: config.color),
        const SizedBox(width: 8),
        Expanded(child: titleWidget),
        if (foldable)
          Icon(
            Icons.expand_more_rounded,
            size: 18,
            color: config.color.withValues(alpha: 0.7),
          ),
      ],
    );
  }
}

/// 可折叠 Callout 交互 widget(对齐 legacy `FoldableCallout`)。
///
/// 头部 InkWell + 200ms easeIn:
/// - 箭头 RotationTransition 0 → 0.5 turns(对齐 legacy 行为)
/// - 内容 heightFactor 0 → 1(底部 padding 包含在 body 内)
///
/// 与 _DetailsWidget 不同点:
/// - 用 callout config 色块包外层(legacy 同)
/// - 内容用 ClipRect + Align 折叠,初始 _controller.value 按 initiallyExpanded
class _FoldableCalloutWidget extends StatefulWidget {
  const _FoldableCalloutWidget({
    required this.nodeId,
    required this.config,
    required this.titleWidget,
    required this.body,
    required this.initiallyExpanded,
  });

  final String nodeId;
  final _CalloutConfig config;
  final Widget titleWidget;
  final Widget body;
  final bool initiallyExpanded;

  @override
  State<_FoldableCalloutWidget> createState() => _FoldableCalloutWidgetState();
}

class _FoldableCalloutWidgetState extends State<_FoldableCalloutWidget>
    with SingleTickerProviderStateMixin {
  static final _open = RenderStateSlot<bool>();
  late bool _expanded;
  late AnimationController _controller;
  late Animation<double> _iconTurns;
  late Animation<double> _heightFactor;

  @override
  void initState() {
    super.initState();
    _expanded = _open.read(context, widget.nodeId) ?? widget.initiallyExpanded;
    _controller = AnimationController(
      value: _expanded ? 1 : 0,
      duration: const Duration(milliseconds: 200),
      vsync: this,
    );
    // 同 _DetailsWidget:动画帧高度变化通知宿主(reverse 半场钉头部)
    _controller.addListener(FoldShiftHook.notify);
    _iconTurns = Tween<double>(
      begin: 0.0,
      end: 0.5,
    ).animate(CurvedAnimation(parent: _controller, curve: Curves.easeIn));
    _heightFactor = CurvedAnimation(parent: _controller, curve: Curves.easeIn);
  }

  @override
  void dispose() {
    _controller.removeListener(FoldShiftHook.notify);
    _controller.dispose();
    super.dispose();
  }

  void _toggle() {
    setState(() {
      _expanded = !_expanded;
      _open.write(context, widget.nodeId, _expanded);
      if (_expanded) {
        _controller.forward();
      } else {
        _controller.reverse();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final config = widget.config;
    return ClipRSuperellipse(
      borderRadius: BorderRadius.only(
        topRight: context.renderShapes.radius(4),
        bottomRight: context.renderShapes.radius(4),
      ),
      child: Container(
        decoration: BoxDecoration(
          color: config.color.withValues(alpha: 0.1),
          border: Border(left: BorderSide(color: config.color, width: 3)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            InkWell(
              onTap: _toggle,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
                child: Row(
                  children: [
                    Icon(config.icon, size: 18, color: config.color),
                    const SizedBox(width: 8),
                    Expanded(child: widget.titleWidget),
                    RotationTransition(
                      turns: _iconTurns,
                      child: Icon(
                        Icons.expand_more_rounded,
                        size: 18,
                        color: config.color.withValues(alpha: 0.7),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            ClipRect(
              child: AnimatedBuilder(
                animation: _controller,
                builder: (context, child) => Align(
                  alignment: Alignment.topLeft,
                  heightFactor: _heightFactor.value,
                  child: child,
                ),
                child: widget.body,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 子包内置 iframe 占位卡(主项目不注入 iframeBuilder 时的 fallback)。
///
/// 视觉:Container 灰底 + 圆角 8 + outline,内部:
///   左:Icon(open_in_new_rounded)
///   中:Text(域名 / "嵌入内容")标题 + src 灰色副标
///   右:箭头图标(暗示可点)
class _IframePlaceholderCard extends StatelessWidget {
  const _IframePlaceholderCard({required this.node, required this.onTap});
  final IframeNode node;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final host = _extractHost(node.src);
    final title = node.title?.isNotEmpty == true ? node.title! : host;
    return Material(
      color: scheme.surfaceContainerHighest.withValues(alpha: 0.5),
      shape: RoundedSuperellipseBorder(
        borderRadius: context.renderShapes.borderRadius(8),
      ),
      child: InkWell(
        onTap: onTap,
        customBorder: RoundedSuperellipseBorder(
          borderRadius: context.renderShapes.borderRadius(8),
        ),
        child: Container(
          padding: const EdgeInsets.all(12),
          decoration: ShapeDecoration(
            shape: RoundedSuperellipseBorder(
              borderRadius: context.renderShapes.borderRadius(8),
              side: BorderSide(color: scheme.outlineVariant, width: 1),
            ),
          ),
          child: Row(
            children: [
              Icon(
                Icons.open_in_new_rounded,
                size: 22,
                color: scheme.onSurfaceVariant,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      title.isEmpty ? '嵌入内容' : title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                    if (node.src.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        node.src,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              Icon(
                Icons.chevron_right_rounded,
                size: 18,
                color: scheme.onSurfaceVariant,
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// 从 url 提 host(`https://www.example.com/path` → `example.com`),
  /// 失败兜底显示原 src。
  static String _extractHost(String src) {
    if (src.isEmpty) return '';
    final uri = Uri.tryParse(src);
    if (uri == null) return src;
    var host = uri.host;
    if (host.startsWith('www.')) host = host.substring(4);
    return host.isEmpty ? src : host;
  }
}

/// 原生上传视频占位卡（未注入 videoBuilder 时）。
///
/// 有封面 poster：画封面 + 中央播放按钮（对齐 lazy_video 卡片观感，AspectRatio
/// 16:9 黑底 + ClipRSuperellipse 圆角 8）；无封面：灰底卡 + 视频图标 + 文件名。
/// 整卡点击 → onTap（降级 linkHandler 跳浏览器）。
class _VideoPlaceholderCard extends StatelessWidget {
  const _VideoPlaceholderCard({required this.node, required this.onTap});
  final VideoNode node;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final hasPoster = node.poster != null && node.poster!.isNotEmpty;
    final aspect =
        (node.width != null &&
            node.height != null &&
            node.width! > 0 &&
            node.height! > 0)
        ? node.width! / node.height!
        : 16 / 9;
    if (hasPoster) {
      return ClipRSuperellipse(
        borderRadius: context.renderShapes.borderRadius(8),
        child: ContentTapTarget(
          onTap: onTap,
          child: Container(
            color: Colors.black,
            child: AspectRatio(
              aspectRatio: aspect,
              child: Stack(
                alignment: Alignment.center,
                fit: StackFit.expand,
                children: [
                  Image.network(
                    node.poster!,
                    fit: BoxFit.cover,
                    errorBuilder: (_, _, _) => Container(
                      color: Colors.black,
                      child: const Center(
                        child: Icon(
                          Icons.movie_rounded,
                          size: 48,
                          color: Colors.white54,
                        ),
                      ),
                    ),
                  ),
                  Container(
                    width: 60,
                    height: 42,
                    decoration: ShapeDecoration(
                      color: Colors.black.withValues(alpha: 0.55),
                      shape: RoundedSuperellipseBorder(
                        borderRadius: context.renderShapes.borderRadius(8),
                      ),
                    ),
                    child: const Icon(
                      Icons.play_arrow_rounded,
                      color: Colors.white,
                      size: 32,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }
    // 无封面：横条卡（同 _IframePlaceholderCard 观感）
    return Material(
      color: scheme.surfaceContainerHighest.withValues(alpha: 0.5),
      shape: RoundedSuperellipseBorder(
        borderRadius: context.renderShapes.borderRadius(8),
      ),
      child: InkWell(
        onTap: onTap,
        customBorder: RoundedSuperellipseBorder(
          borderRadius: context.renderShapes.borderRadius(8),
        ),
        child: Container(
          padding: const EdgeInsets.all(12),
          decoration: ShapeDecoration(
            shape: RoundedSuperellipseBorder(
              borderRadius: context.renderShapes.borderRadius(8),
              side: BorderSide(color: scheme.outlineVariant, width: 1),
            ),
          ),
          child: Row(
            children: [
              Icon(
                Icons.play_circle_outline_rounded,
                size: 24,
                color: scheme.onSurfaceVariant,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  node.src.isEmpty ? '视频' : node.src,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
              Icon(
                Icons.chevron_right_rounded,
                size: 18,
                color: scheme.onSurfaceVariant,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 原生上传音频占位卡（未注入 audioBuilder 时）。
/// 横条卡：音乐图标 + 文件名（title 优先，否则 src），点击 → onTap。
class _AudioPlaceholderCard extends StatelessWidget {
  const _AudioPlaceholderCard({required this.node, required this.onTap});
  final AudioNode node;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final label = (node.title != null && node.title!.isNotEmpty)
        ? node.title!
        : (node.src.isEmpty ? '音频' : node.src);
    return Material(
      color: scheme.surfaceContainerHighest.withValues(alpha: 0.5),
      shape: RoundedSuperellipseBorder(
        borderRadius: context.renderShapes.borderRadius(8),
      ),
      child: InkWell(
        onTap: onTap,
        customBorder: RoundedSuperellipseBorder(
          borderRadius: context.renderShapes.borderRadius(8),
        ),
        child: Container(
          padding: const EdgeInsets.all(12),
          decoration: ShapeDecoration(
            shape: RoundedSuperellipseBorder(
              borderRadius: context.renderShapes.borderRadius(8),
              side: BorderSide(color: scheme.outlineVariant, width: 1),
            ),
          ),
          child: Row(
            children: [
              Icon(
                Icons.audiotrack_rounded,
                size: 22,
                color: scheme.onSurfaceVariant,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ),
              Icon(
                Icons.chevron_right_rounded,
                size: 18,
                color: scheme.onSurfaceVariant,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// 表格渲染常量:极简横线/卡片网格双风格与自适应/固定列宽模式。
const double _kTableBorderWidth = TableColumnLayout.tableBorderWidth;
const double _kTableCardBorderRadius = 8;
const double _kTableScrollFadeWidth = 16;
const int _kTableTopFootnoteMinRows = 9;

/// 表格 widget — 支持极简横线与卡片网格两种视觉风格、自适应与固定限宽两种列宽策略，
/// 配合水平滚动边缘柔渐隐与大表格虚拟化。
///
/// childFactory 是 NodeFactory 的 compact 副本(消除 cell 内 paragraph
/// 多余 margin),build cell 时用它递归 build cell.children。
class _TableWidget extends StatefulWidget {
  const _TableWidget({
    required this.node,
    required this.childFactory,
    this.onOpenFullscreen,
  });
  final TableNode node;
  final NodeFactory childFactory;
  final TableFullscreenHandler? onOpenFullscreen;

  @override
  State<_TableWidget> createState() => _TableWidgetState();
}

class _TableWidgetState extends State<_TableWidget> {
  static final _vertical = RenderStateSlot<double>();
  ScrollController? _rows;

  TableNode get node => widget.node;
  NodeFactory get childFactory => widget.childFactory;

  @override
  void dispose() {
    _rows?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final renderStyle = FluxdoRenderStyle.of(theme);
    final isCard = renderStyle.tableStyle == FluxdoTableStyle.card;
    final isFixedWidth =
        renderStyle.tableWidthMode == FluxdoTableWidthMode.fixed;
    final borderColor = scheme.outlineVariant;
    final baseStyle = childFactory._bodyStyle(context);
    final textScaler = MediaQuery.textScalerOf(context);
    final headerBase = baseStyle.copyWith(
      fontWeight: FluxdoTypographySpec.emphasisWeight,
    );
    final headerChildFactory = childFactory._compactCopy(
      baseTextStyle: headerBase,
    );
    final whole = node.wholeTable;
    final bodyStyle = renderStyle.applyFontWeight(baseStyle);
    final headerStyle = renderStyle.applyFontWeight(headerBase);
    final metrics = TableColumnLayout.measure(
      whole,
      bodyStyle,
      headerStyle,
      textScaler,
      isFixedWidth: isFixedWidth,
    );

    // 分离 header / body
    final headerRow = node.hasHeader && node.rows.isNotEmpty
        ? node.rows.first
        : null;
    final bodyRows = node.hasHeader && node.rows.isNotEmpty
        ? node.rows.sublist(1)
        : node.rows;
    final hasBody = bodyRows.isNotEmpty;

    // 截图模式关掉行虚拟化 → 全渲染,避免离屏截图截断大表格。
    final showInfoBar =
        bodyRows.length > HtmlChunker.tableScrollThreshold &&
        !childFactory.screenshotMode;
    final tableAlign = node.textAlign;

    Widget buildTableContent(double? maxAvailableWidth) {
      final frameExtra = isCard ? _kTableBorderWidth * 2 : 0.0;
      final columnWidths = metrics.widthsFor(maxAvailableWidth, isCard: isCard);
      final totalWidth =
          columnWidths.fold<double>(0, (s, w) => s + w) + frameExtra;

      Widget? bodyWidget;
      if (hasBody) {
        final Widget rowsContent;
        if (showInfoBar) {
          // 大表格行虚拟化(viewport 外的行不构建)。
          // 不设 itemExtent —— cell 内容多行(bullet 列表 / 多段)时让每行按内容自然撑高。
          final maxHeight = MediaQuery.of(context).size.height * 0.6;
          rowsContent = SizedBox(
            height: maxHeight,
            child: ListView.builder(
              controller: _rows ??= _vertical.controller(context, node.id),
              itemCount: bodyRows.length,
              itemBuilder: (ctx, i) => _buildRow(
                ctx,
                bodyRows[i],
                columnWidths,
                borderColor,
                headerChildFactory: headerChildFactory,
                isCard: isCard,
                isHeader: false,
                hasBody: true,
                // 虚拟化分支下方有 infoBar(自带顶边),卡片模式下末行也不需要重复画底边。
                isLastRow: node.isLastSlice && i == bodyRows.length - 1,
                headerBackgroundColor: scheme.surfaceContainerHighest,
              ),
            ),
          );
        } else {
          rowsContent = Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (var i = 0; i < bodyRows.length; i++)
                _buildRow(
                  context,
                  bodyRows[i],
                  columnWidths,
                  borderColor,
                  headerChildFactory: headerChildFactory,
                  isCard: isCard,
                  isHeader: false,
                  hasBody: true,
                  isLastRow: node.isLastSlice && i == bodyRows.length - 1,
                  headerBackgroundColor: scheme.surfaceContainerHighest,
                ),
            ],
          );
        }
        // 分隔线统一 1px outlineVariant 挂在 tbody 上;
        // 仅含 thead 无 tbody 时不渲染 bodyWidget,天然无多余分隔线;
        // 卡片模式已有外框顶边,无表头时不再额外叠加顶边避免双线。
        final showBodyTopBorder =
            node.isFirstSlice && (!isCard || headerRow != null);
        bodyWidget = showBodyTopBorder
            ? DecoratedBox(
                decoration: BoxDecoration(
                  border: Border(
                    top: BorderSide(
                      color: borderColor,
                      width: _kTableBorderWidth,
                    ),
                  ),
                ),
                child: rowsContent,
              )
            : rowsContent;
      }

      final Widget headerAndBody = Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (headerRow != null)
            _buildRow(
              context,
              headerRow,
              columnWidths,
              borderColor,
              headerChildFactory: headerChildFactory,
              isCard: isCard,
              isHeader: true,
              hasBody: hasBody,
              isLastRow: !hasBody,
              headerBackgroundColor: scheme.surfaceContainerHighest,
            ),
          ?bodyWidget,
        ],
      );

      final Widget tableBox;
      if (isCard) {
        final corner = context.renderShapes.radius(_kTableCardBorderRadius);
        final radius = BorderRadius.vertical(
          top: node.isFirstSlice ? corner : Radius.zero,
          bottom: node.isLastSlice ? corner : Radius.zero,
        );
        final frame = ShapeDecoration(
          shape: RoundedSuperellipseBorder(
            borderRadius: radius,
            side: BorderSide(color: borderColor, width: _kTableBorderWidth),
          ),
        );
        final content = ClipRSuperellipse(
          borderRadius: radius,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              // 列分隔竖线整表通高绘制，避免 IntrinsicHeight 对含
              // LayoutBuilder / ListView 的单元格抛固有尺寸异常。
              CustomPaint(
                foregroundPainter: _TableColumnDividerPainter(
                  columnWidths: columnWidths,
                  color: borderColor,
                ),
                child: headerAndBody,
              ),
              if (showInfoBar)
                _buildInfoBar(context, theme, borderColor, node.rows.length),
            ],
          ),
        );
        if (node.isFirstSlice && node.isLastSlice) {
          tableBox = Container(
            width: totalWidth,
            decoration: frame,
            child: content,
          );
        } else {
          // 内部接缝把外框的横边移到裁剪区外，保留整表的左右边和首尾圆角。
          tableBox = SizedBox(
            width: totalWidth,
            child: Stack(
              children: [
                Positioned(
                  left: 0,
                  right: 0,
                  top: node.isFirstSlice ? 0 : -_kTableBorderWidth,
                  bottom: node.isLastSlice ? 0 : -_kTableBorderWidth,
                  child: DecoratedBox(decoration: frame),
                ),
                Padding(
                  padding: EdgeInsets.fromLTRB(
                    _kTableBorderWidth,
                    node.isFirstSlice ? _kTableBorderWidth : 0,
                    _kTableBorderWidth,
                    node.isLastSlice ? _kTableBorderWidth : 0,
                  ),
                  child: content,
                ),
              ],
            ),
          );
        }
      } else {
        tableBox = SizedBox(
          width: totalWidth,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              headerAndBody,
              if (showInfoBar)
                _buildInfoBar(context, theme, borderColor, node.rows.length),
            ],
          ),
        );
      }

      // 容器对齐下放(align 行为):表格盒子比视口窄时整体居中/靠右,
      // 超宽时仍可横向滚动(有限宽下 ConstrainedBox minWidth 撑满,Align 才生效)。
      final Widget scrollChild =
          (tableAlign != null &&
              maxAvailableWidth != null &&
              maxAvailableWidth.isFinite)
          ? ConstrainedBox(
              constraints: BoxConstraints(minWidth: maxAvailableWidth),
              child: Align(
                alignment: tableAlign == TextAlign.right
                    ? Alignment.centerRight
                    : Alignment.center,
                widthFactor: 1,
                child: tableBox,
              ),
            )
          : tableBox;

      final link = TableScrollLink.of(context, node);
      final scrollWidget = _HorizontalScrollEdgeFade(
        key: link == null ? null : ObjectKey(link),
        node: node,
        link: link,
        enabled: !childFactory.screenshotMode,
        child: scrollChild,
      );
      final fullscreenHandler = widget.onOpenFullscreen;
      if (fullscreenHandler == null || childFactory.screenshotMode) {
        return scrollWidget;
      }
      // 无底色极轻表注贴在表格底行下方靠右，不打断上文与表头的阅读流；
      // 超过 8 行的长表在表头上方靠右同步放同款极轻入口，一看到表头就能快速进全屏。
      final showTopAction =
          node.isFirstSlice && whole.rows.length >= _kTableTopFootnoteMinRows;
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (showTopAction)
            Align(
              alignment: Alignment.centerRight,
              child: _TableFootnoteAction(
                rowCount: whole.rows.length,
                columnCount: node.columnCount,
                isTop: true,
                onOpenFullscreen: () =>
                    fullscreenHandler(context, whole, childFactory),
              ),
            ),
          scrollWidget,
          if (node.isLastSlice)
            Align(
              alignment: Alignment.centerRight,
              child: _TableFootnoteAction(
                rowCount: whole.rows.length,
                columnCount: node.columnCount,
                onOpenFullscreen: () =>
                    fullscreenHandler(context, whole, childFactory),
              ),
            ),
        ],
      );
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final width = constraints.maxWidth;
        if (!width.isFinite) return buildTableContent(null);
        final content = buildTableContent(width);
        if (childFactory.screenshotMode) return content;
        return TableWarmupBoundary(
          sample: WarmupContext(
            baseStyle: bodyStyle,
            tableHeaderStyle: headerStyle,
            theme: theme,
            flattener: childFactory._inlineFlattener,
            env: ParagraphEnv.of(context),
            minWidth: width,
            maxWidth: width,
          ),
          child: content,
        );
      },
    );
  }

  Widget _buildRow(
    BuildContext context,
    List<TableCellData> row,
    List<double> columnWidths,
    Color borderColor, {
    required NodeFactory headerChildFactory,
    required bool isCard,
    required bool isHeader,
    required bool hasBody,
    required bool isLastRow,
    required Color headerBackgroundColor,
  }) {
    final rowWidget = TableContentRow(
      widths: columnWidths,
      padding: [
        for (var col = 0; col < row.length && col < node.columnCount; col++)
          TableColumnLayout.cellPadding(
            col: col,
            columnCount: node.columnCount,
            isCard: isCard,
            isHeader: isHeader,
            hasBody: hasBody,
          ),
      ],
      children: [
        for (final cell in row.take(node.columnCount))
          _buildCell(
            context,
            cell,
            isHeader || cell.isHeader ? headerChildFactory : childFactory,
          ),
      ],
    );
    // 表头行无底边(分隔线由 tbody 顶边承载);数据行末行不封底线,其余行底边 1px。
    // 行内不使用 IntrinsicHeight,避免 cell 内含 LayoutBuilder / ListView 时触发固有尺寸断言。
    final Color? bgColor = (isCard && isHeader) ? headerBackgroundColor : null;
    final Border? border = (isHeader || isLastRow)
        ? null
        : Border(
            bottom: BorderSide(color: borderColor, width: _kTableBorderWidth),
          );
    if (bgColor == null && border == null) return rowWidget;
    return DecoratedBox(
      decoration: BoxDecoration(color: bgColor, border: border),
      child: rowWidget,
    );
  }

  // 单段没有块间距，直接复用原段落渲染（含行内样式、交互和选区）。
  // 多段、列表、引用、内嵌表格等继续走完整的块级排版。
  Widget _buildCell(
    BuildContext context,
    TableCellData cell,
    NodeFactory factory,
  ) {
    final only = cell.children.singleOrNull;
    return only is ParagraphNode
        ? factory.build(context, only)
        : factory.buildBlockList(context, cell.children);
  }

  Widget _buildInfoBar(
    BuildContext context,
    ThemeData theme,
    Color borderColor,
    int totalRows,
  ) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.5),
        border: Border(top: BorderSide(color: borderColor, width: 1)),
      ),
      child: Text(
        'Table · $totalRows rows',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: theme.textTheme.bodySmall?.copyWith(
          color: theme.colorScheme.onSurfaceVariant,
        ),
        textAlign: TextAlign.center,
      ),
    );
  }
}

/// 表格底部的无底色极轻表注入口（如 `19×5 · ↗`），贴右排布且不参与正文选区；
/// 长表（> 8 行）也会在顶部复用于表头上方，方便无需滚到底即可秒进全屏。
class _TableFootnoteAction extends StatefulWidget {
  const _TableFootnoteAction({
    required this.rowCount,
    required this.columnCount,
    required this.onOpenFullscreen,
    this.isTop = false,
  });

  final int rowCount;
  final int columnCount;
  final VoidCallback onOpenFullscreen;
  final bool isTop;

  @override
  State<_TableFootnoteAction> createState() => _TableFootnoteActionState();
}

class _TableFootnoteActionState extends State<_TableFootnoteAction> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final fg = scheme.onSurfaceVariant.withValues(alpha: _hovered ? 0.92 : 0.6);

    return SelectionContainer.disabled(
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hovered = true),
        onExit: (_) => setState(() => _hovered = false),
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: widget.onOpenFullscreen,
          child: Padding(
            padding: widget.isTop
                ? const EdgeInsets.fromLTRB(8, 0, 2, 4)
                : const EdgeInsets.fromLTRB(8, 5, 2, 2),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '${widget.rowCount}×${widget.columnCount}',
                  style: TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w500,
                    color: fg,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  child: Text('·', style: TextStyle(fontSize: 11, color: fg)),
                ),
                Icon(Icons.open_in_full_rounded, size: 12.5, color: fg),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// 卡片网格表格的通高列分隔竖线绘制器。
class _TableColumnDividerPainter extends CustomPainter {
  const _TableColumnDividerPainter({
    required this.columnWidths,
    required this.color,
  });

  final List<double> columnWidths;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    if (columnWidths.length < 2) return;
    final paint = Paint()
      ..color = color
      ..strokeWidth = _kTableBorderWidth;
    var x = 0.0;
    for (var i = 0; i < columnWidths.length - 1; i++) {
      x += columnWidths[i];
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), paint);
    }
  }

  @override
  bool shouldRepaint(_TableColumnDividerPainter old) {
    if (old.color != color || old.columnWidths.length != columnWidths.length) {
      return true;
    }
    for (var i = 0; i < columnWidths.length; i++) {
      if (old.columnWidths[i] != columnWidths[i]) return true;
    }
    return false;
  }
}

/// 表格横向滚动容器:仅在左/右侧存在可继续滚动的溢出内容时,于该侧边缘绘制
/// [_kTableScrollFadeWidth] 宽的柔和透明渐隐,既消除硬切半字的割裂感,又提示可横滑。
/// 短表、单列铺满表或截图模式下零 saveLayer、零子树重建。
class _HorizontalScrollEdgeFade extends StatefulWidget {
  const _HorizontalScrollEdgeFade({
    super.key,
    required this.node,
    required this.link,
    required this.enabled,
    required this.child,
  });

  final TableNode node;
  final TableScrollLink? link;
  final bool enabled;
  final Widget child;

  @override
  State<_HorizontalScrollEdgeFade> createState() =>
      _HorizontalScrollEdgeFadeState();
}

class _HorizontalScrollEdgeFadeState extends State<_HorizontalScrollEdgeFade> {
  static final _horizontal = RenderStateSlot<double>();
  late final ScrollController _controller =
      widget.link?.controller() ??
      _horizontal.controller(context, widget.node.id);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final link = widget.link;
    final scroll = SingleChildScrollView(
      controller: _controller,
      scrollDirection: Axis.horizontal,
      physics: FluxdoRenderStyle.of(Theme.of(context)).tableScrollPhysics,
      clipBehavior: link != null ? Clip.none : Clip.hardEdge,
      child: widget.enabled
          ? _ScrollContentBoundary(controller: _controller, child: widget.child)
          : widget.child,
    );
    return _EdgeFadeMask(
      controller: widget.enabled ? _controller : null,
      background: TableBackgroundScope.opaqueColorOf(context, widget.node),
      child: link == null
          ? scroll
          : NotificationListener<ScrollNotification>(
              onNotification: link.isForwarded,
              child: ClipRect(
                clipper: const _TableSliceClipper(),
                child: scroll,
              ),
            ),
    );
  }
}

/// 横移后把内容与视口的裁剪、渐隐分开绘制。只竖滑经过的表格不增加合成层，
/// 真正横滑时只平移内容层，图片加载、选区等变化仍由单元格驱动重绘。
class _ScrollContentBoundary extends SingleChildRenderObjectWidget {
  _ScrollContentBoundary({required this.controller, required super.child})
    : super(key: ObjectKey(controller));

  final ScrollController controller;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderScrollContentBoundary(controller);
}

class _RenderScrollContentBoundary extends RenderProxyBox {
  _RenderScrollContentBoundary(this._controller);

  final ScrollController _controller;
  bool _moved = false;

  @override
  bool get isRepaintBoundary => _moved;

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    if (!_moved) _controller.addListener(_onMove);
  }

  @override
  void detach() {
    if (!_moved) _controller.removeListener(_onMove);
    super.detach();
  }

  void _onMove() {
    _controller.removeListener(_onMove);
    _moved = true;
    markNeedsCompositingBitsUpdate();
    markNeedsPaint();
  }
}

/// 行组可能结束在小数像素上，横向裁剪时给底部分隔线留出抗锯齿范围。
class _TableSliceClipper extends CustomClipper<Rect> {
  const _TableSliceClipper();

  @override
  Rect getClip(Size size) =>
      Rect.fromLTWH(0, 0, size.width, size.height + _kTableBorderWidth);

  @override
  bool shouldReclip(_TableSliceClipper oldClipper) => false;
}

class _EdgeFadeMask extends SingleChildRenderObjectWidget {
  const _EdgeFadeMask({
    required this.controller,
    required this.background,
    required super.child,
  });

  final ScrollController? controller;
  final Color? background;

  @override
  _RenderEdgeFadeMask createRenderObject(BuildContext context) =>
      _RenderEdgeFadeMask(controller, background);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderEdgeFadeMask renderObject,
  ) {
    renderObject
      ..controller = controller
      ..background = background;
  }
}

class _RenderEdgeFadeMask extends RenderProxyBox {
  _RenderEdgeFadeMask(this._controller, this._background);

  ScrollController? _controller;
  Color? _background;
  bool _fadeLeft = false;
  bool _fadeRight = false;

  set background(Color? value) {
    if (value == _background) return;
    final wasComposited = alwaysNeedsCompositing;
    _background = value;
    if (wasComposited != alwaysNeedsCompositing) {
      markNeedsCompositingBitsUpdate();
    }
    markNeedsPaint();
  }

  set controller(ScrollController? value) {
    if (identical(value, _controller)) return;
    if (attached) _controller?.removeListener(_syncFade);
    _controller = value;
    if (attached) _controller?.addListener(_syncFade);
    markNeedsLayout();
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _controller?.addListener(_syncFade);
  }

  @override
  void detach() {
    _controller?.removeListener(_syncFade);
    super.detach();
  }

  // 横向视口布局完成就有真实范围，首帧直接画出渐隐。行组进入列表时
  // 不必再等帧末回调重建滚动容器，横滑跨过阈值也只更新绘制。
  @override
  void performLayout() {
    super.performLayout();
    _syncFade();
  }

  void _syncFade() {
    final controller = _controller;
    final pos = controller != null && controller.hasClients
        ? controller.position
        : null;
    final overflow = pos != null &&
        pos.hasContentDimensions &&
        pos.hasPixels &&
        pos.maxScrollExtent > 1;
    final left = overflow && pos.pixels > 2;
    final right = overflow && pos.pixels < pos.maxScrollExtent - 2;
    if (left == _fadeLeft && right == _fadeRight) return;
    final wasComposited = alwaysNeedsCompositing;
    _fadeLeft = left;
    _fadeRight = right;
    if (wasComposited != alwaysNeedsCompositing) {
      markNeedsCompositingBitsUpdate();
    }
    markNeedsPaint();
  }

  @override
  bool get alwaysNeedsCompositing =>
      _background == null && (_fadeLeft || _fadeRight);

  @override
  void paint(PaintingContext context, Offset offset) {
    final child = this.child;
    if (child == null) return;
    if ((!_fadeLeft && !_fadeRight) || size.width <= 0) {
      layer = null;
      context.paintChild(child, offset);
      return;
    }
    final w = size.width;
    final fade = (_kTableScrollFadeWidth / w).clamp(0.0, 0.25);
    // 在不透明纯色底上，按 1 - 遮罩透明度叠回底色与 dstIn 渐隐等价。
    // 仅绘制两侧窄条，避免每个可见行组都为整块视口分配离屏缓冲。
    final background = _background;
    if (background != null) {
      layer = null;
      context.paintChild(child, offset);
      final width = w * fade;
      final canvas = context.canvas;
      void drawEdge(bool left) {
        final rect = Rect.fromLTWH(
          offset.dx + (left ? 0 : w - width),
          offset.dy,
          width,
          size.height,
        );
        final shader = LinearGradient(
          begin: left ? Alignment.centerLeft : Alignment.centerRight,
          end: left ? Alignment.centerRight : Alignment.centerLeft,
          colors: [background, background.withValues(alpha: 0)],
        ).createShader(rect);
        // 与 ShaderMaskLayer 一样按像素中心决定矩形覆盖范围，行组接缝不重复混色。
        canvas.drawRect(
          rect,
          Paint()
            ..isAntiAlias = false
            ..shader = shader,
        );
      }

      if (_fadeLeft) drawEdge(true);
      if (_fadeRight) drawEdge(false);
      return;
    }
    final fadeL = _fadeLeft ? fade : 0.0;
    final fadeR = _fadeRight ? fade : 0.0;
    final bounds = Offset.zero & size;
    final shader = LinearGradient(
      colors: [
        if (_fadeLeft) Colors.transparent else Colors.white,
        Colors.white,
        Colors.white,
        if (_fadeRight) Colors.transparent else Colors.white,
      ],
      stops: [0.0, fadeL, 1.0 - fadeR, 1.0],
    ).createShader(bounds);
    final maskLayer = (layer as ShaderMaskLayer?) ?? ShaderMaskLayer();
    maskLayer
      ..shader = shader
      ..maskRect = offset & size
      ..blendMode = BlendMode.dstIn;
    layer = maskLayer;
    context.pushLayer(maskLayer, _paintMaskedContent, offset);
  }

  void _paintMaskedContent(PaintingContext context, Offset offset) {
    // 渐隐层会按子树的实际绘制范围收缩。若首笔就是文字，字形顶端可能落在
    // 取整后的图层之外。先在空的遮罩层两角清空一个小方块，保留整块视口。
    final paint = Paint()..blendMode = BlendMode.clear;
    context.canvas.drawRect(offset & const Size.square(1), paint);
    context.canvas.drawRect(
      (offset + Offset(size.width - 1, size.height - 1)) & const Size.square(1),
      paint,
    );
    super.paint(context, offset);
  }
}

/// Discourse policy 区块 fallback 卡(主项目不注入 policyBuilder 时)。
///
/// 视觉对齐 legacy `_PolicyWidget`:
///   外:Container outline 边框 + 圆角 8
///   body padding 12,子节点走 compactCopy
///   footer:横分隔线 + Padding 12 + 静态 acceptLabel 按钮(无交互)
///
/// 主项目接 policyBuilder 后会替换整个 widget。
class _PolicyFallbackCard extends StatelessWidget {
  const _PolicyFallbackCard({required this.node, required this.childFactory});
  final PolicyNode node;
  final NodeFactory childFactory;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final accept = node.acceptLabel?.isNotEmpty == true
        ? node.acceptLabel!
        : '接受';
    return Container(
      decoration: ShapeDecoration(
        shape: RoundedSuperellipseBorder(
          borderRadius: context.renderShapes.borderRadius(8),
          side: BorderSide(color: scheme.outlineVariant, width: 1),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        children: [
          // body
          Padding(
            padding: const EdgeInsets.all(12),
            child: childFactory.buildBlockList(context, node.children),
          ),
          // 分隔线
          Container(
            height: 1,
            color: scheme.outlineVariant.withValues(alpha: 0.5),
          ),
          // footer:静态按钮(占位,主项目通过 policyBuilder 替换)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Row(
              children: [
                // 模拟"按钮"形态(轻度强调,无交互)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 6,
                  ),
                  decoration: ShapeDecoration(color: scheme.primary.withValues(alpha: 0.1),shape: RoundedSuperellipseBorder(borderRadius: context.renderShapes.borderRadius(6), ),),
                  child: Text(
                    accept,
                    style: TextStyle(
                      color: scheme.primary,
                      fontWeight: FontWeight.w500,
                      fontSize: 13,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    'Policy · 接入主项目后显示完整交互',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 投票块 fallback 占位卡(主项目不注入 pollBuilder 时)。
///
/// poll 数据在 API,子包拿不到,只能显示标题 + 接入提示。主项目接
/// pollBuilder 后会替换为带选项/票数/投票交互的真实 widget。
class _PollFallbackCard extends StatelessWidget {
  const _PollFallbackCard({required this.node});
  final PollNode node;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: ShapeDecoration(
        shape: RoundedSuperellipseBorder(
          borderRadius: context.renderShapes.borderRadius(8),
          side: BorderSide(color: scheme.outlineVariant, width: 1),
        ),
      ),
      child: Row(
        children: [
          Icon(Icons.bar_chart_rounded, size: 20, color: scheme.primary),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                if (node.title != null && node.title!.isNotEmpty)
                  Text(
                    node.title!,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                Text(
                  'Poll · 接入主项目后显示选项与投票',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// 聊天记录 fallback 卡(主项目不注入 chatTranscriptBuilder 时)。
///
/// 对齐 legacy chat_transcript_builder 的基础视觉:非 chained 时左侧 4px
/// 竖条 + 圆角;头像首字母 + 用户名 + 消息纯文本(strip HTML)。
/// 主项目接 builder 后会替换为带头像图/反应/线程/消息递归的完整 widget。
class _ChatTranscriptFallbackCard extends StatelessWidget {
  const _ChatTranscriptFallbackCard({required this.node});
  final ChatTranscriptNode node;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final messageText = _stripHtml(node.messagesHtml);
    return Container(
      decoration: ShapeDecoration(
        color: scheme.surfaceContainerHighest.withValues(alpha: 0.3),
        shape: RoundedSuperellipseBorder(
          borderRadius: node.isChained
              ? null
              : BorderRadius.only(
                  topRight: context.renderShapes.radius(4),
                  bottomRight: context.renderShapes.radius(4),
                ),
          side: node.isChained
              ? BorderSide.none
              : (Border(left: BorderSide(color: scheme.outline, width: 4))).top,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (node.channelName != null && !node.isChained)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.tag_rounded,
                    size: 14,
                    color: scheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 4),
                  Text(
                    node.channelName!,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          Padding(
            padding: EdgeInsets.fromLTRB(
              12,
              node.isChained ? 8 : (node.channelName != null ? 4 : 8),
              12,
              0,
            ),
            child: Row(
              children: [
                CircleAvatar(
                  radius: 12,
                  backgroundColor: scheme.surfaceContainerHighest,
                  child: Text(
                    node.username.isNotEmpty
                        ? node.username.characters.first.toUpperCase()
                        : '?',
                    style: theme.textTheme.labelSmall,
                  ),
                ),
                const SizedBox(width: 8),
                Text(
                  '${node.username}:',
                  style: theme.textTheme.labelLarge?.copyWith(
                    color: scheme.onSurfaceVariant,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ],
            ),
          ),
          if (messageText.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
              child: Text(
                messageText,
                style: theme.textTheme.bodyMedium?.copyWith(
                  height: 1.5,
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
        ],
      ),
    );
  }

  /// 极简 strip HTML(fallback 显示纯文本用)。主项目 builder 走 htmlBuilder
  /// 递归渲染真 HTML,这里只是无 builder 时的兜底。
  static String _stripHtml(String html) {
    return html
        .replaceAll(RegExp(r'<[^>]*>'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
  }
}
