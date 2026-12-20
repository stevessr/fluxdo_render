/// 正文划词工具栏。操作、选区几何和根浮层生命周期共用，iOS 横向翻页，
/// 其余平台使用可展开的 Material 菜单。Android 额外接入系统文本处理操作。
library;

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import 'cupertino_selection_toolbar.dart';
import 'material_selection_toolbar.dart';
import 'selection_data.dart';
import 'selection_process_text.dart';
import 'selection_viewport_insets.dart';

class SelectionToolbar {
  SelectionToolbar({
    required this.context,
    required this.fromTouch,
    required this.onQuote,
    required this.onCopied,
    this.onCopyQuote,
    this.onSelectAll,
    this.onProcessTextDone,
    this.onDecrypt,
    this.decryptTextDetector,
    this.tableFullscreenActionResolver,
    this.tapRegionGroupId,
    this.copyQuoteLabel = '复制引用',
    this.quoteLabel = '引用',
    this.decryptLabel = '解密',
    this.tableFullscreenLabel = '全屏表格',
  });

  final BuildContext context;

  /// 创建选区时的输入方式。同一台设备可在触屏与鼠标之间切换。
  final bool fromTouch;

  /// 「引用」回调 —— 把选区纯文本交回主项目打开回复框。
  /// null = 不显示该按钮(未登录等无法引用的场景,仅保留复制类按钮)。
  final void Function(String plainText)? onQuote;
  final VoidCallback? onCopied;

  /// 「复制引用」回调 —— 把选区纯文本交回主项目拼 BBCode 进剪贴板。
  /// null = 不显示该按钮(主项目未接入时)。
  final void Function(String plainText)? onCopyQuote;

  /// 「全选」回调 —— 上层执行 SelectionNavigator.selectAll 并按输入方式决定
  /// 保持/收起 toolbar(对齐 SDK :1723-1729)。null = 不显示该按钮。
  final VoidCallback? onSelectAll;

  /// ProcessText 动作执行完毕(上层清选区,对齐 SDK 执行后 hideToolbar)。
  final VoidCallback? onProcessTextDone;

  /// 「解密」回调 —— 把选区纯文本交回主项目打开解密面板。
  /// null 或 [decryptTextDetector] 判定非密文时不显示该按钮。
  final DecryptRequestCallback? onDecrypt;

  /// 密文特征判定(主项目注入,与主项目 crypto 嗅探逻辑同源)。
  final DecryptTextDetector? decryptTextDetector;

  /// 解析当前选区命中的表格全屏打开动作；选区未命中表格或未注入全屏回调时返回 null。
  final VoidCallback? Function()? tableFullscreenActionResolver;

  /// 与内容层同一 TapRegion groupId —— 点 toolbar 不触发内容的 onTapOutside。
  final Object? tapRegionGroupId;

  final String copyQuoteLabel;
  final String quoteLabel;
  final String decryptLabel;
  final String tableFullscreenLabel;

  final ContextMenuController _menu = ContextMenuController();
  final _materialKey = GlobalKey<MaterialSelectionToolbarState>();

  /// 未展开的菜单不拦截 Esc，交回页面的快捷键处理。
  bool collapseOverflow() =>
      _menu.isShown &&
      _data?.globalRects.isNotEmpty == true &&
      (_materialKey.currentState?.collapse() ?? false);

  /// 当前选区数据(可变)—— 滚动时由 [reposition] 更新,builder 内读最新值
  /// 实时算坐标,markNeedsBuild 即重定位。
  SelectionData? _data;

  /// 竖直滞后补偿(本帧 scroll delta)——滚动时 export 几何滞后一帧,_build 把
  /// 竖直坐标减去它 → 与内容同帧对齐,消抖。show(松手)时归零。
  double _yComp = 0;

  /// 在选区旁显示 toolbar(上方优先,放不下翻下方)。
  void show(SelectionData data) {
    _data = data;
    _yComp = 0;
    // Android:首次触发 ProcessText 动作查询;就绪后若还在显示则补进按钮。
    if (defaultTargetPlatform == TargetPlatform.android) {
      SelectionProcessText.ensureLoaded().then((_) {
        if (_menu.isShown) _menu.markNeedsBuild();
      });
    }
    if (_menu.isShown) {
      _menu.markNeedsBuild();
      return;
    }
    if (Overlay.maybeOf(context, rootOverlay: true) == null) return;
    _menu.show(context: context, contextMenuBuilder: _build);
  }

  /// 滚动时调:更新选区几何并重定位。[yCompensation] = 本帧 scroll delta,
  /// 用于抵消 export 几何的一帧滞后(消抖,见 SelectionContentLayer._onScroll)。
  void reposition(SelectionData? data, {double yCompensation = 0}) {
    if (!_menu.isShown) return;
    if (data == null) {
      hide();
      return;
    }
    // 已经隐藏后继续滚动，无需逐帧重建不可见的菜单。
    if (data.globalRects.isEmpty && _data?.globalRects.isEmpty == true) return;
    _data = data;
    _yComp = yCompensation;
    _menu.markNeedsBuild();
  }

  Widget _build(BuildContext ctx) {
    final data = _data;
    if (data == null) return const SizedBox.shrink();
    final overlay = Overlay.maybeOf(context, rootOverlay: true);
    final overlayBox = overlay?.context.findRenderObject() as RenderBox?;
    if (overlayBox == null) return const SizedBox.shrink();

    // 可见选区外接框 → overlay 局部坐标;减 _yComp 抵消滚动一帧滞后(消抖)。
    final bounds = data.globalBounds;
    final tl = overlayBox.globalToLocal(bounds.topLeft);
    final selRect = Rect.fromLTWH(
      tl.dx,
      tl.dy - _yComp,
      bounds.width,
      bounds.height,
    );

    // 系统安全区与键盘取根浮层的值，悬浮底栏和停靠编辑器从正文作用域读取。
    // 两者可能重叠，逐边取较大的遮挡。
    final screen = Offset.zero & overlayBox.size;
    final system = MediaQuery.paddingOf(ctx) + MediaQuery.viewInsetsOf(ctx);
    final host = SelectionViewportInsetsScope.readInsets(context);
    final viewport = system
        .deflateRect(screen)
        .intersect(host.deflateRect(screen));
    if (viewport.isEmpty) return const SizedBox.shrink();

    final items = _buttonItems(data);
    final selection = selRect.shift(-viewport.topLeft);
    final toolbar = defaultTargetPlatform == TargetPlatform.iOS
        ? CupertinoSelectionToolbar(
            selection: selection,
            viewportSize: viewport.size,
            items: items,
          )
        : MaterialSelectionToolbar(
            key: _materialKey,
            selection: selection,
            viewportSize: viewport.size,
            items: items,
            fromTouch: fromTouch,
          );

    // 选区暂时滚出视口时停止显示和命中，保留翻页、滚动位置及入场动画状态。
    return Positioned.fromRect(
      rect: viewport,
      child: Visibility(
        visible: data.globalRects.isNotEmpty,
        maintainState: true,
        child: TapRegion(
          groupId: tapRegionGroupId,
          child: Stack(fit: StackFit.expand, children: [toolbar]),
        ),
      ),
    );
  }

  /// Material 优先在首排展示「引用」，iOS 保持原有翻页顺序。
  List<ContextMenuButtonItem> _buttonItems(SelectionData data) {
    final openTableFullscreen = tableFullscreenActionResolver?.call();
    final hasText = data.plainText.trim().isNotEmpty;
    final quoteFirst = defaultTargetPlatform != TargetPlatform.iOS;
    final quote = onQuote == null || !hasText
        ? null
        : ContextMenuButtonItem(
            label: quoteLabel,
            onPressed: () {
              onQuote!(data.plainText);
              hide();
            },
          );
    return [
      // 复制/全选用 type,label 由 AdaptiveTextSelectionToolbar 按平台本地化。
      ContextMenuButtonItem(
        type: ContextMenuButtonType.copy,
        onPressed: () {
          _copy(data);
          hide();
        },
      ),
      if (quoteFirst && quote != null) quote,
      if (onSelectAll != null)
        ContextMenuButtonItem(
          type: ContextMenuButtonType.selectAll,
          // 不在此 hide:上层按输入方式决定保持重定位或收起。
          onPressed: onSelectAll,
        ),
      if (openTableFullscreen != null)
        ContextMenuButtonItem(
          label: tableFullscreenLabel,
          onPressed: () {
            hide();
            openTableFullscreen();
          },
        ),
      if (_showDecrypt(data))
        ContextMenuButtonItem(
          label: decryptLabel,
          onPressed: () {
            onDecrypt!(data.plainText);
            hide();
          },
        ),
      if (onCopyQuote != null && hasText)
        ContextMenuButtonItem(
          label: copyQuoteLabel,
          onPressed: () {
            onCopyQuote!(data.plainText);
            hide();
          },
        ),
      if (!quoteFirst && quote != null) quote,
      // Android 用户应用工具(翻译/搜索等)。执行后收 toolbar + 通知上层清选区
      // (对齐 SDK _textProcessingActionButtonItems :1752-1774)。
      for (final action
          in hasText && defaultTargetPlatform == TargetPlatform.android
              ? SelectionProcessText.actions
              : const <ProcessTextAction>[])
        ContextMenuButtonItem(
          label: action.label,
          onPressed: () async {
            hide();
            await SelectionProcessText.run(action.id, data.plainText);
            onProcessTextDone?.call();
          },
        ),
    ];
  }

  /// 「解密」按钮显隐：回调注入且选中文本命中密文特征(ENC1/OpenSSL/
  /// 纯 Base64/Hex/摩斯)。特征逻辑由主项目注入,子包不重复实现。
  bool _showDecrypt(SelectionData data) {
    if (onDecrypt == null) return false;
    final detector = decryptTextDetector;
    if (detector == null) return false;
    final text = data.plainText.trim();
    if (text.isEmpty) return false;
    return detector(text, codeLanguage: data.code?.language);
  }

  void hide() {
    _menu.remove();
    _data = null;
  }

  void _copy(SelectionData data) {
    final code = data.code;
    final text = code != null
        ? '```${code.language ?? ''}\n${data.plainText}\n```'
        : data.clipboardText;
    Clipboard.setData(ClipboardData(text: text));
    onCopied?.call();
  }
}
