import 'document.dart';
import '../../node/node.dart' show PollNode;
import '../model/poll_codec.dart' show serializePollNode;
import 'document_codec.dart';

final _unicodeWordCharRe = RegExp(r'[\p{L}\p{N}_]', unicode: true);
final _unicodePunctRe = RegExp(r'[\p{P}\p{S}]', unicode: true);
final _leadingPunctRe = RegExp(r'^[\p{P}\p{S}]+', unicode: true);
final _trailingPunctRe = RegExp(r'[\p{P}\p{S}]+$', unicode: true);
final _unicodeSpaceRe = RegExp(r'\s', unicode: true);
final _linkifyBoundaryRe = RegExp(r'^[*[\]]');

const _flankingSensitiveMarks = {'em', 'strong', 'strikethrough'};
const _inlineContainerTypes = {'paragraph', 'heading', 'table_cell', 'html_inline'};

/// 提取自 PM MarkdownSerializerState 的延迟闭块及 mark 核心。
/// 只接受生产 schema，脚注显示编号与 Markdown 标签独立。
/// 不修剪输出：扩展显式写入的尾换行属于序列化协议。
String serializeSemantic(SemanticNode doc, {bool strictFootnotes = false}) {
  final normalized = doc.type == 'doc' ? _expelBoundaryPunctuation(doc) : doc;
  final state = _SemanticSerializerState();
  // 只有单次引用的单段行内脚注可以就地回写。命名、共享和多段定义保留引用关系。
  final sections = normalized.content.where((n) => n.type == 'footnote_block');
  if (sections.isNotEmpty) {
    final refs = <int, int>{};
    void count(SemanticNode node) {
      if (node.type == 'footnote_ref') {
        refs.update(node.attrs['id'] as int, (n) => n + 1, ifAbsent: () => 1);
      }
      for (final child in node.content) {
        count(child);
      }
    }
    count(normalized);
    for (final entry in sections.expand((n) => n.content)) {
      final id = entry.attrs['id'] as int;
      if (entry.attrs['label'] != null || refs[id] != 1 ||
          entry.content.length != 1 || entry.content.single.type != 'paragraph') {
        continue;
      }
      final body = _SemanticSerializerState()..renderInline(entry.content.single, false);
      if (body.out.isNotEmpty && !body.out.contains('\n')) {
        state.inlineFootnotes[id] = body.out;
      }
    }
  }
  state.renderContent(normalized);
  return state.out;
}

bool _isFlankingMarkdownMark(SemanticMark m) =>
    _flankingSensitiveMarks.contains(m.type) &&
    m.attrs['syntax'] == null &&
    m.attrs['htmlTag'] == null;

bool _isWordRune(String? ch) =>
    ch != null &&
    ch.isNotEmpty &&
    !_unicodePunctRe.hasMatch(ch) &&
    !_unicodeSpaceRe.hasMatch(ch);

String? _firstRuneStr(String? s) =>
    s == null || s.isEmpty ? null : String.fromCharCode(s.runes.first);

String? _lastRuneStr(String? s) =>
    s == null || s.isEmpty ? null : String.fromCharCode(s.runes.last);

Map<String, dynamic> _stripLiteralSource(Map<String, dynamic> attrs) {
  if (!attrs.containsKey('literalSource')) return attrs;
  return {
    for (final e in attrs.entries)
      if (e.key != 'literalSource') e.key: e.value,
  };
}

/// 对齐 Discourse `expel-boundary-punctuation.ts`：
/// 整篇导出前将仅依赖 `*`/`**`/`~~` 边界规则的标点（如中文 `**注意！**后续`）
/// 推出 mark 外，避免重解析退化为字面星号。
SemanticNode _expelBoundaryPunctuation(SemanticNode node) {
  if (node.content.isEmpty) return node;
  if (_inlineContainerTypes.contains(node.type)) {
    final children = [
      for (final child in node.content)
        child.type == 'html_inline' ? _expelBoundaryPunctuation(child) : child,
    ];
    final out = <SemanticNode>[];
    var changed = false;
    for (var i = 0; i < children.length; i++) {
      final child = children[i];
      if (!identical(child, node.content[i])) changed = true;
      if (child.type != 'text' ||
          child.text == null ||
          child.text!.isEmpty ||
          child.marks.any((m) => m.type == 'code') ||
          !child.marks.any(_isFlankingMarkdownMark)) {
        out.add(child);
        continue;
      }
      final text = child.text!;
      final prev = i > 0 ? children[i - 1] : null;
      final next = i + 1 < children.length ? children[i + 1] : null;
      final prevIsWord =
          prev?.type == 'text' && _isWordRune(_lastRuneStr(prev!.text));
      final nextIsWord =
          next?.type == 'text' && _isWordRune(_firstRuneStr(next!.text));
      final leading =
          prevIsWord ? _leadingPunctRe.firstMatch(text)?.group(0) : null;
      final trailing =
          nextIsWord ? _trailingPunctRe.firstMatch(text)?.group(0) : null;
      if (leading == null && trailing == null) {
        out.add(child);
        continue;
      }
      final stripLeading = <String>{};
      final stripTrailing = <String>{};
      for (final m in child.marks.where(_isFlankingMarkdownMark)) {
        if (leading != null &&
            (prev == null ||
                !prev.marks.any(
                  (pm) => pm.type == m.type && _isFlankingMarkdownMark(pm),
                ))) {
          stripLeading.add(m.type);
        }
        if (trailing != null &&
            (next == null ||
                !next.marks.any(
                  (nm) => nm.type == m.type && _isFlankingMarkdownMark(nm),
                ))) {
          stripTrailing.add(m.type);
        }
      }
      if (stripLeading.isEmpty && stripTrailing.isEmpty) {
        out.add(child);
        continue;
      }
      changed = true;
      final leadEnd = stripLeading.isNotEmpty ? leading!.length : 0;
      final trailStart = stripTrailing.isNotEmpty
          ? text.length - trailing!.length
          : text.length;
      final cuts = <int>{0, leadEnd, trailStart, text.length}.toList()..sort();
      final cleanAttrs = _stripLiteralSource(child.attrs);
      for (var c = 0; c < cuts.length - 1; c++) {
        final s = cuts[c];
        final e = cuts[c + 1];
        if (s >= e) continue;
        final segMarks = [
          for (final m in child.marks)
            if (!(s < leadEnd && stripLeading.contains(m.type)) &&
                !(e > trailStart && stripTrailing.contains(m.type)))
              m,
        ];
        out.add(
          SemanticNode(
            'text',
            text: text.substring(s, e),
            attrs: cleanAttrs,
            marks: segMarks,
          ),
        );
      }
    }
    return changed ? node.copy(content: out) : node;
  }
  if ({'summary', 'code_block', 'html_block', 'math_block'}.contains(node.type)) {
    return node;
  }
  List<SemanticNode>? nextChildren;
  for (var i = 0; i < node.content.length; i++) {
    final original = node.content[i];
    final updated = _expelBoundaryPunctuation(original);
    if (!identical(updated, original)) {
      nextChildren ??= node.content.sublist(0, i);
    }
    if (nextChildren != null) nextChildren.add(updated);
  }
  return nextChildren == null ? node : node.copy(content: nextChildren);
}

// 所有已知字段先经 SemanticSchema 验证，不模拟 JS coercion。
bool _present(Object? value) =>
    value != null && value != '' && value != false && value != 0;
String _scalar(Object? value) {
  if (value is String || value is num || value is bool) return '$value';
  throw const SemanticCodecUnsupported('序列化属性不是标量');
}

String _repeat(String value, Object? count) => value * (count as int);
Iterable<MapEntry<String, Object?>> _htmlEntries(Object? attrs) =>
    attrs == null ? const [] : (attrs as Map<String, dynamic>).entries;

String _htmlValue(Object? value) {
  // 官方调用 v.replace，不对非字符串宽容地 String(v)。
  if (value is! String) {
    throw SemanticCodecUnsupported('HTML 属性值必须为字符串');
  }
  return value
      .replaceAll('&', '&amp;')
      .replaceAll('"', '&quot;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;');
}

bool _eq(SemanticMark a, SemanticMark b) => sameSemanticMarks([a], [b]);
bool _contains(List<SemanticMark> set, SemanticMark mark) =>
    set.any((m) => _eq(m, mark));

/// 对应 to_markdown.ts 的延迟闭块、行前缀和可交换 mark 状态机。
class _SemanticSerializerState {
  final inlineFootnotes = <int, String>{};
  String delim = '', out = '';
  SemanticNode? closed;
  bool? inAutolink;
  Object? linkMarkup;
  int? linkifyEnd;
  int? _atomEnd;
  String? _lastListMarker;
  bool atBlockStart = false;
  bool inTightList = false;
  bool inTable = false;
  bool inExplicitLink = false;
  bool escapeDollar = false;
  bool _justOpenedMark = false;
  String _pendingInlineTrailing = '';

  bool get atBlank => out.isEmpty || out.endsWith('\n');

  void ensureNewLine() {
    if (!atBlank) out += '\n';
  }

  void flushClose([int size = 2]) {
    if (closed == null) return;
    if (!atBlank) out += '\n';
    final min = delim.replaceFirst(RegExp(r'\s+$'), '');
    for (var i = 1; i < size; i++) {
      out += '$min\n';
    }
    closed = null;
  }

  void write([String content = '']) {
    flushClose();
    if (delim.isNotEmpty && atBlank) out += delim;
    out += content;
  }

  void closeBlock(SemanticNode node) {
    closed = node;
    if (node.type != 'bullet_list' && node.type != 'ordered_list') {
      _lastListMarker = null;
    }
  }

  void wrapBlock(
    String extra,
    String? first,
    SemanticNode node,
    void Function() f,
  ) {
    final old = delim;
    write(first ?? extra);
    delim += extra;
    f();
    delim = old;
    closeBlock(node);
  }

  void _writeInlineAtom(
    String source, {
    bool joined = false,
    bool separateFollowingText = true,
  }) {
    flushClose();
    // 即使以 / 等标点结尾，裸链接也可能吞掉后面新插入的节点。
    if (!joined &&
        out.isNotEmpty &&
        (out.length == linkifyEnd || !isInlineBoundaryRune(out.runes.last))) {
      write(' ');
    }
    write(source);
    _atomEnd = separateFollowingText ? out.length : null;
  }

  String _prevCharAt(String s, int index) {
    final code = s.codeUnitAt(index - 1);
    if (code >= 0xDC00 && code <= 0xDFFF && index >= 2) {
      final lead = s.codeUnitAt(index - 2);
      if (lead >= 0xD800 && lead <= 0xDBFF) {
        return s.substring(index - 2, index);
      }
    }
    return s[index - 1];
  }

  String _nextCharAt(String s, int index) {
    final code = s.codeUnitAt(index);
    if (code >= 0xD800 && code <= 0xDBFF && index + 1 < s.length) {
      final trail = s.codeUnitAt(index + 1);
      if (trail >= 0xDC00 && trail <= 0xDFFF) {
        return s.substring(index, index + 2);
      }
    }
    return s[index];
  }

  String esc(String str, [bool start = false]) {
    final original = str;
    // 普通正文不转义 `]`：行内括号语法均由 `[` 开启，转义 `]` 会与行首 `\[` 组成
    // `\[...\]` 触发 discourse-math 块级公式；仅在显式链接内部额外转义 `]`。
    final pattern = switch ((inExplicitLink, escapeDollar)) {
      (true, true) => RegExp(r'[`*\\~\[_<\]$]'),
      (true, false) => RegExp(r'[`*\\~\[_<\]]'),
      (false, true) => RegExp(r'[`*\\~\[_<\$]'),
      (false, false) => RegExp(r'[`*\\~\[_<]'),
    };
    str = str.replaceAllMapped(pattern, (m) {
      if (m[0] == '_' && m.start > 0 && m.end < original.length) {
        final prev = _prevCharAt(original, m.start);
        final next = _nextCharAt(original, m.end);
        if (_unicodeWordCharRe.hasMatch(prev) &&
            _unicodeWordCharRe.hasMatch(next)) {
          return '_';
        }
      }
      return '\\${m[0]}';
    });
    if (start) {
      str = str
          .replaceFirstMapped(
            RegExp(r'^(\s*)(\+ |[\-*>])'),
            (m) => '${m[1]}\\${m[2]}',
          )
          .replaceFirstMapped(
            RegExp(r'^(\s*)(#{1,6})(\s|$)'),
            (m) => '${m[1]}\\${m[2]}${m[3]}',
          )
          .replaceFirstMapped(
            RegExp(r'^(\s*\d+)([.)])(\s|$)'),
            (m) => '${m[1]}\\${m[2]}${m[3]}',
          )
          .replaceFirstMapped(
            RegExp(r'^(\s*)(=+)(\s*)$'),
            (m) => '${m[1]}\\${m[2]}${m[3]}',
          );
    }
    return str;
  }

  void text(String value, [bool escape = true]) {
    final lines = value.split('\n');
    for (var i = 0; i < lines.length; i++) {
      write();
      if (!escape && lines[i].startsWith('[')) {
        final bang = RegExp(r'(\\*)!$').firstMatch(out);
        if (bang != null && bang[1]!.length.isEven) {
          out = '${out.substring(0, out.length - 1)}\\!';
        }
      }
      out += escape ? esc(lines[i], i == 0 ? atBlockStart : true) : lines[i];
      if (i != lines.length - 1) out += '\n';
    }
  }

  void renderContent(SemanticNode parent) {
    for (var i = 0; i < parent.content.length; i++) {
      render(parent.content[i], parent, i);
    }
  }

  int _countParagraphDollars(SemanticNode node) {
    var count = 0;
    void walk(SemanticNode current) {
      if (current.type == 'text') {
        final isCode = current.marks.any((m) => m.type == 'code');
        final isAutoLink = current.marks.any(
          (m) =>
              m.type == 'link' &&
              {'autolink', '<>', 'linkify', 'bare'}.contains(m.attrs['markup']),
        );
        if (!isCode && !isAutoLink && current.text != null) {
          for (var i = 0; i < current.text!.length; i++) {
            if (current.text!.codeUnitAt(i) == 0x24) count++;
          }
        }
        return;
      }
      if (current.type == 'html_inline') {
        for (final child in current.content) {
          walk(child);
        }
      }
    }

    for (final child in node.content) {
      walk(child);
    }
    return count;
  }

  void render(SemanticNode node, SemanticNode parent, int index) {
    final a = node.attrs;
    switch (node.type) {
      case 'math_inline':
        final delimiter = a['mathType'] == 'asciimath' ? '%' : '\$';
        final escaped = _escapeMathDelimiter(a['content'] as String, delimiter);
        _writeInlineAtom('$delimiter$escaped$delimiter');
      case 'check':
        write(
          a['permanent'] == true
              ? '[X]'
              : a['checked'] == true
              ? '[x]'
              : '[ ]',
        );
      case 'footnote_ref':
        final body = inlineFootnotes[a['id']];
        write(
          body == null
              ? '[^${a['label'] ?? (a['id'] as int) + 1}]'
              : '^[$body]',
        );
      case 'footnote_block':
        renderContent(
          node.copy(
            content: [
              for (final note in node.content)
                if (!inlineFootnotes.containsKey(note.attrs['id'])) note,
            ],
          ),
        );
      case 'footnote':
        wrapBlock(
          '    ',
          '[^${a['label'] ?? (a['id'] as int) + 1}]: ',
          node,
          () => renderContent(node),
        );
      case 'poll':
        text(
          serializePollNode(
            PollNode(
              id: 'semantic_poll',
              pollName: a['pollName'] as String? ?? 'poll',
              title: a['title'] as String?,
              rawHtml: a['rawHtml'] as String,
            ),
          ),
          false,
        );
        closeBlock(node);
      case 'callout':
        wrapBlock('> ', null, node, () {
          write(
            '[!${a['typeRaw'] ?? 'note'}]${a['foldable'] == null
                ? ''
                : a['foldable'] == true
                ? '+'
                : '-'}${a['title'] == null ? '' : ' ${a['title']}'}\n',
          );
          if (a['separated'] == true) write('\n');
          renderContent(node);
        });
      case 'hashtag':
        _writeInlineAtom('#${a['ref']}');
      case 'wrap':
        final attributes = a.entries
            .where((e) => e.key.startsWith('data-'))
            .map((e) => ' ${e.key.substring(5)}="${e.value}"')
            .join();
        write('[wrap$attributes]\n');
        renderContent(node);
        write('[/wrap]');
        closeBlock(node);
      case 'toc':
        write('<div data-theme-toc="true">\n\n');
        renderContent(node);
        write('</div>');
        closeBlock(node);
      case 'excerpt':
      case 'spoiler':
        write('[${node.type}]\n');
        renderContent(node);
        if (node.type == 'excerpt') flushClose(1);
        write('[/${node.type}]');
        closeBlock(node);
      case 'image_grid':
        write(
          '[grid${a['data-mode'] == 'carousel' ? ' mode=carousel' : ''}]\n',
        );
        renderContent(node);
        write('[/grid]');
        closeBlock(node);
      case 'math_block':
        write('\$\$\n');
        final mathBody = node.textContent.replaceAllMapped(
          RegExp(r'^([ \t]*)\$\$([ \t]*)$', multiLine: true),
          (m) => '${m[1]}\\\$\\\$${m[2]}',
        );
        if (mathBody.isNotEmpty) {
          text(mathBody, false);
          ensureNewLine();
        }
        write('\$\$');
        closeBlock(node);
      case 'table':
        final rows = <SemanticNode>[];
        for (final child in node.content) {
          if (child.type == 'table_row') {
            rows.add(child);
          } else {
            rows.addAll(child.content);
          }
        }
        if (rows.isEmpty) write('<table></table>');
        for (var r = 0; r < rows.length; r++) {
          write('|');
          for (final cell in rows[r].content) {
            final state = _SemanticSerializerState()..inTable = true;
            state.renderInline(cell);
            final cellOut = _escapeTablePipes(
              state.out,
            ).replaceAll('\n', '<br>');
            write(' $cellOut |');
          }
          write('\n');
          if (r == 0) {
            write(
              '|${rows[r].content.map((c) => switch (c.attrs['style']) {
                'text-align:center' || 'text-align:center;' => ' :---: |',
                'text-align:right' || 'text-align:right;' => ' ---: |',
                'text-align:left' || 'text-align:left;' => ' :--- |',
                _ => ' --- |',
              }).join()}\n',
            );
          }
        }
        closeBlock(node);
      case 'doc':
      case 'list_item':
        renderContent(node);
      case 'text':
        // 等格式标记实际写出后再判断。粗体、显式链接等的开闭标记已提供分隔，
        // 只有裸链接没有标记，导入时已与日期分开识别的仍可紧贴。
        if (index > 0 &&
            out.length == _atomEnd &&
            node.text!.isNotEmpty &&
            !isInlineBoundaryRune(node.text!.runes.first) &&
            !(linkMarkup == 'linkify' &&
                parent.content[index - 1].attrs['joinedBefore'] == 'linkify')) {
          write(' ');
        }
        // 仅重放 tokenizer 已确认的整段字面文本，编辑后失效。
        // 禁止 HTML 字符，即使外部构造了来源属性也不能借此注入标签。
        if (a['literalSource'] == node.text &&
            !node.text!.contains(RegExp(r'[<>\r\n]'))) {
          text(node.text!, false);
          break;
        }
        // 紧邻裸链接的 `*`/`[`/`]` 不加反斜杠：linkify 会把反斜杠吞入前一个 URL。
        if (inAutolink != true &&
            out.length == linkifyEnd &&
            _linkifyBoundaryRe.hasMatch(node.text!)) {
          text(node.text![0], false);
          if (node.text!.length > 1) {
            text(node.text!.substring(1));
          }
        } else {
          text(node.text!, inAutolink != true);
        }
      case 'paragraph':
        renderInline(node);
        // 整段全为行内 spoiler 时尾部补单空格，防止重解析被升级成块级 [spoiler]。
        final nonBreaks = node.content
            .where((c) => c.type != 'hard_break')
            .toList();
        if (!inTable &&
            nonBreaks.isNotEmpty &&
            nonBreaks.every((c) => c.marks.any((m) => m.type == 'spoiler'))) {
          write(' ');
        }
        closeBlock(node);
      case 'heading':
        write('${_repeat('#', a['level'])} ');
        renderInline(node, false);
        closeBlock(node);
      case 'horizontal_rule':
        write(_present(a['markup']) ? _scalar(a['markup']) : '---');
        closeBlock(node);
      case 'hard_break':
        write(inTable ? '<br>' : (a['soft'] == true ? '\n' : '  \n'));
      case 'blockquote':
        wrapBlock('> ', null, node, () {
          if (a['ai'] == true) write('[!AI]\n');
          renderContent(node);
        });
      case 'graphviz':
        final engine = a['data-engine'] ?? 'dot';
        final tag = engine == 'dot'
            ? '[graphviz]'
            : '[graphviz engine=$engine]';
        text(
          a['rawMarkdown'] as String? ??
              '$tag\n${node.textContent}\n[/graphviz]',
          false,
        );
        closeBlock(node);
      case 'code_block':
        final fenceChar = a['fence'] == '~' ? '~' : '`';
        final fencePattern = fenceChar == '~'
            ? RegExp(r'~{3,}', multiLine: true)
            : RegExp(r'`{3,}', multiLine: true);
        var maxRun = 0;
        for (final m in fencePattern.allMatches(node.textContent)) {
          if (m[0]!.length > maxRun) maxRun = m[0]!.length;
        }
        final fence = maxRun == 0 ? fenceChar * 3 : fenceChar * (maxRun + 1);
        write('$fence${_present(a['params']) ? _scalar(a['params']) : ''}\n');
        if (node.textContent.isNotEmpty) {
          text(node.textContent, false);
          write('\n');
        } else if (a['emptyLine'] == true) {
          write('\n');
        }
        write(fence);
        closeBlock(node);
      case 'bullet_list':
        var bullet = _present(a['bullet']) ? _scalar(a['bullet']) : '*';
        if (closed?.type == 'bullet_list' && _lastListMarker == bullet) {
          bullet = bullet == '-' ? '*' : '-';
        }
        renderList(node, '  ', (_) => '$bullet ');
        _lastListMarker = bullet;
      case 'ordered_list':
        final start = a['order'] as int? ?? 1;
        var marker = a['marker'] == ')' ? ')' : '.';
        if (closed?.type == 'ordered_list' && _lastListMarker == marker) {
          marker = marker == '.' ? ')' : '.';
        }
        final width = (start + node.content.length - 1).toString().length;
        renderList(node, ' ' * (width + 2), (i) {
          final label = (start + i).toString();
          return '${' ' * (width - label.length)}$label$marker ';
        });
        _lastListMarker = marker;
      case 'quote':
        final name = _present(a['displayName'])
            ? a['displayName']
            : a['username'];
        final params = _present(name)
            ? '="${_scalar(name)}${_present(a['postNumber']) ? ', post:${_scalar(a['postNumber'])}' : ''}${_present(a['topicId']) ? ', topic:${_scalar(a['topicId'])}' : ''}${_present(a['displayName']) && _present(a['username']) ? ', username:${_scalar(a['username'])}' : ''}${a['full'] == true ? ', full:true' : ''}"'
            : '';
        write('[quote$params${a['ai'] == true ? ' ai' : ''}]\n');
        renderContent(node);
        write('[/quote]');
        closeBlock(node);
      case 'details':
        renderContent(node);
        write('[/details]');
        closeBlock(node);
      case 'summary':
        final flags =
            "${parent.attrs['open'] == true ? ' open' : ''}${parent.attrs['ai'] == true ? ' ai' : ''}";
        // 官方空引号参数产生字面两个引号，不应替换为弯引号。
        if (node.textContent == '""') {
          write('[details=""$flags]\n');
          break;
        }
        write(node.content.isEmpty ? '[details' : '[details="');
        for (final child in node.content) {
          if (child.text != null && child.text!.isNotEmpty) {
            // details 标题属性内不做 Markdown 转义，仅将双引号替换为中文左双引号。
            text(child.text!.replaceAll('"', '“'), false);
          }
        }
        write(node.content.isEmpty ? '$flags]\n' : '"$flags]\n');
      case 'image':
        final src = a['data-orig-src'] as String? ?? a['src'] as String;
        final width = a['origWidth'] ?? a['width'];
        final height = a['origHeight'] ?? a['height'];
        if ((width != null) != (height != null)) {
          // 单边尺寸无法用 Markdown `|WxH` 表达，输出安全 <img> HTML 且空 alt 不赘写。
          final buf = StringBuffer('<img src="${_htmlValue(src)}"');
          final alt = a['alt'] as String?;
          if (alt != null && alt.isNotEmpty) {
            buf.write(' alt="${_htmlValue(alt)}"');
          }
          if (width != null) {
            buf.write(' width="${_dimension(width)}"');
          }
          if (height != null) {
            buf.write(' height="${_dimension(height)}"');
          }
          final title = a['title'] as String?;
          if (title != null && title.isNotEmpty) {
            buf.write(' title="${_htmlValue(title)}"');
          }
          buf.write('>');
          write(buf.toString());
          break;
        }
        final escapedAlt = _escapeImageAlt(a['alt'] as String? ?? '');
        final dimensions = width != null && height != null
            ? '|${_dimension(width)}x${_dimension(height)}${a['scale'] != null ? ',${_dimension(a['scale'])}%' : ''}'
            : '';
        final extras = a['extras'] is String && (a['extras'] as String).isNotEmpty
            ? '|${a['extras']}'
            : '';
        final title = a['title'] == null
            ? ''
            : ' "${_destination(a['title'] as String)}"';
        write('![$escapedAlt$dimensions$extras](${_destination(src)}$title)');
      case 'emoji':
        // 新插入的表情和移到裸链接后的表情仍需分隔。
        _writeInlineAtom(
          ':${a['name']}:',
          joined:
              index > 0 &&
              a['joinedAfter'] == parent.content[index - 1].type &&
              out.length != linkifyEnd,
          separateFollowingText: false,
        );
      case 'mention':
        _writeInlineAtom('@${a['username']}');
      case 'local_date':
        final params = <String, String>{};
        for (final key in ['timezone', 'format', 'recurring']) {
          if (a[key] != null) params[key] = a[key] as String;
        }
        if (a['timezones'] is List && (a['timezones'] as List).isNotEmpty) {
          params['timezones'] = (a['timezones'] as List).join('|');
        }
        if (a['displayedTimezone'] != null) {
          params['displayedTimezone'] = a['displayedTimezone'] as String;
        }
        if (a['countdownRaw'] != null || a['countdown'] == true) {
          params['countdown'] = a['countdownRaw'] as String? ?? 'true';
        }
        final String prefix;
        if (a['endDate'] == null) {
          prefix = '[date=${_bbValue(a['date'] as String)}';
          if (a['time'] != null) params['time'] = a['time'] as String;
        } else {
          final from =
              '${a['date']}${a['time'] == null ? '' : 'T${a['time']}'}';
          final to =
              '${a['endDate']}${a['endTime'] == null ? '' : 'T${a['endTime']}'}';
          prefix = '[date-range from=${_bbValue(from)} to=${_bbValue(to)}';
        }
        // 删掉时间等参数后，紧贴裸链接的单日期会被当成 URL 的一部分。
        _writeInlineAtom(
          '$prefix${params.entries.map((e) => ' ${e.key}="${_bbValue(e.value)}"').join()}]',
          joined:
              a['joinedAfter'] == 'linkify' &&
              out.length == linkifyEnd &&
              (a['endDate'] != null || params.isNotEmpty),
        );
      case 'html_inline':
        if (a['wrapInline'] == true) {
          final attributes = a.entries
              .where((e) => e.key.startsWith('data-'))
              .map((e) => ' ${e.key.substring(5)}="${e.value}"')
              .join();
          write('[wrap$attributes]');
          renderInline(node, false);
          write('[/wrap]');
          break;
        }
        final html = _htmlEntries(
          a['htmlAttrs'],
        ).map((e) => ' ${e.key}="${_htmlValue(e.value)}"').join();
        write('<${_scalar(a['tag'])}$html>');
        renderInline(node, false);
        write('</${_scalar(a['tag'])}>');
      case 'html_block':
        text(node.textContent, false);
        closeBlock(node);
      case 'onebox':
        write(a['url'] as String);
        closeBlock(node);
      case 'onebox_inline':
        flushClose();
        if (!_justOpenedMark &&
            !(parent.type == 'html_inline' && index == 0) &&
            !atBlank &&
            !_unicodeSpaceRe.hasMatch(_lastRuneStr(out)!)) {
          write(' ');
        }
        text(a['url'] as String, false);
        linkifyEnd = out.length;
        if (index + 1 < parent.content.length) {
          final next = parent.content[index + 1];
          final needsTrailingSpace = switch (next.type) {
            'hard_break' || 'onebox_inline' => false,
            'text' =>
              next.text != null &&
                  next.text!.isNotEmpty &&
                  !_unicodeSpaceRe.hasMatch(_firstRuneStr(next.text)!),
            _ => true,
          };
          if (needsTrailingSpace) {
            _pendingInlineTrailing = ' ';
          }
        }
      default:
        throw SemanticCodecUnsupported('序列化不支持 node ${node.type}');
    }
  }

  void renderList(SemanticNode node, String extra, String Function(int) first) {
    if (closed?.type == node.type) {
      flushClose(3);
    } else if (inTightList) {
      flushClose(1);
    }
    final tight = _present(node.attrs['tight']);
    final old = inTightList;
    inTightList = tight;
    for (var i = 0; i < node.content.length; i++) {
      if (i > 0 && tight) flushClose(1);
      wrapBlock(extra, first(i), node, () => render(node.content[i], node, i));
    }
    inTightList = old;
  }

  bool mixable(SemanticMark m) {
    if (!{
      'em',
      'strong',
      'underline',
      'strikethrough',
      'spoiler',
      'link',
      'code',
    }.contains(m.type)) {
      throw SemanticCodecUnsupported('序列化不支持 mark ${m.type}');
    }
    return m.type != 'code';
  }

  bool expel(SemanticMark m) {
    mixable(m);
    return m.type == 'em' ||
        m.type == 'strong' ||
        m.type == 'strikethrough' ||
        m.type == 'underline';
  }

  bool isMarkAhead(List<SemanticNode> children, int index, SemanticMark mark) {
    for (; ; index++) {
      if (index >= children.length) return false;
      final next = children[index];
      if (next.type != 'hard_break') return _contains(next.marks, mark);
      // 检查每个后继换行，不跳过节点。
    }
  }

  int _markSpan(List<SemanticNode> children, int startIndex, SemanticMark mark) {
    var span = 0;
    for (var idx = startIndex; idx < children.length; idx++) {
      final node = children[idx];
      if (node.type == 'hard_break') {
        if (!isMarkAhead(children, idx + 1, mark)) break;
        span++;
        continue;
      }
      if (!_contains(node.marks, mark)) break;
      span++;
    }
    return span;
  }

  String backticksFor(SemanticNode node, int side) {
    var len = 0;
    final content = node.type == 'text' ? (node.text ?? '') : '';
    if (content.isNotEmpty) {
      for (final m in RegExp(r'`+').allMatches(content)) {
        if (m[0]!.length > len) len = m[0]!.length;
      }
    }
    final ticks = '`' * (len + 1);
    final needsSpace =
        len > 0 ||
        content.startsWith('`') ||
        content.endsWith('`') ||
        (content.startsWith(' ') &&
            content.endsWith(' ') &&
            content.trim().isNotEmpty);
    if (!needsSpace) return ticks;
    return side < 0 ? '$ticks ' : ' $ticks';
  }

  String markString(
    SemanticMark mark,
    bool open,
    List<SemanticNode> children,
    int index,
  ) {
    if (mark.attrs['htmlTag'] is String) {
      return open
          ? '<${mark.attrs['htmlTag']}>'
          : '</${mark.attrs['htmlTag']}>';
    }
    switch (mark.type) {
      case 'underline':
        return open ? '[u]' : '[/u]';
      case 'strikethrough':
        return mark.attrs['syntax'] == 's' ? (open ? '[s]' : '[/s]') : '~~';
      case 'spoiler':
        return open ? '[spoiler]' : '[/spoiler]';
      case 'em':
        return mark.attrs['syntax'] == 'i' ? (open ? '[i]' : '[/i]') : '*';
      case 'strong':
        return mark.attrs['syntax'] == 'b' ? (open ? '[b]' : '[/b]') : '**';
      case 'code':
        return backticksFor(children[index - (open ? 0 : 1)], open ? -1 : 1);
      case 'link':
        if (open) {
          linkMarkup = switch (mark.attrs['markup']) {
            '<>' => 'autolink',
            'bare' => 'linkify',
            final value => value,
          };
          if (linkMarkup == 'autolink' || linkMarkup == 'linkify') {
            inAutolink = true;
            return linkMarkup == 'autolink' ? '<' : '';
          }
          inExplicitLink = true;
          return '[';
        }
        inAutolink = null;
        final markup = linkMarkup;
        linkMarkup = null;
        if (markup == 'autolink') return '>';
        if (markup == 'linkify') {
          linkifyEnd = out.length;
          return '';
        }
        inExplicitLink = false;
        final href = mark.attrs['data-orig-href'] != null
            ? _scalar(mark.attrs['data-orig-href'])
            : (mark.attrs['href'] as String).replaceAllMapped(
                RegExp(r'[()"]'),
                (m) => '\\${m[0]}',
              );
        final title = _present(mark.attrs['title'])
            ? ' "${(mark.attrs['title'] as String).replaceAll('"', '\\"')}"'
            : '';
        return '${_present(mark.attrs['attachment']) ? '|attachment' : ''}]($href$title)';
      default:
        throw SemanticCodecUnsupported('序列化不支持 mark ${mark.type}');
    }
  }

  /// 合并相邻同 mark 的行内 code 文本节点，避免拆分导致连续反引号被误解析。
  List<SemanticNode> _mergeAdjacentCodeNodes(List<SemanticNode> nodes) {
    if (nodes.length < 2) return nodes;
    List<SemanticNode>? merged;
    for (var i = 0; i < nodes.length; i++) {
      final node = nodes[i];
      final isCodeText =
          node.type == 'text' &&
          node.text != null &&
          node.marks.any((m) => m.type == 'code');
      if (isCodeText && merged == null && i > 0) {
        final prev = nodes[i - 1];
        if (prev.type == 'text' &&
            prev.text != null &&
            sameSemanticMarks(prev.marks, node.marks)) {
          merged = nodes.sublist(0, i);
        }
      }
      if (merged != null) {
        if (isCodeText &&
            merged.isNotEmpty &&
            merged.last.type == 'text' &&
            merged.last.text != null &&
            sameSemanticMarks(merged.last.marks, node.marks)) {
          merged[merged.length - 1] = merged.last.copy(
            text: '${merged.last.text}${node.text}',
            attrs: _stripLiteralSource(merged.last.attrs),
          );
        } else {
          merged.add(node);
        }
      }
    }
    return merged ?? nodes;
  }

  void renderInline(SemanticNode parent, [bool fromBlockStart = true]) {
    final prevEscapeDollar = escapeDollar;
    final prevJustOpenedMark = _justOpenedMark;
    final prevPendingInlineTrailing = _pendingInlineTrailing;
    _justOpenedMark = false;
    _pendingInlineTrailing = '';
    if (parent.type != 'html_inline') {
      escapeDollar = _countParagraphDollars(parent) >= 2;
    }
    final children = _mergeAdjacentCodeNodes(parent.content);
    final effectiveParent = identical(children, parent.content)
        ? parent
        : parent.copy(content: children);
    atBlockStart = fromBlockStart;
    final active = <SemanticMark>[];
    var trailing = '';
    for (var index = 0; index <= children.length; index++) {
      SemanticNode? node = index < children.length ? children[index] : null;
      var marks = [...?node?.marks];
      if (node?.type == 'hard_break') {
        marks = marks.where((m) {
          if (index + 1 == children.length) return false;
          final next = children[index + 1];
          return _contains(next.marks, m) &&
              (next.type != 'text' || RegExp(r'\S').hasMatch(next.text!));
        }).toList();
      }
      var leading = trailing;
      trailing = '';
      if (node?.type == 'text' &&
          marks.any((m) => expel(m) && !_contains(active, m))) {
        final match = RegExp(
          r'^(\s*)(.*)$',
          multiLine: true,
        ).firstMatch(node!.text!)!;
        if (match[1]!.isNotEmpty) {
          leading += match[1]!;
          node = match[2]!.isEmpty ? null : node.copy(text: match[2]);
          if (node == null) marks = [...active];
        }
      }
      if (node?.type == 'text' &&
          marks.any(
            (m) => expel(m) && !isMarkAhead(children, index + 1, m),
          )) {
        final match = RegExp(
          r'^(.*?)(\s*)$',
          multiLine: true,
        ).firstMatch(node!.text!)!;
        if (match[2]!.isNotEmpty) {
          trailing = match[2]!;
          node = match[1]!.isEmpty ? null : node.copy(text: match[1]);
          if (node == null) marks = [...active];
        }
      }
      final inner = marks.isEmpty ? null : marks.last;
      final noEsc = inner?.type == 'code';
      final len = marks.length - (noEsc ? 1 : 0);
      // 确定性两步排序：先贪心对齐 active 最长可交换前缀，剩余待开 marks 按跨度降序 + markOrder 稳定排序。
      final remaining = marks.sublist(0, len);
      final ordered = <SemanticMark>[];
      for (var k = 0; k < active.length; k++) {
        if (!mixable(active[k])) break;
        final pos = remaining.indexWhere(
          (m) => mixable(m) && _eq(m, active[k]),
        );
        if (pos < 0) break;
        ordered.add(remaining.removeAt(pos));
      }
      if (remaining.length > 1) {
        final spans = <SemanticMark, int>{
          for (final m in remaining) m: _markSpan(children, index, m),
        };
        remaining.sort((a, b) {
          final bySpan = spans[b]!.compareTo(spans[a]!);
          if (bySpan != 0) return bySpan;
          return SemanticSchema.markOrder
              .indexOf(a.type)
              .compareTo(SemanticSchema.markOrder.indexOf(b.type));
        });
      }
      marks = [...ordered, ...remaining, if (noEsc) inner!];

      var keep = 0;
      while (keep < active.length &&
          keep < len &&
          _eq(marks[keep], active[keep])) {
        keep++;
      }
      while (keep < active.length) {
        text(markString(active.removeLast(), false, children, index), false);
      }
      if (leading.isNotEmpty) text(leading);
      if (node != null) {
        final openedAny = active.length < len;
        while (active.length < len) {
          final add = marks[active.length];
          active.add(add);
          text(markString(add, true, children, index), false);
          atBlockStart = false;
        }
        _justOpenedMark = openedAny;
        if (noEsc && node.type == 'text') {
          text(
            '${markString(inner!, true, children, index)}${node.text}${markString(inner, false, children, index + 1)}',
            false,
          );
        } else {
          render(node, effectiveParent, index);
        }
        _justOpenedMark = false;
        if (_pendingInlineTrailing.isNotEmpty) {
          trailing += _pendingInlineTrailing;
          _pendingInlineTrailing = '';
        }
        atBlockStart = node.type == 'hard_break' && !inTable;
      }
    }
    atBlockStart = false;
    escapeDollar = prevEscapeDollar;
    _justOpenedMark = prevJustOpenedMark;
    _pendingInlineTrailing = prevPendingInlineTrailing;
  }
}

String _dimension(Object value) =>
    value is num && value == value.roundToDouble()
    ? value.toInt().toString()
    : '$value';
String _destination(String value) =>
    value.replaceAllMapped(RegExp(r'[\\()"]'), (m) => '\\${m[0]}');
String _bbValue(String value) {
  if (value.contains(RegExp(r'["\r\n\[\]]'))) {
    throw const SemanticCodecUnsupported('BBCode 属性包含控制语法');
  }
  return value;
}

/// 折叠图片 alt 中的换行，并仅转义受管字符 `[` `]` `` ` `` `|` 及其前导/末尾反斜杠，
/// 与 `token_parser._unescapeImageAlt` 构成无损双射，不破坏原帖 `![\_test\_]`。
String _escapeImageAlt(String alt) => alt
    .replaceAll(RegExp(r'[\r\n]+'), ' ')
    .replaceAllMapped(RegExp(r'(\\*)(?:([[\]`|]))|(\\+)$'), (m) {
      final tail = m[3];
      if (tail != null) return '\\' * (tail.length * 2);
      final bs = m[1]!;
      final ch = m[2]!;
      return '${'\\' * (bs.length * 2 + 1)}$ch';
    });

/// 表格单元格仅对偶数个前导反斜杠后的未转义 `|` 单次转义，防二次转义图片 `\|`。
String _escapeTablePipes(String value) => value.replaceAllMapped(
  RegExp(r'(\\*)\|'),
  (m) => m[1]!.length.isEven ? '${m[1]}\\|' : m[0]!,
);

/// 行内公式中对未转义定界符（`$` 或 `%`）单次转义。
String _escapeMathDelimiter(String text, String delimiter) {
  if (text.isEmpty || !text.contains(delimiter)) return text;
  final buf = StringBuffer();
  for (var i = 0; i < text.length; i++) {
    final ch = text[i];
    if (ch == delimiter) {
      var backslashes = 0;
      var j = i - 1;
      while (j >= 0 && text[j] == '\\') {
        backslashes++;
        j--;
      }
      if (backslashes.isEven) buf.write('\\');
    }
    buf.write(ch);
  }
  return buf.toString();
}
