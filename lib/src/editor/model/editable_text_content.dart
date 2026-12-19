/// 可编辑段落的扁平行内模型。
///
/// 编辑操作(插入/删除/切分/合并)在**扁平坐标**上做:一个段落 =
/// 一段纯文本 + 样式区间([MarkSpan]) + 原子表([atoms])。这与
/// ProseMirror 的 inline 表示(text + marks + 原子 node)同构 ——
/// 编辑是 O(区间数) 的简单区间调整,不需要在嵌套树上找路径。
///
/// **原子节点**(M2):emoji/mention 在文本里用 [kAtomChar](U+FFFC,
/// OBJECT REPLACEMENT CHARACTER)占 1 个 code unit,身份存 [atoms]
/// (offset → 原 InlineNode 引用)。选型依据:
/// - FFFC 恰是 Flutter WidgetSpan 的渲染占位字符,渲染/投影层的原子
///   entry 机制已存在;
/// - 与 IME pad(空格)/软换行 ZWSP(U+200B)/codePad NBSP(U+00A0)
///   互不冲突;
/// - grapheme 步长恒 1 → M1 的退格/光标移动逻辑天然把原子当一个单位。
/// 用户输入里的裸 FFFC 由 [sanitizeText] 剥除(防 IME 回显幻造原子)。
///
/// 渲染时通过 [toInlines] 转回 [InlineNode] 树喂现有 InlineFlattener,
/// 保证编辑态与阅读态视觉零差异(行内代码 NBSP 灰底等精调全部复用)。
library;

import 'dart:ui' show Color;

import 'package:flutter/foundation.dart';

import '../../node/inline_node.dart';
import '../../parser/paragraph_parser.dart' show ParagraphParser;
import 'inline_spin.dart' show scanInlineSyntax;
import 'link_text.dart';
import 'markdown_serializer.dart'
    show
        compareSameSpanMarkOpen,
        kMarkNestingOrder,
        markOpeningDelimiter,
        markClosingDelimiter;

/// 原子哨兵字符(U+FFFC OBJECT REPLACEMENT CHARACTER)。
const String kAtomChar = '\uFFFC';

/// 行内样式种类(编辑模型用)。
enum MarkKind {
  em,
  strong,
  inlineCode,
  underline,
  lineThrough,

  /// 行内剧透 `[spoiler]…[/spoiler]`(SpoilerRun)。编辑态显示淡遮罩
  /// 底纹(内容可见可编辑,对齐官方 rich editor 的 spoiler-blurred
  /// decoration 思路的简化版)。
  spoilerInline,

  /// 链接 `[text](href)`(LinkRun)。带 attr(href)—— 见 [MarkSpan.attr]。
  /// 编辑态蓝色下划线,不可点(编辑器语义)。
  link,

  /// 前景色 `[color=X]…[/color]`(ColoredRun.color)。attr 存 **X 的 CSS
  /// 原文**(`red` / `#F00` / `#ff0000` …,服务端 bbcode-color 插件原样
  /// 透传进 style)—— 序列化逐字写回才能过往返门禁,渲染取色时才 parse。
  ///
  /// 做成 mark 而不是留给 ColoredRun 岛化,是因为岛是**不可编辑**的:
  /// 打完一句带色的话整行会变成只读岛、光标直接消失(实测复现)。
  /// 做成 mark 后文字照常可编辑,颜色只是区间样式。
  textColor,

  /// 背景色 `[bgcolor=#rrggbb]…[/bgcolor]`(ColoredRun.background)。
  bgColor,

  /// 字号 `[size=N]…[/size]`(SizedRun.scale)。attr 存百分比字符串
  /// (`_pct`/`parsePct`,如 `150`)。做成 mark 而非留给 SizedRun 岛化,
  /// 同 textColor 的理由 —— 岛不可编辑,mark 化后一行内可以混多个不同
  /// size 区间,逐字正常编辑。
  size,

  /// 其余 HTML 样式标签(`<small>`/`<big>`/`<mark>`/`<sup>`/`<sub>`/
  /// `<samp>`/`<tt>`/`<kbd>`)→ StyledRun(InlineStyleKind.X)。同 underline 一样纯样式、
  /// 无 attr,mark 化道理相同。
  smallStyle,
  bigStyle,
  markStyle,
  superscript,
  subscript,
  monospaceStyle,
  kbd,
}

/// [MarkKind] 的属性推导扩展（穷尽 switch，新增枚举项时编译期强制声明）。
extension MarkKindProperties on MarkKind {
  /// 相邻按键即使样式相同，也分别代表一次输入。
  bool get mergesAdjacent => this != MarkKind.kbd;

  /// 该样式是否依赖 [MarkSpan.attr] 承载语义值。
  ///
  /// 依赖 attr 的样式不参与无参数的 pending 样式集（[EditableTextContent.marksAt]
  /// 与 [EditableTextContent.applyExactMarks]），避免产生 `attr == null` 的脏区间
  /// 或覆盖/挖空既有属性区间。
  bool get requiresAttr => switch (this) {
        MarkKind.link ||
        MarkKind.textColor ||
        MarkKind.bgColor ||
        MarkKind.size =>
          true,
        MarkKind.em ||
        MarkKind.strong ||
        MarkKind.inlineCode ||
        MarkKind.underline ||
        MarkKind.lineThrough ||
        MarkKind.spoilerInline ||
        MarkKind.smallStyle ||
        MarkKind.bigStyle ||
        MarkKind.markStyle ||
        MarkKind.superscript ||
        MarkKind.subscript ||
        MarkKind.kbd ||
        MarkKind.monospaceStyle =>
          false,
      };
}

/// [MarkKind] ↔ [InlineStyleKind] 双向映射。
InlineStyleKind? _styleKindFor(MarkKind kind) => switch (kind) {
      MarkKind.smallStyle => InlineStyleKind.small,
      MarkKind.bigStyle => InlineStyleKind.big,
      MarkKind.markStyle => InlineStyleKind.mark,
      MarkKind.superscript => InlineStyleKind.superscript,
      MarkKind.subscript => InlineStyleKind.subscript,
      MarkKind.monospaceStyle => InlineStyleKind.monospace,
      MarkKind.kbd => InlineStyleKind.kbd,
      _ => null,
    };

MarkKind? _markKindFor(InlineStyleKind kind) => switch (kind) {
      InlineStyleKind.underline => MarkKind.underline,
      InlineStyleKind.lineThrough => MarkKind.lineThrough,
      InlineStyleKind.small => MarkKind.smallStyle,
      InlineStyleKind.big => MarkKind.bigStyle,
      InlineStyleKind.mark => MarkKind.markStyle,
      InlineStyleKind.superscript => MarkKind.superscript,
      InlineStyleKind.subscript => MarkKind.subscript,
      InlineStyleKind.monospace => MarkKind.monospaceStyle,
      InlineStyleKind.kbd => MarkKind.kbd,
    };

/// 一段样式区间 `[start, end)`(扁平文本坐标)。
///
/// [attr]:mark 的附加值([MarkKind.link] 的 href、颜色系的色值)。同 kind
/// 不同 attr 的区间**不合并**(两个不同链接相邻仍是两个链接)。
@immutable
class MarkSpan {
  const MarkSpan({
    required this.start,
    required this.end,
    required this.kind,
    this.attr,
    this.isAutoLink,
  });

  /// true 为已确认的自动链接，false 为保留显式语法的链接。
  /// null 仅供旧调用方/手工构造使用启发式；导入时必须填写来源。
  final bool? isAutoLink;

  final int start;
  final int end;
  final MarkKind kind;

  /// kind 相关附加值:link=href;其余 null。
  final String? attr;

  bool get isEmpty => start >= end;

  MarkSpan copyWith({int? start, int? end}) => MarkSpan(
        start: start ?? this.start,
        end: end ?? this.end,
        kind: kind,
        attr: attr,
        isAutoLink: isAutoLink,
      );

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is MarkSpan &&
          runtimeType == other.runtimeType &&
          start == other.start &&
          end == other.end &&
          kind == other.kind &&
          attr == other.attr &&
          isAutoLink == other.isAutoLink;

  @override
  int get hashCode => Object.hash(start, end, kind, attr, isAutoLink);

  @override
  String toString() =>
      'MarkSpan($kind [$start,$end)${attr == null ? "" : " $attr"})';
}

/// 段落的扁平可编辑内容(不可变;编辑原语返回新实例)。
@immutable
class EditableTextContent {
  EditableTextContent({
    required this.text,
    List<MarkSpan> marks = const [],
    Map<int, InlineNode> atoms = const {},
    Set<int> softBreaks = const {},
  })  : marks = _normalizeMarks(marks, text),
        atoms = Map.unmodifiable(atoms),
        softBreaks = Set.unmodifiable(softBreaks),
        assert(softBreaks.every(
          (o) => o >= 0 && o < text.length && text[o] == '\n',
        ), 'softBreaks 必须指向文本中的换行'),
        assert(
          atoms.keys.every(
            (o) => o >= 0 && o < text.length && text[o] == kAtomChar,
          ),
          'atoms 的每个 offset 必须指向文本中的 kAtomChar',
        );

  /// 构造器不变量归一化：过滤空区间、按 `(start, end)` 排序，并将严格首尾相接
  /// (`prev.end == m.start`) 且 `(kind, attr, isAutoLink)` 相同的非自动裸链 span
  /// 合并为单段。相邻按键各自保留边界，例如 Ctrl、Shift 和句点。
  ///
  /// 严格不合并重叠区间 (`prev.end > m.start`)，以免破坏嵌套标签计数等依赖；
  /// 发生合并后重排以维持 `(start, end)` 升序不变量。
  static List<MarkSpan> _normalizeMarks(List<MarkSpan> marks, String text) {
    final sorted = [
      for (final m in marks)
        if (!m.isEmpty) m,
    ];
    if (sorted.length <= 1) return List.unmodifiable(sorted);
    sorted.sort((a, b) {
      final c = a.start.compareTo(b.start);
      return c != 0 ? c : a.end.compareTo(b.end);
    });
    final out = <MarkSpan>[];
    final lastIndexByKey = <(MarkKind, String?, bool?), int>{};
    var merged = false;
    for (final m in sorted) {
      if (m.kind.mergesAdjacent && !_isAutoBareLinkSpan(text, m)) {
        final key = (m.kind, m.attr, m.isAutoLink);
        final prevIdx = lastIndexByKey[key];
        if (prevIdx != null && out[prevIdx].end == m.start) {
          out[prevIdx] = out[prevIdx].copyWith(end: m.end);
          merged = true;
          continue;
        }
        lastIndexByKey[key] = out.length;
      }
      out.add(m);
    }
    if (merged) {
      out.sort((a, b) {
        final c = a.start.compareTo(b.start);
        return c != 0 ? c : a.end.compareTo(b.end);
      });
    }
    return List.unmodifiable(out);
  }

  /// 该 span 是否为自动裸链（严禁与相邻同 href 自动裸链拼接合并）。
  static bool _isAutoBareLinkSpan(String text, MarkSpan m) {
    if (m.kind != MarkKind.link || m.isAutoLink == false) return false;
    if (m.isAutoLink == true) return true;
    if (m.attr == null || m.attr!.isEmpty) return false;
    final s = m.start.clamp(0, text.length);
    final e = m.end.clamp(s, text.length);
    return isBareLinkText(text.substring(s, e), m.attr!);
  }

  static final EditableTextContent empty = EditableTextContent(text: '');

  final String text;

  /// 按 start 升序;同 kind 区间不重叠(编辑原语与 [toggleMarkInRange]
  /// 维护该语义,构造器只做排序/去空)。
  final List<MarkSpan> marks;

  /// 原子表:offset(指向 text 中的 [kAtomChar])→ 原 InlineNode
  /// (EmojiRun/MentionRun;M2 白名单,其他类型由 doc_converter 拦在岛外)。
  final Map<int, InlineNode> atoms;

  /// 来自 Markdown softbreak 的换行偏移；手动插入的换行默认仍为硬换行。
  final Set<int> softBreaks;

  int get length => text.length;

  /// 剥除文本里的裸 FFFC，并将 `\r\n` / `\r` 统一归一化为 `\n`
  ///（用户/IME 输入不允许自带哨兵或混合换行符 —— 原子只能经 [insertAtom]/fromInlines 建立）。
  static String sanitizeText(String input) {
    var out = input;
    if (out.contains(kAtomChar)) out = out.replaceAll(kAtomChar, '');
    if (out.contains('\r')) {
      out = out.replaceAll('\r\n', '\n').replaceAll('\r', '\n');
    }
    return out;
  }

  /// Color → `#rrggbb`(mark attr 存这个形态,与序列化口径一致)。
  static String _hex(Color c) =>
      '#${(c.toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0')}';

  /// 倍数 → 百分比字符串(`1.5` → `150`;整数不写小数点,与 raw 口径一致)。
  ///
  /// `scale * 100` 是浮点乘法,`0.07 * 100` 会算出 `7.000000000000001`
  /// 这类脏值(0-400 里有几十个 N 中招),直接 `'$v'` 就把脏值写进 raw。
  /// 与最近整数差在浮点误差量级(1e-6)内的按整数写。
  static String _pct(double scale) {
    final v = scale * 100;
    final rounded = v.round();
    if ((v - rounded).abs() < 1e-6) return rounded.toString();
    return '$v';
  }

  /// 百分比字符串 → 倍数(`150` → `1.5`);解析不出返回 null。
  static double? parsePct(String? v) {
    if (v == null) return null;
    final n = double.tryParse(v.trim());
    return (n == null || n < 0) ? null : n / 100.0;
  }

  /// `#rgb` / `#rrggbb` → Color;解析不出返回 null。
  static Color? parseHex(String? v) {
    if (v == null) return null;
    var h = v.trim();
    if (!h.startsWith('#')) return null;
    h = h.substring(1);
    if (h.length == 3) h = h.split('').map((c) => '$c$c').join();
    if (h.length != 6) return null;
    final n = int.tryParse(h, radix: 16);
    return n == null ? null : Color(0xFF000000 | n);
  }

  /// [offset] 处(其后)的字符是否原子。
  bool isAtomAt(int offset) => atoms.containsKey(offset);

  // -----------------------------------------------------------------
  // InlineNode 树 ↔ 扁平 双向转换
  // -----------------------------------------------------------------

  /// 从渲染节点树构建扁平模型。
  ///
  /// 支持:TextRun / EmRun / StrongRun / InlineCodeRun /
  /// StyledRun(underline|lineThrough) / LineBreakRun(转 '\n')/
  /// **EmojiRun / MentionRun(原子,M2)/ SpoilerRun / LinkRun(M5)**。
  ///
  /// 其余节点(image/footnote/...)不在编辑白名单 —— 调用方
  /// (doc_converter.isEditableInline)负责拦截整块岛化,此处的降级
  /// 分支仅作纯文本兜底(防御,不应在正常链路走到)。
  factory EditableTextContent.fromInlines(List<InlineNode> inlines) {
    final buf = StringBuffer();
    final marks = <MarkSpan>[];
    final atoms = <int, InlineNode>{};
    final softBreaks = <int>{};
    _flattenInto(inlines, buf, marks, atoms, softBreaks, const []);
    return EditableTextContent(
      text: buf.toString(),
      marks: marks,
      atoms: atoms,
      softBreaks: softBreaks,
    );
  }

  /// 活动 mark 帧:kind + 可选 attr(link 的 href)。
  static void _flattenInto(
    List<InlineNode> nodes,
    StringBuffer buf,
    List<MarkSpan> marks,
    Map<int, InlineNode> atoms,
    Set<int> softBreaks,
    List<(MarkKind, String?)> activeKinds,
  ) {
    for (final node in nodes) {
      switch (node) {
        // 防御:显形虚拟定界符与 IR 隐藏语法定界符只存在于编辑渲染产物,
        // 不该被喂回模型;不拦的话会落进下面的 TextRun 分支(子类),把定界符
        // 字面量写进文档 —— 显形泄漏成真字符。
        case EditingDelimiterRun():
        case HiddenSyntaxRun():
          break;
        case TextRun(:final text):
          _appendText(buf, marks, activeKinds, sanitizeText(text));
        case LineBreakRun(:final soft):
          if (soft) softBreaks.add(buf.length);
          _appendText(buf, marks, activeKinds, '\n');
        case EmRun(:final children):
          _flattenInto(children, buf, marks, atoms, softBreaks,
              [...activeKinds, (MarkKind.em, node.editorSyntax)]);
        case StrongRun(:final children):
          _flattenInto(children, buf, marks, atoms, softBreaks,
              [...activeKinds, (MarkKind.strong, node.editorSyntax)]);
        case InlineCodeRun(:final text):
          _appendText(
            buf,
            marks,
            [...activeKinds, (MarkKind.inlineCode, null)],
            sanitizeText(text),
          );
        case StyledRun(kind: InlineStyleKind.kbd, :final children):
          // 一对标签对应一个按键。按叶子追加样式会把相邻按键拼成一段。
          final start = buf.length;
          final index = marks.length;
          _flattenInto(children, buf, marks, atoms, softBreaks, activeKinds);
          marks.insert(
            index,
            MarkSpan(start: start, end: buf.length, kind: MarkKind.kbd),
          );
        case StyledRun(:final kind, :final children):
          final mapped = _markKindFor(kind);
          _flattenInto(
            children,
            buf,
            marks,
            atoms,
            softBreaks,
            mapped == null ? activeKinds : [...activeKinds, (mapped, node.editorSyntax)],
          );
        // ---- M5 白名单:行内剧透 / 链接(mark 化,内容可编辑) ----
        case SpoilerRun(:final children):
          _flattenInto(children, buf, marks, atoms, softBreaks,
              [...activeKinds, (MarkKind.spoilerInline, null)]);
        // hashtag 链接:行内原子(mention 同机制)。整体一个哨兵字符,
        // 序列化写回 `#ref`。必须排在普通 LinkRun 分支之前 —— 否则会
        // 被当成普通链接 mark 化,把 `#ref` 写法毁掉。
        case LinkRun(:final isAttachment, :final editorLinkTitle,
            :final editorAngleLink)
            when isAttachment || editorLinkTitle != null || editorAngleLink:
          // 特殊链接使用原子保留完整来源属性，不能降为仅含 href 的 mark。
          atoms[buf.length] = node;
          _appendText(buf, marks, activeKinds, kAtomChar);
        case LinkRun(:final hashtagRef) when hashtagRef != null:
          atoms[buf.length] = node;
          _appendText(buf, marks, activeKinds, kAtomChar);
        case LinkRun(:final href, :final children, :final isOneboxLink,
            :final editorLinkSource):
          if (editorLinkSource != null) {
            final start = buf.length;
            _flattenInto(children, buf, marks, atoms, softBreaks, activeKinds);
            final source = editorLinkSource.isAutoLink;
            final previous = marks.lastIndexWhere((m) => m.kind == MarkKind.link &&
                m.attr == href && m.isAutoLink == source && m.end == start);
            if (previous >= 0) {
              marks[previous] = marks[previous].copyWith(end: buf.length);
            } else {
              marks.add(MarkSpan(start: start, end: buf.length,
                  kind: MarkKind.link, attr: href, isAutoLink: source));
            }
          } else if (isOneboxLink) {
            // 裸 URL 显示安全解码后的地址，不显示动态页面标题，也不把
            // %5C / 中文编码直接铺到正文；mark 仍保存原始 href。
            final start = buf.length;
            // 未加载标题的裸链优先保留已经等价的显示文本，尤其是
            // 省略 http:// 的域名；动态页面标题才回退为安全解码的 href。
            final label = children.every((n) => n is TextRun)
                ? children.cast<TextRun>().map((n) => n.text).join()
                : null;
            final display = label != null &&
                    isBareLinkText(label, href, allowDecoded: true)
                ? label : displayLinkText(href);
            _appendText(buf, marks, activeKinds, sanitizeText(display));
            marks.add(MarkSpan(start: start, end: buf.length,
                kind: MarkKind.link, attr: href, isAutoLink: true));
          } else {
            final start = buf.length;
            _flattenInto(children, buf, marks, atoms, softBreaks, activeKinds);
            // 无自动链接标记的 <a> 不能裸化。尤其同名显式链接独占一行
            // 时，裸写会新增 onebox 语义。普通行内裸链无法仅靠 HTML
            // 区分，保守写回显式语法仍保留其 cooked 结构。
            marks.add(MarkSpan(start: start, end: buf.length,
                kind: MarkKind.link, attr: href, isAutoLink: false));
          }
        // ---- 原子(一等公民):哨兵占位 + 身份入表 ----
        case EmojiRun():
          atoms[buf.length] = node;
          _appendText(buf, marks, activeKinds, kAtomChar);
        case MentionRun():
          atoms[buf.length] = node;
          _appendText(buf, marks, activeKinds, kAtomChar);
        case ChecklistRun():
        case LocalDateRun():
          atoms[buf.length] = node;
          _appendText(buf, marks, activeKinds, kAtomChar);
        case ImageRun():
          // 图片:行内原子,无条件(isEditableInline 同判据 —— 官方
          // ProseMirror image 是 inline:true 一等行内节点)
          atoms[buf.length] = node;
          _appendText(buf, marks, activeKinds, kAtomChar);
        case SizedRun(:final scale, :final pctRaw, :final children):
          // 字号 → 带 attr 的 mark(见 MarkKind.size 注释:岛化不可编辑,
          // mark 化后一行内可以混多个不同 size 区间)。attr 优先存 cooked
          // 里的原文(pctRaw),程序化构造(pctRaw=null)才按 scale 计算。
          _flattenInto(children, buf, marks, atoms, softBreaks,
              [...activeKinds, (MarkKind.size, pctRaw ?? _pct(scale))]);
        case ColoredRun(
            :final color,
            :final background,
            :final colorRaw,
            :final backgroundRaw,
            :final children
          ):
          // 颜色 → 带 attr 的 mark(见 MarkKind.textColor 注释:岛化会
          // 让整行变只读、光标消失)。attr 优先存 CSS 原文(colorRaw/
          // backgroundRaw,`red`/`#F00` 等逐字保留),程序化构造才写 hex。
          // 只有原文没有 Color(取色失败)也照样成 mark —— 渲染降级无色,
          // 但序列化必须把原文写回。
          _flattenInto(children, buf, marks, atoms, softBreaks, [
            ...activeKinds,
            if (background != null || backgroundRaw != null)
              (MarkKind.bgColor, backgroundRaw ?? _hex(background!)),
            if (color != null || colorRaw != null)
              (MarkKind.textColor, colorRaw ?? _hex(color!)),
          ]);
        // ---- 白名单外(防御降级,正常链路由 doc_converter 拦截岛化) ----
        case FootnoteRefRun():
        case ClickCountRun():
        case MathInlineRun():
          break;
      }
    }
  }

  static void _appendText(
    StringBuffer buf,
    List<MarkSpan> marks,
    List<(MarkKind, String?)> activeKinds,
    String text,
  ) {
    if (text.isEmpty) return;
    final start = buf.length;
    buf.write(text);
    final end = buf.length;
    // 去重:嵌套同类标签(<em><strong><em>)会让 kind 重复出现,
    // 重复处理会产出重叠区间(破坏"同 kind 不重叠"语义与往返不动点)。
    // link 按 (kind, attr) 去重 —— 不同 href 的嵌套链接理论不存在
    // (HTML 不允许 a 嵌 a),同帧只会有一个 href。
    for (final frame in {...activeKinds}) {
      final (kind, attr) = frame;
      // 与紧邻的同 kind 同 attr 区间合并(嵌套展开会产生相邻碎段)。
      final lastIdx =
          marks.lastIndexWhere((m) =>
              m.kind == kind && m.attr == attr && m.isAutoLink == null);
      if (lastIdx >= 0 && marks[lastIdx].end == start) {
        marks[lastIdx] = marks[lastIdx].copyWith(end: end);
      } else {
        marks.add(MarkSpan(start: start, end: end, kind: kind, attr: attr));
      }
    }
  }

  /// 转回 InlineNode 树(渲染用)。
  ///
  /// 策略:按所有区间边界 + 原子位置切文本为片段;原子片段直接吐回
  /// [atoms] 里的原节点(样式区间对原子不生效 —— emoji 图片没有粗体;
  /// 但 spoiler/link 包装保留,原子也在剧透/链接里)。
  /// 嵌套顺序固定:spoiler > link > strong > em > underline > lineThrough;
  /// inlineCode 独占。
  ///
  /// [forEditing]:编辑段落渲染模式。spoilerInline/link **不包装**为
  /// SpoilerRun/LinkRun(前者是 WidgetSpan 粒子遮罩会破坏文本编辑,
  /// 后者的 TapGestureRecognizer 会抢编辑器手势),改用纯 TextSpan 视觉
  /// 替代:spoiler=淡灰底纹(内容可见可编辑,对齐官方 rich editor 的
  /// spoiler-blurred decoration 思路的简化),link=[editingLinkColor]
  /// 字色 + 下划线。
  ///
  /// [revealMarkdownAt]:显形位置(内容偏移;仅 [forEditing] 生效)。
  /// - 普通模式：光标命中的 mark 区间(含边界)两端插 [EditingDelimiterRun]
  ///   虚拟定界符(零逻辑宽,纯渲染投影);null = 不显形。
  /// - IR 源视图模式（[syntaxHighlight] 且 [hideUnrevealedDelimiters] 为 true）：
  ///   扫描源文本语法对，闭区间命中 [revealMarkdownAt] 的定界符渲染为淡色可编辑
  ///   文本（`renderLen == delim.length`），未命中的定界符发射 [HiddenSyntaxRun]
  ///   （`renderLen = 0`，不进 TextPainter），内容段统一按对应语法着色渲染。
  /// [editingDelimiterColor]:定界符淡色(主题 outline)。
  List<InlineNode> toInlines({
    bool forEditing = false,
    Color? editingLinkColor,
    Color? editingDelimiterColor,
    int? revealMarkdownAt,
    bool syntaxHighlight = false,
    bool hideUnrevealedDelimiters = false,
  }) {
    if (text.isEmpty) return const [];

    // IR 源视图按光标显隐模式：未命中语法对定界符走 HiddenSyntaxRun(0px)，
    // 命中语法对定界符渲染淡色可编辑文本，内容段始终保持富文本样式。
    if (forEditing && syntaxHighlight && hideUnrevealedDelimiters) {
      return _toInlinesIrSource(
        editingLinkColor: editingLinkColor,
        editingDelimiterColor: editingDelimiterColor,
        revealMarkdownAt: revealMarkdownAt,
      );
    }

    // IR 展开态字面语法着色(符号可见 + 格式保持):把字面语法命中
    // 合成临时 marks（内容段→对应 kind；定界符段→淡色 textColor）
    // 喂回本函数的既有切段/样式管线 —— 纯展示,文本/坐标零改动。
    if (forEditing && syntaxHighlight) {
      final hits = scanInlineSyntax(this);
      if (hits.isNotEmpty) {
        final dim = editingDelimiterColor == null
            ? null
            : _hex(editingDelimiterColor);
        final synthetic = <MarkSpan>[
          for (final h in hits) ...[
            // 内容样式只罩内容段（link 不合成，展开态链接在无隐藏模式下维持待编辑字面）。
            if (h.kind != MarkKind.link)
              MarkSpan(
                start: h.start + h.openLen,
                end: h.start + h.openLen + h.contentLen,
                kind: h.kind,
                attr: h.attr,
              ),
            // 定界符段淡色(dim 区间更窄,fg 取最窄覆盖 → 淡色胜出)
            if (dim != null) ...[
              MarkSpan(
                start: h.start,
                end: h.start + h.openLen,
                kind: MarkKind.textColor,
                attr: dim,
              ),
              MarkSpan(
                start: h.start + h.openLen + h.contentLen,
                end: h.start + h.openLen + h.contentLen + h.closeLen,
                kind: MarkKind.textColor,
                attr: dim,
              ),
            ],
          ],
        ];
        if (synthetic.isNotEmpty) {
          // 合成 marks 是展示专用:递归不传 revealMarkdownAt ——
          // 否则显形逻辑会把临时着色 mark 再展开成 [color=…] 字面。
          return EditableTextContent(
            text: text,
            marks: [...marks, ...synthetic],
            atoms: atoms,
            softBreaks: softBreaks,
          ).toInlines(
            forEditing: true,
            editingLinkColor: editingLinkColor,
            editingDelimiterColor: editingDelimiterColor,
          );
        }
      }
    }

    return _toInlinesCore(
      forEditing: forEditing,
      editingLinkColor: editingLinkColor,
      editingDelimiterColor: editingDelimiterColor,
      revealMarkdownAt: revealMarkdownAt,
      styleMarks: marks,
      revealableSourceMarks: marks,
    );
  }

  /// IR 源视图专用渲染入口：将扫描到的行内语法对按 [revealMarkdownAt] 闭区间
  /// 拆分为「淡色可编辑定界符」「零宽 [HiddenSyntaxRun] 定界符」与「按语法着色的内容段」，
  /// 同时完整保留 `this.marks` 中的不可往返排除区样式与 `atoms` 原子节点。
  List<InlineNode> _toInlinesIrSource({
    Color? editingLinkColor,
    Color? editingDelimiterColor,
    int? revealMarkdownAt,
  }) {
    final hits = scanInlineSyntax(this);
    if (hits.isEmpty) {
      return _toInlinesCore(
        forEditing: true,
        editingLinkColor: editingLinkColor,
        editingDelimiterColor: editingDelimiterColor,
        revealMarkdownAt: revealMarkdownAt,
        styleMarks: marks,
        revealableSourceMarks: marks,
      );
    }

    final caret = revealMarkdownAt?.clamp(0, text.length);
    final hiddenRanges = <(int, int)>[];
    final dimDelimiterRanges = <(int, int)>[];
    final syntaxContentMarks = <MarkSpan>[];

    for (final h in hits) {
      final openStart = h.start;
      final openEnd = openStart + h.openLen;
      final contentEnd = openEnd + h.contentLen;
      final closeEnd = contentEnd + h.closeLen;
      final revealed = caret != null && openStart <= caret && caret <= closeEnd;
      if (revealed) {
        if (openEnd > openStart) dimDelimiterRanges.add((openStart, openEnd));
        if (closeEnd > contentEnd) {
          dimDelimiterRanges.add((contentEnd, closeEnd));
        }
      } else {
        if (openEnd > openStart) hiddenRanges.add((openStart, openEnd));
        if (closeEnd > contentEnd) hiddenRanges.add((contentEnd, closeEnd));
      }
      if (contentEnd > openEnd) {
        syntaxContentMarks.add(
          MarkSpan(
            start: openEnd,
            end: contentEnd,
            kind: h.kind,
            attr: h.attr,
            isAutoLink: h.kind == MarkKind.link ? false : null,
          ),
        );
      }
    }

    return _toInlinesCore(
      forEditing: true,
      editingLinkColor: editingLinkColor,
      editingDelimiterColor: editingDelimiterColor,
      revealMarkdownAt: revealMarkdownAt,
      styleMarks: [...marks, ...syntaxContentMarks],
      revealableSourceMarks: marks,
      hiddenRanges: hiddenRanges,
      dimDelimiterRanges: dimDelimiterRanges,
    );
  }

  List<InlineNode> _toInlinesCore({
    required bool forEditing,
    Color? editingLinkColor,
    Color? editingDelimiterColor,
    int? revealMarkdownAt,
    required List<MarkSpan> styleMarks,
    required List<MarkSpan> revealableSourceMarks,
    List<(int, int)> hiddenRanges = const [],
    List<(int, int)> dimDelimiterRanges = const [],
  }) {
    final revealedMarks = forEditing && revealMarkdownAt != null
        ? _revealableMarksIn(revealableSourceMarks, revealMarkdownAt)
        : const <MarkSpan>[];

    // 1. 收集切点
    final cuts = <int>{0, text.length};
    for (final m in styleMarks) {
      cuts.add(m.start.clamp(0, text.length));
      cuts.add(m.end.clamp(0, text.length));
    }
    for (final (s, e) in hiddenRanges) {
      cuts.add(s.clamp(0, text.length));
      cuts.add(e.clamp(0, text.length));
    }
    for (final (s, e) in dimDelimiterRanges) {
      cuts.add(s.clamp(0, text.length));
      cuts.add(e.clamp(0, text.length));
    }
    // '\n' 与原子单独成段
    for (var i = 0; i < text.length; i++) {
      if (text[i] == '\n' || text[i] == kAtomChar) {
        cuts.add(i);
        cuts.add(i + 1);
      }
    }
    final points = cuts.toList()..sort();

    bool coveredBy(List<(int, int)> ranges, int s, int e) {
      for (final (rs, re) in ranges) {
        if (rs <= s && e <= re) return true;
      }
      return false;
    }

    // 2. 逐片段构建
    final out = <InlineNode>[];

    // 一个按键内可以有多段格式。等到标签末尾再把这些片段包在同一个框中。
    Map<int, List<int>>? keyStartsByEnd;
    void closeKeys(int offset) {
      final starts = keyStartsByEnd?.remove(offset);
      if (starts == null) return;
      for (final start in starts.reversed) {
        final children = out.sublist(start);
        out.removeRange(start, out.length);
        out.add(StyledRun(kind: InlineStyleKind.kbd, children: children));
      }
    }

    // 显形定界符:片段边界处按嵌套序发射(开定界符外层先、闭定界符
    // 内层先 —— 与序列化定序单一真相,显示形态 = raw 形态:同区间尊重
    // marks 列表序(原 DOM 嵌套方向),硬约束 kind 按 kMarkNestingOrder,
    // 见 compareSameSpanMarkOpen)。
    final markListIndex = <MarkSpan, int>{};
    for (var i = 0; i < revealableSourceMarks.length; i++) {
      markListIndex.putIfAbsent(revealableSourceMarks[i], () => i);
    }
    void appendDelimiters(int offset, {required bool opening}) {
      if (revealedMarks.isEmpty) return;
      final atOffset = <MarkSpan>[
        for (final mark in revealedMarks)
          if ((opening ? mark.start : mark.end) == offset) mark,
      ];
      if (atOffset.isEmpty) return;
      int openCompare(MarkSpan a, MarkSpan b) {
        if (a.start == b.start && a.end == b.end) {
          return compareSameSpanMarkOpen(
              a, markListIndex[a] ?? 0, b, markListIndex[b] ?? 0);
        }
        return kMarkNestingOrder
            .indexOf(a.kind)
            .compareTo(kMarkNestingOrder.indexOf(b.kind));
      }

      atOffset.sort((a, b) {
        if (opening) {
          // 外层先开:覆盖更长(end 更大)在前;同界按开序。
          final byEnd = b.end.compareTo(a.end);
          if (byEnd != 0) return byEnd;
          return openCompare(a, b);
        }
        // 内层先闭:start 更大在前;同界按开序反向。
        final byStart = b.start.compareTo(a.start);
        if (byStart != 0) return byStart;
        return openCompare(b, a);
      });
      for (final mark in atOffset) {
        final delimiter = opening
            ? markOpeningDelimiter(mark)
            : markClosingDelimiter(mark);
        if (delimiter.isEmpty) continue; // 覆盖不了的 kind:宁缺毋错
        out.add(EditingDelimiterRun(delimiter, color: editingDelimiterColor));
      }
    }

    for (var i = 0; i + 1 < points.length; i++) {
      final s = points[i];
      final e = points[i + 1];
      if (s >= e) continue;
      closeKeys(s);
      appendDelimiters(s, opening: false);
      appendDelimiters(s, opening: true);
      final piece = text.substring(s, e);
      if (hiddenRanges.isNotEmpty && coveredBy(hiddenRanges, s, e)) {
        out.add(HiddenSyntaxRun(piece));
        continue;
      }
      if (dimDelimiterRanges.isNotEmpty &&
          coveredBy(dimDelimiterRanges, s, e)) {
        out.add(
          editingDelimiterColor != null
              ? ColoredRun(
                  color: editingDelimiterColor,
                  children: [TextRun(piece)],
                )
              : TextRun(piece),
        );
        continue;
      }
      if (piece == '\n') {
        out.add(LineBreakRun(soft: softBreaks.contains(s)));
        continue;
      }
      final kinds = <MarkKind>{
        for (final m in styleMarks)
          if (m.start <= s && m.end >= e) m.kind,
      };
      // link href:覆盖片段的 link mark 的 attr(同帧唯一)
      String? href;
      bool? isAutoLink;
      // 颜色/字号:同 kind 多个区间覆盖同一片段时(嵌套
      // `[color=red]a[color=blue]b[/color]c[/color]`),取**最窄**覆盖
      // 区间的 attr —— CSS 内层胜语义(内层 span 的 style 覆盖外层)。
      String? fgHex;
      String? bgHex;
      String? sizePct;
      String? strongSyntax, emSyntax, underlineSyntax, strikeSyntax;
      var fgW = -1, bgW = -1, szW = -1;
      for (final m in styleMarks) {
        if (m.start > s || m.end < e) continue;
        final w = m.end - m.start;
        switch (m.kind) {
          case MarkKind.kbd:
            if (m.start == s) {
              ((keyStartsByEnd ??= {})[m.end] ??= []).add(out.length);
            }
          case MarkKind.lineThrough:
            strikeSyntax = m.attr;
          case MarkKind.strong:
            strongSyntax = m.attr;
          case MarkKind.em:
            emSyntax = m.attr;
          case MarkKind.underline:
            underlineSyntax = m.attr;
          case MarkKind.link:
            if (href == null) {
              href = m.attr;
              isAutoLink = m.isAutoLink;
            }
          case MarkKind.textColor:
            if (fgW < 0 || w < fgW) {
              fgW = w;
              fgHex = m.attr;
            }
          case MarkKind.bgColor:
            if (bgW < 0 || w < bgW) {
              bgW = w;
              bgHex = m.attr;
            }
          case MarkKind.size:
            if (szW < 0 || w < szW) {
              szW = w;
              sizePct = m.attr;
            }
          default:
            break;
        }
      }
      if (piece == kAtomChar) {
        final atom = atoms[s];
        if (atom != null) {
          // 原子保留 spoiler/link 包装(基础样式对原子不生效)
          out.add(_wrapAtom(atom, kinds, href,
              forEditing: forEditing, isAutoLink: isAutoLink));
        }
        // 无身份的孤儿哨兵(不变量破坏,构造器断言防):静默丢弃。
        continue;
      }
      out.add(_wrapPiece(piece, kinds, href,
          forEditing: forEditing,
          editingLinkColor: editingLinkColor,
          isAutoLink: isAutoLink,
          fgHex: fgHex,
          bgHex: bgHex,
          sizePct: sizePct,
          strongSyntax: strongSyntax, emSyntax: emSyntax, underlineSyntax: underlineSyntax, strikeSyntax: strikeSyntax));
    }
    closeKeys(text.length);
    appendDelimiters(text.length, opening: false);
    return _applyOnlyEmoji(out);
  }

  /// 显形探测:光标(collapsed)在 [offset] 时需要展开定界符的 mark
  /// 集合 —— 区间**含边界**命中(`start <= caret <= end`,官方
  /// getMarkRange 的 inclusive 语义:贴着 mark 两端也显形)。
  List<MarkSpan> revealableMarksAt(int offset) =>
      _revealableMarksIn(marks, offset);

  List<MarkSpan> _revealableMarksIn(List<MarkSpan> source, int offset) {
    final caret = offset.clamp(0, text.length);
    return [
      for (final mark in source)
        if (mark.start <= caret && caret <= mark.end && !isBareLink(mark)) mark,
    ];
  }

  /// 文本与链接目标匹配。这里只判文本，是否省略包装还必须检查来源。
  /// 显式同名链接仍应支持 IR 点击展开，不能仅因文字相同就跳过。
  bool isSelfLabelledLink(MarkSpan mark) => mark.kind == MarkKind.link &&
      mark.attr != null &&
      mark.attr!.isNotEmpty &&
      isBareLinkText(text.substring(mark.start, mark.end), mark.attr!,
          allowDecoded: mark.isAutoLink == true);

  /// 只有自动链接（或未声明来源的旧调用方）可以裸写。
  bool isBareLink(MarkSpan mark) =>
      mark.isAutoLink != false && isSelfLabelledLink(mark);

  /// Discourse 大表情语义:一**行**只有 emoji(空白不算内容)且不超过
  /// [_maxOnlyEmoji] 个 → 该行的 emoji 全标 isOnlyEmoji(渲染 32dp)。
  ///
  /// 判定按**行**(软换行分段)走,不是按整段:`😋⏎aaaa` 发出去以后
  /// 服务端渲染的就是「第一行大表情 + 第二行文字」(cook 引擎实测),
  /// 编辑器要跟它一致 —— 按整段判会让回车后上一行的表情缩回去。每行
  /// 独立计数:`:a:`→1 大 / `:a: :a: :a:`→3 全大 / 4 个→全不大。
  ///
  /// 放在 [toInlines] 里而不是只放导出路径,是因为编辑器实时渲染
  /// (editable_paragraph)和导出(doc_converter)走的是同一个出口 ——
  /// 只在导出侧标记会导致"刚插入的 emoji 是小的,切到源码再切回来才
  /// 变大"(实测复现)。
  static List<InlineNode> _applyOnlyEmoji(List<InlineNode> out) {
    final large = <int>{}; // 需要放大的 EmojiRun 在 out 里的下标

    void judgeLine(int start, int endExclusive) {
      final indices = <int>[];
      for (var i = start; i < endExclusive; i++) {
        final n = out[i];
        if (n is EmojiRun) {
          indices.add(i);
          continue;
        }
        // 显形虚拟定界符与隐藏定界符不算内容—— 否则光标进入
        // 覆盖纯 emoji 行的 mark 时,大表情会因定界符出现而突然缩小。
        // 必须先于 TextRun 判(均为 TextRun 子类)。
        if (n is EditingDelimiterRun || n is HiddenSyntaxRun) continue;
        // 纯空白不算内容;其余任何节点都让本行不再是"只有表情"
        if (n is TextRun && n.text.trim().isEmpty) continue;
        return;
      }
      if (indices.isNotEmpty && indices.length <= _maxOnlyEmoji) {
        large.addAll(indices);
      }
    }

    var lineStart = 0;
    for (var i = 0; i < out.length; i++) {
      if (out[i] is LineBreakRun) {
        judgeLine(lineStart, i);
        lineStart = i + 1;
      }
    }
    judgeLine(lineStart, out.length);

    var changed = false;
    final result = [
      for (var i = 0; i < out.length; i++)
        if (out[i] case final EmojiRun n
            when n.isOnlyEmoji != large.contains(i))
          () {
            changed = true;
            return EmojiRun(
              name: n.name,
              url: n.url,
              isOnlyEmoji: large.contains(i),
            );
          }()
        else
          out[i],
    ];
    return changed ? result : out;
  }

  /// 本段是否含「大表情行」。
  ///
  /// 给渲染侧用:大表情是 32dp + 上下 0.5em 外边距,远超裸行高,段落的
  /// forceStrutHeight 双向钳制会把它压回去(真机症状:补全插入的 emoji
  /// 不放大)。渲染侧据此放开钳制,同图片原子的处理。
  ///
  /// 判据不重写第二份 —— 直接看编辑渲染出口([toInlines] →
  /// [_applyOnlyEmoji])的产物,与实际渲染**构造上同源**,不会漂移。
  /// 实例不可变,late final 缓存首算结果；无 EmojiRun 原子时直接短路返回 false。
  late final bool hasOnlyEmojiLine =
      atoms.values.any((a) => a is EmojiRun) &&
      toInlines(forEditing: true).any((n) => n is EmojiRun && n.isOnlyEmoji);

  /// 超过这个数量就不再算大表情(对齐 Discourse)。
  static const int _maxOnlyEmoji = 3;

  static InlineNode _wrapAtom(
    InlineNode atom,
    Set<MarkKind> kinds,
    String? href, {
    required bool forEditing,
    bool? isAutoLink,
  }) {
    if (forEditing) return atom; // 编辑态原子裸渲染(遮罩/链接壳都不加)
    InlineNode node = atom;
    if (kinds.contains(MarkKind.link)) {
      node = LinkRun(href: href ?? '', children: [node],
          editorLinkSource: (isAutoLink: isAutoLink));
    }
    if (kinds.contains(MarkKind.spoilerInline)) {
      node = SpoilerRun(children: [node]);
    }
    return node;
  }

  static InlineNode _wrapPiece(
    String piece,
    Set<MarkKind> kinds,
    String? href, {
    required bool forEditing,
    Color? editingLinkColor,
    bool? isAutoLink,
    String? fgHex,
    String? bgHex,
    String? sizePct,
    String? strongSyntax,
    String? emSyntax,
    String? underlineSyntax,
    String? strikeSyntax,
  }) {
    InlineNode node;
    if (kinds.contains(MarkKind.inlineCode)) {
      node = InlineCodeRun(piece);
    } else {
      node = TextRun(piece);
      if (kinds.contains(MarkKind.lineThrough)) {
        node = StyledRun(kind: InlineStyleKind.lineThrough, children: [node], editorSyntax: strikeSyntax);
      }
      if (kinds.contains(MarkKind.underline) ||
          (forEditing && kinds.contains(MarkKind.link))) {
        // 编辑态 link 借下划线样式(真 LinkRun 的 recognizer 会抢手势)
        node = StyledRun(kind: InlineStyleKind.underline, children: [node], editorSyntax: underlineSyntax);
      }
      for (final k in const [
        MarkKind.smallStyle,
        MarkKind.bigStyle,
        MarkKind.markStyle,
        MarkKind.superscript,
        MarkKind.subscript,
        MarkKind.monospaceStyle,
      ]) {
        if (kinds.contains(k)) {
          node = StyledRun(kind: _styleKindFor(k)!, children: [node]);
        }
      }
      if (kinds.contains(MarkKind.em)) {
        node = EmRun(children: [node], editorSyntax: emSyntax);
      }
      if (kinds.contains(MarkKind.strong)) {
        node = StrongRun(children: [node], editorSyntax: strongSyntax);
      }
    }
    if (forEditing) {
      // 编辑态视觉替代:link 字色经 ColoredRun(纯 TextSpan,投影透明,
      // 选区/光标/IME 全不受扰)。spoiler 的底纹+虚线框由
      // EditableParagraph._SpoilerDecorPainter 按 mark 区间自绘
      // (这里不加底纹 —— painter 的圆角框视觉更完整)。
      if (kinds.contains(MarkKind.link)) {
        node = ColoredRun(
          color: editingLinkColor ?? const Color(0xFF1F7AED),
          children: [node],
        );
      }
      node = _applyColorMarks(node, kinds, fgHex, bgHex);
      if (kinds.contains(MarkKind.size)) {
        node = _applySizeMark(node, sizePct, forEditing: forEditing);
      }
      return node;
    }
    node = _applyColorMarks(node, kinds, fgHex, bgHex);
    if (kinds.contains(MarkKind.size)) {
      node = _applySizeMark(node, sizePct, forEditing: forEditing);
    }
    // link/spoiler 包最外(阅读端 <a>/<span class=spoiler> 里嵌样式的形态)
    if (kinds.contains(MarkKind.link)) {
      node = LinkRun(href: href ?? '', children: [node],
          editorLinkSource: (isAutoLink: isAutoLink));
    }
    if (kinds.contains(MarkKind.spoilerInline)) {
      node = SpoilerRun(children: [node]);
    }
    return node;
  }

  /// 字号极小(< [hiddenSizeThreshold])时编辑态视为"隐藏标记":夹到
  /// 一个仍可读的小尺寸(而不是变全透明/宽度塌陷),配合
  /// [EditableParagraph] 的 badge 描边框,让用户看得出"这段有隐藏内容"
  /// 且能点进去编辑,不是无提示地变成一段视觉正常的文字。
  static const double hiddenSizeThreshold = 0.15;

  /// 隐藏标记态的编辑态可读尺寸(小于正常字号但不到不可读程度)。
  static const double hiddenSizeEditingScale = 0.6;

  /// 字号 mark → SizedRun。
  ///
  /// **编辑态夹下限**:`[size=0]`(或极小值)真按原值画在编辑器里就是
  /// 隐形/挤成一条缝的,根本没法编辑。夹到 [hiddenSizeEditingScale] 而
  /// 非直接钳成 1 倍 —— 视觉上明显偏小,加上 badge 描边框,一眼能看出
  /// 这是"隐藏内容"而不是普通文字。非隐藏范围(≥ 阈值)的缩放不夹 ——
  /// **判定是严格小于**:`[size=15]` 恰为 0.15 倍,是用户合法设置的
  /// 15% 字号,不是隐藏内容,不能误伤。
  /// 用户设的正常倍数(哪怕 <1)照原样画。
  /// 阅读端([forEditing] = false)不夹,原样对齐网页端。
  /// 注意夹的只是**渲染**;raw 由 mark 的 attr(原文)决定,发出去仍是原值。
  static InlineNode _applySizeMark(
    InlineNode node,
    String? pct, {
    required bool forEditing,
  }) {
    final scale = parsePct(pct);
    if (scale == null) return node;
    final effective =
        forEditing && scale < hiddenSizeThreshold ? hiddenSizeEditingScale : scale;
    return SizedRun(scale: effective, pctRaw: pct, children: [node]);
  }

  /// 颜色 mark → ColoredRun(前景/背景可同时存在,合成一个节点)。
  ///
  /// attr 是 CSS 原文(`red`/`#F00`…)—— 渲染取色走 parser 的完整 CSS
  /// 色解析;解析失败时不上色(渲染降级),但原文仍带在 Run 上,
  /// 序列化写回不丢。
  static InlineNode _applyColorMarks(
    InlineNode node,
    Set<MarkKind> kinds,
    String? fgHex,
    String? bgHex,
  ) {
    final fgRaw = kinds.contains(MarkKind.textColor) ? fgHex : null;
    final bgRaw = kinds.contains(MarkKind.bgColor) ? bgHex : null;
    if (fgRaw == null && bgRaw == null) return node;
    return ColoredRun(
      color: ParagraphParser.parseCssColor(fgRaw),
      background: ParagraphParser.parseCssColor(bgRaw),
      colorRaw: fgRaw,
      backgroundRaw: bgRaw,
      children: [node],
    );
  }

  // -----------------------------------------------------------------
  // 编辑原语(全部返回新实例;atoms 表随区间同步平移)
  // -----------------------------------------------------------------

  /// 末端打字是否延伸该 mark(主流编辑器 inclusive marks 语义:粗体/颜色/字号/行内代码
  /// 末尾继续打字 = 继续格式;link 除外,链接尾打字不延伸)。
  ///
  /// 注意:在 [insert] 中 `m.end == offset` 延伸时，后续 `other.start >= offset`
  /// 的区间会同步右移 `+ len`，不会与不同 attr 的后续同 kind 区间重叠。
  /// 闭定界符收尾的「续打回正文」由 input_rules 通过 pending marks 显式控制。
  static bool isInclusiveMark(MarkSpan m) => m.kind != MarkKind.link;

  /// 在 [offset] 处插入 [inserted]。样式区间调整规则:
  /// - 区间完全在插入点前/后:不变/整体右移;
  /// - 插入点在区间内部(start < offset < end):区间拉长(延续样式);
  /// - 插入点恰在区间边界:由 [extendMarksAtEnd]/[extendAttrMarksAtEnd]/[extendMarksAtStart] 控制。
  ///
  /// 注意:[inserted] 未经 [sanitizeText] —— 调用方(EditorState/
  /// insertAtom)负责;insertAtom 恰要插入哨兵本体,不能在这里一刀切剥。
  EditableTextContent insert(
    int offset,
    String inserted, {
    bool extendMarksAtEnd = false,
    bool extendAttrMarksAtEnd = true,
    bool extendMarksAtStart = false,
  }) {
    assert(offset >= 0 && offset <= text.length);
    if (inserted.isEmpty) return this;
    final len = inserted.length;
    final newText = text.replaceRange(offset, offset, inserted);
    final newMarks = <MarkSpan>[];
    for (final m in marks) {
      final MarkSpan span;
      if (m.end <= offset) {
        // 打字路径([extendMarksAtEnd]):恰在 mark 末端插入时,inclusive
        // kind 延伸覆盖插入段 —— 与 marksAt(工具栏活跃态探测 offset-1)
        // 口径一致,也让显形态"最后一个字符后打字仍在格式内"成立。
        if (extendMarksAtEnd &&
            m.end == offset &&
            isInclusiveMark(m) &&
            (extendAttrMarksAtEnd || !m.kind.requiresAttr)) {
          span = m.copyWith(end: m.end + len);
        } else {
          span = m;
        }
      } else if (m.start >= offset) {
        // 开端二态内侧打字路径([extendMarksAtStart]):恰在 mark 开端
        // 插入时,inclusive kind 前扩覆盖插入段(start 不右移,end 随
        // 内容右移)—— ir 开端内侧停位「`**` 后打字进格式」的落点。
        // 默认(外侧)整体右移 = 插在 mark 前。
        if (extendMarksAtStart && m.start == offset && isInclusiveMark(m)) {
          span = m.copyWith(end: m.end + len);
        } else {
          span = m.copyWith(start: m.start + len, end: m.end + len);
        }
      } else {
        span = m.copyWith(end: m.end + len);
      }
      final synced = _syncSelfLinkedAttr(m, span, newText);
      if (synced != null) newMarks.add(synced);
    }
    return EditableTextContent(
      text: newText,
      marks: newMarks,
      atoms: {
        for (final e in atoms.entries)
          (e.key >= offset ? e.key + len : e.key): e.value,
      },
      softBreaks: {
        for (final o in softBreaks) o >= offset ? o + len : o,
      },
    );
  }

  static final _explicitLinkSchemePattern = RegExp(
    r'^(?:[a-zA-Z][a-zA-Z0-9+.-]*://|mailto:)',
    caseSensitive: false,
  );
  static final _schemeUrlPattern = RegExp(
    r'^[a-zA-Z][a-zA-Z0-9+.-]*://[^\s/][^\s]*$',
  );
  static final _emailAutoLinkPattern = RegExp(
    r'^(?:mailto:)?[^\s@]+@[^\s@]+\.[^\s@]+$',
    caseSensitive: false,
  );
  static final _bareDomainAutoLinkPattern = RegExp(
    r'^[^\s./:@?#]+(?:\.[^\s./:@?#]+)+(?::\d+)?(?:[/?#][^\s]*)?$',
  );

  /// 校验编辑后的裸自动链接文本是否仍为合法 URL 或邮箱形态。
  static bool _isValidBareAutoLinkText(String slice) {
    if (slice.isEmpty ||
        slice.contains(kAtomChar) ||
        RegExp(r'\s').hasMatch(slice)) {
      return false;
    }
    return _schemeUrlPattern.hasMatch(slice) ||
        _emailAutoLinkPattern.hasMatch(slice) ||
        _bareDomainAutoLinkPattern.hasMatch(slice);
  }

  /// 「文本即链接」的 link mark:改文字时把 href 一起改掉；若编辑后的文本
  /// 不再是合法的 URL/邮箱形态（如插入空格或改为普通词），返回 `null`
  /// 由调用方移除该链接（自动褪链）。
  ///
  /// 裸链接(粘贴进来的 URL)的锚文本**就是** href。只改文字不改 attr,
  /// 切到源码就是 `[改过的文字](原地址)` —— 显示一个地址、跳另一个
  /// (真机复现:在编辑器里删掉链接文字末尾的 `?u=xxx`,href 纹丝不动)。
  /// 判据取**编辑前**是否相等:本来就是自定义文案的链接不受影响。
  MarkSpan? _syncSelfLinkedAttr(MarkSpan old, MarkSpan next, String newText) {
    if (old.kind != MarkKind.link || old.isAutoLink == false) return next;
    final os = old.start.clamp(0, text.length);
    final oe = old.end.clamp(os, text.length);
    if (old.attr == null ||
        !isBareLinkText(text.substring(os, oe), old.attr!,
            allowDecoded: old.isAutoLink == true)) {
      return next; // 自定义文案不动，显示解码后的裸 URL 仍同步目标。
    }
    final ns = next.start.clamp(0, newText.length);
    final ne = next.end.clamp(ns, newText.length);
    final slice = newText.substring(ns, ne);
    final previous = text.substring(os, oe);
    if (slice.isEmpty) return null;
    // 段落别处输入或格式物化只会平移区间，不能改写未编辑的目标。
    if (slice == previous) return next;
    if (!_isValidBareAutoLinkText(slice)) return null;
    var target = encodeLinkTarget(slice);
    if (!_explicitLinkSchemePattern.hasMatch(slice)) {
      for (final scheme in const ['http://', 'mailto:']) {
        if (old.attr!.startsWith(scheme) && !previous.startsWith(scheme)) {
          target = '$scheme$target';
          break;
        }
      }
    }
    return MarkSpan(
      start: next.start,
      end: next.end,
      kind: next.kind,
      attr: target,
      isAutoLink: next.isAutoLink,
    );
  }

  /// 在 [offset] 处插入一个原子(哨兵 + 身份)。
  EditableTextContent insertAtom(int offset, InlineNode atom) {
    assert(offset >= 0 && offset <= text.length);
    final withChar = insert(offset, kAtomChar);
    return EditableTextContent(
      text: withChar.text,
      softBreaks: withChar.softBreaks,
      marks: withChar.marks,
      atoms: {...withChar.atoms, offset: atom},
    );
  }

  /// 原位替换 [offset] 处的原子身份，保留文本、全部外层 marks 与 softBreaks。
  EditableTextContent replaceAtom(int offset, InlineNode newAtom) {
    assert(
      offset >= 0 && offset < text.length && atoms.containsKey(offset),
      'replaceAtom 必须指向已存在的原子位置',
    );
    return EditableTextContent(
      text: text,
      marks: marks,
      atoms: {...atoms, offset: newAtom},
      softBreaks: softBreaks,
    );
  }

  /// 删除 `[start, end)` 区间(区间内的原子随之消失)。
  EditableTextContent delete(int start, int end) {
    assert(start >= 0 && end <= text.length && start <= end);
    if (start == end) return this;
    final len = end - start;
    final newText = text.replaceRange(start, end, '');
    final newMarks = <MarkSpan>[];
    for (final m in marks) {
      // 区间平移/收缩:与删除区间求差。
      final ns = m.start <= start
          ? m.start
          : (m.start >= end ? m.start - len : start);
      final ne = m.end <= start ? m.end : (m.end >= end ? m.end - len : start);
      final span = m.copyWith(start: ns, end: ne);
      if (!span.isEmpty) {
        final synced = _syncSelfLinkedAttr(m, span, newText);
        if (synced != null) newMarks.add(synced);
      }
    }
    return EditableTextContent(
      text: newText,
      marks: newMarks,
      atoms: {
        for (final e in atoms.entries)
          if (e.key < start)
            e.key: e.value
          else if (e.key >= end)
            e.key - len: e.value,
      },
      softBreaks: {
        for (final o in softBreaks)
          if (o < start) o else if (o >= end) o - len,
      },
    );
  }

  /// 取 `[start, end)` 子区间(复制/选区片段提取)。
  /// marks/atoms 随区间裁剪平移(delete 组合,先尾后头保偏移正确)。
  EditableTextContent slice(int start, int end) {
    assert(start >= 0 && end <= text.length && start <= end);
    return delete(end, text.length).delete(0, start);
  }

  EditableTextContent _withMarks(List<MarkSpan> updated) => EditableTextContent(
        text: text,
        marks: updated,
        atoms: atoms,
        softBreaks: softBreaks,
      );

  /// 替换 `[start, end)` 为 [replacement](IME composing 更新的主路径)。
  ///
  /// **覆盖整个被替换区间的 mark 延续到替换文本**(主流编辑器语义:
  /// 全选一段粗体后打字仍是粗体)。没有这条,「插入剧透 → 占位文字被
  /// 整选 → 直接打字」会因 delete+insert 在区间边界不延续样式而把
  /// spoiler mark 丢掉,打出来的是普通文字。用原始 span(含 attr)
  /// 重建而非只记 kind,链接 href/颜色值不丢。
  EditableTextContent replace(
    int start,
    int end,
    String replacement, {
    bool extendMarksAtEnd = false,
    bool extendAttrMarksAtEnd = true,
    bool extendMarksAtStart = false,
  }) {
    if (start == end) {
      // 纯插入(IME 打字主形态):透传末端/开端延伸语义
      return insert(
        start,
        replacement,
        extendMarksAtEnd: extendMarksAtEnd,
        extendAttrMarksAtEnd: extendAttrMarksAtEnd,
        extendMarksAtStart: extendMarksAtStart,
      );
    }
    final carried = (start < end && replacement.isNotEmpty)
        ? [
            for (final m in marks)
              if (m.start <= start && m.end >= end) m,
          ]
        : const <MarkSpan>[];
    // 单个按键和外层组合键可能同时覆盖选区。先取出，替换后按原边界
    // 分别恢复，避免 applyMark 合并嵌套范围或拆开改了首尾的键名。
    final separate = carried.where((m) => !m.kind.mergesAdjacent);
    final base = separate.isEmpty
        ? this
        : _withMarks([for (final m in marks) if (!separate.contains(m)) m]);
    var out = base.delete(start, end).insert(start, replacement);
    for (final m in carried) {
      if (!m.kind.mergesAdjacent) continue;
      // 「文本即链接」的裸链接整段重建:delete+insert 各自按**自己当时
      // 覆盖的切片**联动 attr,拼不回一个整体 —— 若 carried 段再按旧
      // attr 罩回去,一个视觉链接会碎成两三段不同 href 的 mark。改为
      // 罩**编辑后完整区间**,attr 取该区间新文本(applyMark 覆盖式,
      // 顺带把 flank 上各自联动出的局部 attr 统一掉)。
      if (isBareLink(m)) {
        final newEnd = m.end - (end - start) + replacement.length;
        final updated = _syncSelfLinkedAttr(
            m, m.copyWith(end: newEnd), out.text);
        if (updated == null) {
          out = out.removeMark(m.start, newEnd, m.kind);
        } else {
          out = out.applyMark(m.start, newEnd, m.kind,
              attr: updated.attr, isAutoLink: m.isAutoLink);
        }
        continue;
      }
      out = out.applyMark(start, start + replacement.length, m.kind,
          attr: m.attr, isAutoLink: m.isAutoLink);
    }
    if (separate.isEmpty) return out;
    final delta = replacement.length - (end - start);
    return out._withMarks([
      ...out.marks,
      for (final m in separate) m.copyWith(end: m.end + delta),
    ]);
  }

  /// 在 [offset] 处切成两半(回车分段)。
  (EditableTextContent before, EditableTextContent after) split(int offset) {
    assert(offset >= 0 && offset <= text.length);
    final before = delete(offset, text.length);
    final after = delete(0, offset);
    return (before, after);
  }

  /// 与 [other] 拼接(段首退格合并)。
  EditableTextContent concat(EditableTextContent other) {
    final base = text.length;
    return EditableTextContent(
      text: text + other.text,
      softBreaks: {
        ...softBreaks,
        for (final offset in other.softBreaks) offset + base,
      },
      marks: [
        ...marks,
        for (final m in other.marks)
          m.copyWith(start: m.start + base, end: m.end + base),
      ],
      atoms: {
        ...atoms,
        for (final e in other.atoms.entries) e.key + base: e.value,
      },
    );
  }

  // -----------------------------------------------------------------
  // mark 区间代数(格式命令用)
  // -----------------------------------------------------------------

  /// `[start, end)` 是否被 [kind] 完全覆盖(toggle 语义判定)。
  ///
  /// 覆盖判定容许多个同 kind 区间**无缝拼接**;区间之间有任何未覆盖
  /// 字符即 false。原子字符也计入(选中含 emoji 的一段"全是粗体"时,
  /// emoji 位置上的 mark 虽不影响渲染,但参与覆盖判定 —— 保证 toggle
  /// 幂等:两次 toggle 回到原状)。
  bool isRangeFullyMarked(int start, int end, MarkKind kind) {
    assert(start >= 0 && end <= text.length && start <= end);
    if (start == end) return false;
    var cursor = start;
    // marks 按 start 升序;同 kind 区间不重叠
    for (final m in marks) {
      if (m.kind != kind) continue;
      if (m.end <= cursor) continue;
      if (m.start > cursor) return false; // 缝隙
      cursor = m.end;
      if (cursor >= end) return true;
    }
    return cursor >= end;
  }

  /// 对 `[start, end)` 应用 [kind](幂等;与既有区间合并归一)。
  ///
  /// [attr]:link 的 href。合并只发生在**同 kind 同 attr** 之间 ——
  /// 相邻两个不同 href 的链接不吞并。施加带 attr 的 mark 前先移除
  /// 区间上同 kind 异 attr 的旧区间(改链接 = 覆盖旧链接)。
  EditableTextContent applyMark(int start, int end, MarkKind kind,
      {String? attr, bool? isAutoLink}) {
    assert(start >= 0 && end <= text.length && start <= end);
    if (start == end) return this;
    // 先清区间上同 kind 异 attr 的部分(removeMark 全清后重加同 attr 的)
    var base = this;
    if (kind == MarkKind.link || kind == MarkKind.textColor ||
        kind == MarkKind.bgColor) {
      base = base.removeMark(start, end, kind);
    }
    final same = <MarkSpan>[];
    final others = <MarkSpan>[];
    for (final m in base.marks) {
      (m.kind == kind && m.attr == attr && m.isAutoLink == isAutoLink
          ? same : others).add(m);
    }
    // 与 [start,end) 相交/相邻的同 kind 同 attr 区间合并成一条
    var ns = start;
    var ne = end;
    final keep = <MarkSpan>[];
    for (final m in same) {
      if (m.end < ns || m.start > ne ||
          (!kind.mergesAdjacent && (m.end == ns || m.start == ne))) {
        keep.add(m);
      } else {
        if (m.start < ns) ns = m.start;
        if (m.end > ne) ne = m.end;
      }
    }
    return EditableTextContent(
      text: text,
      marks: [
        ...others,
        ...keep,
        MarkSpan(start: ns, end: ne, kind: kind, attr: attr,
            isAutoLink: isAutoLink),
      ],
      atoms: atoms,
      softBreaks: softBreaks,
    );
  }

  /// 从 `[start, end)` 移除 [kind](区间切分)。
  EditableTextContent removeMark(int start, int end, MarkKind kind) {
    assert(start >= 0 && end <= text.length && start <= end);
    if (start == end) return this;
    final newMarks = <MarkSpan>[];
    for (final m in marks) {
      if (m.kind != kind || m.end <= start || m.start >= end) {
        newMarks.add(m);
        continue;
      }
      // 相交:留两侧残段;若移除的是裸自动链接，重算残段 href（不合法则自动褪链）。
      if (m.start < start) {
        final left = m.copyWith(end: start);
        final synced = kind == MarkKind.link
            ? _syncSelfLinkedAttr(m, left, text)
            : left;
        if (synced != null) newMarks.add(synced);
      }
      if (m.end > end) {
        final right = m.copyWith(start: end);
        final synced = kind == MarkKind.link
            ? _syncSelfLinkedAttr(m, right, text)
            : right;
        if (synced != null) newMarks.add(synced);
      }
    }
    return EditableTextContent(text: text, marks: newMarks, atoms: atoms,
        softBreaks: softBreaks);
  }

  /// toggle:全覆盖 → 移除;否则 → 补齐(主流编辑器语义)。
  EditableTextContent toggleMarkInRange(int start, int end, MarkKind kind) =>
      isRangeFullyMarked(start, end, kind)
          ? removeMark(start, end, kind)
          : applyMark(start, end, kind);

  /// 对 `[start, end)` 精确设置 marks 集合(pending style 应用:
  /// 先清区间上全部无属性 kind,再施加 [kinds])。
  ///
  /// **带 attr 的样式不参与**（由 [MarkKindProperties.requiresAttr] 穷尽推导）：
  /// pending 机制不带 attr，`applyMark` 会产 `attr == null` 的脏区间或挖空既有属性区间；
  /// 其内部打字的延续由 [insert] 的区间拉伸天然保证，边界打字不延续。
  EditableTextContent applyExactMarks(int start, int end, Set<MarkKind> kinds) {
    var c = this;
    for (final kind in MarkKind.values) {
      if (kind.requiresAttr) continue;
      c = kinds.contains(kind)
          ? c.applyMark(start, end, kind)
          : c.removeMark(start, end, kind);
    }
    return c;
  }

  /// [offset] 光标处的"当前样式集"(pending 初值/工具栏高亮):
  /// 取光标**前一个字符**上的无属性 marks(行首取后一个);原子字符视为无样式。
  /// 带 attr 的样式不计入(不参与 pending,见 [applyExactMarks])。
  Set<MarkKind> marksAt(int offset) {
    assert(offset >= 0 && offset <= text.length);
    if (text.isEmpty) return const {};
    final probe = offset > 0 ? offset - 1 : 0;
    if (isAtomAt(probe)) return const {};
    return {
      for (final m in marks)
        if (!m.kind.requiresAttr && m.start <= probe && probe < m.end) m.kind,
    };
  }

  /// [offset] 光标处覆盖的 link mark 完整区间(链接工具条定位/原位
  /// 编辑用)。返回 (start, end, href);无 → null。
  /// 探测口径与 [linkHrefAt] 一致:光标"贴着链接尾"也算在内(probe =
  /// offset-1,与官方 getMarkRange 的 inclusive 语义对齐)。
  (int, int, String?)? linkRangeAt(int offset) {
    assert(offset >= 0 && offset <= text.length);
    if (text.isEmpty) return null;
    final probe = offset > 0 ? offset - 1 : 0;
    for (final m in marks) {
      if (m.kind == MarkKind.link && m.start <= probe && probe < m.end) {
        return (m.start, m.end, m.attr);
      }
    }
    return null;
  }

  /// [offset] 光标处覆盖的 link href(工具栏"编辑链接"预填用);无 → null。
  String? linkHrefAt(int offset) {
    assert(offset >= 0 && offset <= text.length);
    if (text.isEmpty) return null;
    final probe = offset > 0 ? offset - 1 : 0;
    for (final m in marks) {
      if (m.kind == MarkKind.link && m.start <= probe && probe < m.end) {
        return m.attr;
      }
    }
    return null;
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is EditableTextContent &&
          runtimeType == other.runtimeType &&
          text == other.text &&
          listEquals(marks, other.marks) &&
          mapEquals(atoms, other.atoms) &&
          setEquals(softBreaks, other.softBreaks);

  @override
  int get hashCode => Object.hash(
        text,
        Object.hashAll(marks),
        Object.hashAll(atoms.entries.map((e) => Object.hash(e.key, e.value))),
        Object.hashAllUnordered(softBreaks),
      );

  @override
  String toString() => 'EditableTextContent(${text.length} chars, '
      '${marks.length} marks, ${atoms.length} atoms)';
}
