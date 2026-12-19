import 'package:material_ui/material_ui.dart';

import '../config/render_palette.dart';
import '../config/render_shapes.dart';
import '../config/render_style.dart';
import '../config/typography_spec.dart';
import '../node/node.dart';
import '../parser/paragraph_parser.dart';
import '../render/code_block_handler.dart';
import '../render/document_order.dart';
import '../render/emoji_handler.dart';
import '../render/footnote_handler.dart';
import '../render/audio_handler.dart';
import '../render/iframe_handler.dart';
import '../render/image_handler.dart';
import '../render/video_handler.dart';
import '../render/lazy_video_handler.dart';
import '../render/link_handler.dart';
import '../render/local_date_handler.dart';
import '../render/math_handler.dart';
import '../render/mention_handler.dart';
import '../render/node_factory.dart';
import '../render/onebox_handler.dart';
import '../render/policy_handler.dart';
import '../render/chat_transcript_handler.dart';
import '../render/poll_handler.dart';
import '../render/quote_avatar_handler.dart';
import '../render/quote_card.dart';
import '../render/svg_handler.dart';
import '../selection/selection_data.dart';
import '../selection/selection_geometry.dart';
import '../selection/selection_registry.dart';
import '../selection/selection_scope.dart';
import '../selection/selection_scope_registry.dart';
import 'render_interaction_state.dart';
import 'screenshot_mode.dart';
import 'scroll_replay.dart';
import 'selection_content_layer.dart';

/// 帖子渲染入口 widget。
///
/// 当前作用域(阶段 1):段落 + 标题 + 列表 + 引用块 + 分割线 + 代码块 +
/// 引用卡 + 行内 em/strong/br/text/link/inline_code/emoji/mention/image。
/// 其他节点(spoiler 等)按 docs/node_priority.md 顺序在后续阶段实现。
/// 未识别块级会 fallback 成段落 + textContent。
class FluxdoRender extends StatefulWidget {
  const FluxdoRender({
    super.key,
    required this.cookedHtml,
    this.parsedNodes,
    this.parser,
    this.factory,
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
    this.typographySpec,
    this.compact = false,
    this.screenshotMode = false,
    this.selectionEnabled = true,
    this.onQuoteRequest,
    this.onCopyQuoteRequest,
    this.onCopyToast,
    this.onDecryptRequest,
    this.decryptTextDetector,
    this.imageIndexOffset = 0,
    this.footnotesHtml,
    this.interactionState,
    this.selectionScopeId,
    this.chunkIndex = 0,
    this.chunkCount,
    this.previousBlock,
    this.nextBlock,
    this.trimTopMargin = false,
    this.trimBottomMargin = false,
    this.shrinkWrapWidth = false,
  });

  /// Discourse cooked HTML 内容。
  final String cookedHtml;

  /// 已解析好的节点。长帖分 chunk 时,调用方可在构建分段数据时一次性 parse,
  /// 再传给每个 FluxdoRender,避免 widget mount 时重复解析同一 chunk。
  ///
  /// 传入时节点内的 indexInPost / footnote content 应已按调用场景处理好;
  /// [cookedHtml] 仍保留用于 widget identity / 兼容旧调用。
  final List<BlockNode>? parsedNodes;

  /// 解析器,默认是 ParagraphParser。
  /// 后续可注入自定义实现做 dogfood / fixture 测试。
  final ParagraphParser? parser;

  /// 节点工厂,默认 NodeFactory()。
  /// 调用方可继承 NodeFactory 做场景化覆盖(用户卡 bio / AI 分享卡 等)。
  /// 注意:传 factory 时,factory 自带的 handlers 优先于本 widget 的
  /// 同名参数(避免双重注入)。
  final NodeFactory? factory;

  /// 链接点击 callback —— 主项目注入。优先级见 [factory] 文档。
  final LinkActionHandler? linkHandler;

  /// Emoji 图片 builder —— 主项目注入。优先级见 [factory] 文档。
  final EmojiImageBuilder? emojiImageBuilder;

  /// Mention chip 点击跳用户卡 callback —— 主项目注入。
  final MentionTapHandler? mentionTapHandler;

  /// 内容图片 builder —— 主项目注入,走主项目的 discourseImageProvider
  /// + gallery + lightbox + 长按菜单 等完整体系。
  final ImageContentBuilder? imageContentBuilder;

  /// 代码块高亮 builder —— 主项目注入,走 HighlighterService(highlight.js)
  /// + Mermaid 等。不传则纯 monospace。
  final CodeBlockHighlighter? codeBlockHighlighter;

  /// 代码块整块 override —— 主项目注入(mermaid 等语言整块换成图表容器)。
  /// 返回 null / 不传时走默认代码块外壳 + [codeBlockHighlighter]。
  final CodeBlockBuilder? codeBlockBuilder;
  final PluginBlockBuilder? pluginBlockBuilder;

  /// 代码块自定义卡片外壳(保留字符级选区) —— 主项目注入自定义顶栏/底色/交互。
  final CodeBlockCardBuilder? codeBlockCardBuilder;

  /// 引用卡头像 builder —— 主项目注入,走 SmartAvatar(鉴权 + CDN 重写)。
  /// 不传则首字母 chip。
  final QuoteAvatarBuilder? quoteAvatarBuilder;
  final QuoteCardBuilder? quoteCardBuilder;

  /// Onebox 卡片 builder —— 主项目注入,根据 OneboxKind dispatch 到 6 种
  /// 子 builder(github / video / social / tech / user / default)。
  /// 返回 null 时子包用内置通用卡片(标题 + 描述 + 缩略图)。
  final OneboxBuilder? oneboxBuilder;

  /// 图片网格 carousel builder —— 主项目注入,接 legacy buildImageCarousel
  /// (分页圆点 / >10 张计数器 / 正负 1 预加载 / 画廊左右切)。仅
  /// [ImageGridNode] 的 carousel 形态调用;返回 null 时子包 fallback 单列大图。
  final ImageGridBuilder? imageGridBuilder;

  /// 脚注点击 callback —— 主项目注入弹 popover/dialog 显示 contentHtml。
  /// 不传时仅 debugPrint(默认 [defaultFootnoteTapHandler])。
  final FootnoteTapHandler? footnoteTapHandler;

  /// 懒加载视频 builder —— 主项目注入 webview iframe 嵌入。
  /// 返回 null 时子包用内置缩略图卡片(点击 → linkHandler 跳浏览器)。
  final LazyVideoBuilder? lazyVideoBuilder;

  /// 嵌入 iframe builder —— 主项目注入 webview 真实渲染。
  /// 返回 null 时子包用内置占位卡(图标 + 域名 + 打开按钮)。
  final IframeBuilder? iframeBuilder;

  /// 原生上传视频 builder —— 主项目注入 chewie 真播放器（DiscourseVideoPlayer）。
  /// 返回 null 时子包用内置占位卡（封面/图标 + 点击降级 linkHandler）。
  final VideoBuilder? videoBuilder;

  /// 原生上传音频 builder —— 主项目注入 just_audio 音频条。
  /// 返回 null 时子包用内置占位卡（音乐图标 + 文件名 + 点击降级 linkHandler）。
  final AudioBuilder? audioBuilder;

  /// 本地日期 chip builder —— 主项目注入完整虚线下划线 + 时区换算 + popover。
  /// 返回 null 时子包用内置 fallback(服务端预渲染文本 + 时钟图标)。
  final LocalDateBuilder? localDateBuilder;

  /// Discourse policy builder —— 主项目注入完整交互(接受/撤销 + API +
  /// 已接受用户列表)。返回 null 时子包 fallback 渲染 body + 静态 footer 占位。
  final PolicyBuilder? policyBuilder;

  /// 投票块 builder —— 主项目接 legacy buildPoll(选项/票数/投票 + API)。
  /// 返回 null 时子包 fallback 占位卡。
  final PollBuilder? pollBuilder;

  /// 聊天记录 builder —— 主项目接 legacy buildChatTranscript。
  /// 返回 null 时子包 fallback 卡。
  final ChatTranscriptBuilder? chatTranscriptBuilder;

  /// 块级数学公式 builder —— 主项目接入 flutter_math_fork。
  /// 返回 null 时子包 fallback 用 monospace `$latex$` 原文。
  final MathBlockBuilder? mathBlockBuilder;

  /// 行内数学公式 builder —— 主项目接入 flutter_math_fork。
  /// 返回 null 时子包 fallback 用 monospace `$latex$` 原文。
  final MathInlineBuilder? mathInlineBuilder;

  /// 内容型 SVG builder —— 主项目接入 jovial_svg(ScalableImage.fromSvgString)。
  /// 返回 null 时子包 fallback 画占位框。
  final SvgBuilder? svgBuilder;

  /// 附件(a.attachment)下载 callback —— 主项目注入,带 href + 文件名,
  /// 接内置下载器(startDownload)。不传时附件点击降级到 [linkHandler]
  /// (主项目 launchContentLink 内部按 /uploads/ 路径仍能识别附件并下载/外开)。
  final AttachmentDownloadHandler? onDownloadAttachment;

  /// 表格点击全屏查看回调 —— 主项目注入。不传或截图模式下不显示全屏按钮。
  final TableFullscreenHandler? onOpenTableFullscreen;

  /// 正文基准文字样式。可覆盖档位的字号、行高等属性。
  /// 传 [factory] 时以 factory 自带的样式为准。
  final TextStyle? baseTextStyle;

  /// 正文排版档位。优先继承正文栏档位，否则按窗口宽度选择，收缩宽度时回退紧凑档。
  /// 传 [factory] 时使用工厂配置的档位。
  final FluxdoTypographySpec? typographySpec;

  /// 紧凑模式缩小段距，适用于预览和卡片。
  /// 传 [factory] 时以 factory 自带的 compact 为准。
  final bool compact;

  /// 截图 / 离屏渲染模式 —— 分享成图场景。透传给默认 [NodeFactory](关掉大表格
  /// 行虚拟化,全渲染),并在渲染树上包 [ScreenshotMode],让 mermaid 等懒加载
  /// builder 跳过 VisibilityDetector 立即出图。传 [factory] 时以 factory 自带为准。
  final bool screenshotMode;

  /// 是否启用自研选区(划词选中 → toolbar 复制/引用)。默认 true;
  /// 用户卡 bio 等场景可关掉(不挂手势层 + 高亮,零成本)。
  final bool selectionEnabled;

  /// 引用请求 —— toolbar 点「引用」时调,把选区 plainText 交回主项目。
  final QuoteRequestCallback? onQuoteRequest;

  /// 复制引用请求 —— toolbar 点「复制引用」时调,主项目拼 [quote=...] BBCode
  /// 进剪贴板(需 post 元数据,子包无法自拼)。null = 不显示该按钮。
  final QuoteRequestCallback? onCopyQuoteRequest;

  /// 复制完成 —— 子包复制到剪贴板后通知主项目弹 toast(可选)。
  final CopyToastCallback? onCopyToast;

  /// 「解密」回调与密文特征判定(主项目注入;null 时 toolbar 隐藏该按钮)
  final DecryptRequestCallback? onDecryptRequest;
  final DecryptTextDetector? decryptTextDetector;

  /// 图片 indexInPost 起始偏移(长帖分 chunk 时,该 chunk 之前所有 chunk 的
  /// 图片总数),使图片 heroTag / 画廊索引对齐整帖。整帖渲染时为 0。
  final int imageIndexOffset;

  /// 整帖脚注区源 html(分 chunk 时正文 chunk 不含帖尾脚注区,需额外传以保证
  /// 脚注点击取到内容)。整帖渲染时为 null。
  final String? footnotesHtml;

  /// 当前帖子实例持有的交互状态。同一正文的各分段传同一实例。
  /// 独立预览不传，截图不读取也不修改阅读状态。
  final RenderInteractionState? interactionState;

  /// 共享选区作用域 id(如 post.id)。非 null 时,同 id 的多个 FluxdoRender
  /// (长帖各 chunk)共享一个 SelectionController → 选区可跨 chunk。null 时
  /// 每个 FluxdoRender 自建独立选区(整帖渲染 / 用户卡等)。
  final Object? selectionScopeId;

  /// 该 FluxdoRender 在整帖里的 chunk 文档序号(长帖 sliver 分 chunk 时由主项目
  /// 传入,= chunk 文档顺序)。与块内 docOrder 组成全局选区文档序
  /// `SelectableBlockId(chunkIndex, docOrder)` → 跨 chunk 选区按逻辑序稳定排序。
  /// 整帖渲染(不分 chunk)时为 0。
  final int chunkIndex;

  /// 所属选区作用域的总分块数(长帖分块时传 `chunks.length`;整帖单段渲染时可省,
  /// 内部按 1 处理)。用于边缘自动滚精准识别是否已到本帖末尾。
  final int? chunkCount;

  /// 相邻分块的末块与首块。真实块边界需两边均传入相邻节点，
  /// 两边各承担同一折叠间距的一半。引用或 Callout 续片传入相邻容器节点。
  /// 已有调用仅传 [chunkIndex]/[chunkCount] 时按本侧节点保留半距。
  final BlockNode? previousBlock;
  final BlockNode? nextBlock;

  /// 把首/末块的上/下外边距裁成 0。长帖分块时,若本 chunk 是「被切断的单段落」
  /// 的延续(首块接上一片)或前段(末块接下一片),裁掉接缝侧边距 → 拼接处与
  /// 连续渲染一致(无缝)。真正块边界(如 `<p>` 之间)的 chunk 不设,保留间距。
  final bool trimTopMargin;
  final bool trimBottomMargin;

  /// 根块级列按内容宽度收缩(crossAxis=start)而非撑满(stretch)。
  /// 聊天气泡专用:让段落收到内容自然宽,外层 ConstrainedBox 封顶,
  /// 气泡贴合内容而非占满可用宽。默认 false(帖子/正文仍撑满,
  /// 保证代码块/分隔线/图片按全宽排布不变)。
  final bool shrinkWrapWidth;

  @override
  State<FluxdoRender> createState() => _FluxdoRenderState();
}

class _FluxdoRenderState extends State<FluxdoRender> {
  late List<BlockNode> _nodes;
  late int _totalImagesInPost;

  /// 节点/ListItem → 文档序(parse 后算,选区按它定全局视觉序)。
  Map<Object, int> _docOrders = const {};

  /// 当前 chunk 中每个非嵌套表格覆盖的文档序闭区间 `[startOrder, endOrder]`，
  /// 用于在选区落在表格内部时给悬浮工具栏提供「全屏表格」入口。
  List<({TableNode node, int startOrder, int endOrder})> _tableOrderRanges =
      const [];

  /// 最近一次构建正文列时使用的 [NodeFactory]，供选区工具栏打开全屏表格时派生单元格工厂。
  NodeFactory? _lastFactory;

  /// 自研选区控制器(selectionEnabled 时非 null)。
  /// scopeId 非 null 时为共享(SelectionScopeRegistry,跨 chunk),否则自建。
  SelectionController? _selectionController;
  bool _ownsController = false;

  /// 块级 widget 树缓存(Column 及其全部 factory.build 产物)。
  ///
  /// 输入不变时跨 rebuild 返回 identical 的 Column → Element.updateChild
  /// 看到相同 widget 直接跳过整棵内容子树的 rebuild(此前每次 build 新建
  /// NodeFactory + 重跑所有 block,任何 ancestor rebuild 都放大成全部
  /// 可见内容重建/重排版)。
  ///
  /// 失效时机:
  /// - _reparse(内容变了)
  /// - didUpdateWidget 检出渲染配置(handlers/样式/trim/chunkIndex)变化
  /// - 正文排版档位、主题、文字方向或视口高度变化。
  Widget? _cachedColumn;
  ThemeData? _cacheThemeRaw;
  _RenderThemeKey? _cacheThemeKey;
  TextDirection? _cacheDirectionality;
  double? _cacheViewportHeight;
  FluxdoTypographySpec? _cachedTypographySpec;
  bool? _cachedWrapWidth;

  @override
  void initState() {
    super.initState();
    _reparse();
    _acquireController();
  }

  /// selectionEnabled 时获取选区控制器:有 scopeId 用共享(跨 chunk),否则自建。
  void _acquireController() {
    if (!widget.selectionEnabled) return;
    final scopeId = widget.selectionScopeId;
    if (scopeId != null) {
      _selectionController = SelectionScopeRegistry.retain(scopeId);
      _ownsController = false;
    } else {
      _selectionController = SelectionController(SelectionRegistry());
      _ownsController = true;
    }
    _syncChunkCount();
  }

  void _syncChunkCount() {
    final registry = _selectionController?.registry;
    if (registry == null) return;
    if (widget.chunkCount != null) {
      registry.chunkCount = widget.chunkCount;
    } else if (widget.selectionScopeId == null) {
      registry.chunkCount = 1;
    }
  }

  void _releaseController() {
    final c = _selectionController;
    if (c == null) return;
    if (_ownsController) {
      c.dispose();
    } else if (widget.selectionScopeId != null) {
      SelectionScopeRegistry.release(widget.selectionScopeId!);
    }
    _selectionController = null;
    _ownsController = false;
  }

  @override
  void didUpdateWidget(covariant FluxdoRender oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.cookedHtml != widget.cookedHtml ||
        oldWidget.parsedNodes != widget.parsedNodes ||
        oldWidget.parser != widget.parser ||
        oldWidget.imageIndexOffset != widget.imageIndexOffset ||
        oldWidget.footnotesHtml != widget.footnotesHtml) {
      _reparse();
    } else if (_renderConfigChanged(oldWidget)) {
      _cachedColumn = null;
    }
    // selectionEnabled / scopeId 变化 → 重新获取控制器。
    if (oldWidget.selectionEnabled != widget.selectionEnabled ||
        oldWidget.selectionScopeId != widget.selectionScopeId) {
      _releaseController();
      _acquireController();
    } else if (oldWidget.chunkCount != widget.chunkCount) {
      _syncChunkCount();
    }
  }

  /// 除内容外,所有会进入 NodeFactory / factory.build 产物的配置项。
  /// 任一身份变化 → 块缓存失效(主项目 callbacks 按 post 缓存,稳态下全部
  /// identical,不会误失效)。
  bool _renderConfigChanged(FluxdoRender old) =>
      !identical(old.factory, widget.factory) ||
      !identical(old.linkHandler, widget.linkHandler) ||
      !identical(old.emojiImageBuilder, widget.emojiImageBuilder) ||
      !identical(old.mentionTapHandler, widget.mentionTapHandler) ||
      !identical(old.imageContentBuilder, widget.imageContentBuilder) ||
      !identical(old.codeBlockHighlighter, widget.codeBlockHighlighter) ||
      !identical(old.codeBlockBuilder, widget.codeBlockBuilder) ||
      !identical(old.pluginBlockBuilder, widget.pluginBlockBuilder) ||
      !identical(old.codeBlockCardBuilder, widget.codeBlockCardBuilder) ||
      !identical(old.quoteAvatarBuilder, widget.quoteAvatarBuilder) ||
      !identical(old.quoteCardBuilder, widget.quoteCardBuilder) ||
      !identical(old.oneboxBuilder, widget.oneboxBuilder) ||
      !identical(old.imageGridBuilder, widget.imageGridBuilder) ||
      !identical(old.footnoteTapHandler, widget.footnoteTapHandler) ||
      !identical(old.lazyVideoBuilder, widget.lazyVideoBuilder) ||
      !identical(old.iframeBuilder, widget.iframeBuilder) ||
      !identical(old.videoBuilder, widget.videoBuilder) ||
      !identical(old.audioBuilder, widget.audioBuilder) ||
      !identical(old.localDateBuilder, widget.localDateBuilder) ||
      !identical(old.policyBuilder, widget.policyBuilder) ||
      !identical(old.pollBuilder, widget.pollBuilder) ||
      !identical(old.chatTranscriptBuilder, widget.chatTranscriptBuilder) ||
      !identical(old.mathBlockBuilder, widget.mathBlockBuilder) ||
      !identical(old.mathInlineBuilder, widget.mathInlineBuilder) ||
      !identical(old.svgBuilder, widget.svgBuilder) ||
      !identical(old.onDownloadAttachment, widget.onDownloadAttachment) ||
      !identical(old.onOpenTableFullscreen, widget.onOpenTableFullscreen) ||
      old.baseTextStyle != widget.baseTextStyle ||
      old.typographySpec != widget.typographySpec ||
      old.shrinkWrapWidth != widget.shrinkWrapWidth ||
      old.compact != widget.compact ||
      old.screenshotMode != widget.screenshotMode ||
      old.chunkIndex != widget.chunkIndex ||
      old.chunkCount != widget.chunkCount ||
      old.previousBlock != widget.previousBlock ||
      old.nextBlock != widget.nextBlock ||
      old.trimTopMargin != widget.trimTopMargin ||
      old.trimBottomMargin != widget.trimBottomMargin;

  @override
  void reassemble() {
    // hot reload 后强制重建,渲染代码改动立即可见
    _cachedColumn = null;
    super.reassemble();
  }

  @override
  void dispose() {
    _releaseController();
    super.dispose();
  }

  void _reparse() {
    _nodes = widget.parsedNodes ??
        (widget.parser ?? ParagraphParser()).parse(
          widget.cookedHtml,
          imageIndexStart: widget.imageIndexOffset,
          footnotesHtml: widget.footnotesHtml,
        );
    _totalImagesInPost = countImageRuns(_nodes);
    _docOrders = assignDocumentOrder(_nodes);
    _tableOrderRanges = _collectTableOrderRanges(_nodes, _docOrders);
    _cachedColumn = null;
  }

  /// 收集顶层（含引用/折叠/列表内，不含表格嵌套子表）表格的文档序范围。
  static List<({TableNode node, int startOrder, int endOrder})>
      _collectTableOrderRanges(List<BlockNode> nodes, Map<Object, int> orders) {
    final result = <({TableNode node, int startOrder, int endOrder})>[];

    int maxOrderInBlock(BlockNode block, int currentMax) {
      var m = currentMax;
      final o = orders[block];
      if (o != null && o > m) m = o;
      switch (block) {
        case ListNode():
          for (final item in block.items) {
            final io = orders[item];
            if (io != null && io > m) m = io;
            if (item.children != null) {
              for (final sub in item.children!) {
                m = maxOrderInBlock(sub, m);
              }
            }
            if (item.blocks != null) {
              for (final b in item.blocks!) {
                m = maxOrderInBlock(b, m);
              }
            }
          }
        case BlockquoteNode(:final children):
        case QuoteCardNode(:final children):
        case SpoilerBlockNode(:final children):
        case CalloutNode(:final children):
        case DetailsNode(:final children):
        case PolicyNode(:final children):
          for (final c in children) {
            m = maxOrderInBlock(c, m);
          }
        case TableNode():
          for (final row in block.rows) {
            for (final cell in row) {
              for (final c in cell.children) {
                m = maxOrderInBlock(c, m);
              }
            }
          }
        case DefinitionListNode():
          for (final item in block.items) {
            final io = orders[item];
            if (io != null && io > m) m = io;
            for (final dd in item.definitions) {
              for (final c in dd) {
                m = maxOrderInBlock(c, m);
              }
            }
          }
        default:
          break;
      }
      return m;
    }

    void visit(BlockNode node) {
      if (node is TableNode) {
        final start = orders[node];
        if (start != null) {
          result.add((
            node: node,
            startOrder: start,
            endOrder: maxOrderInBlock(node, start),
          ));
        }
        // 不再递归进单元格内的嵌套子表，保持与正文字段全屏入口语义一致。
        return;
      }
      switch (node) {
        case ListNode():
          for (final item in node.items) {
            if (item.children != null) {
              for (final sub in item.children!) {
                visit(sub);
              }
            }
            if (item.blocks != null) {
              for (final b in item.blocks!) {
                visit(b);
              }
            }
          }
        case BlockquoteNode(:final children):
        case QuoteCardNode(:final children):
        case SpoilerBlockNode(:final children):
        case CalloutNode(:final children):
        case DetailsNode(:final children):
        case PolicyNode(:final children):
          for (final c in children) {
            visit(c);
          }
        case DefinitionListNode():
          for (final item in node.items) {
            for (final dd in item.definitions) {
              for (final c in dd) {
                visit(c);
              }
            }
          }
        default:
          break;
      }
    }

    for (final n in nodes) {
      visit(n);
    }
    return result;
  }

  VoidCallback? _resolveTableFullscreenForSelection(
    DocumentSelection selection,
  ) {
    final handler =
        widget.factory?.onOpenTableFullscreen ?? widget.onOpenTableFullscreen;
    if (handler == null || widget.screenshotMode || _tableOrderRanges.isEmpty) {
      return null;
    }

    TableNode? findTable(SelectableBlockId blockId) {
      if (blockId.chunkIndex != widget.chunkIndex) return null;
      final order = blockId.docOrder;
      for (final entry in _tableOrderRanges) {
        if (order >= entry.startOrder && order <= entry.endOrder) {
          return entry.node.wholeTable;
        }
      }
      return null;
    }

    final table =
        findTable(selection.base.blockId) ??
        findTable(selection.extent.blockId);
    if (table == null) return null;
    final cellFactory =
        (_lastFactory ?? widget.factory ?? NodeFactory()).withBaseTextStyle(
          null,
        );
    return () => handler(context, table, cellFactory);
  }

  /// 截图模式时在树上包 [ScreenshotMode],供 mermaid 等懒加载 builder 感知。
  Widget _wrapScreenshot(Widget child) => widget.screenshotMode
      ? ScreenshotMode(enabled: true, child: child)
      : child;

  @override
  Widget build(BuildContext context) {
    if (_nodes.isEmpty) {
      return const SizedBox.shrink();
    }
    final theme = Theme.of(context);
    final directionality = Directionality.of(context);
    final viewportHeight = MediaQuery.maybeSizeOf(context)?.height;
    var themeChanged = false;
    if (!identical(_cacheThemeRaw, theme)) {
      final nextThemeKey = _RenderThemeKey.fromTheme(theme);
      _cacheThemeRaw = theme;
      if (_cacheThemeKey != nextThemeKey) {
        _cacheThemeKey = nextThemeKey;
        themeChanged = true;
      }
    }
    if (themeChanged ||
        _cacheDirectionality != directionality ||
        _cacheViewportHeight != viewportHeight) {
      _cachedColumn = null;
      _cacheDirectionality = directionality;
      _cacheViewportHeight = viewportHeight;
    }

    final spec =
        widget.factory?.typographySpec ??
        widget.typographySpec ??
        FluxdoTypographyScope.maybeOf(context) ??
        (widget.shrinkWrapWidth
            ? FluxdoTypographySpec.compact
            : FluxdoTypographySpec.forWidth(
                MediaQuery.maybeSizeOf(context)?.width ?? 0,
              ));
    Widget column = _columnFor(
      context,
      spec,
      wrapWidth: widget.shrinkWrapWidth,
    );
    final interactions = widget.screenshotMode ? null : widget.interactionState;
    // 内嵌预览即使没有独立状态，也要隔断外层正文的节点编号。
    if (interactions != null ||
        context.getInheritedWidgetOfExactType<RenderInteractionScope>() !=
            null) {
      column = RenderInteractionScope(
        state: interactions,
        chunkIndex: widget.chunkIndex,
        child: column,
      );
    }

    final controller = _selectionController;
    if (controller == null) return _wrapScreenshot(column);
    if (!widget.screenshotMode &&
        widget.factory == null &&
        widget.parsedNodes != null &&
        (widget.chunkCount ?? 0) > 1 &&
        widget.selectionScopeId != null) {
      column = wrapScrollReplay(
        context,
        nodes: _nodes,
        document: interactions,
        selection: controller,
        chunk: widget.chunkIndex,
        style: (
          ObjectKey(theme),
          directionality,
          viewportHeight,
          spec,
          widget.baseTextStyle,
          widget.compact,
          widget.shrinkWrapWidth,
          widget.trimTopMargin,
          widget.trimBottomMargin,
          ObjectKey(widget.previousBlock),
          ObjectKey(widget.nextBlock),
          widget.chunkCount,
          widget.onOpenTableFullscreen != null,
        ),
        child: column,
      );
    }

    // 选区树:Scope 下传 controller 给各 InlineSpanText(注册 + 高亮),
    // 顶层手势层管长按选区,toolbar 弹复制/引用浮层。
    //
    // 关键:用 SelectionContainer.disabled 把内容从**外层系统 SelectionArea**
    // (主项目 topic_post_list 包了一层)里排除——否则 Text.rich 会自动参与
    // 外层系统选区,系统高亮抢先接管拖拽,自研手势层/toolbar 永远触发不了。
    // 自研选区直接用 RenderParagraph,不依赖 SelectionContainer,disabled 不影响它。
    return _wrapScreenshot(SelectionContainer.disabled(
      child: SelectionScope(
        controller: controller,
        child: SelectionContentLayer(
          controller: controller,
          chunkIndex: widget.chunkIndex,
          onQuoteRequest: widget.onQuoteRequest,
          onCopyQuoteRequest: widget.onCopyQuoteRequest,
          onCopyToast: widget.onCopyToast,
          onDecryptRequest: widget.onDecryptRequest,
          decryptTextDetector: widget.decryptTextDetector,
          resolveTableFullscreenAction: _resolveTableFullscreenForSelection,
          child: column,
        ),
      ),
    ));
  }

  Widget _columnFor(
    BuildContext context,
    FluxdoTypographySpec spec, {
    required bool wrapWidth,
  }) {
    if (_cachedTypographySpec != spec || _cachedWrapWidth != wrapWidth) {
      _cachedColumn = null;
      _cachedTypographySpec = spec;
      _cachedWrapWidth = wrapWidth;
    }
    return _cachedColumn ??= _buildColumn(context, spec, wrapWidth: wrapWidth);
  }

  Widget _buildColumn(
    BuildContext context,
    FluxdoTypographySpec spec, {
    required bool wrapWidth,
  }) {
    final factory =
        widget.factory ??
        NodeFactory(
          linkHandler: widget.linkHandler,
          emojiImageBuilder: widget.emojiImageBuilder,
          mentionTapHandler: widget.mentionTapHandler,
          imageContentBuilder: widget.imageContentBuilder,
          codeBlockHighlighter: widget.codeBlockHighlighter,
          codeBlockBuilder: widget.codeBlockBuilder,
          pluginBlockBuilder: widget.pluginBlockBuilder,
          codeBlockCardBuilder: widget.codeBlockCardBuilder,
          quoteAvatarBuilder: widget.quoteAvatarBuilder,
          quoteCardBuilder: widget.quoteCardBuilder,
          oneboxBuilder: widget.oneboxBuilder,
          imageGridBuilder: widget.imageGridBuilder,
          footnoteTapHandler: widget.footnoteTapHandler,
          lazyVideoBuilder: widget.lazyVideoBuilder,
          iframeBuilder: widget.iframeBuilder,
          videoBuilder: widget.videoBuilder,
          audioBuilder: widget.audioBuilder,
          localDateBuilder: widget.localDateBuilder,
          policyBuilder: widget.policyBuilder,
          pollBuilder: widget.pollBuilder,
          chatTranscriptBuilder: widget.chatTranscriptBuilder,
          mathBlockBuilder: widget.mathBlockBuilder,
          mathInlineBuilder: widget.mathInlineBuilder,
          svgBuilder: widget.svgBuilder,
          onDownloadAttachment: widget.onDownloadAttachment,
          onOpenTableFullscreen: widget.onOpenTableFullscreen,
          baseTextStyle: widget.baseTextStyle,
          typographySpec: spec,
          compact: widget.compact,
          screenshotMode: widget.screenshotMode,
          totalImagesInPost: _totalImagesInPost,
          chunkIndex: widget.chunkIndex,
          docOrders: _docOrders,
        );
    _lastFactory = factory;
    return factory.buildBlockList(
      context,
      _nodes,
      previousBlock: widget.previousBlock,
      nextBlock: widget.nextBlock,
      hasPreviousChunk: widget.chunkIndex > 0,
      hasNextChunk: widget.chunkIndex + 1 < (widget.chunkCount ?? 1),
      trimTop: widget.trimTopMargin,
      trimBottom: widget.trimBottomMargin,
      mainAxisSize: MainAxisSize.max,
      crossAxisAlignment: wrapWidth
          ? CrossAxisAlignment.start
          : CrossAxisAlignment.stretch,
    );
  }
}

/// 正文列缓存的主题值指纹:只比较真正影响 [NodeFactory] 产出的主题字段,
/// 避免 `Theme.of(context)` 本地化缓存被其他页面局部主题挤出后产生同值新
/// 实例,导致已渲染正文无故整棵重建。
@immutable
class _RenderThemeKey {
  const _RenderThemeKey({
    required this.brightness,
    required this.colorScheme,
    required this.textTheme,
    required this.cardColor,
    required this.dividerColor,
    required this.renderStyle,
    required this.renderPalette,
    required this.renderShapes,
  });

  factory _RenderThemeKey.fromTheme(ThemeData theme) => _RenderThemeKey(
        brightness: theme.brightness,
        colorScheme: theme.colorScheme,
        textTheme: theme.textTheme,
        cardColor: theme.cardTheme.color,
        dividerColor: theme.dividerColor,
        renderStyle: FluxdoRenderStyle.of(theme),
        renderPalette: FluxdoRenderPalette.of(theme),
        renderShapes: FluxdoRenderShapes.of(theme),
      );

  final Brightness brightness;
  final ColorScheme colorScheme;
  final TextTheme textTheme;
  final Color? cardColor;
  final Color dividerColor;
  final FluxdoRenderStyle renderStyle;
  final FluxdoRenderPalette renderPalette;
  final FluxdoRenderShapes renderShapes;

  @override
  bool operator ==(Object other) =>
      other is _RenderThemeKey &&
      other.brightness == brightness &&
      other.colorScheme == colorScheme &&
      other.textTheme == textTheme &&
      other.cardColor == cardColor &&
      other.dividerColor == dividerColor &&
      other.renderStyle == renderStyle &&
      other.renderPalette == renderPalette &&
      other.renderShapes == renderShapes;

  @override
  int get hashCode => Object.hash(
        brightness,
        colorScheme,
        textTheme,
        cardColor,
        dividerColor,
        renderStyle,
        renderPalette,
        renderShapes,
      );
}
