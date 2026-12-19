import 'dart:math' as math;

import '../config/typography_spec.dart';
import '../node/node.dart';

const _paragraph = FluxdoTypographySpec.paragraphSpacingEm;
const _compactParagraph = FluxdoTypographySpec.compactParagraphSpacingEm;
const _beforeList = FluxdoTypographySpec.paragraphToListSpacingEm;
const _afterList = FluxdoTypographySpec.listToParagraphSpacingEm;
const _container = FluxdoTypographySpec.blockContainerSpacingEm;
const _rule = FluxdoTypographySpec.horizontalRuleSpacingEm;

double blockGapEm(BlockNode previous, BlockNode next, {required bool compact}) {
  if (previous is ChatTranscriptNode &&
      next is ChatTranscriptNode &&
      next.isChained) {
    return 0;
  }
  if (previous is HorizontalRuleNode || next is HorizontalRuleNode) {
    return _rule;
  }
  if (previous is HeadingNode && next is HeadingNode) {
    return FluxdoTypographySpec.consecutiveHeadingTopMarginEm;
  }
  if (previous is ParagraphNode && next is ParagraphNode) {
    return paragraphGapEm(compact);
  }
  return math.max(_margin(previous, top: false), _margin(next, top: true));
}

double _margin(BlockNode block, {required bool top}) => switch (block) {
  HeadingNode(:final level) =>
    (top
        ? FluxdoTypographySpec.headingTopMarginEm
        : FluxdoTypographySpec.headingBottomMarginEm)[level - 1],
  HorizontalRuleNode() => _rule,
  // 段距只用于相邻段落；列表、标题和容器使用各自的边距。
  ParagraphNode() || BlankLineNode() => 0,
  ListNode() => top ? _beforeList : _afterList,
  _ => _container,
};

double paragraphGapEm(bool compact) => compact ? _compactParagraph : _paragraph;

/// 旧调用点只有当前节点时，保留半距。段落与段落、列表、容器或分割线
/// 相邻时可复原常见间距；混合标题等边界需传入相邻节点才能精确折叠。
double fallbackBlockSeamEm(
  BlockNode block, {
  required bool top,
  required bool compact,
}) {
  final halfParagraph = paragraphGapEm(compact) / 2;
  return switch (block) {
    ParagraphNode() || BlankLineNode() => halfParagraph,
    ListNode() => (top ? _beforeList : _afterList) - halfParagraph,
    HorizontalRuleNode() => _rule - halfParagraph,
    HeadingNode() => _margin(block, top: top) / 2,
    _ => _container - halfParagraph,
  };
}
