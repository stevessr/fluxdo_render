/// 选区放大镜 —— 拖拽手柄时显示放大预览,看清手指下的字。
///
/// 直接用 Flutter SDK 的 **`TextMagnifier.adaptiveMagnifierConfiguration`**
/// (对齐 SelectionOverlay.showMagnifier,text_selection.dart:1151-1181):
/// - Android → Material [TextMagnifier](77.37×37.9,scale 1.25,圆角 40,
///   跨行 70ms 跳变动画,X 夹在当前行内);
/// - iOS → [CupertinoTextMagnifier](80×47.5,椭圆 60/50,主题色边 2.0,
///   下拖阻力 + 超阈值自动隐藏,150ms in/out 动画);
/// - 桌面 → builder 返回 null,不显示。
/// 视觉与跟随动画全部由 SDK 组件自管,本类只负责喂 [MagnifierInfo] 四字段
/// 并管理 [MagnifierController] 的 show/hide。
library;

import 'package:material_ui/material_ui.dart';

class _MagnifierInfoNotifier extends ValueNotifier<MagnifierInfo> {
  _MagnifierInfoNotifier(super.value);

  /// 值相等时显式重新派发通知，交由平台放大镜组件按自身几何阈值决定是否显示。
  void refresh() => notifyListeners();
}

class SelectionMagnifier {
  SelectionMagnifier(this.context, {TextMagnifierConfiguration? configuration})
    : _configuration = configuration;

  final BuildContext context;
  final TextMagnifierConfiguration? _configuration;

  final MagnifierController _controller = MagnifierController();

  /// 平台放大镜自己监听它重定位(TextMagnifier/CupertinoTextMagnifier 内部
  /// addListener),show 后每帧只需更新 value,零重插。
  final _MagnifierInfoNotifier _info =
      _MagnifierInfoNotifier(MagnifierInfo.empty);

  bool _disposed = false;
  bool _hiding = false;
  int _lifecycleToken = 0;

  bool get isShowing => !_disposed && _controller.overlayEntry != null;
  bool get isDisposed => _disposed;

  /// 显示/更新放大镜。
  ///
  /// - [gestureGlobal]:拖拽点全局坐标(镜子 X 跟它;iOS 下拖过远自动隐藏)。
  /// - [caretRect]:被拖端点的 caret 全局矩形(焦点锁其**行中心**,对齐 SDK
  ///   MagnifierInfo.caretRect —— 焦点指文字,不指手指)。
  /// - [currentLineBoundaries]:被拖端所在行的全局矩形(Material 镜子 X 夹在
  ///   行首尾之间)。
  /// - [fieldBounds]:内容区全局矩形(Material 焦点 X 不出内容区)。
  /// - [below]:插到该 OverlayEntry 之下(Android 传托柄 entry → 镜内不映
  ///   托柄,对齐 shouldDisplayHandlesInMagnifier=false;iOS 传 null)。
  void show({
    required Offset gestureGlobal,
    required Rect caretRect,
    required Rect currentLineBoundaries,
    required Rect fieldBounds,
    OverlayEntry? below,
  }) {
    if (_disposed || !context.mounted) return;
    final wasHiding = _hiding;
    _lifecycleToken++;
    _hiding = false;

    final nextInfo = MagnifierInfo(
      globalGesturePosition: gestureGlobal,
      caretRect: caretRect,
      currentLineBoundaries: currentLineBoundaries,
      fieldBounds: fieldBounds,
    );
    final unchanged = _info.value == nextInfo;
    _info.value = nextInfo;
    if (_controller.overlayEntry != null) {
      // 若镜体仍在 overlay 且此前由 hide() 进入退出动画，同时新旧 info 相等
      // 导致 ValueNotifier 未通知镜体，则显式派发通知，由平台放大镜组件自己按
      // 几何阈值（如 iOS 48dp 越界自动隐藏）决定是否恢复显示，绝不绕过阈值强拉。
      if (wasHiding && unchanged) {
        _info.refresh();
      }
      return;
    }

    if (Overlay.maybeOf(context, rootOverlay: true) == null) return;

    // 统一读取同一份放大镜配置（支持自定义覆盖 shouldDisplayHandlesInMagnifier）。
    final config =
        _configuration ?? TextMagnifier.adaptiveMagnifierConfiguration;

    // 按平台构建;桌面返回 null → 不显示(对齐 SDK showMagnifier 的预构建判空)。
    final magnifier = config.magnifierBuilder(context, _controller, _info);
    if (magnifier == null) return;

    _controller.show(
      context: context,
      below: config.shouldDisplayHandlesInMagnifier ? null : below,
      builder: (_) => magnifier,
    );
  }

  /// 暂时隐藏放大镜（可复用，供失焦/拖动结束/`deactivate` 后再次显示）。
  void hide() {
    if (_disposed || _controller.overlayEntry == null) return;
    if (_hiding) return;
    final token = ++_lifecycleToken;
    // 无退出动画控制器（Android，或 iOS 首次 pump 前尚未挂载）：同步摘除并释放。
    if (_controller.animationController == null) {
      _removeOverlaySynchronously();
      return;
    }
    _hiding = true;
    final entry = _controller.overlayEntry;
    _controller.hide(removeFromOverlay: false).then((_) {
      if (_disposed ||
          _lifecycleToken != token ||
          !identical(_controller.overlayEntry, entry)) {
        return;
      }
      _hiding = false;
      _removeOverlaySynchronously();
    });
  }

  /// 终态销毁放大镜：立即同步摘除活跃的 OverlayEntry（不等待退场动画），
  /// 释放内部 [_info] 通知器并阻断后续迟到调用。重复调用幂等安全。
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _hiding = false;
    _lifecycleToken++;
    _removeOverlaySynchronously();
    _info.dispose();
  }

  /// 通过清空 [MagnifierController.animationController] 走公开的同步摘除路径，
  /// 确保 0 悬空窗口、释放 OverlayEntry 且停止在途退出动画。
  void _removeOverlaySynchronously() {
    final anim = _controller.animationController;
    _controller.animationController = null;
    anim?.stop(canceled: true);
    if (_controller.overlayEntry != null) {
      _controller.hide();
    }
  }
}
