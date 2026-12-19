/// 全局选区注册表 —— 当前 post 的「逻辑文档」+「可见块句柄」两张表。
///
/// 对齐成熟方案(Flutter SelectionArea / CodeMirror state.doc / ProseMirror
/// doc model):选区是逻辑模型,几何按需、只对可见块算。故拆两张表:
/// - **[_logical] 逻辑块表**:order → {projection 快照, renderLength,
///   codeLanguage}。块注册/每次 flatten 写入,**unregister 不删**(整帖生命周期
///   常驻,像 state.doc)。复制/区间走它 → 滚出视口被回收的块照样完整。
/// - **[_live] 可见块句柄**:order → handle,仅已 mount 的块。命中/高亮/toolbar
///   锚点等几何走它(只对可见块算,视口外无几何是设计)。
///
/// 视觉/文档序由 SelectableBlockId `(chunkIndex, docOrder)` 字典序给出(纯逻辑,
/// 不读 globalRect)→ 虚拟化/重叠/回收下排序天然稳定。
library;

import 'dart:collection' show LinkedHashSet, UnmodifiableListView;

import 'package:flutter/foundation.dart';

import 'selectable_block_handle.dart';
import 'selection_coordinator.dart';
import 'selection_geometry.dart';
import 'projection.dart';

typedef _LogicalChangeListener = void Function({
  SelectableBlockId? changedId,
  int? prunedChunkIndex,
});

/// 逻辑块快照 —— 与 mount 无关,整帖常驻。
class LogicalBlock {
  LogicalBlock({required this.id, required this.projection, this.codeLanguage});

  final SelectableBlockId id;

  /// 渲染偏移 ↔ 逻辑投影 映射表快照(每次 flatten 刷新;块回收后保留最后值)。
  RenderTextProjection projection;

  /// 代码块语言(复制带 ```lang);非代码块为 null。
  String? codeLanguage;

  int get renderLength => projection.renderLength;
}

/// 注册表。每个 post 一个(scopeId 共享时跨 chunk 同一个)。
class SelectionRegistry {
  /// 已 mount(可见)的块句柄,按 id 索引。几何走它。
  ///
  /// 用 **List**(而非单值):分块长帖在 resize/重建/回收的瞬态里,同一
  /// `(chunkIndex,docOrder)` 可能短暂存在两个 handle(旧块未注销 + 新块已注册)。
  /// 单值会被后注册者覆盖,导致命中/高亮落到陈旧那个块(划词跳到别段)。改存多个,
  /// [byId]/命中/高亮统一取「当前可见(globalRect 有效)」的那个 → 始终落在你点的块。
  final Map<SelectableBlockId, List<SelectableBlockHandle>> _live = {};

  /// 逻辑块表(整帖常驻,unregister 不删)。复制/区间走它。
  final Map<SelectableBlockId, LogicalBlock> _logical = {};

  /// 按 `(chunkIndex, docOrder)` 排序后的不可变逻辑块缓存。
  /// 仅随 [_logical] 键的增/删/裁剪/重置失效；同键原地刷新 projection 或
  /// 仅变更 [_live] 句柄时不失效。
  List<LogicalBlock>? _orderedCache;

  final LinkedHashSet<_LogicalChangeListener> _logicalListeners =
      LinkedHashSet<_LogicalChangeListener>();

  void _addLogicalListener(_LogicalChangeListener listener) {
    _logicalListeners.add(listener);
  }

  void _removeLogicalListener(_LogicalChangeListener listener) {
    _logicalListeners.remove(listener);
  }

  void _notifyLogicalChanged({
    SelectableBlockId? changedId,
    int? prunedChunkIndex,
  }) {
    if (_logicalListeners.isEmpty) return;
    for (final listener in List<_LogicalChangeListener>.of(_logicalListeners)) {
      listener(changedId: changedId, prunedChunkIndex: prunedChunkIndex);
    }
  }

  static bool _sameProjection(
    RenderTextProjection a,
    RenderTextProjection b,
  ) {
    if (identical(a, b)) return true;
    if (a.renderLength != b.renderLength) return false;
    final ae = a.entries;
    final be = b.entries;
    if (ae.length != be.length) return false;
    for (var i = 0; i < ae.length; i++) {
      final x = ae[i];
      final y = be[i];
      if (x.renderStart != y.renderStart ||
          x.renderLen != y.renderLen ||
          x.kind != y.kind) {
        return false;
      }
    }
    return true;
  }

  /// 本选区作用域的总分块数(单帖整段渲染为 1,长帖分块时由宿主传入 chunks.length;
  /// 未显式声明时为 null)。用于边缘自动滚判断是否已到达整帖首/末分块。
  int? chunkCount;

  /// 块 mount → 登记可见句柄。
  void register(SelectableBlockHandle handle) {
    final list = _live.putIfAbsent(handle.id, () => []);
    if (!list.contains(handle)) list.add(handle);
  }

  /// 块卸载 → 摘**该** handle(按 identity,不误删同 id 的新块),
  /// **保留逻辑块表**(回收块仍可复制/算区间)。
  void unregister(SelectableBlockHandle handle) {
    final list = _live[handle.id];
    if (list == null) return;
    list.remove(handle);
    if (list.isEmpty) _live.remove(handle.id);
  }

  /// 写/刷新逻辑块表(每次 flatten 调,内容变即更新快照)。
  void updateLogical(
    SelectableBlockId id,
    RenderTextProjection projection, {
    String? codeLanguage,
  }) {
    final e = _logical[id];
    if (e == null) {
      _logical[id] =
          LogicalBlock(id: id, projection: projection, codeLanguage: codeLanguage);
      _orderedCache = null;
      _notifyLogicalChanged(changedId: id);
    } else {
      final projectionChanged = !_sameProjection(e.projection, projection);
      e.projection = projection;
      e.codeLanguage = codeLanguage;
      if (projectionChanged) {
        _notifyLogicalChanged(changedId: id);
      }
    }
  }

  /// 裁剪指定 [chunkIndex] 的无效逻辑块（如编辑器块删除/合并后的高位幽灵块，
  /// 或重排后被其他块换占的槽位），并失效有序缓存。
  ///
  /// 仅移除 `id.chunkIndex == chunkIndex` 且满足
  /// `id.docOrder >= validBlockCount` 或命中 [invalidatedOrders] 的逻辑块；
  /// 不影响其他分块，也不改变阅读端滚出视口块的保留语义。
  void pruneChunkLogical(
    int chunkIndex,
    int validBlockCount, {
    Set<int>? invalidatedOrders,
  }) {
    var removed = false;
    _logical.removeWhere((id, _) {
      if (id.chunkIndex != chunkIndex) return false;
      final shouldRemove = id.docOrder >= validBlockCount ||
          (invalidatedOrders != null &&
              invalidatedOrders.contains(id.docOrder));
      if (shouldRemove) removed = true;
      return shouldRemove;
    });
    if (removed) {
      _orderedCache = null;
      _notifyLogicalChanged(prunedChunkIndex: chunkIndex);
    }
  }

  /// 清空全部逻辑块表并失效有序缓存（如编辑器整体替换文档状态时使用）。
  void resetLogical() {
    if (_logical.isEmpty) return;
    _logical.clear();
    _orderedCache = null;
    _notifyLogicalChanged();
  }

  /// 取可见(已 mount)块句柄;块滚出视口被回收时返回 null。
  ///
  /// 同 id 多 handle 时优先返回**当前可见**(globalRect 有效)的那个 —— resize/
  /// 重建瞬态下旧块陈旧、新块可见,务必取可见的(否则命中/高亮落到陈旧块)。
  SelectableBlockHandle? byId(SelectableBlockId id) {
    final list = _live[id];
    if (list == null || list.isEmpty) return null;
    for (final h in list) {
      if (h.globalRect() != null) return h;
    }
    return list.last;
  }

  /// 取逻辑块快照(回收块也在)。复制/区间用。
  LogicalBlock? logicalById(SelectableBlockId id) => _logical[id];

  /// 当前可见块句柄(命中测试用,只在可见块里找)。同 id 多 handle 全列出
  /// → 框架命中按 identical 在其中找到点下真实可见的那个。
  Iterable<SelectableBlockHandle> get liveHandles =>
      _live.values.expand((l) => l);

  int get length => _logical.length;

  /// 当前已 mount(可见)块句柄总数。
  int get liveLength => _live.values.fold(0, (a, l) => a + l.length);

  /// 按文档/视觉序 `(chunkIndex, docOrder)` 排序的**全部逻辑块**(含回收块)。
  /// 纯逻辑排序,不读 globalRect → 虚拟化/重叠下稳定。区间/端点导航用它。
  /// 返回只读视图，调用方不可就地修改。
  List<LogicalBlock> orderedBlocks() {
    final cached = _orderedCache;
    if (cached != null) return cached;
    if (_logical.isEmpty) {
      return _orderedCache = const <LogicalBlock>[];
    }
    final list = _logical.values.toList()
      ..sort((a, b) => a.id.compareTo(b.id));
    return _orderedCache = UnmodifiableListView<LogicalBlock>(list);
  }

  @override
  String toString() =>
      'SelectionRegistry(${_logical.length} logical / ${_live.length} live)';
}

/// 轻量纯 Listenable：统一承接选区高亮层的重绘订阅，底层使用 LinkedHashSet
/// 保证大文档 N 个高亮块集中挂载/卸载时均为均摊 O(1) 注册、注销与去重，
/// 彻底避免经由 ChangeNotifier 线性数组或 Listenable.merge 退化为 O(N²)。
class _SelectionHighlightRepaintNotifier implements Listenable {
  final LinkedHashSet<VoidCallback> _listeners = LinkedHashSet<VoidCallback>();
  bool _disposed = false;

  int get length => _listeners.length;

  @override
  void addListener(VoidCallback listener) {
    if (_disposed) return;
    _listeners.add(listener);
  }

  @override
  void removeListener(VoidCallback listener) {
    _listeners.remove(listener);
  }

  void notify() {
    if (_disposed || _listeners.isEmpty) return;
    for (final listener in List<VoidCallback>.of(_listeners)) {
      listener();
    }
  }

  void dispose() {
    _disposed = true;
    _listeners.clear();
  }
}

/// 当前选区 + registry 的下传载体(实际作为 InheritedWidget 由 SelectionScope 持有)。
class SelectionController extends ChangeNotifier {
  SelectionController(this.registry) {
    registry._addLogicalListener(_onRegistryLogicalChanged);
  }

  final SelectionRegistry registry;

  final _SelectionHighlightRepaintNotifier _highlightRepaint =
      _SelectionHighlightRepaintNotifier();

  /// 高亮绘制层唯一专用重绘通知源（底层 LinkedHashSet O(1) 注册/注销）：
  /// 同时响应选区/outline 变更与活动选区范围内的逻辑块表变更，跳过严格落在
  /// 选区起止端点范围之外的无关块/分块更新，且绝不向 ChangeNotifier 线性列表
  /// 叠加 painter 监听。
  Listenable get highlightRepaintListenable => _highlightRepaint;

  @visibleForTesting
  bool get debugHasControllerListeners => hasListeners;

  @visibleForTesting
  int get debugHighlightRepaintListenerCount => _highlightRepaint.length;

  void _onRegistryLogicalChanged({
    SelectableBlockId? changedId,
    int? prunedChunkIndex,
  }) {
    final sel = _selection;
    if (sel == null || sel.isCollapsed) return;
    final baseId = sel.base.blockId;
    final extentId = sel.extent.blockId;
    final (minId, maxId) = baseId.compareTo(extentId) <= 0
        ? (baseId, extentId)
        : (extentId, baseId);
    if (changedId != null) {
      if (changedId.compareTo(minId) < 0 || changedId.compareTo(maxId) > 0) {
        return;
      }
    } else if (prunedChunkIndex != null) {
      if (prunedChunkIndex < minId.chunkIndex ||
          prunedChunkIndex > maxId.chunkIndex) {
        return;
      }
    }
    _highlightRepaint.notify();
  }

  @override
  void notifyListeners() {
    super.notifyListeners();
    _highlightRepaint.notify();
  }

  /// 编辑器单选图片时使用紧贴图像的淡色选区；普通选词使用整行盒。
  bool _outlineSelection = false;
  bool get outlineSelection => _outlineSelection;
  set outlineSelection(bool value) {
    if (_outlineSelection == value) return;
    _outlineSelection = value;
    notifyListeners();
  }

  DocumentSelection? _selection;
  DocumentSelection? get selection => _selection;

  set selection(DocumentSelection? value) {
    if (_selection == value) return;
    _selection = value;
    // 全局唯一活动选区:起选时清掉其他帖的选区;自己清空时注销活动者。
    if (value != null) {
      SelectionCoordinator.instance.activate(this);
    } else {
      SelectionCoordinator.instance.deactivate(this);
    }
    notifyListeners();
  }

  void clear() => selection = null;

  @override
  void dispose() {
    registry._removeLogicalListener(_onRegistryLogicalChanged);
    _highlightRepaint.dispose();
    SelectionCoordinator.instance.deactivate(this);
    super.dispose();
  }
}
