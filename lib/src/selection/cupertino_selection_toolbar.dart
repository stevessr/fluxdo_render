import 'dart:math' as math;

import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter/foundation.dart' show listEquals;

/// 保留 Cupertino 的箭头、横向翻页及过渡。正文滚动时只移动锚点。
class CupertinoSelectionToolbar extends StatefulWidget {
  const CupertinoSelectionToolbar({
    super.key,
    required this.selection,
    required this.viewportSize,
    required this.items,
  });

  final Rect selection;
  final Size viewportSize;
  final List<ContextMenuButtonItem> items;

  @override
  State<CupertinoSelectionToolbar> createState() =>
      _CupertinoSelectionToolbarState();
}

class _CupertinoSelectionToolbarState extends State<CupertinoSelectionToolbar> {
  List<(ContextMenuButtonKind, String?, bool)>? _actions;
  late List<Widget> _buttons;

  @override
  Widget build(BuildContext context) {
    // Cupertino 会在 children 换成新列表时回到第一页。只有按钮本身发生变化
    // 才换列表，点击时按索引取最新回调，不捕获重定位之前的选中文字。
    final actions = [
      for (final item in widget.items)
        (item.kind, item.label, item.onPressed != null),
    ];
    if (!listEquals(_actions, actions)) {
      _actions = actions;
      _buttons = [
        for (var i = 0; i < widget.items.length; i++)
          CupertinoTextSelectionToolbarButton.buttonItem(
            buttonItem: widget.items[i].copyWith(
              onPressed: widget.items[i].onPressed == null
                  ? null
                  : () => widget.items[i].onPressed?.call(),
            ),
          ),
      ];
    }

    final viewport = widget.viewportSize;
    final selection = widget.selection;
    final x = selection.center.dx.clamp(0.0, viewport.width);
    final media = MediaQuery.of(context);
    // Cupertino 自动判断上方能否放下，但下方锚点没有底部限位。为一行
    // 可缩放文字、按钮上下内边距和屏幕边距留出空间，长选区仍可操作。
    const margin = CupertinoTextSelectionToolbar.kToolbarScreenPadding;
    final reserve = 2 * margin + 36 + media.textScaler.scale(15) * 1.5;
    final maxBelow = math.max(0.0, viewport.height - reserve);
    // 浮层已扣除系统和宿主遮挡，子树使用局部尺寸，避免重复扣减安全区。
    return MediaQuery(
      data: media.copyWith(size: viewport, padding: EdgeInsets.zero),
      child: CupertinoTextSelectionToolbar(
        // 可用宽度或字号变化后重新分页，避免原页码超出范围。
        key: ValueKey((viewport.width, media.textScaler)),
        anchorAbove: Offset(x, selection.top.clamp(0.0, viewport.height)),
        anchorBelow: Offset(x, selection.bottom.clamp(0.0, maxBelow)),
        children: _buttons,
      ),
    );
  }
}
