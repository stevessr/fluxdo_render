/// 容器壳(M5-B):可进入容器的编辑态装饰。
///
/// FluxdoEditor 按相邻块的 containers 公共前缀分组后,把组内子 widget
/// 交给本文件按帧类型包壳。**壳只是装饰**(竖条/底纹/边框/标题行),
/// 子块本体仍是正常 EditableParagraph —— 光标/选区/IME 完全不感知壳。
///
/// 视觉对照阅读端 NodeFactory 同类容器(quote 竖条灰底、spoiler 遮罩感
/// 底纹、details 折叠框、callout 彩条),编辑态一律**展开显示**(不折叠
/// 不遮蔽 —— 编辑时内容必须可见,对齐官方 rich editor 行为)。
library;

import 'package:material_ui/material_ui.dart';

import '../../config/render_palette.dart';
import '../../config/render_shapes.dart';
import '../../node/node.dart' show CalloutKind;
import '../../render/ai_content_badge.dart';
import '../model/editor_block.dart';
import 'editor_table_grid.dart' show kEditorSelfManagedRegion;

/// 把一组同容器子块包上对应装饰壳。
class EditorContainerShell extends StatelessWidget {
  const EditorContainerShell({
    super.key,
    required this.frame,
    required this.children,
    this.onTitleTap,
    this.onContextMenu,
    this.onSecondaryTapUp,
    this.onSelect,
    this.irActiveQuote = false,
    this.excerptLabel = 'Excerpt',
    this.tocLabel = 'Contents',
  });

  final String excerptLabel;
  final String tocLabel;
  final ContainerFrame frame;
  final List<Widget> children;

  /// 点壳标题行(details summary / callout 标题)→ 宿主弹原位编辑。
  /// null = 标题不可改(quote 的 username 行是引用元数据,不开放)。
  final VoidCallback? onTitleTap;
  final VoidCallback? onContextMenu;
  final GestureTapUpCallback? onSecondaryTapUp;

  /// 单击容器标题行选中整卡(如 QuoteCardFrame)；未传时 QuoteCardFrame
  /// 回退复用 [onTitleTap] 或 [onContextMenu]。
  final VoidCallback? onSelect;

  /// 即时渲染模式下，当前光标活跃块位于该 [QuoteFrame] 内时为 true；
  /// 在既有左侧 12px 内边距槽位内原位淡显 `>`，不改变内边距宽度与正文 X 坐标。
  final bool irActiveQuote;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final column = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: switch (frame) {
        QuoteFrame(aiGenerated: true) || QuoteCardFrame(aiGenerated: true) => [
          const Padding(
            padding: EdgeInsets.only(bottom: 4),
            child: AiContentBadge(framed: true),
          ),
          ...children,
        ],
        _ => children,
      },
    );

    switch (frame) {
      case QuoteFrame():
        // 阅读端 buildBlockquote 视觉:左 4px 竖条 + 浅灰底；
        // 统一 6px 容器圆角语言并补右边距，左侧 12px 内边距兼作透明长按/右键热区。
        final body = Padding(
          padding: const EdgeInsets.fromLTRB(12, 4, 12, 4),
          child: column,
        );
        return ClipRSuperellipse(
          borderRadius: context.renderShapes.borderRadius(6),
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: scheme.surfaceContainerHighest.withValues(alpha: 0.3),
              border: Border(
                left: BorderSide(color: scheme.outlineVariant, width: 4),
              ),
            ),
            child: onContextMenu == null
                ? body
                : Stack(
                    children: [
                      body,
                      Positioned(
                        left: 0,
                        top: 0,
                        bottom: 0,
                        width: 12,
                        child: _ShellContextHotspot(
                          key: const ValueKey('quote-frame-context-hotspot'),
                          onContextMenu: onContextMenu!,
                          onSecondaryTapUp: onSecondaryTapUp,
                        ),
                      ),
                    ],
                  ),
          ),
        );

      case QuoteCardFrame(:final username, :final displayName):
        // 阅读端 QuoteCard 视觉简化:灰底圆角 + 头部 username 行
        // (头像/徽章是服务端注入的展示字段,编辑态不渲染)
        final name = displayName ?? username;
        final cardBody = Padding(
          padding: const EdgeInsets.fromLTRB(12, 6, 12, 6),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (name.isNotEmpty)
                _TitleRow(
                  key: const ValueKey('quote-card-title-row'),
                  onTap: onSelect ?? onTitleTap ?? onContextMenu,
                  onContextMenu: onContextMenu,
                  onSecondaryTapUp: onSecondaryTapUp,
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Text(
                    '$name:',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
              column,
            ],
          ),
        );
        return ClipRSuperellipse(
          borderRadius: context.renderShapes.borderRadius(6),
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: scheme.surfaceContainerHighest.withValues(alpha: 0.35),
              border: Border(
                left: BorderSide(color: scheme.outlineVariant, width: 4),
              ),
            ),
            child: name.isEmpty && onContextMenu != null
                ? Stack(
                    children: [
                      cardBody,
                      Positioned(
                        left: 0,
                        top: 0,
                        bottom: 0,
                        width: 12,
                        child: _ShellContextHotspot(
                          key: const ValueKey('quote-card-context-hotspot'),
                          onContextMenu: onContextMenu!,
                          onSecondaryTapUp: onSecondaryTapUp,
                        ),
                      ),
                    ],
                  )
                : cardBody,
          ),
        );

      case TocFrame():
      case ExcerptFrame():
      case SpoilerFrame():
        final (key, icon, label) = switch (frame) {
          TocFrame() => ('toc', Icons.toc_rounded, tocLabel),
          ExcerptFrame() => ('excerpt', Icons.short_text_rounded, excerptLabel),
          _ => ('spoiler', Icons.visibility_off_outlined, '剧透'),
        };
        return DecoratedBox(
          decoration: ShapeDecoration(
            color: scheme.onSurface.withValues(alpha: 0.06),
            shape: RoundedSuperellipseBorder(
              borderRadius: context.renderShapes.borderRadius(6),
              side: BorderSide(
                color: scheme.outlineVariant.withValues(alpha: 0.6),
              ),
            ),
          ),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 6, 10, 6),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _TitleRow(
                  key: ValueKey('$key-frame-title-row'),
                  onTap: onSelect,
                  onContextMenu: onContextMenu,
                  onSecondaryTapUp: onSecondaryTapUp,
                  padding: const EdgeInsets.only(bottom: 4),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        icon,
                        size: 13,
                        color: scheme.onSurfaceVariant,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        label,
                        style: TextStyle(
                          fontSize: 11,
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                column,
              ],
            ),
          ),
        );

      case DetailsFrame(:final summary):
        // 编辑态 details:边框 + summary 标题行(恒展开;点标题改文案)
        return DecoratedBox(
          decoration: ShapeDecoration(
            shape: RoundedSuperellipseBorder(
              borderRadius: context.renderShapes.borderRadius(6),
              side: BorderSide(color: scheme.outlineVariant),
            ),
          ),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 6, 10, 6),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _TitleRow(
                  onTap: onTitleTap,
                  onContextMenu: onContextMenu,
                  onSecondaryTapUp: onSecondaryTapUp,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.arrow_drop_down,
                        size: 18,
                        color: scheme.onSurfaceVariant,
                      ),
                      Expanded(
                        child: Text(
                          summary.isEmpty ? '详情' : summary,
                          style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: scheme.onSurfaceVariant,
                          ),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      if ((frame as DetailsFrame).aiGenerated)
                        const Padding(
                          padding: EdgeInsets.only(left: 6, right: 4),
                          child: AiContentBadge(framed: true),
                        ),
                      if (onTitleTap != null)
                        Icon(
                          Icons.edit_outlined,
                          size: 13,
                          color: scheme.onSurfaceVariant.withValues(alpha: 0.6),
                        ),
                    ],
                  ),
                ),
                const SizedBox(height: 2),
                column,
              ],
            ),
          ),
        );

      case CalloutFrame(:final kind, :final typeRaw, :final title):
        // 阅读端 callout 视觉:主色底 10% + 左 4px 彩条 + 图标标题行
        // (色/图标映射走 FluxdoRenderPalette，与 node_factory._calloutConfigFor 同源)
        final (calloutColor, calloutIcon) = _calloutStyle(
          kind,
          FluxdoRenderPalette.of(theme),
        );
        final displayTitle = (title ?? '').isEmpty
            ? (typeRaw.isEmpty
                  ? ''
                  : typeRaw[0].toUpperCase() + typeRaw.substring(1))
            : title!;
        return ClipRSuperellipse(
          borderRadius: context.renderShapes.borderRadius(6),
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: calloutColor.withValues(alpha: 0.1),
              border: Border(left: BorderSide(color: calloutColor, width: 4)),
            ),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(12, 6, 12, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _TitleRow(
                    onTap: onTitleTap,
                    onContextMenu: onContextMenu,
                    onSecondaryTapUp: onSecondaryTapUp,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(calloutIcon, size: 16, color: calloutColor),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            displayTitle,
                            style: TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: calloutColor,
                            ),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        if (onTitleTap != null)
                          Icon(
                            Icons.edit_outlined,
                            size: 13,
                            color: calloutColor.withValues(alpha: 0.6),
                          ),
                      ],
                    ),
                  ),
                  column,
                ],
              ),
            ),
          ),
        );
    }
  }

  /// callout kind → (主题调色板语义色, 图标)，与 node_factory._calloutConfigFor 同源。
  static (Color, IconData) _calloutStyle(
    CalloutKind kind,
    FluxdoRenderPalette palette,
  ) => switch (kind) {
    CalloutKind.note => (palette.blue, Icons.edit_note_rounded),
    CalloutKind.summary => (palette.cyan, Icons.subject_rounded),
    CalloutKind.info => (palette.blue, Icons.info_rounded),
    CalloutKind.todo => (palette.blue, Icons.check_circle_rounded),
    CalloutKind.tip => (palette.teal, Icons.tips_and_updates_rounded),
    CalloutKind.success => (palette.green, Icons.check_circle_rounded),
    CalloutKind.question => (palette.orange, Icons.help_rounded),
    CalloutKind.warning => (palette.orange, Icons.warning_amber_rounded),
    CalloutKind.failure => (palette.red, Icons.close_rounded),
    CalloutKind.danger => (palette.red, Icons.dangerous_rounded),
    CalloutKind.bug => (palette.red, Icons.bug_report_rounded),
    CalloutKind.example => (palette.purple, Icons.list_rounded),
    CalloutKind.quote => (palette.grey, Icons.format_quote_rounded),
    CalloutKind.unknown => (palette.grey, Icons.format_quote_rounded),
  };
}

/// 壳标题行:可点或有上下文菜单时加 InkWell 反馈；不可点原样。
class _TitleRow extends StatelessWidget {
  const _TitleRow({
    super.key,
    required this.onTap,
    required this.child,
    this.onContextMenu,
    this.onSecondaryTapUp,
    this.padding = const EdgeInsets.symmetric(vertical: 2),
  });

  final VoidCallback? onTap;
  final Widget child;
  final VoidCallback? onContextMenu;
  final GestureTapUpCallback? onSecondaryTapUp;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final padded = padding == EdgeInsets.zero
        ? child
        : Padding(padding: padding, child: child);
    if (onTap == null && onContextMenu == null && onSecondaryTapUp == null) {
      return padded;
    }
    return MetaData(
      metaData: kEditorSelfManagedRegion,
      child: Material(
        type: MaterialType.transparency,
        child: InkWell(
          onTap: onTap,
          onLongPress: onContextMenu,
          onSecondaryTap: onSecondaryTapUp == null ? onContextMenu : null,
          onSecondaryTapUp: onSecondaryTapUp,
          customBorder: RoundedSuperellipseBorder(
            borderRadius: context.renderShapes.borderRadius(4),
          ),
          child: padded,
        ),
      ),
    );
  }
}

/// 无标题容器壳的左侧透明长按/右键热区，零视觉入侵。
class _ShellContextHotspot extends StatelessWidget {
  const _ShellContextHotspot({
    super.key,
    required this.onContextMenu,
    this.onSecondaryTapUp,
  });

  final VoidCallback onContextMenu;
  final GestureTapUpCallback? onSecondaryTapUp;

  @override
  Widget build(BuildContext context) => MetaData(
    metaData: kEditorSelfManagedRegion,
    child: GestureDetector(
      behavior: HitTestBehavior.opaque,
      onLongPress: onContextMenu,
      onSecondaryTap: onSecondaryTapUp == null ? onContextMenu : null,
      onSecondaryTapUp: onSecondaryTapUp,
      child: const SizedBox.expand(),
    ),
  );
}
