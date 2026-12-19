/// 孤岛内可编辑子态（代码块、表格单元格等）的统一主动落盘契约。
///
/// 宿主在发布、切源码、预览、关闭确认或撤销前主动触发，
/// 避免在 `dispose()` 期间同步通知父级引发 `setState()` 崩溃。
abstract mixin class EditorPendingEditTarget {
  /// 当前是否处于活跃的内联子编辑态。
  bool get isEditingPendingInline;

  /// 同步提交当前未落盘的内联编辑，返回是否产生提交。
  bool commitPendingInlineEdit();

  /// 异步提交当前未落盘的内联编辑（供需等待异步回写的组件覆写）。
  Future<bool> commitPendingInlineEditAsync() async =>
      commitPendingInlineEdit();
}
