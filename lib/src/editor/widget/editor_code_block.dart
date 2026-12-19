/// 代码块岛内原位编辑(对齐官方 ProseMirror composer:代码块直接在
/// 内容区编辑,不弹源码对话框)。
///
/// 结构照 EditorTableGrid 的成功先例:
/// - 主体在 [kEditorSelfManagedRegion] 自管区内 —— 编辑器 tap/pan 命中
///   即让路,内部 TextField 的焦点/IME/按键不被编辑器抢;
/// - 左上角块级选择柄在自管区**外**(hover/选中显)→ 编辑器整选本岛,
///   选中后退格删整块;
/// - 展示态视觉 = NodeFactory.buildCodeBlock 同款外壳(灰底圆角 + 语言
///   顶栏);单击代码区原位切换为 monospace 多行 TextField,失焦提交;
/// - 语言标签编辑态变成单行小输入框,改完随代码一起上抛。
///
/// 提交:[onChanged] 上抛新 code/language,宿主直接
/// `state.updateIslandNode(CodeBlockNode(...))` —— 结构化节点原位形变,
/// 不经 cook(比表格链路更短;序列化器 fence 冲突已处理:内容含 ```
/// 自动升 ````)。
library;

import 'dart:math' as math;

import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/rendering.dart' show RenderEditable, RendererBinding;
import 'package:flutter/scheduler.dart' show SchedulerBinding, SchedulerPhase;
import 'package:flutter/services.dart'
    show
        FilteringTextInputFormatter,
        HardwareKeyboard,
        KeyDownEvent,
        KeyRepeatEvent,
        LogicalKeyboardKey;
import 'package:material_ui/material_ui.dart';

import '../../config/render_shapes.dart';
import '../../node/node.dart';
import '../../render/ai_content_badge.dart';
import 'editor_pending_edit_target.dart';
import 'editor_table_grid.dart' show kEditorSelfManagedRegion;

final RegExp _kForbiddenLangChars = RegExp(r'[`\r\n]');
final RegExp _kLeadingAiOptionRe = RegExp(r'^ai(?:[\s,]|$)');
const String _kCodeIndent = '  ';

class EditorCodeBlock extends StatefulWidget {
  const EditorCodeBlock({
    super.key,
    required this.node,
    required this.onChanged,
    this.selected = false,
    this.autoEdit = false,
    this.editRequestGeneration = 0,
    this.onSelectRequest,
    this.onContextMenu,
    this.onExitCodeBlock,
    this.onExitCodeBlockBefore,
    this.onEditingRectChanged,
    this.onUndoExhausted,
    this.highlightBuilder,
  });

  final CodeBlockNode node;

  /// 编辑提交(失焦/主动落盘/Shift+Enter):新 code + language。宿主 updateIslandNode。
  final void Function(String code, String? language) onChanged;

  /// 整选态(编辑器选区恰覆盖本块):primary 描边。
  final bool selected;

  /// 插入后自动进入编辑态并聚焦代码框(``` 回车新建时为 true)。
  final bool autoEdit;

  /// 外部显式请求自动进入代码编辑态的递增代次。
  final int editRequestGeneration;

  /// 左上角选择柄点击 → 编辑器整选本块(选中后退格/Delete 删除)。
  final VoidCallback? onSelectRequest;
  final VoidCallback? onContextMenu;

  /// 向下退出代码块（Shift+Enter、末行按 ↓、末尾空行再按 Enter）时触发。
  final VoidCallback? onExitCodeBlock;

  /// 首行按 ↑ 向上退出代码块时触发。
  final VoidCallback? onExitCodeBlockBefore;

  /// 当前编辑区（优先当前光标行）的全局矩形；失焦或退出编辑态上报 null。
  final ValueChanged<Rect?>? onEditingRectChanged;

  /// 编辑态按 Cmd/Ctrl+Z 且代码正文与语言均已回到本次进入编辑态时的初始快照时触发，
  /// 由宿主接回主编辑器焦点并衔接主撤销栈。
  final VoidCallback? onUndoExhausted;

  /// 展示态代码渲染(宿主注入语法高亮;null 用 monospace 纯文本)。
  final Widget Function(BuildContext context, String code, String? language)?
  highlightBuilder;

  @override
  State<EditorCodeBlock> createState() => _EditorCodeBlockState();
}

class _EditorCodeBlockState extends State<EditorCodeBlock>
    with WidgetsBindingObserver, EditorPendingEditTarget {
  bool _editing = false;
  bool _hover = false;
  bool _deactivated = false;
  bool _rectReportScheduled = false;
  String? _preservedFenceOptions;
  String _initialCode = '';
  String _initialLang = '';

  final GlobalKey _codeFieldKey = GlobalKey();
  final GlobalKey _langFieldKey = GlobalKey();
  late final TextEditingController _codeController = TextEditingController();
  late final TextEditingController _langController = TextEditingController();
  final FocusNode _codeFocus = FocusNode(debugLabel: 'codeblock-code');
  final FocusNode _langFocus = FocusNode(debugLabel: 'codeblock-lang');

  @override
  bool get isEditingPendingInline => _editing;

  @override
  bool commitPendingInlineEdit() => _commit();

  static (String lang, String? options) _splitLanguageAndOptions(String? raw) {
    final source = raw ?? '';
    final trimmed = source.trim();
    if (trimmed.isEmpty) return ('', null);
    if (source.startsWith(RegExp(r'\s')) &&
        _kLeadingAiOptionRe.hasMatch(trimmed)) {
      return ('', trimmed);
    }
    final space = trimmed.indexOf(RegExp(r'\s'));
    if (space < 0) return (trimmed, null);
    final lang = trimmed.substring(0, space);
    final opts = trimmed.substring(space).trim();
    return (lang, opts.isEmpty ? null : opts);
  }

  static String _sanitizeLanguageInput(String raw) =>
      raw.replaceAll(_kForbiddenLangChars, '').trim().toLowerCase();

  /// 合并净化后的语言名与原有非语言围栏选项（对齐 Discourse `code-block.js`）：
  /// 若保留了非 `ai` 选项且用户清空语言，写入 `auto <options>` 避免选项被误判为语言名；
  /// 若仅保留 `ai` 选项且用户清空语言，写入 `' <options>'` 保留无语言 AI 围栏形态。
  static String? _composeLanguage(String sanitizedLang, String? options) {
    if (options != null && options.isNotEmpty) {
      if (sanitizedLang.contains(RegExp(r'\s'))) {
        return sanitizedLang;
      }
      final effectiveLang = sanitizedLang.isNotEmpty
          ? sanitizedLang
          : (_kLeadingAiOptionRe.hasMatch(options) ? '' : 'auto');
      return effectiveLang.isEmpty ? ' $options' : '$effectiveLang $options';
    }
    return sanitizedLang.isEmpty ? null : sanitizedLang;
  }

  void _syncControllersFromNode() {
    _codeController.text = widget.node.code;
    final (lang, options) = _splitLanguageAndOptions(widget.node.language);
    _preservedFenceOptions = options;
    _langController.text = lang;
  }

  void _safeSetState(VoidCallback fn, {bool allowSync = true}) {
    fn();
    if (!mounted || _deactivated) return;
    final phase = SchedulerBinding.instance.schedulerPhase;
    if (allowSync &&
        phase != SchedulerPhase.persistentCallbacks &&
        phase != SchedulerPhase.midFrameMicrotasks) {
      setState(() {});
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_deactivated) setState(() {});
    });
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _syncControllersFromNode();
    // 首次挂载即请求自动编辑时同步建立编辑态，消除首帧非编辑态空窗并让主帧后立即聚焦。
    if (widget.autoEdit) {
      _editing = true;
      _initialCode = _codeController.text;
      _initialLang = _langController.text;
    }
    // 失焦提交:code 与 lang 两个焦点都离开才算离开编辑态(在两个
    // 输入框之间切换不提交不退出)。
    _codeFocus.addListener(_onFocusChange);
    _langFocus.addListener(_onFocusChange);
    _codeController.addListener(_onFieldValueChanged);
    _langController.addListener(_onFieldValueChanged);
    if (widget.autoEdit) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_deactivated && _editing) {
          _codeFocus.requestFocus();
          _scheduleEditingRectReport();
        }
      });
    }
  }

  @override
  void activate() {
    super.activate();
    _deactivated = false;
  }

  @override
  void deactivate() {
    _deactivated = true;
    super.deactivate();
  }

  @override
  void didUpdateWidget(covariant EditorCodeBlock oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_editing && (_codeFocus.hasFocus || _langFocus.hasFocus)) {
      _scheduleEditingRectReport();
    }
    final requestedAutoEdit =
        (widget.autoEdit && !oldWidget.autoEdit) ||
        widget.editRequestGeneration != oldWidget.editRequestGeneration;
    if (requestedAutoEdit) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _deactivated) return;
        if (!_editing) {
          _startEdit();
        } else if (!_codeFocus.hasFocus && !_langFocus.hasFocus) {
          _codeFocus.requestFocus();
          _scheduleEditingRectReport();
        }
      });
    }
    if (oldWidget.node != widget.node) {
      // 外部变更（如 Undo/Redo 或远端同步）强制退出编辑态并同步最新节点，
      // 避免失焦时把过期输入缓冲反向写回覆盖撤销结果。
      if (_editing) {
        _editing = false;
        widget.onEditingRectChanged?.call(null);
        _codeFocus.unfocus();
        _langFocus.unfocus();
      }
      _syncControllersFromNode();
    }
  }

  @override
  void didChangeMetrics() {
    if (_editing && (_codeFocus.hasFocus || _langFocus.hasFocus)) {
      _scheduleEditingRectReport();
    }
  }

  @override
  void dispose() {
    // 严禁在 dispose 内同步调 widget.onChanged 触发父级 setState()（修补 #9a）；
    // 主动落盘统一由宿主在卸载前经 EditorPendingEditTarget.commitPendingInlineEdit 触发。
    widget.onEditingRectChanged?.call(null);
    WidgetsBinding.instance.removeObserver(this);
    _codeFocus.removeListener(_onFocusChange);
    _langFocus.removeListener(_onFocusChange);
    _codeController.removeListener(_onFieldValueChanged);
    _langController.removeListener(_onFieldValueChanged);
    _codeController.dispose();
    _langController.dispose();
    _codeFocus.dispose();
    _langFocus.dispose();
    super.dispose();
  }

  void _onFieldValueChanged() {
    if (_editing && (_codeFocus.hasFocus || _langFocus.hasFocus)) {
      _scheduleEditingRectReport();
    }
  }

  static RenderEditable? _findRenderEditable(RenderObject? root) {
    if (root == null) return null;
    if (root is RenderEditable) return root;
    RenderEditable? found;
    root.visitChildren((child) {
      found ??= _findRenderEditable(child);
    });
    return found;
  }

  Rect? _resolveEditingGlobalRect() {
    if (_codeFocus.hasFocus) {
      final root = _codeFieldKey.currentContext?.findRenderObject();
      final editable = _findRenderEditable(root);
      if (editable != null && editable.attached && editable.hasSize) {
        final sel = _codeController.selection;
        if (sel.isValid) {
          final offset = sel.extentOffset.clamp(0, _codeController.text.length);
          final localCaret = editable.getLocalRectForCaret(
            TextPosition(offset: offset),
          );
          final topLeft = editable.localToGlobal(localCaret.topLeft);
          return topLeft &
              Size(
                math.max(2.0, localCaret.width),
                math.max(16.0, localCaret.height),
              );
        }
      }
      if (root is RenderBox && root.attached && root.hasSize) {
        return root.localToGlobal(Offset.zero) & root.size;
      }
      return null;
    }
    if (_langFocus.hasFocus) {
      final root = _langFieldKey.currentContext?.findRenderObject();
      if (root is RenderBox && root.attached && root.hasSize) {
        return root.localToGlobal(Offset.zero) & root.size;
      }
    }
    return null;
  }

  void _scheduleEditingRectReport() {
    if (widget.onEditingRectChanged == null || _rectReportScheduled) return;
    _rectReportScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _rectReportScheduled = false;
      if (!mounted ||
          _deactivated ||
          !_editing ||
          (!_codeFocus.hasFocus && !_langFocus.hasFocus)) {
        return;
      }
      final rect = _resolveEditingGlobalRect();
      if (rect != null) {
        widget.onEditingRectChanged?.call(rect);
      }
    });
  }

  void _onFocusChange() {
    if (!_editing || _deactivated) return;
    if (_codeFocus.hasFocus || _langFocus.hasFocus) {
      _scheduleEditingRectReport();
      return;
    }
    // 帧后再判一次:两个框之间 tab 切换时会有一帧双 false
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _deactivated || !_editing) return;
      if (_codeFocus.hasFocus || _langFocus.hasFocus) {
        _scheduleEditingRectReport();
        return;
      }
      _commit();
    });
  }

  void _startEdit() {
    if (_editing || _deactivated) return;
    setState(() {
      _editing = true;
      _syncControllersFromNode();
      _initialCode = _codeController.text;
      _initialLang = _langController.text;
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !_deactivated && _editing) {
        _codeFocus.requestFocus();
        _scheduleEditingRectReport();
      }
    });
  }

  bool _commit({bool allowSyncSetState = true}) {
    if (!_editing) return false;
    final code = _codeController.text;
    final sanitizedLang = _sanitizeLanguageInput(_langController.text);
    final lang = (widget.node.rawHtml || widget.node.rawMarkdown)
        ? widget.node.language
        : _composeLanguage(sanitizedLang, _preservedFenceOptions);
    _safeSetState(() => _editing = false, allowSync: allowSyncSetState);
    widget.onEditingRectChanged?.call(null);
    final changed = code != widget.node.code || lang != widget.node.language;
    if (changed) {
      widget.onChanged(code, lang);
    }
    return changed;
  }

  /// 向上查找最近的宿主主编辑器可获焦节点（遇 FocusScopeNode 即停，避免落入路由作用域黑洞）。
  static FocusNode? _findHostEditorFocusNode(FocusNode node) {
    for (final ancestor in node.ancestors) {
      if (ancestor is FocusScopeNode) break;
      if (ancestor.canRequestFocus) return ancestor;
    }
    return null;
  }

  /// 将焦点明确归还给主编辑器（优先整选当前块，必要时直接聚焦宿主主编辑器节点）。
  void _returnFocusToHost(FocusNode? hostFocus) {
    var delegated = false;
    if (mounted && !_deactivated && widget.onSelectRequest != null) {
      widget.onSelectRequest!();
      delegated = true;
    }
    if (hostFocus != null &&
        hostFocus.canRequestFocus &&
        hostFocus.context != null) {
      hostFocus.requestFocus();
      delegated = true;
    }
    if (!delegated) {
      if (_codeFocus.hasFocus) _codeFocus.unfocus();
      if (_langFocus.hasFocus) _langFocus.unfocus();
    }
  }

  /// Esc = 放弃本次修改退出编辑态；[returnFocus] 为 true 时归还主编辑器焦点。
  void _cancel({bool returnFocus = true}) {
    if (!_editing) return;
    final hostFocus = returnFocus
        ? (_findHostEditorFocusNode(_codeFocus) ??
              _findHostEditorFocusNode(_langFocus))
        : null;
    widget.onEditingRectChanged?.call(null);
    _safeSetState(() {
      _editing = false;
      _syncControllersFromNode();
    });
    if (returnFocus) {
      _returnFocusToHost(hostFocus);
    } else {
      if (_codeFocus.hasFocus) _codeFocus.unfocus();
      if (_langFocus.hasFocus) _langFocus.unfocus();
    }
  }

  bool get _hasActiveComposing {
    final codeComposing = _codeController.value.composing;
    final langComposing = _langController.value.composing;
    return (codeComposing.isValid && !codeComposing.isCollapsed) ||
        (langComposing.isValid && !langComposing.isCollapsed);
  }

  /// 代码块内 Tab / Shift+Tab 缩进与反缩进（2 空格，对齐 Discourse `code-block.js`）。
  void _applyCodeIndent({required bool outdent}) {
    final value = _codeController.value;
    final sel = value.selection;
    if (!sel.isValid) return;
    final text = value.text;
    final from = sel.start;
    final to = sel.end;
    final reversed = sel.baseOffset > sel.extentOffset;

    if (!outdent && sel.isCollapsed) {
      final nextText = text.replaceRange(from, to, _kCodeIndent);
      _codeController.value = TextEditingValue(
        text: nextText,
        selection: TextSelection.collapsed(offset: from + _kCodeIndent.length),
      );
      return;
    }

    final firstLineStart = from == 0 ? 0 : text.lastIndexOf('\n', from - 1) + 1;
    final effectiveTo = (to > from && text[to - 1] == '\n') ? to - 1 : to;
    final lineStarts = <int>[firstLineStart];
    var nextLineStart = text.indexOf('\n', firstLineStart) + 1;
    while (nextLineStart > 0 && nextLineStart <= effectiveTo) {
      lineStarts.add(nextLineStart);
      nextLineStart = text.indexOf('\n', nextLineStart) + 1;
    }

    var newText = text;
    var newFrom = from;
    var newTo = to;

    for (final lineStart in lineStarts.reversed) {
      if (outdent) {
        final tail = newText.substring(lineStart);
        final removeCount = tail.startsWith(_kCodeIndent)
            ? _kCodeIndent.length
            : (tail.startsWith(' ') ? 1 : 0);
        if (removeCount == 0) continue;
        newText = newText.replaceRange(lineStart, lineStart + removeCount, '');
        if (newFrom > lineStart) {
          newFrom -= math.min(removeCount, newFrom - lineStart);
        }
        if (newTo > lineStart) {
          newTo -= math.min(removeCount, newTo - lineStart);
        }
      } else {
        newText = newText.replaceRange(lineStart, lineStart, _kCodeIndent);
        if (lineStart <= newFrom) {
          newFrom += _kCodeIndent.length;
        }
        newTo += _kCodeIndent.length;
      }
    }

    if (newText == text) return;
    _codeController.value = TextEditingValue(
      text: newText,
      selection: reversed
          ? TextSelection(baseOffset: newTo, extentOffset: newFrom)
          : TextSelection(baseOffset: newFrom, extentOffset: newTo),
    );
  }

  /// 检查是否命中内部撤销已耗尽时的 Cmd/Ctrl+Z：
  /// 若代码正文与语言输入均与本次进入编辑态时的初始快照完全一致，
  /// 则干净退出编辑态（不产生无效空提交）并回调 [EditorCodeBlock.onUndoExhausted]；
  /// 若仍有本轮未撤回修改，则放行给内部 TextField 原生撤销栈。
  bool _tryHandleUndoExhausted(KeyEvent event) {
    if (event is! KeyDownEvent ||
        event.logicalKey != LogicalKeyboardKey.keyZ ||
        widget.onUndoExhausted == null) {
      return false;
    }
    final kb = HardwareKeyboard.instance;
    final isMac = defaultTargetPlatform == TargetPlatform.macOS;
    final primary = isMac
        ? (kb.isMetaPressed && !kb.isControlPressed)
        : (kb.isControlPressed && !kb.isMetaPressed);
    if (!primary || kb.isShiftPressed || kb.isAltPressed) {
      return false;
    }
    if (_codeController.text != _initialCode ||
        _langController.text != _initialLang) {
      return false;
    }
    _cancel(returnFocus: false);
    widget.onUndoExhausted!();
    return true;
  }

  KeyEventResult _handleContainerKeyEvent(FocusNode node, KeyEvent event) {
    if (!_editing || _hasActiveComposing) return KeyEventResult.ignored;
    if (event is KeyDownEvent &&
        event.logicalKey == LogicalKeyboardKey.escape) {
      _cancel();
      return KeyEventResult.handled;
    }
    if (_tryHandleUndoExhausted(event)) {
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  /// 判断折叠光标是否位于代码正文的首视觉行（firstLine=true）或末视觉行。
  /// 优先用 RenderEditable 精确测量视觉行纵坐标，避免软换行中段误退出。
  bool _isAtCodeLineBoundary({required bool firstLine}) {
    final value = _codeController.value;
    final sel = value.selection;
    if (!sel.isValid || !sel.isCollapsed) return false;
    final text = value.text;
    final offset = sel.extentOffset.clamp(0, text.length);
    final editable = _findRenderEditable(
      _codeFieldKey.currentContext?.findRenderObject(),
    );
    if (editable != null && editable.attached && editable.hasSize) {
      final current = editable.getLocalRectForCaret(
        TextPosition(offset: offset),
      );
      final boundary = editable.getLocalRectForCaret(
        TextPosition(offset: firstLine ? 0 : text.length),
      );
      final tolerance = math.max(
        1.0,
        math.min(current.height, boundary.height) * 0.5,
      );
      return (current.top - boundary.top).abs() < tolerance;
    }
    return firstLine
        ? !text.substring(0, offset).contains('\n')
        : !text.substring(offset).contains('\n');
  }

  KeyEventResult _handleCodeKeyEvent(FocusNode node, KeyEvent event) {
    if (!_editing) return KeyEventResult.ignored;
    if (_hasActiveComposing) {
      // IME 组词期不触发代码块快捷键；同时吞掉 Tab 防止焦点遍历切出代码框。
      return (event is KeyDownEvent || event is KeyRepeatEvent) &&
              event.logicalKey == LogicalKeyboardKey.tab
          ? KeyEventResult.handled
          : KeyEventResult.ignored;
    }
    if (_tryHandleUndoExhausted(event)) {
      return KeyEventResult.handled;
    }

    final kb = HardwareKeyboard.instance;
    final hasOtherModifier =
        kb.isControlPressed || kb.isMetaPressed || kb.isAltPressed;
    if (hasOtherModifier) return KeyEventResult.ignored;

    final isEnter =
        event.logicalKey == LogicalKeyboardKey.enter ||
        event.logicalKey == LogicalKeyboardKey.numpadEnter;
    if (event is KeyDownEvent && isEnter && kb.isShiftPressed) {
      _commit();
      _codeFocus.unfocus();
      widget.onExitCodeBlock?.call();
      return KeyEventResult.handled;
    }

    // 末尾连续空行（或末行全空且已有换行）再按 Enter：裁掉尾部多余空行并向下退出。
    if (event is KeyDownEvent &&
        isEnter &&
        !kb.isShiftPressed &&
        widget.onExitCodeBlock != null) {
      final value = _codeController.value;
      final sel = value.selection;
      final text = value.text;
      if (sel.isValid &&
          sel.isCollapsed &&
          sel.extentOffset == text.length &&
          text.endsWith('\n')) {
        final trimmed = text.replaceFirst(RegExp(r'\n+$'), '');
        _codeController.value = TextEditingValue(
          text: trimmed,
          selection: TextSelection.collapsed(offset: trimmed.length),
        );
        _commit();
        _codeFocus.unfocus();
        widget.onExitCodeBlock!();
        return KeyEventResult.handled;
      }
    }

    // 首行按 ↑ 向上退出代码块，末行按 ↓ 向下退出代码块。
    if (event is KeyDownEvent && !kb.isShiftPressed) {
      if (event.logicalKey == LogicalKeyboardKey.arrowUp &&
          widget.onExitCodeBlockBefore != null &&
          _isAtCodeLineBoundary(firstLine: true)) {
        _commit();
        _codeFocus.unfocus();
        widget.onExitCodeBlockBefore!();
        return KeyEventResult.handled;
      }
      if (event.logicalKey == LogicalKeyboardKey.arrowDown &&
          widget.onExitCodeBlock != null &&
          _isAtCodeLineBoundary(firstLine: false)) {
        _commit();
        _codeFocus.unfocus();
        widget.onExitCodeBlock!();
        return KeyEventResult.handled;
      }
    }

    if ((event is KeyDownEvent || event is KeyRepeatEvent) &&
        event.logicalKey == LogicalKeyboardKey.tab) {
      _applyCodeIndent(outdent: kb.isShiftPressed);
      return KeyEventResult.handled;
    }

    return KeyEventResult.ignored;
  }

  static bool get _isDesktopPlatform =>
      defaultTargetPlatform == TargetPlatform.macOS ||
      defaultTargetPlatform == TargetPlatform.windows ||
      defaultTargetPlatform == TargetPlatform.linux;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final codeStyle = TextStyle(
      fontFamily: 'monospace',
      fontFamilyFallback: const ['Menlo', 'Consolas', 'monospace'],
      fontSize: 13,
      height: 1.5,
      color: scheme.onSurface,
    );

    // ---- 顶栏:语言标签(编辑态=输入框)+ 徽章/菜单 + 编辑提示 ----
    // 使用 LayoutBuilder 避免窄屏/AI 徽章下 RenderFlex 溢出，仅在窄屏/移动端编辑态
    // 隐藏 'Esc 取消 · 点击外部保存' 提示（宽屏桌面端与非编辑态 0 变化）。
    final topBar = Padding(
      padding: const EdgeInsets.fromLTRB(12, 4, 6, 4),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final showEditHint =
              _editing && _isDesktopPlatform && constraints.maxWidth >= 420;
          final langDisplay = widget.node.rawHtml
              ? 'HTML 源码'
              : widget.node.rawMarkdown
              ? 'Markdown 源码'
              : ((widget.node.language == null ||
                        widget.node.language!.trim().isEmpty)
                    ? 'TEXT'
                    : widget.node.language!.toUpperCase());
          final langFieldWidth = math.min(
            120.0,
            math.max(60.0, constraints.maxWidth * 0.35),
          );
          final isEditableLang =
              _editing && !widget.node.rawHtml && !widget.node.rawMarkdown;
          return Row(
            children: [
              if (isEditableLang) ...[
                SizedBox(
                  width: langFieldWidth,
                  child: TextField(
                    key: _langFieldKey,
                    controller: _langController,
                    focusNode: _langFocus,
                    inputFormatters: [
                      FilteringTextInputFormatter.deny(_kForbiddenLangChars),
                    ],
                    style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w600,
                      letterSpacing: 0.4,
                      color: scheme.onSurface.withValues(alpha: 0.85),
                    ),
                    decoration: InputDecoration(
                      isDense: true,
                      hintText: '语言(如 dart)',
                      hintStyle: TextStyle(
                        fontSize: 11,
                        color: scheme.onSurfaceVariant.withValues(alpha: 0.55),
                      ),
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 6,
                        vertical: 4,
                      ),
                      border: OutlineInputBorder(
                        borderRadius: context.renderShapes.borderRadius(4),
                        borderSide: BorderSide(color: scheme.outlineVariant),
                      ),
                    ),
                    onSubmitted: (_) {
                      final hostFocus =
                          _findHostEditorFocusNode(_langFocus) ??
                          _findHostEditorFocusNode(_codeFocus);
                      _commit();
                      _returnFocusToHost(hostFocus);
                    },
                  ),
                ),
                if (widget.node.aiGenerated) ...[
                  const SizedBox(width: 8),
                  const AiContentBadge(),
                ],
                const SizedBox(width: 8),
                Expanded(
                  child: Align(
                    alignment: Alignment.centerRight,
                    child: showEditHint
                        ? Text(
                            'Esc 取消 · 点击外部保存',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 10,
                              color: scheme.onSurfaceVariant.withValues(
                                alpha: 0.6,
                              ),
                            ),
                          )
                        : const SizedBox.shrink(),
                  ),
                ),
              ] else ...[
                Expanded(
                  child: Row(
                    children: [
                      Flexible(
                        child: Text(
                          langDisplay,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: scheme.onSurface.withValues(alpha: 0.8),
                            letterSpacing: 0.4,
                          ),
                        ),
                      ),
                      if (widget.node.aiGenerated) ...[
                        const SizedBox(width: 8),
                        const AiContentBadge(),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                if (showEditHint)
                  Text(
                    'Esc 取消 · 点击外部保存',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 10,
                      color: scheme.onSurfaceVariant.withValues(alpha: 0.6),
                    ),
                  )
                else if (!_editing && _hover)
                  Text(
                    '点击编辑',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: 10,
                      color: scheme.onSurfaceVariant.withValues(alpha: 0.6),
                    ),
                  ),
              ],
              if (widget.onContextMenu != null) ...[
                const SizedBox(width: 2),
                IconButton(
                  tooltip: '代码块操作',
                  visualDensity: VisualDensity.compact,
                  constraints: const BoxConstraints.tightFor(
                    width: 34,
                    height: 30,
                  ),
                  padding: EdgeInsets.zero,
                  onPressed: () {
                    widget.onSelectRequest?.call();
                    widget.onContextMenu!();
                  },
                  icon: Icon(
                    Icons.more_horiz_rounded,
                    size: 16,
                    color: scheme.onSurfaceVariant,
                  ),
                ),
              ],
            ],
          );
        },
      ),
    );

    // ---- 主体:展示态(高亮/纯文本)或编辑态(多行 TextField)----
    final Widget bodyContent;
    if (_editing) {
      bodyContent = Padding(
        padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
        child: Focus(
          skipTraversal: true,
          canRequestFocus: false,
          onKeyEvent: _handleCodeKeyEvent,
          child: TextField(
            key: _codeFieldKey,
            controller: _codeController,
            focusNode: _codeFocus,
            style: codeStyle,
            maxLines: null,
            minLines: 3,
            // 主题的 enabledBorder / focusedBorder 优先于 border，需逐个清掉并关闭默认填充色
            decoration: const InputDecoration(
              filled: false,
              isDense: true,
              isCollapsed: true,
              border: InputBorder.none,
              enabledBorder: InputBorder.none,
              focusedBorder: InputBorder.none,
              errorBorder: InputBorder.none,
              focusedErrorBorder: InputBorder.none,
              disabledBorder: InputBorder.none,
            ),
          ),
        ),
      );
    } else {
      final display =
          widget.highlightBuilder?.call(
            context,
            widget.node.code,
            widget.node.language,
          ) ??
          Text(widget.node.code, style: codeStyle);
      // 展示态限高 + 双向滚动交给内容自身(与阅读端一致的简化版:编辑
      // 场景代码通常不长,超长走编辑态滚动)。
      bodyContent = InkWell(
        onTap: _startEdit,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 400),
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 8),
            child: Align(
              alignment: Alignment.topLeft,
              child: SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: display,
              ),
            ),
          ),
        ),
      );
    }

    final body = MetaData(
      metaData: kEditorSelfManagedRegion,
      behavior: HitTestBehavior.opaque,
      child: Focus(
        // 统一拦截语言框与正文框的 Esc，放弃本次修改并阻止冒泡到外层页面。
        skipTraversal: true,
        canRequestFocus: false,
        onKeyEvent: _handleContainerKeyEvent,
        child: Container(
          decoration: ShapeDecoration(
            color: scheme.surfaceContainerHighest.withValues(alpha: 0.5),
            shape: RoundedSuperellipseBorder(
              borderRadius: context.renderShapes.borderRadius(8),
              side: BorderSide(
                color: widget.selected
                    ? scheme.primary
                    : _editing
                    ? scheme.primary.withValues(alpha: 0.6)
                    : scheme.outlineVariant.withValues(alpha: 0.5),
                width: widget.selected || _editing ? 1.5 : 1,
              ),
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            mainAxisSize: MainAxisSize.min,
            children: [
              topBar,
              Container(
                height: 1,
                color: scheme.outlineVariant.withValues(alpha: 0.3),
              ),
              bodyContent,
            ],
          ),
        ),
      ),
    );

    return MouseRegion(
      onEnter: (_) => setState(() => _hover = true),
      onExit: (_) => setState(() => _hover = false),
      child: Stack(
        clipBehavior: Clip.none,
        children: [
          Padding(padding: const EdgeInsets.only(top: 4), child: body),
          // 左上角块级选择柄(表格同款;自管区外走编辑器整选)。
          // 触屏无 hover:编辑态常显(否则手机上无入口整选删块)
          if (widget.onContextMenu == null &&
              widget.onSelectRequest != null &&
              (_hover ||
                  widget.selected ||
                  (!RendererBinding.instance.mouseTracker.mouseIsConnected &&
                      _editing)))
            Positioned(
              left: -2,
              top: -6,
              child: Material(
                type: MaterialType.transparency,
                child: Tooltip(
                  message: '选中代码块(选中后退格删除)',
                  child: InkWell(
                    onTap: widget.onSelectRequest,
                    customBorder: RoundedSuperellipseBorder(
                      borderRadius: context.renderShapes.borderRadius(4),
                    ),
                    child: Container(
                      padding: const EdgeInsets.all(3),
                      decoration: ShapeDecoration(
                        color: widget.selected
                            ? scheme.primary
                            : scheme.surfaceContainerHighest,
                        shape: RoundedSuperellipseBorder(
                          borderRadius: context.renderShapes.borderRadius(4),
                          side: BorderSide(
                            color: widget.selected
                                ? scheme.primary
                                : scheme.outlineVariant,
                          ),
                        ),
                      ),
                      child: Icon(
                        Icons.drag_indicator,
                        size: 12,
                        color: widget.selected
                            ? scheme.onPrimary
                            : scheme.onSurfaceVariant,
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
