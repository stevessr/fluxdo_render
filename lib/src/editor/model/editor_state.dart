/// 编辑器文档状态与事务。
///
/// 设计:不可变快照 + 事务栈:
/// - 文档 = `List<EditorBlock>`(TextBlock 段落/标题/列表项 + IslandBlock 只读孤岛);
/// - 每个编辑方法产生新快照并压入历史栈，undo/redo 直接切换快照;
/// - IME composing 是状态而非内容:composing 文本已实时进文档，
///   [composing] 只记录当前块内未上屏预编辑区间;
/// - 扩展点经 [FluxdoEditorExtension] / [EditorExtensionRegistry] 声明式接入，
///   零扩展时保持零额外开销。
///
/// 职责拆分（Dart `part`）：
/// - `editor_state_history.dart`：历史栈、事务提交 `_commit`、原子编辑与文档绑定同步；
/// - `editor_state_formatting.dart`：行内样式切换、链接、`clearFormatting` 与行内规则；
/// - `editor_state_structure.dart`：文本编辑、拆块合并、块转换、容器帧与块级重排；
/// - `editor_state_navigation.dart`：选区/预编辑更新、水平导航与行内样式边界逃逸；
/// - `editor_state_clipboard.dart`：剪贴板导出/粘贴与行内原子/孤岛操作。
library;

import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show TextRange;

import 'package:characters/characters.dart';
import 'package:flutter/foundation.dart';

import '../../node/node.dart';
import '../extension/editor_extension.dart';
import 'editable_text_content.dart';
import 'editor_block.dart';
import 'editor_document_binding.dart';
import 'inline_markdown_parser.dart';
import 'inline_spin.dart';
import 'ir_active_block_buffer.dart';
import 'markdown_serializer.dart';

export '../extension/editor_extension.dart';
export 'editor_block.dart';
export 'editor_document_binding.dart';

part 'editor_state_history.dart';
part 'editor_state_formatting.dart';
part 'editor_state_structure.dart';
part 'editor_state_navigation.dart';
part 'editor_state_clipboard.dart';

/// 将偏移 [offset] 钳制到 `[0, text.length]` 并对齐到合法 UTF-16 边界。
///
/// 若落点恰好位于高代理 (`0xD800..0xDBFF`) 与低代理 (`0xDC00..0xDFFF`) 之间，
/// 向前回退 1 个 code unit 到该代理对起点，防止拆断 Emoji 等非 BMP 字符。
int snapToValidUtf16Offset(String text, int offset) {
  final clamped = offset.clamp(0, text.length);
  if (clamped > 0 && clamped < text.length) {
    final prev = text.codeUnitAt(clamped - 1);
    final curr = text.codeUnitAt(clamped);
    if (prev >= 0xD800 && prev <= 0xDBFF && curr >= 0xDC00 && curr <= 0xDFFF) {
      return clamped - 1;
    }
  }
  return clamped;
}

/// 编辑器光标/选区:块 id + 块内编辑文本偏移(渲染偏移换算在视图层)。
/// 孤岛块的合法 offset 仅 0(前)/1(后)。
@immutable
class EditorPosition {
  const EditorPosition({required this.blockId, required this.offset});

  final String blockId;
  final int offset;

  EditorPosition copyWith({String? blockId, int? offset}) => EditorPosition(
    blockId: blockId ?? this.blockId,
    offset: offset ?? this.offset,
  );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is EditorPosition &&
          runtimeType == other.runtimeType &&
          blockId == other.blockId &&
          offset == other.offset;

  @override
  int get hashCode => Object.hash(blockId, offset);

  @override
  String toString() => 'EditorPosition($blockId @$offset)';
}

@immutable
class EditorSelection {
  const EditorSelection({required this.base, required this.extent});

  const EditorSelection.collapsed(EditorPosition position)
    : base = position,
      extent = position;

  final EditorPosition base;
  final EditorPosition extent;

  bool get isCollapsed => base == extent;
  bool get isSingleBlock => base.blockId == extent.blockId;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is EditorSelection &&
          runtimeType == other.runtimeType &&
          base == other.base &&
          extent == other.extent;

  @override
  int get hashCode => Object.hash(base, extent);

  @override
  String toString() => 'EditorSelection($base → $extent)';
}

/// 编辑器工作模式。
///
/// 两者共享同一份文档模型/序列化/输入规则，仅在格式边界的交互语义上分叉。
enum EditorMode {
  /// 所见即所得(默认):任何时候不显形字面定界符；退格恒删字符且 mark 自然收缩。
  wysiwyg,

  /// 即时渲染(instant render):光标进入行内 mark 范围时两端显形字面定界符。
  ir,
}

/// 历史快照(undo 单元)。
@immutable
class _HistoryEntry {
  const _HistoryEntry({
    required this.blocks,
    required this.selection,
    this.documentBindingState,
  });

  final Object? documentBindingState;
  final List<EditorBlock> blocks;
  final EditorSelection? selection;
}

/// 输入规则单槽即时回滚快照（仅在规则刚刚触发后的紧接着一次退格生效）。
@immutable
class _InputRuleUndoEntry {
  const _InputRuleUndoEntry({
    required this.before,
    required this.appliedSelection,
    required this.appliedRevision,
  });

  /// 规则触发前的不可变快照（含块列表、选区与文档绑定状态）。
  final _HistoryEntry before;

  /// 规则落地后的折叠光标位置（命中前校验光标未移走）。
  final EditorPosition appliedSelection;

  /// 规则落地后的文档修订号（命中前校验未发生其他编辑）。
  final int appliedRevision;
}

/// 用于光标滚屏追踪的只读编辑位置快照，避免无关文档变更强行把视图滚回光标处。
typedef EditorCaretRevealKey = (EditorSelection?, TextBlock?);

/// 编辑器状态机核心字段、公共基础查询与 IR 活跃块源缓冲桥接底座。
abstract class _EditorStateBase extends ChangeNotifier {
  _EditorStateBase({
    required List<EditorBlock> blocks,
    this.documentBinding,
    List<FluxdoEditorExtension> extensions = const [],
  }) : _blocks = List.unmodifiable(
         blocks.any((b) => b is TextBlock)
             ? blocks
             // 不变量:文档至少一个 TextBlock(全岛/空输入自动补空段;
             // id 用不会与 e_N 冲突的保留名,后续编辑发号从 e_0 起)
             : [
                 ...blocks,
                 TextBlock(
                   id: 'e_auto_pad',
                   content: EditableTextContent.empty,
                 ),
               ],
       ),
       _extensions = EditorExtensionRegistry(extensions) {
    _advanceIdCounter(_blocks);
  }

  static final _blockIdCounterPattern = RegExp(r'^e_(\d+)$');

  void _advanceIdCounter(Iterable<EditorBlock> blocks) {
    for (final b in blocks) {
      final m = _blockIdCounterPattern.firstMatch(b.id);
      if (m != null) {
        final n = int.parse(m.group(1)!);
        if (n >= _idCounter) _idCounter = n + 1;
      }
    }
  }

  // -----------------------------------------------------------------
  // 核心状态字段与基础属性
  // -----------------------------------------------------------------

  /// 绑定在构造时固定，避免既有历史缺少对应语义快照。
  final EditorDocumentBinding? documentBinding;
  Object? _documentBindingState;

  /// 与当前正文同步发布的不可变语义快照；无绑定时为 null。
  Object? get documentBindingState => _documentBindingState;

  final EditorExtensionRegistry _extensions;

  /// 已注册的编辑器扩展注册表。
  EditorExtensionRegistry get extensions => _extensions;

  /// 注册或按相同 id 更新一个编辑器扩展。
  void registerExtension(FluxdoEditorExtension extension) =>
      _extensions.register(extension);

  /// 按扩展 id 注销已注册扩展；确实移除返回 `true`。
  bool unregisterExtension(String id) => _extensions.unregister(id);

  /// 查询是否已注册指定名称的扩展命令。
  bool hasExtensionCommand(String name) => _extensions.hasCommand(name);

  /// 按名称分发已注册的扩展命令；未注册时安全返回 null。
  Object? runExtensionCommand(String name, [Object? args]) =>
      _extensions.runCommand(this as EditorState, name, args);

  bool _atomicEditActive = false;
  bool _atomicEditNotified = false;
  bool _atomicHistoryRecorded = false;
  bool? _atomicTimerAction;
  bool _runningTransactionGuards = false;
  bool _guardMutatedInPass = false;

  List<EditorBlock> _blocks;
  List<EditorBlock> get blocks => _blocks;

  /// 空标题、列表项和引用各有自己的输入位置，不显示整篇正文的占位提示。
  bool get isEmptyDocument {
    final block = _blocks.first;
    return _blocks.length == 1 &&
        block is TextBlock &&
        block.isParagraph &&
        block.containers.isEmpty &&
        displayBlockFor(block).content.length == 0;
  }

  /// `[!type]` 输入规则命中时临时存放匹配到的 callout 类型，视图层读取后清空。
  String? pendingCalloutType;

  /// 回车是否插软换行(段内 `\n`)而非新建块；默认 false 保持回车分块。
  bool enterInsertsSoftBreak = false;

  /// 站点关闭清单插件时，手打的方括号保持原文。
  bool checklistInputEnabled = true;

  /// 仅启用脚注的宿主接管，传入原始选区，空内容交给脚注编辑器。
  bool Function(EditorSelection range, bool needsBody)? onFootnoteInput;

  /// 文档修订号:每次 [_blocks] 快照替换 +1(选区/composing/IR 纯视觉变化不计)。
  int get docRevision => _docRevision;
  int _docRevision = 0;

  IrActiveBlockBuffer? _irBuffer;
  int _irVisualRevision = 0;

  /// IR 纯视觉显隐或活跃源缓冲更新版本号。
  int get irVisualRevision => _irVisualRevision;

  EditorSelection? _selection;
  EditorSelection? get selection => _selection;

  /// 光标滚动追踪键；除选区外同时快照当前展示块，感知同偏移内容改写。
  EditorCaretRevealKey get caretRevealKey => (
    _selection,
    _selection == null
        ? null
        : () {
            final raw = textBlockById(_selection!.extent.blockId);
            return raw == null ? null : displayBlockFor(raw);
          }(),
  );

  /// 当前块内的 composing 区间(编辑文本坐标),empty = 无。
  TextRange _composing = TextRange.empty;
  TextRange get composing => _composing;
  bool get hasComposing => _composing.isValid && !_composing.isCollapsed;

  /// 编辑器工作模式(默认所见即所得)。
  EditorMode _mode = EditorMode.wysiwyg;
  EditorMode get mode => _mode;
  set mode(EditorMode value) {
    if (_mode == value) return;
    final leavingIr = _mode == EditorMode.ir;
    if (leavingIr) {
      _flushIrActiveBlockInternal(deactivate: true, notify: false);
    }
    _mode = value;
    _clearInputRuleUndo();
    if (leavingIr) {
      _foldAllLiterals();
      _foldHistoryStacks();
    } else if (_mode == EditorMode.ir) {
      _activateIrBufferForCurrentCollapsedSelection(notify: false);
    }
    _irVisualRevision++;
    notifyListeners();
  }

  // pending marks(折叠光标切换样式 → 下次输入生效)
  Set<MarkKind>? _pendingMarks;
  EditorPosition? _pendingAnchor;
  bool _pendingConsumedInComposing = false;
  bool _pendingClearAttrMarks = false;

  /// 当前 pending 样式集(工具栏高亮用;null = 无 pending)。
  Set<MarkKind>? get pendingMarks => _pendingMarks;

  void _clearPending() {
    _pendingMarks = null;
    _pendingAnchor = null;
    _pendingConsumedInComposing = false;
    _pendingClearAttrMarks = false;
  }

  /// 输入规则触发后的瞬态单槽回滚记录；任意后续选区变更或编辑操作立即清零。
  _InputRuleUndoEntry? _lastInputRuleUndo;

  void _clearInputRuleUndo() {
    _lastInputRuleUndo = null;
  }

  int _idCounter = 0;
  String _nextId() => 'e_${_idCounter++}';

  /// 块 id 发号(结构命令新建块用,与内部序列一致不撞号)。
  String nextBlockId() => _nextId();

  /// 待自动进入编辑态的岛块 id，由岛组件消费一次即清空。
  String? _pendingIslandEdit;

  /// 是否存在尚未被视图层消费的孤岛自动编辑请求。
  bool get hasPendingIslandEdit => _pendingIslandEdit != null;

  /// 请求 [blockId] 岛插入后自动进入编辑态。
  void requestIslandEdit(String blockId) {
    _pendingIslandEdit = blockId;
    notifyListeners();
  }

  /// 岛组件取用编辑请求(取到即清,不重复触发)。
  bool consumeIslandEditRequest(String blockId) {
    if (_pendingIslandEdit != blockId) return false;
    _pendingIslandEdit = null;
    return true;
  }

  final List<_HistoryEntry> _undoStack = [];
  final List<_HistoryEntry> _redoStack = [];
  bool _openGroup = false;
  Timer? _sealIdleTimer;

  bool _irReconcilePending = false;
  String? _pendingIrReconcileFrom;

  /// 最近一次文本编辑事务后的光标位(连续编辑豁免判据)。
  EditorPosition? _lastEditPos;
  EditorPosition? get lastEditPos => _lastEditPos;

  @override
  void dispose() {
    _sealIdleTimer?.cancel();
    super.dispose();
  }

  // -----------------------------------------------------------------
  // 公共基础查询
  // -----------------------------------------------------------------

  int indexOfBlock(String blockId) =>
      _blocks.indexWhere((b) => b.id == blockId);

  EditorBlock? blockById(String blockId) {
    final i = indexOfBlock(blockId);
    return i < 0 ? null : _blocks[i];
  }

  /// 取文本块(岛/不存在返回 null)。IME/文本事务的守门人。
  TextBlock? textBlockById(String blockId) {
    final b = blockById(blockId);
    return b is TextBlock ? b : null;
  }

  /// 归一化选区:返回 (前位置, 后位置)(按文档序)。
  (EditorPosition, EditorPosition)? normalizedSelection() {
    final sel = _selection;
    if (sel == null) return null;
    final bi = indexOfBlock(sel.base.blockId);
    final ei = indexOfBlock(sel.extent.blockId);
    if (bi < 0 || ei < 0) return null;
    if (bi < ei || (bi == ei && sel.base.offset <= sel.extent.offset)) {
      return (sel.base, sel.extent);
    }
    return (sel.extent, sel.base);
  }

  /// 光标处的有效样式集(工具栏高亮):pending 仅在折叠选区命中锚点时生效,否则取内容。
  Set<MarkKind> effectiveMarksAtCaret() {
    final sel = _selection;
    if (sel == null || !sel.isCollapsed) return const {};
    final pending = _pendingMarks;
    if (pending != null && _pendingAnchor == sel.extent) return pending;
    final block = textBlockById(sel.extent.blockId);
    if (block == null) return const {};
    final buf = _irBuffer;
    if (_mode == EditorMode.ir && buf != null && buf.blockId == block.id) {
      return buf.marksAtSourceOffset(sel.extent.offset);
    }
    return block.content.marksAt(
      sel.extent.offset.clamp(0, block.content.length),
    );
  }

  // -----------------------------------------------------------------
  // IR 活跃块源缓冲桥接
  // -----------------------------------------------------------------

  /// 返回供视图层与 IME 渲染/同步的展示块：
  /// 非 IR 模式或非活跃块 O(1) 原样返回 [block]；IR 活跃块返回携带当前源缓冲
  /// 内容的 [TextBlock]（保留原块全部块级属性）。
  TextBlock displayBlockFor(TextBlock block) {
    if (_mode != EditorMode.ir) return block;
    final buf = _irBuffer;
    if (buf == null || buf.blockId != block.id) return block;
    return buf.displayBlock(block);
  }

  /// 当前块是否为 `EditorMode.ir` 下光标所在的活跃块（折叠选区且光标在该文本块内）。
  bool isIrActiveBlock(String blockId) {
    if (_mode != EditorMode.ir) return false;
    final sel = _selection;
    if (sel == null || !sel.isCollapsed || sel.extent.blockId != blockId) {
      return false;
    }
    return textBlockById(blockId) != null;
  }

  /// 返回 IR 模式下 [blockId] 用于行内语法显隐的源坐标偏移。
  int? irEffectiveRevealOffsetFor(String blockId, {bool freeze = false}) {
    if (_mode != EditorMode.ir) return null;
    final buf = _irBuffer;
    if (buf == null || buf.blockId != blockId) return null;
    final sel = _selection;
    if (sel == null || !sel.isSingleBlock || sel.extent.blockId != blockId) {
      return null;
    }
    if (hasComposing || freeze || !sel.isCollapsed) {
      final frozen = buf.frozenRevealOffset;
      return frozen?.clamp(0, buf.sourceContent.length);
    }
    final live = sel.extent.offset.clamp(0, buf.sourceContent.length);
    buf.frozenRevealOffset = live;
    return live;
  }

  /// 将脏的 IR 活跃块源缓冲一次性无损折叠回 L1 权威 [blocks] 与文档绑定，
  /// 并收口活跃缓冲、将选区同步映射回 L1 折叠坐标。
  void flushIrActiveBlock() {
    _flushIrActiveBlockInternal(deactivate: true);
  }

  /// IR 模式下裸 `Tab` 一键跃过展开态行内格式闭定界符。
  bool jumpOutOfIrClosingDelimiter() {
    if (_mode != EditorMode.ir || hasComposing) return false;
    final sel = _selection;
    if (sel == null || !sel.isCollapsed) return false;
    final blockId = sel.extent.blockId;
    final block = textBlockById(blockId);
    if (block == null || block.isListItem) return false;
    final buf = _irBuffer;
    if (buf == null || buf.blockId != blockId) return false;
    final target = buf.closingDelimiterJumpTarget(sel.extent.offset);
    if (target == null) return false;
    _selection = EditorSelection.collapsed(
      EditorPosition(blockId: blockId, offset: target),
    );
    buf.frozenRevealOffset = target;
    _irReconcilePending = false;
    _pendingIrReconcileFrom = null;
    _clearPending();
    _clearInputRuleUndo();
    _lastEditPos = null;
    _irVisualRevision++;
    notifyListeners();
    return true;
  }

  /// 将活跃源缓冲坐标系下的选区折算回当前 L1 `_blocks` 坐标系（供历史快照使用）。
  EditorSelection _toL1Selection(EditorSelection liveSel) {
    final buf = _irBuffer;
    if (buf == null) return liveSel;
    final baseIn = liveSel.base.blockId == buf.blockId;
    final extentIn = liveSel.extent.blockId == buf.blockId;
    if (!baseIn && !extentIn) return liveSel;
    final mapped = buf.mapSourceOffsetsToL1([
      if (baseIn) liveSel.base.offset,
      if (extentIn) liveSel.extent.offset,
    ]);
    var k = 0;
    final nextBase = baseIn
        ? liveSel.base.copyWith(offset: mapped[k++])
        : liveSel.base;
    final nextExtent = extentIn
        ? liveSel.extent.copyWith(offset: mapped[k++])
        : liveSel.extent;
    if (nextBase == liveSel.base && nextExtent == liveSel.extent) {
      return liveSel;
    }
    return EditorSelection(base: nextBase, extent: nextExtent);
  }

  /// 构造展示态块表副本（将活跃块替换为 [displayBlockFor]），供语义选区导出切片。
  List<EditorBlock> _displayBlocksSnapshot() {
    final buf = _irBuffer;
    if (_mode != EditorMode.ir || buf == null) return _blocks;
    final idx = indexOfBlock(buf.blockId);
    if (idx < 0 || _blocks[idx] is! TextBlock) return _blocks;
    final raw = _blocks[idx] as TextBlock;
    final display = buf.displayBlock(raw);
    if (identical(display, raw)) return _blocks;
    final copy = [..._blocks];
    copy[idx] = display;
    return copy;
  }

  /// 若当前处于 IR 模式且选区折叠在某个 [TextBlock] 上，从 L1 只读派生活跃缓冲。
  void _activateIrBufferForCurrentCollapsedSelection({
    bool freezeInitialReveal = false,
    bool notify = true,
  }) {
    if (_mode != EditorMode.ir) return;
    final sel = _selection;
    if (sel == null || !sel.isCollapsed) return;
    final block = textBlockById(sel.extent.blockId);
    if (block == null) return;
    final mapComposing = hasComposing;
    final derived = IrActiveBlockBuffer.derive(
      block,
      foldedCarets: [
        sel.extent.offset,
        if (mapComposing) _composing.start,
        if (mapComposing) _composing.end,
      ],
      boundaryOutside: true,
      freezeInitialReveal: freezeInitialReveal,
    );
    _irBuffer = derived.buffer;
    _selection = EditorSelection.collapsed(
      EditorPosition(blockId: block.id, offset: derived.sourceCarets.first),
    );
    _composing = _clampComposing(
      mapComposing
          ? TextRange(
              start: derived.sourceCarets[1],
              end: derived.sourceCarets[2],
            )
          : _composing,
      _selection,
    );
    _irVisualRevision++;
    if (notify) notifyListeners();
  }

  /// 在 IR 模式下对单块非折叠选区（当前为 L1 坐标）重新派生活跃源缓冲，
  /// 保持展开态并将选区精确映射到源坐标内侧，避免格式化操作把用户踢出展开态。
  void _reactivateIrBufferForSingleBlockSelection() {
    if (_mode != EditorMode.ir) return;
    final sel = _selection;
    if (sel == null || sel.isCollapsed || !sel.isSingleBlock) return;
    final block = textBlockById(sel.extent.blockId);
    if (block == null) return;
    final derived = IrActiveBlockBuffer.derive(
      block,
      foldedCarets: [sel.base.offset, sel.extent.offset],
      boundaryOutside: false,
    );
    _irBuffer = derived.buffer;
    final nextBase = derived.sourceCarets[0];
    final nextExtent = derived.sourceCarets[1];
    _irBuffer!.frozenRevealOffset = math.min(nextBase, nextExtent);
    _selection = _clampSelection(
      EditorSelection(
        base: sel.base.copyWith(offset: nextBase),
        extent: sel.extent.copyWith(offset: nextExtent),
      ),
    );
    _composing = _clampComposing(_composing, _selection);
    _irVisualRevision++;
  }

  /// 内部落盘/收口活跃块源缓冲。
  void _flushIrActiveBlockInternal({
    required bool deactivate,
    bool notify = true,
  }) {
    final buf = _irBuffer;
    if (buf == null) return;
    final blockIdx = indexOfBlock(buf.blockId);
    if (blockIdx < 0 || _blocks[blockIdx] is! TextBlock) {
      _irBuffer = null;
      _irVisualRevision++;
      if (notify) notifyListeners();
      return;
    }
    final rawBlock = _blocks[blockIdx] as TextBlock;

    if (buf.dirty) {
      final sel = _selection;
      final baseHere = sel != null && sel.base.blockId == buf.blockId;
      final extentHere = sel != null && sel.extent.blockId == buf.blockId;
      final carets = <int>[
        if (baseHere) sel.base.offset,
        if (extentHere) sel.extent.offset,
      ];
      final folded = buf.fold(carets: carets);
      final foldedContent = folded.content;
      EditorSelection? foldedSel = sel;
      if (sel != null && (baseHere || extentHere)) {
        var k = 0;
        final nextBase = baseHere
            ? sel.base.copyWith(offset: folded.carets[k++])
            : sel.base;
        final nextExtent = extentHere
            ? sel.extent.copyWith(offset: folded.carets[k++])
            : sel.extent;
        foldedSel = EditorSelection(base: nextBase, extent: nextExtent);
      }

      if (foldedContent != rawBlock.content) {
        runAtomicEdit(() {
          final liveSel = _selection;
          final liveComp = _composing;
          final nextBlocks = [..._blocks];
          nextBlocks[blockIdx] = rawBlock.copyWith(content: foldedContent);
          _commit(
            nextBlocks,
            foldedSel,
            composing: deactivate ? TextRange.empty : liveComp,
            intent: const EditorStructureIntent('flushIrActiveBlock'),
            groupWithPrevious: true,
            recordHistory: true,
          );
          if (deactivate) {
            _irBuffer = null;
            _selection = foldedSel == null ? null : _clampSelection(foldedSel);
            _composing = TextRange.empty;
          } else {
            buf.baseContent = foldedContent;
            buf.dirty = false;
            _selection = liveSel == null ? null : _clampSelection(liveSel);
            _composing = _clampComposing(liveComp, _selection);
          }
          _irVisualRevision++;
          if (notify) notifyListeners();
        });
        return;
      }

      buf.dirty = false;
      buf.baseContent = rawBlock.content;
    }

    if (!deactivate) return;

    final sel = _selection;
    if (sel != null) {
      final baseHere = sel.base.blockId == buf.blockId;
      final extentHere = sel.extent.blockId == buf.blockId;
      if (baseHere || extentHere) {
        final carets = <int>[
          if (baseHere) sel.base.offset,
          if (extentHere) sel.extent.offset,
        ];
        final mapped = buf.mapSourceOffsetsToL1(carets);
        var k = 0;
        final nextBase = baseHere
            ? sel.base.copyWith(offset: mapped[k++])
            : sel.base;
        final nextExtent = extentHere
            ? sel.extent.copyWith(offset: mapped[k++])
            : sel.extent;
        _selection = EditorSelection(base: nextBase, extent: nextExtent);
      }
    }
    _irBuffer = null;
    _composing = _clampComposing(_composing, _selection);
    _irVisualRevision++;
    if (notify) notifyListeners();
  }

  /// 在 IR 活跃块源缓冲上执行一次非 composing 真实编辑并同步回 L1 权威块与文档绑定。
  void _commitIrSourceEdit({
    required IrActiveBlockBuffer buf,
    required int blockIndex,
    required TextBlock rawBlock,
    required EditableTextContent nextSource,
    required int nextSourceCaret,
    required String intentCommand,
    required bool groupWithPrevious,
    bool sealBeforeCommit = false,
    bool clearPendingOnCommit = true,
    bool rederiveFromFolded = false,
  }) {
    runAtomicEdit(() {
      final safeCaret = nextSourceCaret.clamp(0, nextSource.length);
      final folded = foldInlineMarksForExport(nextSource, carets: [safeCaret]);
      final foldedContent = folded.content;
      final foldedCaret = folded.carets.first;
      final newBlocks = [..._blocks];
      newBlocks[blockIndex] = rawBlock.copyWith(content: foldedContent);
      _commit(
        newBlocks,
        EditorSelection.collapsed(
          EditorPosition(blockId: rawBlock.id, offset: foldedCaret),
        ),
        sealBeforeCommit: sealBeforeCommit,
        intent: EditorStructureIntent(intentCommand),
        groupWithPrevious: groupWithPrevious,
        clearPendingOnCommit: clearPendingOnCommit,
      );
      if (rederiveFromFolded) {
        final derived = IrActiveBlockBuffer.derive(
          newBlocks[blockIndex] as TextBlock,
          foldedCarets: [foldedCaret],
          boundaryOutside: false,
        );
        _irBuffer = derived.buffer;
        final pos = EditorPosition(
          blockId: rawBlock.id,
          offset: derived.sourceCarets.first,
        );
        _selection = EditorSelection.collapsed(pos);
        _lastEditPos = pos;
      } else {
        buf.updateSource(
          nextSource,
          syncedBase: foldedContent,
          isDirty: false,
        );
        buf.frozenRevealOffset = safeCaret;
        final pos = EditorPosition(blockId: rawBlock.id, offset: safeCaret);
        _selection = _clampSelection(EditorSelection.collapsed(pos));
        _lastEditPos = _selection!.extent;
      }
      _irReconcilePending = false;
      _pendingIrReconcileFrom = null;
      _irVisualRevision++;
      notifyListeners();
    });
  }

  /// 全文档字面收口(离开 ir 模式时调用，语义保持变换，不进 undo)。
  void _foldAllLiterals() {
    if (hasComposing) return;
    for (var i = 0; i < _blocks.length; i++) {
      final block = _blocks[i];
      if (block is! TextBlock) continue;
      if (!hasInlineDelimiterChar(block.content.text)) continue;
      final sel = _selection;
      final baseHere = sel != null && sel.base.blockId == block.id;
      final extentHere = sel != null && sel.extent.blockId == block.id;
      final carets = <int>[
        if (baseHere) sel.base.offset,
        if (extentHere) sel.extent.offset,
      ];
      final spun = foldInlineMarksForExport(block.content, carets: carets);
      if (identical(spun.content, block.content)) continue;
      final newBlocks = [..._blocks];
      newBlocks[i] = block.copyWith(content: spun.content);
      EditorSelection? nextSel = sel;
      if (sel != null && (baseHere || extentHere)) {
        var idx = 0;
        final nextBase = baseHere
            ? sel.base.copyWith(offset: spun.carets[idx++])
            : sel.base;
        final nextExtent = extentHere
            ? sel.extent.copyWith(offset: spun.carets[idx++])
            : sel.extent;
        nextSel = EditorSelection(base: nextBase, extent: nextExtent);
      }
      _commit(
        newBlocks,
        nextSel,
        intent: const EditorStructureIntent('_foldAllLiterals'),
        groupWithPrevious: false,
        recordHistory: false,
      );
    }
  }

  /// 将单条历史快照中的物化态字面全量折叠，并同步重映射快照选区坐标。
  _HistoryEntry _foldHistoryEntry(_HistoryEntry entry) {
    var changed = false;
    var base = entry.selection?.base;
    var extent = entry.selection?.extent;
    final outBlocks = <EditorBlock>[];
    for (final block in entry.blocks) {
      if (block is! TextBlock || !hasInlineDelimiterChar(block.content.text)) {
        outBlocks.add(block);
        continue;
      }
      final baseHere = base != null && base.blockId == block.id;
      final extentHere = extent != null && extent.blockId == block.id;
      final carets = <int>[
        if (baseHere) base.offset,
        if (extentHere) extent.offset,
      ];
      final res = foldInlineMarksForExport(block.content, carets: carets);
      if (identical(res.content, block.content)) {
        outBlocks.add(block);
        continue;
      }
      changed = true;
      outBlocks.add(block.copyWith(content: res.content));
      var idx = 0;
      if (baseHere) base = base.copyWith(offset: res.carets[idx++]);
      if (extentHere) extent = extent.copyWith(offset: res.carets[idx++]);
    }
    if (!changed) return entry;
    final sel = entry.selection;
    final nextSel = sel == null
        ? null
        : (base == sel.base && extent == sel.extent)
        ? sel
        : EditorSelection(base: base!, extent: extent!);
    return _HistoryEntry(
      blocks: List<EditorBlock>.unmodifiable(outBlocks),
      selection: nextSel,
      documentBindingState: entry.documentBindingState,
    );
  }

  /// 离开 IR 模式时同步收口撤销/重做历史栈，防止切到 WYSIWYG 后撤销恢复出未折叠字面。
  void _foldHistoryStacks() {
    for (var i = 0; i < _undoStack.length; i++) {
      _undoStack[i] = _foldHistoryEntry(_undoStack[i]);
    }
    for (var i = 0; i < _redoStack.length; i++) {
      _redoStack[i] = _foldHistoryEntry(_redoStack[i]);
    }
  }

  // -----------------------------------------------------------------
  // 跨职责域共享内部辅助工具
  // -----------------------------------------------------------------

  /// mark 多重集合等价(整簇往返探针用)。
  static bool _sameMarkSet(List<MarkSpan> a, List<MarkSpan> b) {
    if (a.length != b.length) return false;
    final rest = [...b];
    for (final m in a) {
      if (rest.remove(m)) continue;
      final index = rest.indexWhere(
        (old) =>
            m.kind == MarkKind.link &&
            old.kind == m.kind &&
            m.isAutoLink == false &&
            old.isAutoLink == null &&
            old.start == m.start &&
            old.end == m.end &&
            old.attr == m.attr,
      );
      if (index < 0) return false;
      rest.removeAt(index);
    }
    return true;
  }

  /// 将 IME composing 区间钳制到当前光标所在文本块的有效长度 `[0, len]`。
  TextRange _clampComposing(TextRange range, EditorSelection? sel) {
    if (!range.isValid || range.isCollapsed) return TextRange.empty;
    if (sel == null) return TextRange.empty;
    final block = textBlockById(sel.extent.blockId);
    if (block == null) return TextRange.empty;
    final maxLen = displayBlockFor(block).content.length;
    final start = range.start.clamp(0, maxLen);
    final end = range.end.clamp(start, maxLen);
    if (start == end) return TextRange.empty;
    return TextRange(start: start, end: end);
  }

  EditorSelection _clampSelection(EditorSelection sel) {
    EditorPosition clampPos(EditorPosition p) {
      final block = blockById(p.blockId);
      if (block == null) {
        final lastText = _blocks.lastWhere((b) => b is TextBlock) as TextBlock;
        final display = displayBlockFor(lastText);
        return EditorPosition(
          blockId: lastText.id,
          offset: display.content.length,
        );
      }
      if (block is TextBlock) {
        final display = displayBlockFor(block);
        final offset = snapToValidUtf16Offset(display.content.text, p.offset);
        if (sel.isCollapsed && offset == 1 && display.hasTaskSeparator) {
          return p.copyWith(offset: 2);
        }
        return p.copyWith(offset: offset);
      }
      return p.copyWith(offset: p.offset.clamp(0, block.selectionLength));
    }

    return EditorSelection(
      base: clampPos(sel.base),
      extent: clampPos(sel.extent),
    );
  }

  /// 全岛文档兜底:确保 [blocks] 至少含一个 TextBlock(尾部补空段)。
  List<EditorBlock> _ensureTextBlock(List<EditorBlock> blocks) {
    if (blocks.any((b) => b is TextBlock)) return blocks;
    return [
      ...blocks,
      TextBlock(id: _nextId(), content: EditableTextContent.empty),
    ];
  }

  /// 删除块区间后，从 [blocks] 中计算最近的可编辑落点：
  /// 优先落回前邻文本块末尾，前方无文本块时再落后邻文本块开头。
  EditorSelection _selectionAfterBlockRemoval(
    List<EditorBlock> blocks,
    int anchorIndex,
  ) {
    final safe = _ensureTextBlock(blocks);
    final start = anchorIndex.clamp(0, safe.length);
    for (var k = start - 1; k >= 0; k--) {
      final b = safe[k];
      if (b is TextBlock) {
        return EditorSelection.collapsed(
          EditorPosition(blockId: b.id, offset: b.content.length),
        );
      }
    }
    for (var k = start; k < safe.length; k++) {
      final b = safe[k];
      if (b is TextBlock) {
        return EditorSelection.collapsed(
          EditorPosition(blockId: b.id, offset: 0),
        );
      }
    }
    final fallback = safe.firstWhere((b) => b is TextBlock) as TextBlock;
    return EditorSelection.collapsed(
      EditorPosition(blockId: fallback.id, offset: 0),
    );
  }

  /// 按基类 [EditorBlock.containers] 扫描全文档：若同一 `groupId` 被拆成不连续段，
  /// 自动为后续段重发 `groupId`，防止不同位置的容器被错误合并。
  List<EditorBlock> _reIdDisjointContainerRuns(
    List<EditorBlock> blocks,
  ) {
    if (blocks.length < 2) return blocks;
    final activeIds = <String>{};
    final closedIds = <String>{};
    final activeRemap = <String, String>{};
    List<EditorBlock>? out;

    for (var i = 0; i < blocks.length; i++) {
      final block = blocks[i];
      final frames = block.containers;
      final currentIds = <String>{for (final f in frames) f.groupId};

      for (final oldId in activeIds.toList()) {
        if (!currentIds.contains(oldId)) {
          activeIds.remove(oldId);
          activeRemap.remove(oldId);
          closedIds.add(oldId);
        }
      }

      List<ContainerFrame>? replacedFrames;
      for (var j = 0; j < frames.length; j++) {
        final frame = frames[j];
        final origId = frame.groupId;
        String? remappedId = activeRemap[origId];
        if (remappedId == null && closedIds.contains(origId)) {
          remappedId = nextFrameGroupId();
          activeRemap[origId] = remappedId;
        }
        if (remappedId != null) {
          replacedFrames ??= [...frames];
          replacedFrames[j] = frame.withGroupId(remappedId);
        }
        activeIds.add(origId);
      }

      if (replacedFrames != null) {
        out ??= [...blocks];
        out[i] = switch (block) {
          final TextBlock tb => tb.copyWith(containers: replacedFrames),
          final IslandBlock ib => ib.copyWith(containers: replacedFrames),
        };
      }
    }
    return out ?? blocks;
  }

  /// 当前选区是否为单个行内图片原子的整选（直接打字落图旁而不覆写删图）。
  bool _isSingleImageAtomSelection(EditorSelection? sel) {
    if (sel == null || sel.isCollapsed || !sel.isSingleBlock) return false;
    final norm = normalizedSelection();
    if (norm == null) return false;
    final (from, to) = norm;
    if (to.offset != from.offset + 1) return false;
    final block = textBlockById(from.blockId);
    if (block == null) return false;
    return displayBlockFor(block).content.atoms[from.offset] is ImageRun;
  }

  /// 即时渲染模式下对 [content] 执行行内字面扫描重折叠；所见即所得模式原样返回。
  SpinResult _maybeSpin(EditableTextContent content, int caret) {
    if (_mode != EditorMode.ir) return (content: content, caret: caret);
    return spinInlineMarks(content, caret: caret, guardInclusive: true);
  }

  /// 剪贴板/文本替换共用的内容拼接辅助。
  EditableTextContent _spliceContent(
    EditableTextContent content,
    int offset,
    EditableTextContent inserted,
  ) {
    final (head, tail) = content.split(offset);
    return head.concat(inserted).concat(tail);
  }

  // -----------------------------------------------------------------
  // 跨职责域抽象协作契约（由各职责 mixin 实现）
  // -----------------------------------------------------------------

  _HistoryEntry get _currentHistoryEntry;

  void _commit(
    List<EditorBlock> newBlocks,
    EditorSelection? newSelection, {
    required bool groupWithPrevious,
    TextRange composing = TextRange.empty,
    bool recordHistory = true,
    bool sealBeforeCommit = false,
    bool clearPendingOnCommit = true,
    EditorStructureIntent? intent,
  });

  T runAtomicEdit<T>(T Function() edit);
  void sealHistory();
  void _recordInputRuleUndo({
    required _HistoryEntry before,
    required int revisionBefore,
  });
  bool _tryUndoInputRule();

  void updateSelection(
    EditorSelection? selection, {
    bool deferIrReconcile = false,
  });
  void _reconcileLiteralsAfterCaretMove(String? prevBlockId);
  void _selectIsland(String islandId);

  void insertText(String inserted);
  bool replaceCrossBlockSelection(
    String inserted, {
    required int caretOffset,
    TextRange composing = TextRange.empty,
  });
  void deleteSelection();
  void splitBlock();
  void mergeWithPrevious(String blockId);

  bool _isContinuousEditAt(String blockId, int offset);
  bool _suppressEndExtension(
    EditableTextContent c,
    String blockId,
    int offset,
    String inserted,
  );
  EditableTextContent _stripNonLinkAttrMarks(
    EditableTextContent content,
    int start,
    int end,
  );
  bool applyAutoLinkifyBeforeOffset(String blockId, int boundaryOffset);

  void insertAtom(InlineNode atom);
  List<EditorBlock> exportBlocks({List<EditorBlock>? fragment});
  EditorPosition toFoldedPosition(
    EditorPosition livePos, {
    List<EditorBlock>? blocks,
  });
  EditorSelection toFoldedSelection(
    EditorSelection liveSel, {
    List<EditorBlock>? blocks,
  });
}

/// 编辑器状态机。
class EditorState extends _EditorStateBase
    with
        _EditorStateHistoryMixin,
        _EditorStateNavigationMixin,
        _EditorStateFormattingMixin,
        _EditorStateStructureMixin,
        _EditorStateClipboardMixin {
  EditorState({
    required super.blocks,
    super.documentBinding,
    super.extensions,
  }) {
    _documentBindingState = documentBinding?.prepare(null, exportBlocks());
  }

  /// 便捷构造:从纯文本段落列表建文档。
  factory EditorState.fromTexts(
    List<String> paragraphs, {
    List<FluxdoEditorExtension> extensions = const [],
  }) {
    var counter = 0;
    return EditorState(
      blocks: [
        for (final t in (paragraphs.isEmpty ? [''] : paragraphs))
          TextBlock(
            id: 'e_${counter++}',
            content: EditableTextContent(text: t),
          ),
      ],
      extensions: extensions,
    );
  }
}

extension<T> on T {
  R let<R>(R Function(T) f) => f(this);
}
