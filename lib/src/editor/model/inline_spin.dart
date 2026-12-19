/// ir spin:整块「物化 → 重折叠」到不动点(Vditor 整块重解析的等价物)。
///
/// Vditor ir 语义的核心一环:任何编辑落地后整块重解析,**不存在
/// 「语法合法但不渲染」的滞留态**。v1 只折叠纯字面标记对,盲区是
/// **字面与既有 mark 的混合形态**:`*1*` 折叠成 em 后,用户在前后各补
/// 一个 `*` —— 文档是 字面`*` + em(1) + 字面`*`,序列化明明是 `**1**`
/// 却永远不会变粗体(纯字面扫描看不见 mark)。
///
/// v2 两阶段:
/// 1. **全量物化**:把块内所有**可安全往返**的 mark 展开回字面定界符,
///    与用户新打的字面汇成一份纯 markdown 源文本;
/// 2. **重折叠**:对源文本跑完整对扫描循环,按 CommonMark 语义重新
///    成 mark —— `*` + em(1) + `*` → `**1**` → strong(1)。
///
/// **可安全往返**(_refoldableMark)是物化的准入门槛:mark 的字面形态
/// `open+content+close` 必须能被折叠规则原样折回(探针实折验证)。
/// 折不回的(内容含定界字符/首尾空格 —— cook 导入的 `<strong> x</strong>`
/// 等合法形态)**不物化**,连同 link/inlineCode 一起作为**排除区**:
/// 折叠命中不得跨其边界(可整体包住 —— `**a`x`b**` 字面星号包住 code
/// mark 折成嵌套是合法的;不可切进去 —— 防止 mark 内容里的字面 `*` 与
/// 外部字面配对撕裂区间)。
///
/// 不动点契约:结果与入参等价(text/marks/atoms 逐项)时返回
/// **identical** 入参 —— 调用方免拷贝、渲染缓存不失效;文本无任何
/// 字面定界符时 O(n) 快退(普通打字/删改零正则开销)。
///
/// 回归防线:重折叠折不回输入已有的结构(如 em 前打 `*` 得 `**1*`,
/// em 规则 lookbehind 拒绝)时放弃本轮 spin —— 结构只增不减,中间态
/// 保持「字面 + mark」混合(与 CommonMark 对 `**1*` 的解析视觉一致),
/// 等后续编辑补全再折。
///
/// 纯函数:不碰 EditorState/历史,调用方(EditorState._maybeSpin)在
/// 既有事务 _commit 前对新 content 施加 = 同一 undo 步。
library;

import 'package:flutter/foundation.dart'
    show listEquals, mapEquals, visibleForTesting;

import '../input/inline_pair_defs.dart';
import 'editable_text_content.dart';
import 'markdown_serializer.dart'
    show compareSameSpanMarkOpen, markOpeningDelimiter, markClosingDelimiter;

/// spin 结果:折叠后的内容 + 重映射后的 caret。
/// 无变化时 content 与入参 **identical**(调用方可据此免拷贝)。
typedef SpinResult = ({EditableTextContent content, int caret});

/// 多光标 spin 结果:折叠后的内容 + 同步重映射后的多个偏移。
typedef SpinMultiResult = ({EditableTextContent content, List<int> carets});

/// 单轮命中:`[start, start+openLen+contentLen+closeLen)` 是一对完整
/// 合法标记,折叠为 [kind](attr 进 mark)。
typedef _PairHit = ({
  int start,
  int openLen,
  int contentLen,
  int closeLen,
  MarkKind kind,
  String? attr,
});

/// BBCode 属性标记完整对(非锚定扫描版;group 1 = attr,group 2 = 内容)。
final List<(RegExp, MarkKind, String)> _bbcodeAttrScanRules = [
  for (final (open, kind, close) in kBbcodeAttrSpecs)
    (RegExp('$open$kBbcodeContentPattern${RegExp.escape(close)}'), kind, close),
];

/// 快退/触发探针:任一定界符族的首字符。text 一个都不含时字面折叠必然
/// 无命中(物化-重折叠恒等),O(n) 一趟直接返回。也供编辑事务判断
/// 「插入的是格式符还是普通内容」—— 含定界符字符的插入不做 inclusive
/// 延伸(格式符是语法,归字面平面重解析,不该被吸进 mark 当内容)。
bool hasInlineDelimiterChar(String text) {
  for (var i = 0; i < text.length; i++) {
    switch (text.codeUnitAt(i)) {
      case 0x2A: // *
      case 0x7E: // ~
      case 0x60: // `
      case 0x5F: // _
      case 0x5B: // [
      case 0x3C: // <
        return true;
    }
  }
  return false;
}

/// link 完整字面对:`[label](href)`(label 非空不含 `]`,href 不含
/// `)`/空白;`!` 前缀是图片,lookbehind 排除)。折叠带 **caret 守卫**:
/// caret 还停在字面区间内(正在编辑 href/label)不折,离开才折 ——
/// 否则打完 `(` 的瞬间就被折走,URL 没法输入(Vditor 同款语义:光标
/// 所在节点保持展开态)。
final RegExp kLinkPairRe = RegExp(r'(?<!!)\[([^\]\n]+)\]\(([^)\s]+)\)');

/// 对 [content] 做「物化 → 重折叠」,返回等价重排后的内容与 caret。
///
/// [caret] 两阶段重映射:物化阶段随字面插入平移(边界落**内侧** ——
/// 恰在 mark.start 停开定界符后、恰在 mark.end 停闭定界符前:编辑事务
/// 后的 caret 贴边 = 刚在格式内编辑完,留在格式内;点击进入的外侧语义
/// 见 [materializeMarksToLiteral]),折叠阶段按 [_remapCaret] 回收 ——
/// 纯 mark 内容往返后 caret 不变。
///
/// [guardAtCaret]:光标守卫 —— true(默认)时光标驻留的字面对跳过
/// 不折(光标所在节点保持展开态,字面区内编辑不被折走 —— Vditor
/// 同款);false = 全折(光标离开收口/序列化安全口)。
///
/// [guardInclusive]:守卫口径 —— false(默认,编辑事务后)严格内部
/// (打完闭定界符立即折叠);true(光标移动收口)闭区间(贴字面区
/// 边界也算驻留,防「折叠→贴边→重物化」振荡与提前折叠打断补字符)。
///
/// [maxPasses]:折叠循环防御上限(每轮至少消掉一对定界符,文本单调
/// 变短,理论必然终止;上限只防未知病态)。
SpinResult spinInlineMarks(
  EditableTextContent content, {
  required int caret,
  bool guardAtCaret = true,
  bool guardInclusive = false,
  int maxPasses = 32,
}) {
  final result = spinInlineMarksWithCarets(
    content,
    carets: [caret],
    guardAtCaret: guardAtCaret,
    guardInclusive: guardInclusive,
    maxPasses: maxPasses,
  );
  return (content: result.content, caret: result.carets.first);
}

/// 对 [content] 做「物化 → 重折叠」，并同步重映射多个偏移 [carets]。
///
/// 当 [guardAtCaret] 为 true 且 [carets] 非空时，使用 `carets.first` 作为
/// 光标守卫；导出/坐标折算场景传入 `guardAtCaret: false` 可单次折叠精确
/// 映射选区的 base 与 extent。
SpinMultiResult spinInlineMarksWithCarets(
  EditableTextContent content, {
  required List<int> carets,
  bool guardAtCaret = true,
  bool guardInclusive = false,
  int maxPasses = 32,
}) {
  // 快退:无字面定界符 = 折叠必无命中、物化-重折叠恒等。普通打字/
  // 删改(含带 mark 的块)零正则开销。
  if (!hasInlineDelimiterChar(content.text)) {
    return (content: content, carets: carets);
  }

  final clampedCarets = [for (final c in carets) c.clamp(0, content.length)];

  // 阶段一:物化可安全往返的 mark 连通簇;不可安全往返的留作排除区。
  final m9n = _materializeAllMulti(content, clampedCarets);

  // 阶段二:重折叠,循环至不动点。守卫跳过过的命中说明光标驻留在某
  // 字面对内部(进入态),记录下来供回归防线验证。
  final folded = _foldPairsOnly(
    m9n.content,
    m9n.exclusions,
    carets: m9n.carets,
    guardAtCaret: guardAtCaret,
    guardInclusive: guardInclusive,
    maxPasses: maxPasses,
  );
  final cur = folded.content;
  final positions = folded.carets;

  // 回归防线:折不回输入已有的结构 → 放弃本轮(结构只增不减)。
  // 若发生过光标守卫跳过，不能直接靠全局 guardSkipped 放行（否则同行他处
  // 的交错/邻接结构回归会被误放行）：再以无守卫模式验证全折，只有关闭
  // 守卫后能完全复原已有结构时，才说明减少的 mark 纯属光标驻留的合法展开态。
  if (cur.marks.length < content.marks.length) {
    if (!folded.guardSkipped) {
      return (content: content, carets: carets);
    }
    final verify = _foldPairsOnly(
      cur,
      folded.exclusions,
      carets: const [],
      guardAtCaret: false,
      guardInclusive: false,
      maxPasses: cur.length + 1,
    );
    if (verify.content.marks.length < content.marks.length) {
      return (content: content, carets: carets);
    }
  }

  // 不动点:与入参等价 → identical 返回。
  if (cur.text == content.text &&
      listEquals(cur.marks, content.marks) &&
      mapEquals(cur.atoms, content.atoms)) {
    return (content: content, carets: carets);
  }
  return (content: cur, carets: positions);
}

/// 按不可变 [EditableTextContent] 对象身份弱引用缓存无光标守卫全量折叠结果。
///
/// 仅缓存纯内容变换；调用方负责保留块顺序、块级属性并逐次执行文档绑定校验。
final Expando<EditableTextContent> _exportFoldCache =
    Expando<EditableTextContent>('foldInlineMarksForExport');

/// 供单测观测 [foldInlineMarksForExport] 实际进入折叠计算的次数（缓存命中不计）。
@visibleForTesting
int debugFoldInlineMarksForExportCount = 0;

const int _kDelimStar = 1 << 0;
const int _kDelimTilde = 1 << 1;
const int _kDelimBacktick = 1 << 2;
const int _kDelimUnderscore = 1 << 3;
const int _kDelimBracket = 1 << 4;
const int _kDelimAngle = 1 << 5;
const int _kDelimUnknown = 1 << 6;

int _delimiterFamilyBit(int codeUnit) => switch (codeUnit) {
      0x2A => _kDelimStar, // *
      0x7E => _kDelimTilde, // ~
      0x60 => _kDelimBacktick, // `
      0x5F => _kDelimUnderscore, // _
      0x5B => _kDelimBracket, // [
      0x3C => _kDelimAngle, // <
      _ => 0,
    };

/// 阶段一自动物化可能吐出的定界符族位掩码（与 [_refoldableMark] 及
/// [markOpeningDelimiter] 同源；`link` / `inlineCode` 不参与自动物化，返回 0）。
int _markMaterializeDelimMask(MarkSpan mark) {
  if (mark.kind == MarkKind.link || mark.kind == MarkKind.inlineCode) return 0;
  final open = markOpeningDelimiter(mark);
  if (open.isEmpty) return 0;
  final firstBit = _delimiterFamilyBit(open.codeUnitAt(0));
  if (firstBit == 0) return _kDelimUnknown;
  var mask = firstBit;
  for (var i = 1; i < open.length; i++) {
    mask |= _delimiterFamilyBit(open.codeUnitAt(i));
  }
  return mask;
}

/// 判断 [folded] 作为 [source] 全量折叠产物时，再次执行无守卫全量折叠是否
/// 数学等价于自身（可安全登记自映射，消除活跃块提交时的二次折叠）。
///
/// 采用单趟 O(n + m) 零正则充分条件，覆盖 `**ok** x_y`、`[b]ok[/b] x_y` 等
/// 稳定混合内容，同时严格排除 `*__a__` 等同族标准化碰撞、BBCode `[` 与 `(`
/// 跨族链接交互、`>= 2` 反引号以及 `_` 紧邻可物化 mark 的词边界变化风险。
bool _canRegisterExportFoldSelfMapping(
  EditableTextContent source,
  EditableTextContent folded,
) {
  if (identical(folded, source)) return true;
  final text = folded.text;
  var textMask = 0;
  var backtickCount = 0;
  var underscoreCount = 0;
  var hasOpenParen = false;
  for (var i = 0; i < text.length; i++) {
    switch (text.codeUnitAt(i)) {
      case 0x2A: // *
        textMask |= _kDelimStar;
      case 0x7E: // ~
        textMask |= _kDelimTilde;
      case 0x60: // `
        textMask |= _kDelimBacktick;
        backtickCount++;
      case 0x5F: // _
        textMask |= _kDelimUnderscore;
        underscoreCount++;
      case 0x5B: // [
        textMask |= _kDelimBracket;
      case 0x3C: // <
        textMask |= _kDelimAngle;
      case 0x28: // (
        hasOpenParen = true;
    }
  }
  if (textMask == 0 || folded.marks.isEmpty) return true;

  // marks 按 (start, end) 升序且均非空：单趟 O(M) 同步检测同区间重复以及
  // 保留/不可物化 mark 与可物化 mark 之间的任意区间相交，消除 O(M²) 退化。
  var markMask = 0;
  var prevStart = -1;
  var prevEnd = -1;
  var maxPreservedEnd = -1;
  var maxMaterializableEnd = -1;
  for (final m in folded.marks) {
    if (m.start == prevStart && m.end == prevEnd) return false;
    prevStart = m.start;
    prevEnd = m.end;

    final bits = _markMaterializeDelimMask(m);
    if ((bits & _kDelimUnknown) != 0) return false;
    if (bits == 0) {
      if (m.start < maxMaterializableEnd) return false;
      if (m.end > maxPreservedEnd) maxPreservedEnd = m.end;
    } else {
      if (m.start < maxPreservedEnd) return false;
      if (m.end > maxMaterializableEnd) maxMaterializableEnd = m.end;
      markMask |= bits;
    }
  }
  if (markMask == 0) return true;
  if (backtickCount >= 2) return false;
  if ((textMask & markMask) != 0) return false;
  if ((markMask & _kDelimBracket) != 0 && hasOpenParen) return false;
  if (underscoreCount >= 2) {
    for (final m in folded.marks) {
      if (_markMaterializeDelimMask(m) == 0) continue;
      final scanStart = m.start > 0 ? m.start - 1 : 0;
      final scanEnd = m.end < text.length ? m.end + 1 : text.length;
      for (var i = scanStart; i < scanEnd; i++) {
        if (text.codeUnitAt(i) == 0x5F) return false;
      }
    }
  }
  return true;
}

/// 全量折叠统一入口（无光标守卫、`maxPasses: content.length + 1` 不截断长段）：
/// 供 `exportBlocks`、live→folded 偏移折算与 IR 历史栈收口共用，保证单一真相。
SpinMultiResult foldInlineMarksForExport(
  EditableTextContent content, {
  List<int> carets = const [],
}) {
  final cached = _exportFoldCache[content];
  if (cached != null) {
    if (carets.isEmpty) {
      return (content: cached, carets: carets);
    }
    if (identical(cached, content)) {
      return (content: content, carets: carets);
    }
  }
  assert(() {
    debugFoldInlineMarksForExportCount++;
    return true;
  }());
  final result = spinInlineMarksWithCarets(
    content,
    carets: carets,
    guardAtCaret: false,
    maxPasses: content.length + 1,
  );
  _exportFoldCache[content] = result.content;
  if (_canRegisterExportFoldSelfMapping(content, result.content)) {
    _exportFoldCache[result.content] = result.content;
  }
  return result;
}

/// 将 IR 展开态 [content] 中的单个偏移折算为与 [foldInlineMarksForExport]
/// 同源的折叠态偏移。无定界符时 O(1) 快退。
int mapLiveOffsetToFolded(EditableTextContent content, int offset) {
  final clamped = offset.clamp(0, content.length);
  if (!hasInlineDelimiterChar(content.text)) return clamped;
  return foldInlineMarksForExport(content, carets: [clamped]).carets.first;
}

/// 将 IR 展开态 [content] 中的多个偏移单次折算为折叠态偏移（如选区 base/extent）。
List<int> mapLiveOffsetsToFolded(
  EditableTextContent content,
  List<int> offsets,
) {
  final clamped = [for (final o in offsets) o.clamp(0, content.length)];
  if (!hasInlineDelimiterChar(content.text)) return clamped;
  return foldInlineMarksForExport(content, carets: clamped).carets;
}

/// 仅执行阶段二重折叠循环（不做物化），返回折叠后的内容、同步平移后的
/// 偏移列表、剩余排除区以及是否触发过光标守卫跳过。
({
  EditableTextContent content,
  List<int> carets,
  List<(int, int)> exclusions,
  bool guardSkipped,
}) _foldPairsOnly(
  EditableTextContent initial,
  List<(int, int)> initialExclusions, {
  required List<int> carets,
  required bool guardAtCaret,
  required bool guardInclusive,
  required int maxPasses,
}) {
  var cur = initial;
  final positions = [...carets];
  var exclusions = initialExclusions;
  var guardSkipped = false;
  for (var pass = 0; pass < maxPasses; pass++) {
    final guardPos = guardAtCaret && positions.isNotEmpty ? positions.first : null;
    final (hit, skipped) = _findEarliestPair(
      cur,
      exclusions,
      guardCaret: guardPos,
      guardInclusive: guardInclusive,
    );
    guardSkipped = guardSkipped || skipped;
    if (hit == null) break;
    final openEnd = hit.start + hit.openLen;
    final contentEnd = openEnd + hit.contentLen;
    final matchEnd = contentEnd + hit.closeLen;
    cur = cur
        .delete(contentEnd, matchEnd)
        .delete(hit.start, openEnd)
        .applyMark(
          hit.start,
          hit.start + hit.contentLen,
          hit.kind,
          attr: hit.attr,
          isAutoLink: hit.kind == MarkKind.link ? false : null,
        );
    for (var k = 0; k < positions.length; k++) {
      positions[k] = _remapCaret(
        positions[k],
        hit.start,
        openEnd,
        contentEnd,
        matchEnd,
      );
    }
    exclusions = [
      for (final (s, e) in exclusions)
        if (s >= matchEnd)
          (s - hit.openLen - hit.closeLen, e - hit.openLen - hit.closeLen)
        else if (s >= openEnd)
          (s - hit.openLen, e - hit.openLen) // 命中内容区里(被整体包住)
        else
          (s, e),
    ];
  }
  return (
    content: cur,
    carets: positions,
    exclusions: exclusions,
    guardSkipped: guardSkipped,
  );
}

/// 行内代码扫描正则（单行、非空、不含反引号；用于代码区间隔离保护）。
final RegExp _inlineCodeSpanRe = RegExp(r'`([^`\n]+)`');

/// 单 `*` 斜体扫描正则（去除尾部静态前瞻，改由 [_isValidSingleStarClose] 结合
/// 左侧未闭合开 `**` 判定尾部 `*` 串归属，兼容 `**粗*斜***`c`` 等嵌套紧贴场景）。
final RegExp _singleStarEmRe = RegExp(
  r'(?<!\*)\*([^*\s](?:[^*]*[^*\s])?)\*',
  unicode: true,
);

/// 校验单 `*` 斜体命中 `[start, matchEnd)` 的闭合是否合法：
/// - 闭 `*` 后未紧跟 `*`，或后随 `*` 串紧接行尾/空白 → 合法；
/// - 闭 `*` 后紧跟 `**` + 非空白（如 `**粗*斜***`c`` / `**粗*斜***x`）：
///   仅当同段左侧存在紧邻未闭合开 `**`（构成外层嵌套 `**...*...***`）时放行，
///   仍拒绝孤立的 `*a**b`。
bool _isValidSingleStarClose(
  String text,
  int start,
  int matchEnd,
  List<(int, int)> codeSpans,
) {
  if (matchEnd >= text.length || text.codeUnitAt(matchEnd) != 0x2A) {
    return true;
  }
  var afterStars = matchEnd;
  while (afterStars < text.length && text.codeUnitAt(afterStars) == 0x2A) {
    afterStars++;
  }
  final trailingStars = afterStars - matchEnd;
  if (afterStars >= text.length) return true;
  final nextCu = text.codeUnitAt(afterStars);
  if (nextCu == 0x20 ||
      nextCu == 0x09 ||
      nextCu == 0x0A ||
      nextCu == 0x0D ||
      nextCu == 0x0B ||
      nextCu == 0x0C) {
    return true;
  }
  if (trailingStars != 2) return false;

  var doubleStarCount = 0;
  var lastRunStart = -1;
  var lastRunLen = 0;
  var idx = 0;
  while (idx < start) {
    var skipped = false;
    for (final (cs, ce) in codeSpans) {
      if (idx >= cs && idx < ce) {
        idx = ce;
        skipped = true;
        break;
      }
    }
    if (skipped) continue;
    if (text.codeUnitAt(idx) == 0x2A) {
      final runStart = idx;
      while (idx < start && text.codeUnitAt(idx) == 0x2A) {
        idx++;
      }
      final runLen = idx - runStart;
      lastRunStart = runStart;
      lastRunLen = runLen;
      if (runLen == 2) {
        doubleStarCount++;
      }
    } else {
      idx++;
    }
  }
  if (lastRunLen != 2 || !doubleStarCount.isOdd) return false;
  final openEnd = lastRunStart + 2;
  if (openEnd >= start) return false;
  final openNext = text.codeUnitAt(openEnd);
  if (openNext == 0x20 ||
      openNext == 0x09 ||
      openNext == 0x0A ||
      openNext == 0x0D) {
    return false;
  }
  return true;
}

/// [m] 能否安全物化:字面形态 `open+content+close` 经折叠规则**原样折
/// 回同 kind/attr/区间**(探针实折)。放开单行无反引号的 `inlineCode`
/// 安全往返；自动裸链、含原子哨兵链接及无法无损折回的特殊属性/交错形态
/// 仍留在排除区。
///
/// 公开给状态层与 [IrActiveBlockBuffer] 做源视图派生 —— 物化准入与
/// spin 折叠能力保持同口径,确保展开后可无损折回。
bool isRefoldableMark(EditableTextContent c, MarkSpan m) {
  if (c.isBareLink(m)) return false;
  final inner = c.text.substring(m.start, m.end);
  if (m.kind == MarkKind.inlineCode) {
    if (inner.isEmpty ||
        inner.contains('`') ||
        inner.contains('\n') ||
        inner.contains(kAtomChar)) {
      return false;
    }
  }
  if (m.kind == MarkKind.link) {
    // link 可物化(点击进入改 href 的主路径),但 label 含原子哨兵的
    // 嵌套图片链接不拆(物化再折叠会丢原子)。
    if ((m.attr ?? '').isEmpty) return false;
    if (inner.contains(kAtomChar)) return false;
    if (inner.isEmpty || inner.contains(']') || inner.contains('\n')) {
      return false;
    }
    final href = m.attr!;
    if (href.contains(')') || href.contains(' ')) return false;
    return true;
  }
  final open = markOpeningDelimiter(m);
  final close = markClosingDelimiter(m);
  if (open.isEmpty || close.isEmpty) return false;
  if (inner.isEmpty) return false;
  final probe = EditableTextContent(text: '$open$inner$close');
  final (hit, _) = _findEarliestPair(probe, const []);
  return hit != null &&
      hit.start == 0 &&
      hit.kind == m.kind &&
      hit.attr == m.attr &&
      hit.openLen == open.length &&
      hit.closeLen == close.length &&
      hit.contentLen == inner.length;
}

/// 将 [cluster] 中的 mark 展开为字面定界符，并同步平移多个偏移 [carets]。
///
/// 供 [IrActiveBlockBuffer] 派生单块源视图时复用与 spin 同源的事件排序。
({
  EditableTextContent content,
  List<int> carets,
  List<(int, int)> exclusions,
})
materializeMarksToLiteralMulti(
  EditableTextContent c,
  Set<MarkSpan> cluster, {
  List<int> carets = const [],
  bool boundaryOutside = true,
}) => _materializeSetMulti(
  c,
  cluster,
  [for (final p in carets) p.clamp(0, c.length)],
  boundaryOutside: boundaryOutside,
);

/// [cluster] 中的 mark 展开为字面(状态层「进入物化」用;与 spin 内部
/// 物化阶段同一事件排序)。link 的字面 = `[label](href)`(开 `[`、闭
/// `](href)`,定界符文案本就如此)。
///
/// caret 边界语义 = **外侧**(boundaryOutside):点击折叠 mark 边界进入
/// 时,光标视觉在格式外,物化后应停定界符外 —— 打字落格式外。与 spin
/// 物化阶段(内侧)相反:那边 caret 贴 mark.end 是「刚在格式内打完字」,
/// 必须留在闭定界符前继续写。
({EditableTextContent content, int caret}) materializeMarksToLiteral(
  EditableTextContent c,
  Set<MarkSpan> cluster, {
  required int caret,
}) {
  final r = _materializeSetMulti(
    c,
    cluster,
    [caret.clamp(0, c.length)],
    boundaryOutside: true,
  );
  return (content: r.content, caret: r.carets.first);
}

/// spin 内部自动物化判定：link 与 inlineCode 仅在 IR 活跃块源缓冲按需展开，
/// 避免自动 spin 反复拆装无关链接或代码区间。
bool _refoldableMark(EditableTextContent c, MarkSpan m) =>
    m.kind != MarkKind.link &&
    m.kind != MarkKind.inlineCode &&
    isRefoldableMark(c, m);

/// 阶段一产物:物化后内容 + 同步平移后的多个 caret + 排除区(未物化 mark 的新坐标区间)。
typedef _MaterializedMulti = ({
  EditableTextContent content,
  List<int> carets,
  List<(int, int)> exclusions,
});

/// 判断单个字符是否可能与行内定界符交互（用于局部上下文切片扩展）。
bool _isDelimiterContextChar(int codeUnit) => switch (codeUnit) {
      0x2A || // *
      0x7E || // ~
      0x60 || // `
      0x5F || // _
      0x5B || // [
      0x5D || // ]
      0x3C || // <
      0x3E => // >
        true,
      _ => false,
    };

/// 局部上下文往返校验:判断连通簇 [cluster] 在当前紧邻上下文中物化后
/// 能否无损折回（或合法升格，如 `*` + em(1) + `*` → strong(1)）。
/// 拦截交错嵌套（strong(0,2)+em(1,3)）或紧贴孤立定界符（*+em(foo)）等
/// 拆开后无法复原的簇，令其保留在排除区中不被破坏。
bool _isClusterRefoldableInContext(
  EditableTextContent c,
  Set<MarkSpan> cluster,
) {
  var minStart = c.length;
  var maxEnd = 0;
  for (final m in cluster) {
    if (m.start < minStart) minStart = m.start;
    if (m.end > maxEnd) maxEnd = m.end;
  }
  final text = c.text;
  var ctxStart = minStart;
  while (ctxStart > 0 && _isDelimiterContextChar(text.codeUnitAt(ctxStart - 1))) {
    ctxStart--;
  }
  if (ctxStart > 0) {
    final prev = text.codeUnitAt(ctxStart - 1);
    if (prev != 0x20 && prev != 0x09 && prev != 0x0A && prev != 0x0D) {
      ctxStart--;
      if (ctxStart > 0 &&
          text.codeUnitAt(ctxStart) >= 0xDC00 &&
          text.codeUnitAt(ctxStart) <= 0xDFFF &&
          text.codeUnitAt(ctxStart - 1) >= 0xD800 &&
          text.codeUnitAt(ctxStart - 1) <= 0xDBFF) {
        ctxStart--;
      }
    }
  }
  var ctxEnd = maxEnd;
  while (ctxEnd < text.length && _isDelimiterContextChar(text.codeUnitAt(ctxEnd))) {
    ctxEnd++;
  }
  if (ctxEnd < text.length) {
    final next = text.codeUnitAt(ctxEnd);
    if (next != 0x20 && next != 0x09 && next != 0x0A && next != 0x0D) {
      ctxEnd++;
      if (ctxEnd < text.length &&
          text.codeUnitAt(ctxEnd - 1) >= 0xD800 &&
          text.codeUnitAt(ctxEnd - 1) <= 0xDBFF &&
          text.codeUnitAt(ctxEnd) >= 0xDC00 &&
          text.codeUnitAt(ctxEnd) <= 0xDFFF) {
        ctxEnd++;
      }
    }
  }

  final ctx = c.slice(ctxStart, ctxEnd);
  final localCluster = <MarkSpan>{
    for (final m in cluster)
      m.copyWith(start: m.start - ctxStart, end: m.end - ctxStart),
  };
  final probeMat = _materializeSetMulti(ctx, localCluster, const []);
  final probeFolded = _foldPairsOnly(
    probeMat.content,
    probeMat.exclusions,
    carets: const [],
    guardAtCaret: false,
    guardInclusive: false,
    maxPasses: probeMat.content.length + 1,
  );
  return probeFolded.content.marks.length >= ctx.marks.length;
}

/// 把所有可安全往返的 mark 连通簇展开回字面定界符。
///
/// 按相交/相接划分为连通簇，逐簇在紧邻上下文中进行往返校验，拒绝不可逆
/// 交错簇与孤立定界符冲突簇，避免在同段他处触发光标守卫时误拆已有格式。
_MaterializedMulti _materializeAllMulti(EditableTextContent c, List<int> carets) {
  final candidates = <MarkSpan>[
    for (final m in c.marks)
      if (_refoldableMark(c, m)) m,
  ];
  if (candidates.isEmpty) {
    return (
      content: c,
      carets: carets,
      exclusions: [for (final m in c.marks) (m.start, m.end)],
    );
  }

  // 按区间相交/相接划分连通簇
  final visited = <MarkSpan>{};
  final materialize = <MarkSpan>{};
  for (final seed in candidates) {
    if (visited.contains(seed)) continue;
    final cluster = <MarkSpan>{seed};
    visited.add(seed);
    var grew = true;
    while (grew) {
      grew = false;
      for (final m in candidates) {
        if (visited.contains(m)) continue;
        final touches = cluster.any((x) => m.start <= x.end && x.start <= m.end);
        if (touches) {
          cluster.add(m);
          visited.add(m);
          grew = true;
        }
      }
    }
    if (_isClusterRefoldableInContext(c, cluster)) {
      materialize.addAll(cluster);
    }
  }

  return _materializeSetMulti(c, materialize, carets);
}

/// [materialize] 集合展开为字面的通用实现(spin 阶段一与状态层
/// materializeMarksToLiteral 共用)。
///
/// [boundaryOutside]:caret 恰在 mark 边界时的落位 —— false(spin 物化,
/// 默认)落**内侧**(贴 mark.end = 刚在格式内编辑完,停闭定界符前继续
/// 写;贴 mark.start 停开定界符后);true(点击进入物化)落**外侧**
/// (光标视觉在格式外,物化后停定界符外,打字落格式外)。
_MaterializedMulti _materializeSetMulti(
  EditableTextContent c,
  Set<MarkSpan> materialize,
  List<int> carets, {
  bool boundaryOutside = false,
}) {
  final marks = c.marks;
  final kept = [
    for (final m in marks)
      if (!materialize.contains(m)) m,
  ];
  if (materialize.isEmpty) {
    return (
      content: c,
      carets: [...carets],
      exclusions: [for (final m in kept) (m.start, m.end)],
    );
  }

  final listIndex = <MarkSpan, int>{};
  for (var i = 0; i < marks.length; i++) {
    listIndex.putIfAbsent(marks[i], () => i);
  }
  int openCompare(MarkSpan a, MarkSpan b) {
    if (a.start == b.start && a.end == b.end) {
      return compareSameSpanMarkOpen(
        a,
        listIndex[a] ?? 0,
        b,
        listIndex[b] ?? 0,
      );
    }
    return (b.end - b.start).compareTo(a.end - a.start); // 覆盖长的在外
  }

  final events =
      <({int offset, String literal, bool opening, MarkSpan mark})>[
        for (final m in materialize) ...[
          (
            offset: m.start,
            literal: markOpeningDelimiter(m),
            opening: true,
            mark: m,
          ),
          (
            offset: m.end,
            literal: markClosingDelimiter(m),
            opening: false,
            mark: m,
          ),
        ],
      ]..sort((x, y) {
        final byOffset = x.offset.compareTo(y.offset);
        if (byOffset != 0) return byOffset;
        if (x.opening != y.opening) return x.opening ? 1 : -1; // 闭先于开
        if (x.opening) return openCompare(x.mark, y.mark); // 开:外层先
        return openCompare(y.mark, x.mark); // 闭:内层先
      });

  var out = EditableTextContent(
    text: c.text,
    marks: kept,
    atoms: c.atoms,
    softBreaks: c.softBreaks,
  );
  final newCarets = [...carets];
  for (final e in events.reversed) {
    out = out.insert(e.offset, e.literal);
    // 边界落位([boundaryOutside] 两档):
    // - 内侧(spin 物化):恰在 caret 的开定界符推(caret 停开后 = 原
    //   内容位置)、闭不推(停闭前 = 内容尾)—— 刚编辑完的光标留在
    //   格式内,工具栏 pending 打字后连续输入不被挤出包装;
    // - 外侧(点击进入):开不推、闭推 —— 折叠态光标贴边 = 视觉在
    //   格式外,物化后打字落格式外(「光标在末尾输入却进里面」的修法)。
    final pushAtCaret = boundaryOutside ? !e.opening : e.opening;
    for (var k = 0; k < newCarets.length; k++) {
      if (e.offset < newCarets[k] ||
          (pushAtCaret && e.offset == newCarets[k])) {
        newCarets[k] += e.literal.length;
      }
    }
  }
  // 排除区 = 未物化 mark 在插入后的新区间(insert 已平移,直接读)。
  return (
    content: out,
    carets: newCarets,
    exclusions: [for (final m in out.marks) (m.start, m.end)],
  );
}

int _remapCaret(int p, int start, int openEnd, int contentEnd, int matchEnd) {
  final openLen = openEnd - start;
  final closeLen = matchEnd - contentEnd;
  if (p <= start) return p;
  if (p < openEnd) return start; // 开定界符内 → 折叠区起点
  if (p <= contentEnd) return p - openLen; // 内容内(含边界)
  if (p < matchEnd) return contentEnd - openLen; // 闭定界符内 → 内容尾
  return p - openLen - closeLen; // 命中区后 → 整体左移
}

/// 全表扫一轮,取最靠前的合法命中;无命中返回 null。
///
/// [exclusions]:未物化 mark 的区间。命中不得**切进**排除区(部分重叠
/// 会撕裂 mark 内容与外部字面的配对);允许命中的**内容区**整体包住
/// 排除区(字面对包住 link/code mark 折成嵌套是合法结构 —— 定界符段
/// 本身不得触碰排除区)。
///
/// [guardCaret]:caret 守卫(所有 kind 统一)—— caret 严格在字面对区间
/// 内部时该命中跳过(返回值第二项 = 是否发生过守卫跳过,回归防线据此
/// 识别「光标驻留物化态」),光标移到边界/外部才折。
// 即使调用方传入含空行的单块，也不得把两个段落的定界符配成一对。
// 先分段再扫描，而非命中后拒绝，避免无效跨段命中吞掉后段的开符。
final RegExp _paragraphBoundary = RegExp(r'\r?\n[ \t\r]*\n');

(_PairHit?, bool) _findEarliestPair(
  EditableTextContent content,
  List<(int, int)> exclusions, {
  int? guardCaret,
  bool guardInclusive = false,
}) {
  final boundaries = _paragraphBoundary.allMatches(content.text).toList();
  if (boundaries.isEmpty) {
    return _findPairInParagraph(
      content,
      exclusions,
      guardCaret: guardCaret,
      guardInclusive: guardInclusive,
    );
  }
  var start = 0;
  var skipped = false;
  for (final end in [...boundaries.map((m) => m.start), content.length]) {
    final (hit, guarded) = _findPairInParagraph(
      content.slice(start, end),
      [
        for (final (s, e) in exclusions)
          if (s < end && e > start) (s - start, e - start),
      ],
      guardCaret: guardCaret == null ? null : guardCaret - start,
      guardInclusive: guardInclusive,
    );
    skipped = skipped || guarded;
    if (hit != null) {
      return (
        (
          start: hit.start + start,
          openLen: hit.openLen,
          contentLen: hit.contentLen,
          closeLen: hit.closeLen,
          kind: hit.kind,
          attr: hit.attr,
        ),
        skipped,
      );
    }
    // 分隔符包含空行；跳过它后继续找下一段。
    final boundary = _paragraphBoundary.matchAsPrefix(content.text, end);
    start = boundary?.end ?? end;
  }
  return (null, skipped);
}

(_PairHit?, bool) _findPairInParagraph(
  EditableTextContent content,
  List<(int, int)> exclusions, {
  int? guardCaret,
  bool guardInclusive = false,
}) {
  final text = content.text;
  _PairHit? best;
  var guardSkipped = false;

  void consider(_PairHit h) {
    if (best == null || h.start < best!.start) best = h;
  }

  bool allowed(
    int start,
    int openLen,
    int contentLen,
    int closeLen, {
    bool isCode = false,
    List<(int, int)> codeSpans = const [],
  }) {
    final openEnd = start + openLen;
    final contentEnd = openEnd + contentLen;
    final matchEnd = contentEnd + closeLen;
    for (final (s, e) in exclusions) {
      final intersects = start < e && s < matchEnd;
      if (!intersects) continue;
      // 仅允许「内容区整体包住排除区」(定界符段不触碰)
      if (!(openEnd <= s && e <= contentEnd)) return false;
    }
    if (!isCode && codeSpans.isNotEmpty) {
      for (final (cs, ce) in codeSpans) {
        final intersects = start < ce && cs < matchEnd;
        if (!intersects) continue;
        // 代码区间优先级高于强调/链接/BBCode/HTML：只允许外层内容区整体包住代码区间，
        // 禁止其他语法定界符落入反引号内部与代码字面字符误配对。
        if (!(openEnd <= cs && ce <= contentEnd)) return false;
      }
    }
    return true;
  }

  // 预扫段落中的合法字面行内代码区间，供其他语法规则隔离保护。
  final codeSpans = <(int, int)>[];
  if (text.contains('`')) {
    for (final m in _inlineCodeSpanRe.allMatches(text)) {
      final inner = m.group(1)!;
      if (inner.contains(kAtomChar)) continue;
      if (allowed(m.start, 1, inner.length, 1, isCode: true)) {
        codeSpans.add((m.start, m.end));
      }
    }
  }

  // caret 守卫(所有 kind 统一):光标驻留的字面对跳过不折。
  // 两档口径([guardInclusive]):
  // - 严格内部(默认,编辑事务后的 spin):caret 在区间内部才算驻留
  //   —— 打完闭定界符(caret == matchEnd)立即折叠,input rules 的
  //   即时成型语义;
  // - 闭区间(光标移动收口):贴边界(== start / == matchEnd)也算
  //   驻留 —— 移动到字面区头尾不折,否则折叠后光标又贴回 mark 边界
  //   被重物化(振荡),且「在开定界符前补字符」会被提前折叠打断。
  bool guarded(int start, int matchEnd) {
    final c = guardCaret;
    if (c == null) return false;
    final inside = guardInclusive
        ? (c >= start && c <= matchEnd)
        : (c > start && c < matchEnd);
    if (inside) {
      guardSkipped = true;
      return true;
    }
    return false;
  }

  bool valid(
    int start,
    int openLen,
    int contentLen,
    int closeLen,
    String inner, {
    bool isCode = false,
  }) {
    // 单个换行属于块内 inline 内容；段落边界已在外层隔离。
    if (guarded(start, start + openLen + contentLen + closeLen)) return false;
    return allowed(
      start,
      openLen,
      contentLen,
      closeLen,
      isCode: isCode,
      codeSpans: codeSpans,
    );
  }

  // link `[label](href)` → link mark(href 进 attr)
  for (final m in kLinkPairRe.allMatches(text)) {
    if (best != null && m.start >= best!.start) break;
    final label = m.group(1)!;
    final href = m.group(2)!;
    // label 含原子哨兵不拆(嵌套图片链接交给 cook)
    if (label.contains(kAtomChar)) continue;
    final openLen = 1; // `[`
    final closeLen = m.end - (m.start + 1 + label.length); // `](href)`
    if (!valid(m.start, openLen, label.length, closeLen, label)) continue;
    consider((
      start: m.start,
      openLen: openLen,
      contentLen: label.length,
      closeLen: closeLen,
      kind: MarkKind.link,
      attr: href,
    ));
    break;
  }

  // markdown 对称定界符
  for (final (re, kind, delim) in kInlineScanRules) {
    final scanRe = kind == MarkKind.em && delim == '*' ? _singleStarEmRe : re;
    for (final m in scanRe.allMatches(text)) {
      if (best != null && m.start >= best!.start) break;
      final inner = m.group(1)!;
      if (kind == MarkKind.em &&
          delim == '*' &&
          !_isValidSingleStarClose(text, m.start, m.end, codeSpans)) {
        continue;
      }
      // 行内代码仍遵守原有单行契约，且不含原子哨兵。
      if (kind == MarkKind.inlineCode &&
          (inner.contains('\n') || inner.contains(kAtomChar))) {
        continue;
      }
      if (!valid(
        m.start,
        delim.length,
        inner.length,
        delim.length,
        inner,
        isCode: kind == MarkKind.inlineCode,
      )) {
        continue;
      }
      consider((
        start: m.start,
        openLen: delim.length,
        contentLen: inner.length,
        closeLen: delim.length,
        kind: kind,
        attr: null,
      ));
      break;
    }
  }

  // BBCode 属性标记(group 1 = attr,group 2 = 内容)
  for (final (re, kind, close) in _bbcodeAttrScanRules) {
    for (final m in re.allMatches(text)) {
      if (best != null && m.start >= best!.start) break;
      final inner = m.group(2)!;
      final openLen = m.group(0)!.length - inner.length - close.length;
      if (!valid(m.start, openLen, inner.length, close.length, inner)) {
        continue;
      }
      consider((
        start: m.start,
        openLen: openLen,
        contentLen: inner.length,
        closeLen: close.length,
        kind: kind,
        attr: m.group(1),
      ));
      break;
    }
  }

  // BBCode 无 attr 标记 / HTML 样式标签(字面标签对;内容禁字符 =
  // 各自闭标签的首字符,与 input rules 同款)
  void scanLiteral(
    List<(String, MarkKind, String)> tags, {
    required String forbidden,
  }) {
    for (final (open, kind, close) in tags) {
      var from = 0;
      while (true) {
        final o = text.indexOf(open, from);
        if (o < 0 || (best != null && o >= best!.start)) break;
        final cs = o + open.length;
        final ce = text.indexOf(close, cs);
        if (ce < 0) break; // 右侧再无闭标记,后续 open 也无望
        final inner = text.substring(cs, ce);
        if (inner.isNotEmpty &&
            !inner.contains(forbidden) &&
            !inner.startsWith(' ') &&
            !inner.endsWith(' ') &&
            valid(o, open.length, inner.length, close.length, inner)) {
          consider((
            start: o,
            openLen: open.length,
            contentLen: inner.length,
            closeLen: close.length,
            kind: kind,
            attr: null,
          ));
          break;
        }
        from = o + 1; // 本 open 不合法,试下一个
      }
    }
  }

  scanLiteral(kBbcodeMarkTags, forbidden: '[');
  scanLiteral(kHtmlMarkTags, forbidden: '<');

  return (best, guardSkipped);
}

/// 字面语法命中(展示着色用,只读):`[start, end)` 是一对完整合法
/// 标记,open/close 段是定界符,中间是内容。
typedef InlineSyntaxHit = ({
  int start,
  int openLen,
  int contentLen,
  int closeLen,
  MarkKind kind,
  String? attr,
});

/// 按不可变 [EditableTextContent] 对象身份弱引用缓存行内语法扫描结果。
///
/// 扫描器依赖原始 marks 作为排除区，因此必须按整个不可变 [EditableTextContent]
/// 实例缓存，供 `EditableParagraph`、`toInlines`、剧透边框与 `IrActiveBlockBuffer` 共用。
final Expando<List<InlineSyntaxHit>> _inlineSyntaxScanCache =
    Expando<List<InlineSyntaxHit>>('scanInlineSyntax');

/// 供单测观测 [scanInlineSyntax] 实际执行扫描的次数（缓存命中不计）。
@visibleForTesting
int debugScanInlineSyntaxCount = 0;

/// 只读扫描 [content] 里的全部完整字面标记对(IR 源视图显隐与语法着色用)。
///
/// **不折叠不改模型**,坐标全是 `content.text` 真实源坐标。
/// 采用与 [_foldPairsOnly] 同源的虚拟剥离循环并维护原始下标映射，天然支持
/// 任意层级嵌套（如 `**foo *bar* baz**`、`***x***`、`[**a**](url)`），同时对
/// `inlineCode` 内部隔离不递归扫描，且不受 32 对上限截断。
List<InlineSyntaxHit> scanInlineSyntax(EditableTextContent content) {
  final cached = _inlineSyntaxScanCache[content];
  if (cached != null) return cached;
  assert(() {
    debugScanInlineSyntaxCount++;
    return true;
  }());
  if (!hasInlineDelimiterChar(content.text)) {
    const empty = <InlineSyntaxHit>[];
    _inlineSyntaxScanCache[content] = empty;
    return empty;
  }
  final out = <InlineSyntaxHit>[];
  var cur = content;
  final orig = List<int>.generate(content.length, (i) => i);
  var exclusions = <(int, int)>[
    for (final m in content.marks) (m.start, m.end),
  ];
  final maxPasses = content.length + 1;
  for (var pass = 0; pass < maxPasses; pass++) {
    final (hit, _) = _findEarliestPair(cur, exclusions);
    if (hit == null) break;
    final openEnd = hit.start + hit.openLen;
    final contentEnd = openEnd + hit.contentLen;
    final matchEnd = contentEnd + hit.closeLen;

    // 仅登记开/闭定界符各自在原始源串中连续的合法嵌套命中。
    final origStart = orig[hit.start];
    final origOpenLast = orig[openEnd - 1];
    final origCloseStart = orig[contentEnd];
    final origCloseLast = orig[matchEnd - 1];
    final openContiguous = (origOpenLast - origStart + 1) == hit.openLen;
    final closeContiguous =
        (origCloseLast - origCloseStart + 1) == hit.closeLen;
    if (openContiguous &&
        closeContiguous &&
        origCloseStart >= origOpenLast + 1) {
      out.add((
        start: origStart,
        openLen: hit.openLen,
        contentLen: origCloseStart - (origOpenLast + 1),
        closeLen: hit.closeLen,
        kind: hit.kind,
        attr: hit.attr,
      ));
    }

    // 虚拟剥离开闭定界符，保留内容段及其原始源下标供外层嵌套继续识别。
    cur = cur.delete(contentEnd, matchEnd).delete(hit.start, openEnd);
    orig.removeRange(contentEnd, matchEnd);
    orig.removeRange(hit.start, openEnd);

    // 同步平移排除区；inlineCode 内容进入排除区，阻止内部符号被外层或内层误扫。
    exclusions = [
      for (final (s, e) in exclusions)
        if (s >= matchEnd)
          (s - hit.openLen - hit.closeLen, e - hit.openLen - hit.closeLen)
        else if (s >= openEnd)
          (s - hit.openLen, e - hit.openLen)
        else
          (s, e),
      if (hit.kind == MarkKind.inlineCode)
        (hit.start, hit.start + hit.contentLen),
    ];
  }
  out.sort((a, b) {
    final byStart = a.start.compareTo(b.start);
    if (byStart != 0) return byStart;
    final aEnd = a.start + a.openLen + a.contentLen + a.closeLen;
    final bEnd = b.start + b.openLen + b.contentLen + b.closeLen;
    return bEnd.compareTo(aEnd);
  });
  final frozen = List<InlineSyntaxHit>.unmodifiable(out);
  _inlineSyntaxScanCache[content] = frozen;
  return frozen;
}
