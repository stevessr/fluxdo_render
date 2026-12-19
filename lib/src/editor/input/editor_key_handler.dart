/// 编辑器硬件键盘处理。
///
/// 职责边界(对齐 appflowy keyboard_service_widget 的分层):
/// - **可打印字符不在这里处理** —— 全部走 IME(updateEditingValue);
/// - 本层只管导航/结构键:方向、Backspace/Delete、Enter、Cmd/Ctrl 组合;
/// - **composing 非空时一律让路**(返回 ignored,平台把按键交给 IME 处理
///   候选窗上下移动/翻页等)。
library;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../model/editable_text_content.dart' show MarkKind;
import '../model/editor_state.dart';
import 'editor_shortcut.dart';

/// 处理结果由调用方(FluxdoEditor 的 Focus.onKeyEvent)透传给框架。
///
/// [onMoveVertical]:上下键的垂直光标移动。需要行几何(RenderParagraph),
/// 纯 EditorState 做不了 → 由 FluxdoEditor 注入实现。
///
/// [onMoveByWord]/[onMoveToLineBoundary]/[onMoveToDocumentBoundary]/[onMoveByPage]:
/// 桌面端词/行/文首尾/翻页导航；未注入时由本层提供基于文本与块的兜底实现。
///
/// [onDeleteWord]/[onDeleteToLineBoundary]:按词/删至行首删除；未注入时走纯文本兜底。
///
/// [onFormatCode]/[onInsertHorizontalRule]/[onToggleEditorMode]:
/// 上下文代码格式化(`Cmd/Ctrl+E`)、分隔线(`Cmd/Ctrl+Shift+_`)、
/// 富文本/源码切换(`Ctrl+M`)回调。
///
/// [onClipboardCopy]/[onClipboardCut]/[onClipboardPaste]/[onClipboardPastePlainText]:
/// 剪贴板快捷键。未注入时按键不处理(ignored)。
KeyEventResult handleEditorKeyEvent(
  EditorState state,
  KeyEvent event, {
  required void Function() onEdited,
  void Function(int direction, {required bool extend})? onMoveVertical,
  void Function(int direction, {required bool extend})? onMoveByWord,
  void Function(int direction, {required bool extend})? onMoveToLineBoundary,
  void Function(int direction, {required bool extend})?
  onMoveToDocumentBoundary,
  void Function(int direction, {required bool extend})? onMoveByPage,
  void Function(int direction)? onDeleteWord,
  void Function(int direction)? onDeleteToLineBoundary,
  void Function()? onFormatCode,
  void Function()? onInsertHorizontalRule,
  void Function()? onToggleEditorMode,
  void Function()? onClipboardCopy,
  void Function()? onClipboardCut,
  void Function()? onClipboardPaste,
  void Function()? onClipboardPastePlainText,
}) {
  // 修饰键自跟踪必须在下面的 KeyUp 早退**之前**做,否则永远收不到抬起,
  // 本地状态会一直卡在按下。
  _trackShift(event);
  _trackModifierDown(event, isMac: defaultTargetPlatform == TargetPlatform.macOS);

  if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
    return KeyEventResult.ignored;
  }

  // IME 预编辑中:候选窗需要方向/回车/退格 —— 用 skipRemainingHandlers
  // 而非 ignored:事件仍交还平台(IME 正常收到),但**不再冒泡**到上层
  // Shortcuts(否则方向键会触发 DirectionalFocusIntent,焦点被遍历走)。
  if (state.hasComposing) {
    return KeyEventResult.skipRemainingHandlers;
  }

  final isMac = defaultTargetPlatform == TargetPlatform.macOS;
  final isApple = isMac || defaultTargetPlatform == TargetPlatform.iOS;
  final pressed = HardwareKeyboard.instance;
  final ctrl = pressed.isControlPressed;
  final meta = pressed.isMetaPressed;
  final alt = pressed.isAltPressed;
  final primary =
      (isMac ? meta : ctrl) ||
      (!_producedPrintable(event) && _isSyntheticModifiedKey(event));
  final shift = _shiftHeld(pressed);

  // 扩展点按键责任链：按优先级优先运行，命中即拦截，ignored 透传至默认快捷键。
  if (state.extensions.hasKeyHandlers) {
    final extResult = state.extensions.dispatchKeyEvent(
      state,
      event,
      onEdited: onEdited,
    );
    if (extResult != KeyEventResult.ignored) {
      return extResult;
    }
  }

  bool handled = true;
  switch (event.logicalKey) {
    case LogicalKeyboardKey.arrowLeft:
      if (isApple && primary && !alt) {
        if (onMoveToLineBoundary != null) {
          onMoveToLineBoundary(-1, extend: shift);
        } else {
          _moveToBlockBoundaryFallback(state, -1, extend: shift);
        }
      } else if (isApple ? (alt && !primary) : (primary && !alt)) {
        if (onMoveByWord != null) {
          onMoveByWord(-1, extend: shift);
        } else {
          _moveByWordFallback(state, -1, extend: shift);
        }
      } else if (!primary && !alt) {
        state.moveCaretHorizontal(-1, extend: shift);
      } else {
        handled = false;
      }
    case LogicalKeyboardKey.arrowRight:
      if (isApple && primary && !alt) {
        if (onMoveToLineBoundary != null) {
          onMoveToLineBoundary(1, extend: shift);
        } else {
          _moveToBlockBoundaryFallback(state, 1, extend: shift);
        }
      } else if (isApple ? (alt && !primary) : (primary && !alt)) {
        if (onMoveByWord != null) {
          onMoveByWord(1, extend: shift);
        } else {
          _moveByWordFallback(state, 1, extend: shift);
        }
      } else if (!primary && !alt) {
        state.moveCaretHorizontal(1, extend: shift);
      } else {
        handled = false;
      }
    case LogicalKeyboardKey.arrowUp:
      if (isApple && primary && !alt) {
        if (onMoveToDocumentBoundary != null) {
          onMoveToDocumentBoundary(-1, extend: shift);
        } else {
          _moveToDocumentBoundaryFallback(state, -1, extend: shift);
        }
      } else if (alt && !primary && !shift) {
        if (state.moveCurrentBlock(delta: -1)) onEdited();
      } else if (!primary && !alt) {
        onMoveVertical?.call(-1, extend: shift);
      } else {
        handled = false;
      }
    case LogicalKeyboardKey.arrowDown:
      if (isApple && primary && !alt) {
        if (onMoveToDocumentBoundary != null) {
          onMoveToDocumentBoundary(1, extend: shift);
        } else {
          _moveToDocumentBoundaryFallback(state, 1, extend: shift);
        }
      } else if (alt && !primary && !shift) {
        if (state.moveCurrentBlock(delta: 1)) onEdited();
      } else if (!primary && !alt) {
        onMoveVertical?.call(1, extend: shift);
      } else {
        handled = false;
      }
    case LogicalKeyboardKey.home:
      if (isApple && !alt) {
        // 已拍板：macOS Home 按原生语义跳文首
        if (onMoveToDocumentBoundary != null) {
          onMoveToDocumentBoundary(-1, extend: shift);
        } else {
          _moveToDocumentBoundaryFallback(state, -1, extend: shift);
        }
      } else if (!isApple && primary && !alt) {
        if (onMoveToDocumentBoundary != null) {
          onMoveToDocumentBoundary(-1, extend: shift);
        } else {
          _moveToDocumentBoundaryFallback(state, -1, extend: shift);
        }
      } else if (!isApple && !primary && !alt) {
        // 已拍板：Win/Linux Home 跳视觉行首
        if (onMoveToLineBoundary != null) {
          onMoveToLineBoundary(-1, extend: shift);
        } else {
          _moveToBlockBoundaryFallback(state, -1, extend: shift);
        }
      } else {
        handled = false;
      }
    case LogicalKeyboardKey.end:
      if (isApple && !alt) {
        // 已拍板：macOS End 按原生语义跳文尾
        if (onMoveToDocumentBoundary != null) {
          onMoveToDocumentBoundary(1, extend: shift);
        } else {
          _moveToDocumentBoundaryFallback(state, 1, extend: shift);
        }
      } else if (!isApple && primary && !alt) {
        if (onMoveToDocumentBoundary != null) {
          onMoveToDocumentBoundary(1, extend: shift);
        } else {
          _moveToDocumentBoundaryFallback(state, 1, extend: shift);
        }
      } else if (!isApple && !primary && !alt) {
        // 已拍板：Win/Linux End 跳视觉行尾
        if (onMoveToLineBoundary != null) {
          onMoveToLineBoundary(1, extend: shift);
        } else {
          _moveToBlockBoundaryFallback(state, 1, extend: shift);
        }
      } else {
        handled = false;
      }
    case LogicalKeyboardKey.pageUp when !primary && !alt:
      if (onMoveByPage != null) {
        onMoveByPage(-1, extend: shift);
      } else {
        _moveToDocumentBoundaryFallback(state, -1, extend: shift);
      }
    case LogicalKeyboardKey.pageDown when !primary && !alt:
      if (onMoveByPage != null) {
        onMoveByPage(1, extend: shift);
      } else {
        _moveToDocumentBoundaryFallback(state, 1, extend: shift);
      }
    case LogicalKeyboardKey.backspace:
      if (isApple && primary && !alt) {
        if (onDeleteToLineBoundary != null) {
          onDeleteToLineBoundary(-1);
        } else {
          _deleteToBlockBoundaryFallback(state, -1);
        }
        onEdited();
      } else if (isApple ? (alt && !primary) : (primary && !alt)) {
        if (onDeleteWord != null) {
          onDeleteWord(-1);
        } else {
          _deleteWordFallback(state, -1);
        }
        onEdited();
      } else if (!primary && !alt) {
        state.backspace();
        onEdited();
      } else {
        handled = false;
      }
    case LogicalKeyboardKey.delete:
      if (isApple ? (alt && !primary) : (primary && !alt)) {
        if (onDeleteWord != null) {
          onDeleteWord(1);
        } else {
          _deleteWordFallback(state, 1);
        }
        onEdited();
      } else if (!primary && !alt) {
        state.deleteForward();
        onEdited();
      } else {
        handled = false;
      }
    // primary+Enter 不吃:落到底部返回 ignored('\n' < 0x20 不触发
    // skipRemainingHandlers),冒泡给宿主的提交快捷键(Cmd/Ctrl+Enter 发送)。
    case LogicalKeyboardKey.enter when !primary && !alt:
    case LogicalKeyboardKey.numpadEnter when !primary && !alt:
      state.sealHistory();
      state.splitBlock();
      onEdited();
    case LogicalKeyboardKey.tab when !primary && !alt:
      // 列表项缩进/反缩进；非列表项在 IR 模式下按裸 Tab 尝试一键跃过展开态行内闭定界符
      // （仍返回 handled 防止 Tab 焦点遍历带离编辑区；代码块与表格 Tab 由子组件消费）。
      final sel = state.selection;
      final block =
          sel == null ? null : state.textBlockById(sel.extent.blockId);
      if (block != null && block.isListItem) {
        if (shift) {
          state.outdentListItem();
        } else {
          state.indentListItem();
        }
        onEdited();
      } else if (!shift) {
        state.jumpOutOfIrClosingDelimiter();
      }
    default:
      final command = EditorShortcut.match(
        event.logicalKey,
        primary: primary,
        shift: shift,
        alt: alt,
        ctrl: ctrl,
        meta: meta,
        isMac: isMac,
      );
      switch (command) {
        // ---- 格式快捷键 ----
        case EditorShortcut.bold:
          state.toggleMark(MarkKind.strong);
          onEdited();
        case EditorShortcut.italic:
          state.toggleMark(MarkKind.em);
          onEdited();
        case EditorShortcut.underline:
          state.toggleMark(MarkKind.underline);
          onEdited();
        case EditorShortcut.inlineCode:
          if (onFormatCode != null) {
            onFormatCode();
          } else {
            state.toggleMark(MarkKind.inlineCode);
            onEdited();
          }
        case EditorShortcut.strikethrough:
          state.toggleMark(MarkKind.lineThrough);
          onEdited();
        case EditorShortcut.clearFormatting:
          state.clearFormatting();
          onEdited();
        case EditorShortcut.hr:
          if (onInsertHorizontalRule != null) {
            onInsertHorizontalRule();
          } else {
            handled = false;
          }
        // 跨平台模式切换，保留系统最小化快捷键。
        case EditorShortcut.switchEditorMode:
          if (onToggleEditorMode != null) {
            onToggleEditorMode();
          } else {
            handled = false;
          }
        // 块级格式。
        case EditorShortcut.numberedList:
          state.toggleList(ordered: true);
          onEdited();
        case EditorShortcut.bulletList:
          state.toggleList(ordered: false);
          onEdited();
        case EditorShortcut.quote:
          state.toggleQuote();
          onEdited();
        case EditorShortcut.paragraph:
          state.setHeading(null);
          onEdited();
        case EditorShortcut.heading1:
          state.setHeading(1);
          onEdited();
        case EditorShortcut.heading2:
          state.setHeading(2);
          onEdited();
        case EditorShortcut.heading3:
          state.setHeading(3);
          onEdited();
        case EditorShortcut.heading4:
          state.setHeading(4);
          onEdited();
        case EditorShortcut.heading5:
          state.setHeading(5);
          onEdited();
        case EditorShortcut.heading6:
          state.setHeading(6);
          onEdited();
        // ---- 剪贴板 ----
        case EditorShortcut.copy:
          if (onClipboardCopy == null) {
            handled = false;
          } else {
            onClipboardCopy();
          }
        case EditorShortcut.cut:
          if (onClipboardCut == null) {
            handled = false;
          } else {
            onClipboardCut();
          }
        case EditorShortcut.pastePlainText:
          if (onClipboardPastePlainText == null) {
            handled = false;
          } else {
            onClipboardPastePlainText();
          }
        case EditorShortcut.paste:
          if (onClipboardPaste == null) {
            handled = false;
          } else {
            onClipboardPaste();
          }
        case EditorShortcut.selectAll:
          state.selectAll();
        case EditorShortcut.redo:
          state.redo();
          onEdited();
        case EditorShortcut.undo:
          state.undo();
          onEdited();
        case null:
          handled = false;
      }
  }
  if (handled) return KeyEventResult.handled;

  // 无修饰可打印字符:skipRemainingHandlers —— 事件交还平台走 IME
  // insertText 路径(注:不能 handled,否则嵌入层不再路由给
  // NSTextInputContext,字符进不了输入通道),同时**不冒泡** Flutter
  // 框架内的上层 handler。否则宿主 app 的全局单键快捷键(j/k/d/s
  // 话题导航等)会把字母抢走。
  final ch = event.character;
  if (!primary &&
      !ctrl &&
      !meta &&
      ch != null &&
      ch.isNotEmpty &&
      ch.codeUnitAt(0) >= 0x20 &&
      ch.codeUnitAt(0) != 0x7f) {
    return KeyEventResult.skipRemainingHandlers;
  }
  return KeyEventResult.ignored;
}

// ---------------------------------------------------------------------
// 纯状态层导航 / 删词兜底实现（无 RenderParagraph 布局几何时使用）
// ---------------------------------------------------------------------

void _moveToDocumentBoundaryFallback(
  EditorState state,
  int direction, {
  required bool extend,
}) {
  final blocks = state.blocks;
  if (blocks.isEmpty) return;
  final sel = state.selection;
  final boundaryBlock = direction < 0 ? blocks.first : blocks.last;
  if (!extend && boundaryBlock is IslandBlock) {
    // 孤岛禁止折叠落岛，非扩选跳至文档首/尾孤岛时统一整选 0..1。
    state.updateSelection(
      EditorSelection(
        base: EditorPosition(blockId: boundaryBlock.id, offset: 0),
        extent: EditorPosition(blockId: boundaryBlock.id, offset: 1),
      ),
    );
    return;
  }
  final target = direction < 0
      ? EditorPosition(blockId: blocks.first.id, offset: 0)
      : EditorPosition(
          blockId: blocks.last.id,
          offset: blocks.last is TextBlock
              ? state.displayBlockFor(blocks.last as TextBlock).selectionLength
              : blocks.last.selectionLength,
        );
  final nextSel = extend && sel != null
      ? EditorSelection(base: sel.base, extent: target)
      : EditorSelection.collapsed(target);
  if (nextSel.isCollapsed && boundaryBlock is IslandBlock) {
    state.updateSelection(
      EditorSelection(
        base: EditorPosition(blockId: boundaryBlock.id, offset: 0),
        extent: EditorPosition(blockId: boundaryBlock.id, offset: 1),
      ),
    );
    return;
  }
  state.updateSelection(nextSel);
}

void _moveToBlockBoundaryFallback(
  EditorState state,
  int direction, {
  required bool extend,
}) {
  final sel = state.selection;
  if (sel == null) return;
  final block = state.textBlockById(sel.extent.blockId);
  if (block == null) return;
  final text = state.displayBlockFor(block).content.text;
  final off = sel.extent.offset.clamp(0, text.length);
  final int targetOffset;
  if (direction < 0) {
    final nl = off == 0 ? -1 : text.lastIndexOf('\n', off - 1);
    targetOffset = nl < 0 ? 0 : nl + 1;
  } else {
    final nl = text.indexOf('\n', off);
    targetOffset = nl < 0 ? text.length : nl;
  }
  final target = EditorPosition(blockId: block.id, offset: targetOffset);
  state.updateSelection(
    extend
        ? EditorSelection(base: sel.base, extent: target)
        : EditorSelection.collapsed(target),
  );
}

bool _isWordChar(int codeUnit) {
  return (codeUnit >= 0x30 && codeUnit <= 0x39) ||
      (codeUnit >= 0x41 && codeUnit <= 0x5A) ||
      (codeUnit >= 0x61 && codeUnit <= 0x7A) ||
      codeUnit == 0x5F ||
      codeUnit >= 0x80;
}

int _wordStepOffset(String text, int offset, int direction) {
  final len = text.length;
  var pos = offset.clamp(0, len);
  if (direction < 0) {
    if (pos == 0) return 0;
    while (pos > 0 && !_isWordChar(text.codeUnitAt(pos - 1))) {
      pos--;
    }
    while (pos > 0 && _isWordChar(text.codeUnitAt(pos - 1))) {
      pos--;
    }
    return pos;
  }
  if (pos >= len) return len;
  while (pos < len && !_isWordChar(text.codeUnitAt(pos))) {
    pos++;
  }
  while (pos < len && _isWordChar(text.codeUnitAt(pos))) {
    pos++;
  }
  return pos;
}

void _moveByWordFallback(
  EditorState state,
  int direction, {
  required bool extend,
}) {
  final sel = state.selection;
  if (sel == null) return;
  if (!extend && !sel.isCollapsed) {
    final norm = state.normalizedSelection()!;
    final collapsed = direction < 0 ? norm.$1 : norm.$2;
    if (state.blockById(collapsed.blockId) is IslandBlock) {
      // 选区端点在孤岛上时禁止折叠落岛，交由水平导航离开孤岛或保持整选。
      state.moveCaretHorizontal(direction, extend: false);
      return;
    }
    state.updateSelection(EditorSelection.collapsed(collapsed));
    return;
  }
  final pos = sel.extent;
  final block = state.textBlockById(pos.blockId);
  if (block == null) {
    state.moveCaretHorizontal(direction, extend: extend);
    return;
  }
  final text = state.displayBlockFor(block).content.text;
  final nextOff = _wordStepOffset(text, pos.offset, direction);
  if (nextOff != pos.offset) {
    final target = EditorPosition(blockId: block.id, offset: nextOff);
    state.updateSelection(
      extend
          ? EditorSelection(base: sel.base, extent: target)
          : EditorSelection.collapsed(target),
    );
    return;
  }
  // 已在块边界，跨块步进
  final idx = state.indexOfBlock(block.id);
  final neighborIdx = direction < 0 ? idx - 1 : idx + 1;
  if (neighborIdx < 0 || neighborIdx >= state.blocks.length) return;
  final neighbor = state.blocks[neighborIdx];
  if (!extend && neighbor is IslandBlock) {
    // 非扩选按词跨入孤岛时统一整选 0..1，禁止生成折叠落岛选区。
    state.updateSelection(
      EditorSelection(
        base: EditorPosition(blockId: neighbor.id, offset: 0),
        extent: EditorPosition(blockId: neighbor.id, offset: 1),
      ),
    );
    return;
  }
  final target = neighbor is IslandBlock
      ? EditorPosition(blockId: neighbor.id, offset: direction < 0 ? 0 : 1)
      : EditorPosition(
          blockId: neighbor.id,
          offset: direction < 0 ? (neighbor as TextBlock).content.length : 0,
        );
  final nextSel = extend
      ? EditorSelection(base: sel.base, extent: target)
      : EditorSelection.collapsed(target);
  if (nextSel.isCollapsed && neighbor is IslandBlock) {
    state.updateSelection(
      EditorSelection(
        base: EditorPosition(blockId: neighbor.id, offset: 0),
        extent: EditorPosition(blockId: neighbor.id, offset: 1),
      ),
    );
    return;
  }
  state.updateSelection(nextSel);
}

void _deleteWordFallback(EditorState state, int direction) {
  final sel = state.selection;
  if (sel == null) return;
  if (!sel.isCollapsed) {
    state.deleteSelection();
    return;
  }
  state.runAtomicEdit(() {
    _moveByWordFallback(state, direction, extend: true);
    if (state.selection != null && !state.selection!.isCollapsed) {
      state.deleteSelection();
    } else if (direction < 0) {
      state.backspace();
    } else {
      state.deleteForward();
    }
  });
}

void _deleteToBlockBoundaryFallback(EditorState state, int direction) {
  final sel = state.selection;
  if (sel == null) return;
  if (!sel.isCollapsed) {
    state.deleteSelection();
    return;
  }
  state.runAtomicEdit(() {
    _moveToBlockBoundaryFallback(state, direction, extend: true);
    if (state.selection != null && !state.selection!.isCollapsed) {
      state.deleteSelection();
    } else if (direction < 0) {
      state.backspace();
    }
  });
}

// ---------------------------------------------------------------------
// 合成按键的修饰键补偿(Windows 剪贴板历史 Win+V)
// ---------------------------------------------------------------------
//
// Win+V 面板选中条目后,系统用 SendInput 模拟 Ctrl+V。真机日志实测:
// 注入的 `V` 消息**自身不带 Ctrl 修饰位**,Flutter 据此合成了一次 Ctrl
// 抬起 —— 处理 `V` 时 isControlPressed 已经是 false。于是既不算粘贴、
// 也不算打字(character 为 null,系统认为 Ctrl 按着没产生字符),表现
// 为「Win+V 完全没反应」。对照组手按 Ctrl+V 时 V 事件 ctrl=true。
//
// 判据取两个条件的合取,避免误伤:
// - character == null:裸敲 `v` 一定带 character('v'),为 null 说明确
//   实有修饰键压制了字符 —— 中文输入法下拼音 `v` 也带 character,不命中;
// - 主修饰键刚按下过(_modifierWindow 内):Win+V 的注入序列里 Ctrl 按下
//   紧挨着 V,而普通打字前不会有这个前缀。
//
// **窗口边界**(2026-07 评审定案):
// - 只在 **Windows** 生效(SendInput 注入/IME 假抬起都是 Windows 平台
//   行为,其他平台吃这个补偿只会扩大误判面);
// - 只服务**可逆**操作(粘贴/复制/格式切换/Enter 路由 —— 错了顶多多插
//   一行,undo 能回)。发送类不可逆动作的判定([primaryModifierHeld])
//   **不吃**这个窗口 —— 2s 的暴露面对可逆操作可接受,对「误发帖」不行。
//
// 状态是库级 top-level:编辑器同时只有一个键盘焦点实例,且
// [observeModifierKeyEvent] 要求宿主在**页面级**喂事件(多编辑器实例
// 共享同一物理键盘,状态本就该全局)。测试间用 [debugResetModifierState]
// 重置。
const Duration _modifierWindow = Duration(milliseconds: 2000);
DateTime? _lastModifierDownAt;

// ---------------------------------------------------------------------
// Shift 状态自跟踪(Windows 输入法切中英文导致的卡键)
// ---------------------------------------------------------------------
//
// HardwareKeyboard 的缓存修饰键状态在 Windows 上会失真:中文输入法用
// **Shift 切中英文**,IME 会吞掉 Shift 的 key-up,Flutter 便一直认为
// Shift 按着。此后按方向键 → `extend: true` → 光标移动变成扩选。真机
// 现象:用户没按 shift,从行尾按左键却选中了末尾几个字(还有更早一次
// 表现为方向键把整个岛"选中")。同一文件上方 Win+V 那段注释是同类问题
// 的另一例 —— 平台注入/IME 介入时修饰键状态不可信。
//
// 判据改为**合取**(仅限 Windows):全局状态说按着 **且** 本处理器确实收到过
// 左/右 Shift 按下且未抬起。分键追踪左右 Shift，松开单边不清另一边。
// 非 Windows 平台直接信任 HardwareKeyboard.instance.isShiftPressed。
final Set<LogicalKeyboardKey> _localShiftKeys = <LogicalKeyboardKey>{};

void _trackShift(KeyEvent event) {
  final k = event.logicalKey;
  if (k != LogicalKeyboardKey.shiftLeft && k != LogicalKeyboardKey.shiftRight) {
    return;
  }
  if (event is KeyDownEvent) {
    _localShiftKeys.add(k);
  } else if (event is KeyUpEvent) {
    _localShiftKeys.remove(k);
  }
}

bool _shiftHeld(HardwareKeyboard pressed) {
  if (defaultTargetPlatform != TargetPlatform.windows) {
    return pressed.isShiftPressed;
  }
  return pressed.isShiftPressed &&
      _localShiftKeys.isNotEmpty &&
      _physicalHeld(
        pressed,
        PhysicalKeyboardKey.shiftLeft,
        PhysicalKeyboardKey.shiftRight,
      );
}

// 注:曾尝试给 primary(Ctrl/Cmd)也加一条 physicalKeysPressed 析取兜底,
// 实测直接翻车——Windows 上 Ctrl+V 松开 Ctrl 后 physicalKeysPressed 会
// 滞留一小段时间没清干净,导致粘贴后紧接着敲的纯 Enter 被误判成
// Ctrl+Enter,两层因为「这是发送快捷键不能碰」而让路,回车穿透给平台
// IME 兜底插入,表现为「粘贴后回车多插一行」。physical 状态在这台平台上
// 和 logical 状态一样不可信,不能当独立信号源。只留 Shift 这条**合取**
// (收紧误判、不引入新误判),primary 的判据维持原样。

bool _physicalHeld(HardwareKeyboard pressed, PhysicalKeyboardKey a, PhysicalKeyboardKey b) =>
    pressed.physicalKeysPressed.contains(a) || pressed.physicalKeysPressed.contains(b);

/// 本地看到的主修饰键是否按下(**仅用于诊断/保留,不参与 primary 判定**)。
///
/// 曾把它并进 primary 取析取,结果是灾难:Ctrl 的 key-up 一旦丢失,
/// _localPrimaryDown 永久为真 → **此后每一次回车都被当成 Ctrl+Enter**,
/// 直接把帖子发出去(实测:回车 / Shift+回车 / Ctrl+回车 全部发送)。
/// 而它对 Win+V 那个场景本就没用 —— 那里 Flutter 合成的是 Ctrl **抬起**,
/// 本地跟踪同样会被清掉,真正兜住的是 [_isSyntheticModifiedKey] 的 250ms
/// 窗口。故 primary 回到「HardwareKeyboard 或 250ms 窗口」这套已验证的判据。
///
/// 教训:修饰键判据宁可漏认(顶多快捷键不生效),**绝不能多认** —— 多认
/// 会触发发送/删除这类不可逆动作。Shift 那条取合取正是这个道理。
///
/// 与 [_localShiftDown] 同源问题、**方向相反**:Ctrl 会被平台/IME 弄成
/// 假的「已抬起」(见上方 Win+V 注释),导致 `primary` 为 false ——
/// Ctrl+Enter 于是被当成普通回车:内核 `splitBlock()` 分一段、宿主的软
/// 换行再插一个,真机表现为**按一次换两行**,而且发不出去。
/// 既有的 [_isSyntheticModifiedKey] 只覆盖 [_modifierWindow] 窗口,按住
/// Ctrl 太久(超过窗口)再敲 Enter 就失效——2026-07-24 实测 250ms 太短,
/// 日常操作很容易超过,已放宽到 2s。
///
/// 所以这里取**析取**(任一为真即认):宁可多认一次 Ctrl(最坏是少插一个
/// 换行),也不能漏认(漏认会毁掉正在写的内容)。Shift 那条相反,取合取。
void _trackModifierDown(KeyEvent event, {required bool isMac}) {
  final k = event.logicalKey;
  final isPrimaryModifier = isMac
      ? (k == LogicalKeyboardKey.metaLeft || k == LogicalKeyboardKey.metaRight)
      : (k == LogicalKeyboardKey.controlLeft ||
          k == LogicalKeyboardKey.controlRight);
  if (!isPrimaryModifier) return;
  if (event is KeyDownEvent) _lastModifierDownAt = DateTime.now();
  // 真实收到过 Ctrl/Cmd 的抬起(比如 Ctrl+V 粘贴完正常松开 Ctrl)→ 窗口
  // 立即作废,不能让"2 秒前按过 Ctrl"继续污染之后敲的纯 Enter。实测:
  // 粘贴链接(Ctrl+V)后紧接着按纯 Enter,被窗口误判成 Ctrl+Enter,内核
  // splitBlock + 宿主软换行都因「不能碰发送快捷键」让路,回车穿透给平台
  // IME 兜底插入,表现为「粘贴后回车多插一行」——这条 KeyUp 是真实的
  // (不同于 Win+V 那种合成抬起),收到就该立刻清空窗口。
  //
  // 曾用 `event.synthesized` 区分真实/合成抬起,但真机抓包证伪:Win+V
  // 注入的 Ctrl-up 在 Flutter 眼里就是一次**普通**的真实 KeyUpEvent
  // (`synthesized == false`),只是发生得极快——抓到的真实序列是
  //   Ctrl-down → Ctrl-up(间隔仅 10~40ms)→ V-down → V-up → Ctrl-down → Ctrl-up
  // 也就是说窗口在 V 到达**之前**就被这条"真实"的 Ctrl-up 清空了,
  // `synthesized` 判据完全没生效,Win+V 依然一点反应都没有。
  //
  // 真人不可能在 <80ms 内完成一次按下+抬起,这种"抖动式抬起"本身就是
  // 合成序列的信号,不能当真实释放处理——否则窗口在 V 出现前就没了,
  // 永远补偿不到。
  if (event is KeyUpEvent) {
    final downAt = _lastModifierDownAt;
    final isFlickerUp = downAt != null &&
        DateTime.now().difference(downAt) < const Duration(milliseconds: 80);
    if (!isFlickerUp) _lastModifierDownAt = null;
  }
}

/// 本次按键是否**产出了可打印字符**。
///
/// 产出字符 = 用户在打字,此时不能把本地跟踪的修饰键当成快捷键修饰位 ——
/// 否则 Ctrl 状态卡住时,中文输入法敲拼音 `v` 会被误判成 Ctrl+V 粘贴
/// (既有 _isSyntheticModifiedKey 正是靠 character==null 防这个)。
/// 阈值取 0x20:回车等控制字符(0x0A)不算「打字」。
bool _producedPrintable(KeyEvent event) {
  final ch = event.character;
  return ch != null && ch.isNotEmpty && ch.codeUnitAt(0) >= 0x20;
}

/// Shift 是否按下 —— **权威判定**,宿主按键拦截层必须用这个。
///
/// 与 [primaryModifierHeld] 同源:`HardwareKeyboard` 的缓存状态在 Windows
/// 上会失真(中文输入法用 Shift 切中英文,IME 吞掉 key-up)。取**合取**:
/// 全局说按着 且 本处理器确实收到过 Shift 按下且未收到抬起。
///
/// 漏用它的实测后果:宿主 `_handleEnterAsSoftBreak` 的判据是
/// `soft == shift`,Shift 卡住时「回车=软换行」被反转成分段 —— 用户设置
/// 了「回车不空行」,回车却插出空行。
bool shiftModifierHeld() => _shiftHeld(HardwareKeyboard.instance);

int _modifierObserverRefs = 0;

bool _hardwareKeyObserver(KeyEvent event) {
  observeModifierKeyEvent(event);
  return false;
}

/// 挂载全局硬件键盘修饰键观察者（引用计数，成对调用 [detachModifierKeyObserver]）。
/// 观察者固定返回 false，绝不消费任何按键事件。
void attachModifierKeyObserver() {
  if (_modifierObserverRefs == 0) {
    HardwareKeyboard.instance.addHandler(_hardwareKeyObserver);
  }
  _modifierObserverRefs++;
}

/// 卸载全局硬件键盘修饰键观察者。
void detachModifierKeyObserver() {
  if (_modifierObserverRefs <= 0) return;
  _modifierObserverRefs--;
  if (_modifierObserverRefs == 0) {
    HardwareKeyboard.instance.removeHandler(_hardwareKeyObserver);
    resetModifierKeyTracking();
  }
}

/// 清空修饰键的本地跟踪状态（切后台/窗口失焦/测试隔离）。
void resetModifierKeyTracking() {
  _localShiftKeys.clear();
  _lastModifierDownAt = null;
}

/// 清空修饰键的本地跟踪状态。
///
/// 这些状态是**模块级全局**(编辑器同时只有一个焦点实例,不必按实例存)。
/// 测试之间必须重置,否则上个用例按下的 Ctrl 会连同补偿窗口一起
/// 污染下一个用例。
@visibleForTesting
void debugResetModifierState() => resetModifierKeyTracking();

/// 喂修饰键自跟踪状态(宿主层非编辑器焦点场景用)。
///
/// [primaryModifierHeld] 的补偿窗口原本只由 [handleEditorKeyEvent] 喂
/// (编辑器有焦点时才走到),焦点在标题输入框等纯 TextField 上时窗口
/// 收不到 Ctrl 按下,长时间使用后 HardwareKeyboard 逻辑状态失同步就
/// 没有任何兜底。宿主的提交快捷键拦截层对**每个**按键事件调一次本函数
/// (幂等,与编辑器内的跟踪重复调用无害),让窗口在全页面范围内有效。
void observeModifierKeyEvent(KeyEvent event) {
  _trackShift(event);
  _trackModifierDown(
    event,
    isMac: defaultTargetPlatform == TargetPlatform.macOS,
  );
}

/// 主修饰键(Windows/Linux 的 Ctrl、macOS 的 Cmd)是否按下 —— **权威判定,
/// 供宿主的发送类快捷键(Cmd/Ctrl+Enter 提交)使用**。
///
/// **只认 `HardwareKeyboard` 的真实状态,不吃 2s 补偿窗口**:发送是
/// 不可逆动作,补偿窗口的存在意义是救 Win+V 注入/假抬起这类**可逆**
/// 操作(粘贴错了能 undo)。若发送也吃窗口,评审场景直接成立:Ctrl+V
/// 粘贴后 Ctrl 的 key-up 丢失,2s 内敲**纯回车**会被误判成 Ctrl+Enter
/// 把没写完的帖子发出去 —— 比「Ctrl+Enter 偶尔失效需要重按」严重得多。
///
/// 口径拆分(可逆吃补偿、不可逆不吃):
/// - 内核 [handleEditorKeyEvent] 的 primary(粘贴/复制/格式/Enter 路由,
///   全部可逆)继续用「真实状态 或 补偿窗口」;
/// - 本函数(发送判定)只用真实状态。两边不一致的最坏情形:补偿窗口
///   活跃时敲 Enter,内核放行、宿主不发送,回车穿透给平台 IME 兜底插行
///   —— 多一个换行,可逆,可接受。
bool primaryModifierHeld(KeyEvent event) {
  final isMac = defaultTargetPlatform == TargetPlatform.macOS;
  final pressed = HardwareKeyboard.instance;
  return isMac ? pressed.isMetaPressed : pressed.isControlPressed;
}

/// 主修饰键判定的**可逆动作版**:真实状态 **或** 补偿窗口 —— 与内核
/// [handleEditorKeyEvent] 里 primary 的口径逐字一致。
///
/// 宿主同样有可逆的修饰键路径(如 Ctrl+V 走图片粘贴),那些地方必须用
/// 本函数而不是 [primaryModifierHeld]:Win+V 注入的 `V` 不带 Ctrl 修饰位,
/// 只认真实状态会让整条粘贴路径失效(真机复现:Win+V 粘图没反应)。
///
/// 反过来,**发送/删除这类不可逆动作一律用 [primaryModifierHeld]** ——
/// 补偿窗口的 2s 暴露面对可逆操作可接受,对误发帖不行(见上方口径拆分)。
bool primaryModifierHeldForReversibleAction(KeyEvent event) =>
    primaryModifierHeld(event) ||
    (!_producedPrintable(event) && _isSyntheticModifiedKey(event));

bool _isSyntheticModifiedKey(KeyEvent event) {
  // SendInput 注入 / IME 假抬起是 Windows 平台行为 —— 别的平台不吃补偿,
  // 免得白白扩大误判面。
  if (defaultTargetPlatform != TargetPlatform.windows) return false;
  if (event.character != null) return false;
  final at = _lastModifierDownAt;
  if (at == null) return false;
  return DateTime.now().difference(at) <= _modifierWindow;
}
