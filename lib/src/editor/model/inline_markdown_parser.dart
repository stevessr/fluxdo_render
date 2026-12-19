/// 轻量行内 markdown 解析(纯文本粘贴降级用)。
///
/// 宿主接了 markdownImporter(走服务端 cook)时**不经过这里** —— 那条
/// 路产物更全(onebox/表格/代码块…)。这里只管「没有 importer / cook
/// 失败」的降级路径:从别处复制一段 `**加粗**` 过来,总不该原样躺成
/// 字面星号。
///
/// 三阶段解析管线：
/// 1. O(N) 线性多反引号扫描建立 `inlineCode` 保护区（零 ReDoS）；
/// 2. 跳过代码保护区解析安全图片原子与非空链接；
/// 3. 复用 [kInlineScanRules]（共享 CommonMark Unicode 下划线词边界）解析强调类，
///    跳过与已有保护区/同类样式重叠的候选而不中断后续解析。
library;

import '../input/inline_pair_defs.dart' show kInlineScanRules;
import 'editable_text_content.dart';
import 'markdown_serializer.dart' show parseImageMarkdown;

final RegExp _imageRe = RegExp(r'!\[[^\]]*\]\([^)\s]+\)');
final RegExp _linkRe = RegExp(r'(?<!!)\[([^\]\n]+)\]\(([^)\s]+)\)');
final RegExp _unsafeControlRe = RegExp(r'[\x00-\x20]');
final RegExp _schemePrefixRe = RegExp(r'^([a-zA-Z][a-zA-Z0-9+.-]*):');
const Set<String> _allowedPasteSchemes = {'http', 'https', 'mailto', 'upload'};

/// 强调类扫描规则（排除已在阶段一线性提取的 `inlineCode`）。
final List<(RegExp, MarkKind, String)> _emphasisRules = [
  for (final rule in kInlineScanRules)
    if (rule.$2 != MarkKind.inlineCode) rule,
];

bool _isSafePasteUrl(String url) {
  if (url.isEmpty || _unsafeControlRe.hasMatch(url)) return false;
  final schemeMatch = _schemePrefixRe.firstMatch(url);
  if (schemeMatch != null) {
    final scheme = schemeMatch.group(1)!.toLowerCase();
    return _allowedPasteSchemes.contains(scheme);
  }
  return true;
}

bool _overlapsMark(
  EditableTextContent content,
  int start,
  int end,
  MarkKind kind,
) {
  if (start >= end) return false;
  for (final m in content.marks) {
    if (m.kind == kind && m.start < end && m.end > start) return true;
  }
  return false;
}

/// 阶段 1：O(N) 线性扫描多反引号行内代码跨度，构出已保护的初始内容。
///
/// 预索引各长度反引号串的位置列表并维护单调游标，即使存在大量未闭合反引号
/// 亦严格保持线性时间复杂度，杜绝回溯与 ReDoS。
EditableTextContent _extractInlineCodeSpans(String source) {
  if (!source.contains('`')) return EditableTextContent(text: source);

  // 1. 单趟收集所有连续反引号串 (start, len)
  final runsByLen = <int, List<int>>{};
  final runEndByStart = <int, int>{};
  var i = 0;
  while (i < source.length) {
    if (source.codeUnitAt(i) == 0x60 /* ` */) {
      final start = i;
      while (i < source.length && source.codeUnitAt(i) == 0x60) {
        i++;
      }
      final len = i - start;
      (runsByLen[len] ??= []).add(start);
      runEndByStart[start] = i;
    } else {
      i++;
    }
  }

  final cursorByLen = <int, int>{};
  final buf = StringBuffer();
  final codeMarks = <MarkSpan>[];
  i = 0;
  while (i < source.length) {
    final openEnd = runEndByStart[i];
    if (openEnd == null) {
      buf.writeCharCode(source.codeUnitAt(i));
      i++;
      continue;
    }
    final tickLen = openEnd - i;
    final list = runsByLen[tickLen]!;
    var cursor = cursorByLen[tickLen] ?? 0;
    while (cursor < list.length && list[cursor] <= i) {
      cursor++;
    }
    cursorByLen[tickLen] = cursor;
    if (cursor >= list.length) {
      // 无同长度闭合反引号 → 原样输出字面反引号
      buf.write(source.substring(i, openEnd));
      i = openEnd;
      continue;
    }
    final closeStart = list[cursor];
    final closeEnd = runEndByStart[closeStart]!;
    final rawInner = source.substring(openEnd, closeStart);
    // 单行限制：跨空行不构成行内代码；内部含普通单换行按原实现不匹配
    if (rawInner.contains('\n')) {
      buf.write(source.substring(i, openEnd));
      i = openEnd;
      continue;
    }
    cursorByLen[tickLen] = cursor + 1;
    // CommonMark 规则：内容非全空格且首尾各有一个空格时剥去首尾单空格
    final inner = rawInner.length >= 2 &&
            rawInner.startsWith(' ') &&
            rawInner.endsWith(' ') &&
            rawInner.trim().isNotEmpty
        ? rawInner.substring(1, rawInner.length - 1)
        : rawInner;
    if (inner.isEmpty) {
      buf.write(source.substring(i, closeEnd));
      i = closeEnd;
      continue;
    }
    final startOut = buf.length;
    buf.write(inner);
    codeMarks.add(
      MarkSpan(start: startOut, end: buf.length, kind: MarkKind.inlineCode),
    );
    i = closeEnd;
  }

  return EditableTextContent(text: buf.toString(), marks: codeMarks);
}

/// 解析行内 markdown;没有任何标记时等价于 [EditableTextContent] 直建。
EditableTextContent parseInlineMarkdown(String source) {
  if (source.isEmpty) return EditableTextContent(text: source);

  // 1. O(N) 线性提取多反引号行内代码保护区
  var content = _extractInlineCodeSpans(source);

  // 2a. 图片原子（跳过 inlineCode 保护区，校验非空且安全的 URL）
  for (var searchFrom = 0; searchFrom < content.length;) {
    final m = _imageRe.firstMatch(content.text.substring(searchFrom));
    if (m == null) break;
    final start = searchFrom + m.start;
    final end = searchFrom + m.end;
    if (_overlapsMark(content, start, end, MarkKind.inlineCode)) {
      searchFrom = end;
      continue;
    }
    final img = parseImageMarkdown(m.group(0)!);
    if (img == null || !_isSafePasteUrl(img.src)) {
      searchFrom = end;
      continue;
    }
    content = content.delete(start, end).insertAtom(start, img);
    searchFrom = start + 1;
  }

  // 2b. 非空安全链接（跳过 inlineCode 保护区，保留 label 内部已有样式）
  for (var searchFrom = 0; searchFrom < content.length;) {
    final m = _linkRe.firstMatch(content.text.substring(searchFrom));
    if (m == null) break;
    final start = searchFrom + m.start;
    final end = searchFrom + m.end;
    final label = m.group(1)!;
    final href = m.group(2)!;
    final labelStart = start + 1;
    final labelEnd = labelStart + label.length;
    if (label.contains(kAtomChar) ||
        !_isSafePasteUrl(href) ||
        _overlapsMark(content, start, labelStart, MarkKind.inlineCode) ||
        _overlapsMark(content, labelEnd, end, MarkKind.inlineCode)) {
      searchFrom = end;
      continue;
    }
    content = content
        .delete(labelEnd, end)
        .delete(start, labelStart)
        .applyMark(
          start,
          start + label.length,
          MarkKind.link,
          attr: href,
          isAutoLink: false,
        );
    searchFrom = start + label.length;
  }

  // 3. 强调类（复用共享 Unicode 词边界，跳过 inlineCode 与已有同类重叠而非中断）
  for (;;) {
    RegExpMatch? best;
    MarkKind? bestKind;
    for (final (re, kind, _) in _emphasisRules) {
      for (final m in re.allMatches(content.text)) {
        final inner = m.group(1)!;
        if (inner.contains('\n')) continue;
        if (_overlapsMark(content, m.start, m.end, MarkKind.inlineCode)) {
          continue;
        }
        final delimLen = (m.group(0)!.length - inner.length) ~/ 2;
        if (delimLen <= 0) continue;
        if (_overlapsMark(content, m.start, m.start + delimLen, kind) ||
            _overlapsMark(content, m.end - delimLen, m.end, kind)) {
          continue;
        }
        if (best == null || m.start < best.start) {
          best = m;
          bestKind = kind;
        }
        break; // 同一规则后续匹配必然更靠后
      }
    }
    if (best == null || bestKind == null) break;
    final inner = best.group(1)!;
    final delimLen = (best.group(0)!.length - inner.length) ~/ 2;
    if (delimLen <= 0) break;
    content = content
        .delete(best.end - delimLen, best.end)
        .delete(best.start, best.start + delimLen)
        .applyMark(best.start, best.start + inner.length, bestKind);
  }

  return content;
}
