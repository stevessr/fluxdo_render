import 'package:characters/characters.dart';

import '../node/inline_node.dart';
import 'soft_break.dart';

/// 只参与排版的字符。选区、复制和编辑坐标均跳过。
class KeycapPad extends TextRun {
  const KeycapPad(super.text);
}

/// 数字宽度的不换行空格留给边框，外侧的零宽断点允许在相邻键之间换行。
const kKeycapStart = KeycapPad('$kSoftBreakChar\u2007');
const kKeycapEnd = KeycapPad('\u2007$kSoftBreakChar');
const kKeycapJoiner = KeycapPad('\u2060');

/// 展示与选区共用同一套排版规则。组合键的外层标签不再套一层边框。
List<InlineNode>? keycapInlines(List<InlineNode> children) {
  if (children.isEmpty ||
      children.any((n) => n is StyledRun && n.kind == InlineStyleKind.kbd)) {
    return null;
  }
  final result = <InlineNode>[kKeycapStart];
  for (final child in children) {
    // “回车”“Page Up”等键名允许在键前换行，键内用零宽连接符保持完整。
    // 长文本仍走段落的软换行规则，不给长串逐字创建节点。
    if (child is TextRun &&
        child is! HiddenSyntaxRun &&
        child is! EditingDelimiterRun &&
        child.text.length < kSoftBreakThreshold &&
        _hasBreakOpportunity.hasMatch(child.text)) {
      var first = true;
      for (final grapheme in child.text.characters) {
        if (!first) result.add(kKeycapJoiner);
        result.add(TextRun(grapheme));
        first = false;
      }
    } else {
      result.add(child);
    }
  }
  return result..add(kKeycapEnd);
}

final _hasBreakOpportunity = RegExp(r'\W');
