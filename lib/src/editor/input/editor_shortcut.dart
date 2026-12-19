import 'package:flutter/services.dart';

/// 编辑器与宿主共用的主修饰键组合。按键状态由输入层读取，保留输入法补偿。
class EditorKeyBinding {
  const EditorKeyBinding(
    this.key, {
    this.shift = false,
    this.alt = false,
    this.controlOnly = false,
  });

  final LogicalKeyboardKey key;
  final bool shift;
  final bool alt;
  final bool controlOnly;
}

/// 内核自带的编辑动作。宿主可直接引用键位来绑定源码命令和生成快捷键提示。
enum EditorShortcut implements EditorKeyBinding {
  bold(LogicalKeyboardKey.keyB),
  italic(LogicalKeyboardKey.keyI),
  underline(LogicalKeyboardKey.keyU),
  inlineCode(LogicalKeyboardKey.keyE),
  strikethrough(LogicalKeyboardKey.keyX, shift: true),
  clearFormatting(LogicalKeyboardKey.backslash),
  hr(LogicalKeyboardKey.minus, shift: true),
  numberedList(LogicalKeyboardKey.digit7, shift: true),
  bulletList(LogicalKeyboardKey.digit8, shift: true),
  quote(LogicalKeyboardKey.digit9, shift: true),
  paragraph(LogicalKeyboardKey.digit0, alt: true),
  heading1(LogicalKeyboardKey.digit1, alt: true),
  heading2(LogicalKeyboardKey.digit2, alt: true),
  heading3(LogicalKeyboardKey.digit3, alt: true),
  heading4(LogicalKeyboardKey.digit4, alt: true),
  heading5(LogicalKeyboardKey.digit5, alt: true),
  heading6(LogicalKeyboardKey.digit6, alt: true),
  switchEditorMode(LogicalKeyboardKey.keyM, controlOnly: true),
  copy(LogicalKeyboardKey.keyC),
  cut(LogicalKeyboardKey.keyX),
  pastePlainText(LogicalKeyboardKey.keyV, shift: true),
  paste(LogicalKeyboardKey.keyV),
  selectAll(LogicalKeyboardKey.keyA),
  redo(LogicalKeyboardKey.keyZ, shift: true),
  undo(LogicalKeyboardKey.keyZ);

  const EditorShortcut(
    this.key, {
    this.shift = false,
    this.alt = false,
    this.controlOnly = false,
  });
  @override
  final LogicalKeyboardKey key;
  @override
  final bool shift;
  @override
  final bool alt;
  @override
  final bool controlOnly;

  static final _keys = {
    for (final command in values)
      (command.key, command.shift, command.alt): command,
    // 部分键盘在 Shift+- 时直接上报下划线。
    (LogicalKeyboardKey.underscore, true, false): hr,
  };

  static EditorShortcut? match(
    LogicalKeyboardKey key, {
    required bool primary,
    required bool shift,
    required bool alt,
    required bool ctrl,
    required bool meta,
    required bool isMac,
  }) {
    if (!primary && !ctrl) return null;
    if (!isMac && primary && !shift && !alt && key == LogicalKeyboardKey.keyY) {
      return redo;
    }
    final command = _keys[(key, shift, alt)];
    if (command == null) return null;
    final pressed = command.controlOnly ? ctrl && !meta : primary;
    return pressed ? command : null;
  }
}
