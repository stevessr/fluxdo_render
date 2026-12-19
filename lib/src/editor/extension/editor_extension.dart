/// 编辑器声明式扩展点协议与注册表。
///
/// 提供按键拦截、输入规则、事务后置规范化守卫、粘贴处理与自定义命令 5 类
/// 可插拔扩展能力，按优先级顺序调度；未注册扩展时保持零额外开销。
library;

import 'package:flutter/widgets.dart';

import '../model/editor_state.dart';

/// 事务后置守卫的最大收敛轮次，防止相互触发或自激守卫引发无限循环。
const int kMaxTransactionGuardPasses = 8;

/// 按键扩展处理器。
///
/// 返回 [KeyEventResult.ignored] 表示不消费并继续透传给下一优先级扩展或默认分支；
/// 返回 [KeyEventResult.handled] 或 [KeyEventResult.skipRemainingHandlers] 时立即短路返回。
typedef EditorExtensionKeyHandler =
    KeyEventResult Function(
      EditorState state,
      KeyEvent event,
      VoidCallback onEdited,
    );

/// 输入规则扩展处理器。
///
/// 返回 `true` 表示规则已命中并消费本次触发，停止继续向低优先级规则分发。
typedef EditorInputRuleHandler =
    bool Function(EditorState state, String blockId, String typedChar);

/// 事务后置守卫回调。
///
/// 在单次事务落盘后按扩展优先级依次执行；守卫可在回调中发起规范化改写，
/// 内核会在 [kMaxTransactionGuardPasses] 轮次上限内自动收敛并合并为同一步撤销。
typedef EditorTransactionGuard =
    void Function(EditorState state, EditorTransactionContext context);

/// 粘贴扩展处理器。
///
/// 返回 `true` 表示已处理本次粘贴，停止继续向低优先级处理器或默认粘贴管线透传。
typedef EditorPasteHandler =
    bool Function(EditorState state, EditorPasteContext context);

/// 扩展命令处理器。
///
/// 通过 [EditorState.runExtensionCommand] 按命令名分发，可返回任意执行结果。
typedef EditorExtensionCommand =
    Object? Function(EditorState state, [Object? args]);

/// 事务后置守卫上下文快照。
@immutable
class EditorTransactionContext {
  const EditorTransactionContext({
    required this.previousBlocks,
    required this.nextBlocks,
    required this.previousSelection,
    required this.nextSelection,
    required this.intent,
    required this.recordHistory,
    required this.pass,
  });

  /// 本轮事务提交前的块列表快照。
  final List<EditorBlock> previousBlocks;

  /// 当前已落盘的最新块列表快照。
  final List<EditorBlock> nextBlocks;

  /// 本轮事务提交前的选区快照。
  final EditorSelection? previousSelection;

  /// 当前已落盘的最新选区快照。
  final EditorSelection? nextSelection;

  /// 触发本次事务的结构意图（无显式意图时为 null）。
  final EditorStructureIntent? intent;

  /// 原始事务是否记录了撤销历史。
  final bool recordHistory;

  /// 当前守卫收敛轮次（从 0 开始，严格小于 [kMaxTransactionGuardPasses]）。
  final int pass;
}

/// 粘贴扩展上下文。
@immutable
class EditorPasteContext {
  const EditorPasteContext({this.plainText, this.html, this.blocks});

  /// 剪贴板纯文本内容。
  final String? plainText;

  /// 剪贴板 HTML 内容。
  final String? html;

  /// 已解析好的块级片段（如有）。
  final List<EditorBlock>? blocks;
}

/// 声明式编辑器扩展定义。
///
/// 通过 [priority] 控制调度顺序：数值越大越先执行，相同优先级按注册先后顺序稳定执行。
/// 同 [id] 再次注册时会替换旧定义。
@immutable
class FluxdoEditorExtension {
  const FluxdoEditorExtension({
    required this.id,
    this.priority = 0,
    this.keyHandlers = const [],
    this.inputRules = const [],
    this.transactionGuards = const [],
    this.pasteHandlers = const [],
    this.commands = const {},
  });

  /// 扩展唯一标识。
  final String id;

  /// 调度优先级（数值越大越优先执行，默认 0）。
  final int priority;

  /// 按键责任链处理器列表。
  final List<EditorExtensionKeyHandler> keyHandlers;

  /// 输入规则责任链处理器列表。
  final List<EditorInputRuleHandler> inputRules;

  /// 事务后置守卫列表。
  final List<EditorTransactionGuard> transactionGuards;

  /// 粘贴责任链处理器列表。
  final List<EditorPasteHandler> pasteHandlers;

  /// 可通过 [EditorState.runExtensionCommand] 调用的命名命令表。
  final Map<String, EditorExtensionCommand> commands;
}

class _RegisteredExtension {
  const _RegisteredExtension(this.extension, this.order);

  final FluxdoEditorExtension extension;
  final int order;
}

/// 编辑器扩展注册表。
///
/// 负责维护扩展的优先级排序与各类扩展点的预扁平化缓存，保证空注册表下全部热路径
/// 仅需一次布尔字段读取，零额外集合分配。
class EditorExtensionRegistry {
  EditorExtensionRegistry([
    Iterable<FluxdoEditorExtension> initial = const [],
  ]) {
    for (final ext in initial) {
      _entries[ext.id] = _RegisteredExtension(ext, _orderCounter++);
    }
    if (_entries.isNotEmpty) {
      _rebuildCaches();
    }
  }

  final Map<String, _RegisteredExtension> _entries =
      <String, _RegisteredExtension>{};
  int _orderCounter = 0;

  List<FluxdoEditorExtension> _ordered = const [];
  List<EditorExtensionKeyHandler> _keyHandlers = const [];
  List<EditorInputRuleHandler> _inputRules = const [];
  List<EditorTransactionGuard> _transactionGuards = const [];
  List<EditorPasteHandler> _pasteHandlers = const [];
  Map<String, EditorExtensionCommand> _commands = const {};

  /// 当前是否未注册任何扩展。
  bool get isEmpty => _ordered.isEmpty;

  /// 当前是否至少注册了一个扩展。
  bool get isNotEmpty => _ordered.isNotEmpty;

  /// 已注册扩展数量。
  int get length => _ordered.length;

  /// 按优先级降序（同优先级按注册先后）排列的只读扩展列表。
  List<FluxdoEditorExtension> get all => _ordered;

  /// 是否存在任意按键扩展处理器。
  bool get hasKeyHandlers => _keyHandlers.isNotEmpty;

  /// 是否存在任意输入规则扩展处理器。
  bool get hasInputRules => _inputRules.isNotEmpty;

  /// 是否存在任意事务后置守卫。
  bool get hasTransactionGuards => _transactionGuards.isNotEmpty;

  /// 是否存在任意粘贴扩展处理器。
  bool get hasPasteHandlers => _pasteHandlers.isNotEmpty;

  /// 是否存在任意注册命令。
  bool get hasCommands => _commands.isNotEmpty;

  /// 按优先级排好序的事务后置守卫只读快照。
  List<EditorTransactionGuard> get transactionGuards => _transactionGuards;

  /// 是否已注册指定 [id] 的扩展。
  bool contains(String id) => _entries.containsKey(id);

  /// 按 [id] 查找已注册扩展，未找到返回 null。
  FluxdoEditorExtension? byId(String id) => _entries[id]?.extension;

  /// 注册或覆盖同 [FluxdoEditorExtension.id] 的扩展。
  void register(FluxdoEditorExtension extension) {
    final existing = _entries[extension.id];
    _entries[extension.id] = _RegisteredExtension(
      extension,
      existing?.order ?? _orderCounter++,
    );
    _rebuildCaches();
  }

  /// 按 [id] 注销扩展；确实移除返回 `true`，不存在返回 `false`。
  bool unregister(String id) {
    if (_entries.remove(id) == null) return false;
    _rebuildCaches();
    return true;
  }

  /// 清空全部已注册扩展。
  void clear() {
    if (_entries.isEmpty) return;
    _entries.clear();
    _rebuildCaches();
  }

  /// 按优先级顺序分发硬件键盘事件；首个返回非 [KeyEventResult.ignored] 时立即短路返回。
  KeyEventResult dispatchKeyEvent(
    EditorState state,
    KeyEvent event, {
    required VoidCallback onEdited,
  }) {
    final handlers = _keyHandlers;
    if (handlers.isEmpty) return KeyEventResult.ignored;
    for (final handler in handlers) {
      final result = handler(state, event, onEdited);
      if (result != KeyEventResult.ignored) {
        return result;
      }
    }
    return KeyEventResult.ignored;
  }

  /// 按优先级顺序分发输入规则；首个返回 `true` 时短路返回。
  bool dispatchInputRules(
    EditorState state,
    String blockId,
    String typedChar,
  ) {
    final rules = _inputRules;
    if (rules.isEmpty) return false;
    for (final rule in rules) {
      if (rule(state, blockId, typedChar)) return true;
    }
    return false;
  }

  /// 按优先级顺序分发粘贴处理器；首个返回 `true` 时短路返回。
  bool dispatchPasteHandlers(EditorState state, EditorPasteContext context) {
    final handlers = _pasteHandlers;
    if (handlers.isEmpty) return false;
    for (final handler in handlers) {
      if (handler(state, context)) return true;
    }
    return false;
  }

  /// 是否已注册名为 [name] 的扩展命令。
  bool hasCommand(String name) => _commands.containsKey(name);

  /// 查询名为 [name] 的最高优先级扩展命令。
  EditorExtensionCommand? commandOf(String name) => _commands[name];

  /// 分发名为 [name] 的扩展命令；未注册时安全返回 null。
  Object? runCommand(EditorState state, String name, [Object? args]) {
    final command = _commands[name];
    if (command == null) return null;
    return command(state, args);
  }

  void _rebuildCaches() {
    if (_entries.isEmpty) {
      _ordered = const [];
      _keyHandlers = const [];
      _inputRules = const [];
      _transactionGuards = const [];
      _pasteHandlers = const [];
      _commands = const {};
      return;
    }
    final sorted = _entries.values.toList()
      ..sort((a, b) {
        final byPriority = b.extension.priority.compareTo(a.extension.priority);
        if (byPriority != 0) return byPriority;
        return a.order.compareTo(b.order);
      });
    final ordered = <FluxdoEditorExtension>[];
    final keyHandlers = <EditorExtensionKeyHandler>[];
    final inputRules = <EditorInputRuleHandler>[];
    final transactionGuards = <EditorTransactionGuard>[];
    final pasteHandlers = <EditorPasteHandler>[];
    final commands = <String, EditorExtensionCommand>{};

    for (final entry in sorted) {
      final ext = entry.extension;
      ordered.add(ext);
      if (ext.keyHandlers.isNotEmpty) {
        keyHandlers.addAll(ext.keyHandlers);
      }
      if (ext.inputRules.isNotEmpty) {
        inputRules.addAll(ext.inputRules);
      }
      if (ext.transactionGuards.isNotEmpty) {
        transactionGuards.addAll(ext.transactionGuards);
      }
      if (ext.pasteHandlers.isNotEmpty) {
        pasteHandlers.addAll(ext.pasteHandlers);
      }
      if (ext.commands.isNotEmpty) {
        for (final cmd in ext.commands.entries) {
          // 高优先级先注册的命令优先保留，不被低优先级覆盖。
          commands.putIfAbsent(cmd.key, () => cmd.value);
        }
      }
    }

    _ordered = List<FluxdoEditorExtension>.unmodifiable(ordered);
    _keyHandlers = keyHandlers.isEmpty
        ? const []
        : List<EditorExtensionKeyHandler>.unmodifiable(keyHandlers);
    _inputRules = inputRules.isEmpty
        ? const []
        : List<EditorInputRuleHandler>.unmodifiable(inputRules);
    _transactionGuards = transactionGuards.isEmpty
        ? const []
        : List<EditorTransactionGuard>.unmodifiable(transactionGuards);
    _pasteHandlers = pasteHandlers.isEmpty
        ? const []
        : List<EditorPasteHandler>.unmodifiable(pasteHandlers);
    _commands = commands.isEmpty
        ? const {}
        : Map<String, EditorExtensionCommand>.unmodifiable(commands);
  }
}
