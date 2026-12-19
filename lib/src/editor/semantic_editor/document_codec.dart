/// 正式语义 codec：只支持声明的生产子集，不能回退实验 codec 或扁平块导出。
library;

import 'document.dart';
import 'token_parser.dart';
import 'token_serializer.dart';

/// 允许的链接 URL 协议白名单（相对路径默认放行）。
const defaultSafeLinkSchemes = {'http', 'https', 'mailto', 'upload'};

/// 允许的媒体 URL 协议白名单（相对路径默认放行）。
const defaultSafeMediaSchemes = {'http', 'https', 'upload'};

final _unsafeUrlCharsRe = RegExp(r'[\x00-\x20]');
final _dangerousUrlSchemeRe = RegExp(
  r'^(?:javascript|vbscript|data):',
  caseSensitive: false,
);
final _urlSchemePrefixRe = RegExp(r'^([a-zA-Z][a-zA-Z0-9+.-]*):');
final _bbControlCharsRe = RegExp(r'["\r\n\[\]]');
final _lineBreakRe = RegExp(r'[\r\n]');
final _inlineBoundaryRe = RegExp(r'[\s\p{P}\p{S}]', unicode: true);

/// 空白、标点和符号本身就能分隔行内节点，无需另补空格。
bool isInlineBoundaryRune(int rune) =>
    _inlineBoundaryRe.hasMatch(String.fromCharCode(rune));

/// 校验语义层链接或媒体 URL 安全性：
/// 禁止空白与控制字符、禁止危险伪协议、显式协议须命中 [allowedSchemes]。
bool isSafeSemanticUrl(
  String value, {
  Set<String> allowedSchemes = defaultSafeLinkSchemes,
  bool allowEmpty = false,
  bool requireValidUri = false,
}) {
  if (value.isEmpty) return allowEmpty;
  if (_unsafeUrlCharsRe.hasMatch(value)) return false;
  if (_dangerousUrlSchemeRe.hasMatch(value)) return false;
  final schemeMatch = _urlSchemePrefixRe.firstMatch(value);
  if (schemeMatch != null &&
      !allowedSchemes.contains(schemeMatch.group(1)!.toLowerCase())) {
    return false;
  }
  if (requireValidUri && Uri.tryParse(value) == null) return false;
  return true;
}

class SemanticCodecUnsupported implements Exception {
  const SemanticCodecUnsupported(this.message);
  final String message;
  @override
  String toString() => 'SemanticCodecUnsupported: $message';
}

class SemanticDocumentCodec {
  const SemanticDocumentCodec();
  SemanticNode parseTokens(List<dynamic> tokens) =>
      SemanticTokenParser().parseTokens(tokens);
  String serialize(SemanticNode document, {bool strictFootnotes = false}) {
    SemanticSchema().check(document, strictFootnotes: strictFootnotes);
    if (document.type != 'doc') {
      throw const SemanticCodecUnsupported('根必须是 doc');
    }
    return serializeSemantic(document, strictFootnotes: strictFootnotes);
  }
}

/// 不进行 JS 隐式转换，不填充虚构正文；未知 JSON 属性保留在原树。
/// 常用生产扩展使用显式节点；真正未知结构仍明确拒绝。
class SemanticSchema {
  static const markOrder = [
    'em',
    'strong',
    'underline',
    'strikethrough',
    'spoiler',
    'link',
    'code',
  ];
  static const blocks = {
    'footnote_block',
    'excerpt',
    'toc',
    'table',
    'image_grid',
    'wrap',
    'poll',
    'spoiler',
    'callout',
    'math_block',
    'onebox',
    'paragraph',
    'heading',
    'blockquote',
    'quote',
    'details',
    'bullet_list',
    'ordered_list',
    'code_block',
    'graphviz',
    'html_block',
    'horizontal_rule',
  };
  static const inlines = {
    'math_inline',
    'check',
    'footnote_ref',
    'onebox_inline',
    'text',
    'hard_break',
    'html_inline',
    'image',
    'emoji',
    'mention',
    'hashtag',
    'local_date',
  };
  static const _structural = {
    'doc',
    'list_item',
    'footnote',
    'summary',
    'table_head',
    'table_body',
    'table_row',
    'table_cell',
  };
  static const _knownTypes = {
    ..._structural,
    ...blocks,
    ...inlines,
  };
  SemanticMark mark(String type, [Map<String, dynamic> attrs = const {}]) {
    final result = SemanticMark(type, attrs);
    _checkMark(result);
    return result;
  }

  SemanticNode create(
    String type, {
    Map<String, dynamic> attrs = const {},
    List<SemanticNode> content = const [],
    List<SemanticMark> marks = const [],
    String? text,
  }) => SemanticNode(
    type,
    attrs: attrs,
    content: content,
    marks: marks,
    text: text,
  );

  void _json(Object? value) {
    if (value == null ||
        value is String ||
        value is bool ||
        value is num && value.isFinite) {
      return;
    }
    if (value is List) {
      for (final item in value) {
        _json(item);
      }
      return;
    }
    if (value is Map && value.keys.every((k) => k is String)) {
      for (final item in value.values) {
        _json(item);
      }
      return;
    }
    throw const SemanticCodecUnsupported('属性必须为有限 JSON 值');
  }

  void _fields(
    Map<String, dynamic> attrs, {
    Set<String> strings = const {},
    Set<String> numbers = const {},
    Set<String> booleans = const {},
  }) {
    _json(attrs);
    for (final e in attrs.entries) {
      if (e.value == null) continue;
      if (strings.contains(e.key) && e.value is! String ||
          numbers.contains(e.key) &&
              (e.value is! num || !(e.value as num).isFinite) ||
          booleans.contains(e.key) && e.value is! bool) {
        throw SemanticCodecUnsupported('属性类型错误 ${e.key}');
      }
    }
  }

  void _required(Map<String, dynamic> attrs, String key) {
    if (attrs[key] is! String || (attrs[key] as String).isEmpty) {
      throw SemanticCodecUnsupported('缺少字符串属性 $key');
    }
  }

  void _checkMark(SemanticMark m) {
    if (!markOrder.contains(m.type)) {
      throw SemanticCodecUnsupported('不支持 mark ${m.type}');
    }
    _fields(
      m.attrs,
      strings: {'href', 'title', 'markup', 'data-orig-href', 'filename'},
      booleans: {'attachment'},
    );
    if (m.attrs['htmlTag'] != null &&
        !{
          'strong',
          'b',
          'em',
          'i',
          'code',
          's',
          'strike',
          'u',
        }.contains(m.attrs['htmlTag'])) {
      throw const SemanticCodecUnsupported('非法 HTML mark 标签');
    }
    if (m.type == 'link') {
      _required(m.attrs, 'href');
      for (final key in ['href', 'data-orig-href']) {
        final value = m.attrs[key];
        if (value is String && !isSafeSemanticUrl(value)) {
          throw const SemanticCodecUnsupported('不安全链接 URL');
        }
      }

      if (!{
        null,
        'autolink',
        'linkify',
        '<>',
        'bare',
      }.contains(m.attrs['markup'])) {
        throw const SemanticCodecUnsupported('不支持链接语法');
      }
    }
  }

  void check(
    SemanticNode n, {
    bool strictFootnotes = true,
    Set<SemanticNode>? skipNodes,
    bool allowOpaqueBlocks = false,
  }) {
    if (skipNodes != null && skipNodes.contains(n)) return;
    final a = n.attrs;
    if (n.type == 'doc' && strictFootnotes) {
      final refs = <int, String?>{};
      final definitions = <int, String?>{};
      void collect(SemanticNode node) {
        if ({'footnote_ref', 'footnote'}.contains(node.type)) {
          final id = node.attrs['id'];
          if (id is! int) throw const SemanticCodecUnsupported('脚注 id 非法');
          final target = node.type == 'footnote' ? definitions : refs;
          final label = node.attrs['label'] as String?;
          if (target.containsKey(id) &&
              (node.type == 'footnote' || target[id] != label)) {
            throw const SemanticCodecUnsupported('脚注重复或标签冲突');
          }
          target[id] = label;
        }
        node.content.forEach(collect);
      }

      collect(n);
      if (refs.length != definitions.length ||
          refs.entries.any(
            (e) =>
                !definitions.containsKey(e.key) ||
                definitions[e.key] != e.value,
          )) {
        throw const SemanticCodecUnsupported('脚注引用与定义不匹配');
      }
    }
    if (!_knownTypes.contains(n.type)) {
      if (!allowOpaqueBlocks) {
        throw SemanticCodecUnsupported('不支持 node ${n.type}');
      }
      _json(a);
      if ({'video', 'audio'}.contains(n.type)) {
        _required(a, 'src');
        for (final key in ['src', 'origSrc', 'poster']) {
          final value = a[key];
          if (value == null) continue;
          if (value is! String ||
              !isSafeSemanticUrl(
                value,
                allowedSchemes: defaultSafeMediaSchemes,
                requireValidUri: true,
              )) {
            throw SemanticCodecUnsupported('不安全 URL 属性 $key');
          }
        }
      }
      return;
    }
    _json(a);
    final isMediaNode = {'image', 'emoji'}.contains(n.type);
    for (final key in [
      'src',
      'url',
      'href',
      'data-orig-src',
      'data-orig-href',
      'lightboxUrl',
    ]) {
      final value = a[key];
      if (value == null) continue;
      final isMediaAttr =
          isMediaNode ||
          key == 'src' ||
          key == 'data-orig-src' ||
          key == 'lightboxUrl';
      final allowEmpty = n.type == 'hashtag' && key == 'href';
      if (value is! String ||
          !isSafeSemanticUrl(
            value,
            allowedSchemes: isMediaAttr
                ? defaultSafeMediaSchemes
                : defaultSafeLinkSchemes,
            allowEmpty: allowEmpty,
            requireValidUri: isMediaAttr,
          )) {
        throw SemanticCodecUnsupported('不安全 URL 属性 $key');
      }
    }
    if (n.type == 'text'
        ? n.text == null || n.text!.isEmpty || n.content.isNotEmpty
        : n.text != null) {
      throw const SemanticCodecUnsupported('非法文本结构');
    }
    Set<String> allowed = const {};
    if ({'doc', 'quote', 'blockquote', 'list_item'}.contains(n.type)) {
      allowed = blocks;
    }
    if ({'paragraph', 'heading', 'summary', 'html_inline'}.contains(n.type)) {
      allowed = inlines;
    }
    if ({'code_block', 'html_block', 'graphviz'}.contains(n.type)) {
      allowed = {'text'};
    }
    if ({'ordered_list', 'bullet_list'}.contains(n.type)) {
      allowed = {'list_item'};
    }
    if ({
      'spoiler',
      'callout',
      'image_grid',
      'wrap',
      'excerpt',
      'toc',
    }.contains(n.type)) {
      allowed = blocks;
    }
    if (n.type == 'wrap') {
      for (final entry in a.entries.where((e) => e.key.startsWith('data-'))) {
        if (!RegExp(r'^data-[a-zA-Z0-9_-]+$').hasMatch(entry.key) ||
            entry.value is! String ||
            (entry.value as String).contains(RegExp(r'["\r\n\[\]]'))) {
          throw const SemanticCodecUnsupported('非法 wrap 属性');
        }
      }
    }
    if (n.type == 'hashtag') {
      _required(a, 'ref');
      _fields(a, strings: {'ref', 'href'});
      if ((a['ref'] as String).contains(RegExp(r'[\s#]'))) {
        throw const SemanticCodecUnsupported('非法 hashtag 引用');
      }
    }
    if (n.type == 'table') allowed = {'table_head', 'table_body', 'table_row'};
    if ({'table_head', 'table_body'}.contains(n.type)) allowed = {'table_row'};
    if (n.type == 'table_row') allowed = {'table_cell'};
    if (n.type == 'table_cell') allowed = inlines;
    if (n.type == 'math_block') allowed = {'text'};
    if (n.type == 'footnote_block') allowed = {'footnote'};
    if (n.type == 'footnote') allowed = blocks;
    if (n.type == 'math_inline') {
      _fields(a, strings: {'content', 'mathType'});
      if (a['content'] is! String ||
          !{null, 'tex', 'asciimath'}.contains(a['mathType'])) {
        throw const SemanticCodecUnsupported('非法行内数学');
      }
    }
    if (n.type == 'check') _fields(a, booleans: {'checked', 'permanent'});
    if ({'footnote_ref', 'footnote'}.contains(n.type)) {
      if (a['id'] is! int || a['id'] < 0) {
        throw const SemanticCodecUnsupported('脚注 id 非法');
      }
      if (a['label'] != null &&
          (a['label'] is! String ||
              (a['label'] as String).contains(RegExp(r'[\[\]\r\n]')))) {
        throw const SemanticCodecUnsupported('脚注 label 非法');
      }
    }
    if (n.type == 'poll') {
      _required(a, 'rawHtml');
      _fields(a, strings: {'pollName', 'title'});
    }
    if (n.type == 'onebox') {
      _required(a, 'url');
      _required(a, 'html');
      _fields(a, strings: {'url', 'html'});
    }
    if (n.type == 'onebox_inline') {
      _required(a, 'url');
      _required(a, 'title');
      _fields(a, strings: {'url', 'title', 'cssClass'});
      if (n.marks.any((m) => m.type == 'link' || m.type == 'code')) {
        throw const SemanticCodecUnsupported('onebox_inline 不支持 link 或 code mark');
      }
    }
    if (n.type == 'callout') {
      _fields(
        a,
        strings: {'typeRaw', 'title'},
        booleans: {'foldable', 'separated'},
      );
      if (a['typeRaw'] != null &&
          !RegExp(r'^[a-zA-Z]+$').hasMatch(a['typeRaw'] as String)) {
        throw const SemanticCodecUnsupported('callout 类型非法');
      }
      if (a['title'] is String && _lineBreakRe.hasMatch(a['title'] as String)) {
        throw const SemanticCodecUnsupported('callout 标题包含换行');
      }
    }
    if (n.type == 'summary' &&
        n.content.any(
          (c) =>
              c.type != 'text' ||
              c.marks.isNotEmpty ||
              (c.text != null && _lineBreakRe.hasMatch(c.text!)),
        )) {
      throw const SemanticCodecUnsupported('summary 仅支持单行纯文本');
    }
    if ({'code_block', 'html_block', 'graphviz'}.contains(n.type) &&
        n.content.any((c) => c.marks.isNotEmpty)) {
      throw const SemanticCodecUnsupported('代码或 HTML 块不能携带 marks');
    }
    bool isAllowedChild(SemanticNode child, Set<String> allowedTypes) {
      if (allowedTypes.contains(child.type)) return true;
      if (skipNodes != null && skipNodes.contains(child)) return true;
      if (allowOpaqueBlocks &&
          allowedTypes.contains('paragraph') &&
          !_knownTypes.contains(child.type)) {
        return true;
      }
      return false;
    }

    if (n.type == 'details') {
      if (n.content.isEmpty ||
          n.content.first.type != 'summary' ||
          n.content.skip(1).any((c) => !isAllowedChild(c, blocks))) {
        throw const SemanticCodecUnsupported('details 结构错误');
      }
      allowed = {...blocks, 'summary'};
    }
    if (n.content.any((c) => !isAllowedChild(c, allowed))) {
      throw SemanticCodecUnsupported('非法 ${n.type} 子节点');
    }
    if (n.type == 'heading' &&
        (a['level'] is! int || a['level'] < 1 || a['level'] > 6)) {
      throw const SemanticCodecUnsupported('heading level 必须为 1..6 整数');
    }
    if ({'bullet_list', 'ordered_list'}.contains(n.type)) {
      _fields(a, booleans: {'tight'}, strings: {'bullet', 'marker'});
      if (a['order'] != null && (a['order'] is! int || a['order'] < 0)) {
        throw const SemanticCodecUnsupported('列表起始必须为非负整数');
      }
      if (a['bullet'] != null && !{'*', '-', '+'}.contains(a['bullet'])) {
        throw const SemanticCodecUnsupported('非法列表符号');
      }
      if (a['marker'] != null && !{'.', ')'}.contains(a['marker'])) {
        throw const SemanticCodecUnsupported('非法有序列表分隔符');
      }
    }
    if (n.type == 'quote') {
      _fields(a, strings: {'username', 'displayName'}, booleans: {'full'});
      for (final key in ['postNumber', 'topicId']) {
        if (a[key] != null && a[key] is! int) {
          throw SemanticCodecUnsupported('引用 $key 必须为整数');
        }
      }
      for (final key in ['username', 'displayName']) {
        if (a[key] is String &&
            (a[key] as String).contains(RegExp(r'[\r\n"\[\]]'))) {
          throw const SemanticCodecUnsupported('引用属性包含控制语法');
        }
      }
    }
    if (n.type == 'html_inline') {
      _fields(a, strings: {'tag'}, booleans: {'wrapInline'});
      if (a['tag'] is! String ||
          !{
            'kbd',
            'sup',
            'sub',
            'small',
            'big',
            'del',
            'ins',
            'mark',
            'ruby',
            'rb',
            'rt',
            'rp',
            'span',
          }.contains(a['tag'])) {
        throw const SemanticCodecUnsupported('不支持 HTML tag');
      }
      if (a['htmlAttrs'] != null) {
        if (a['htmlAttrs'] is! Map) {
          throw const SemanticCodecUnsupported('HTML attrs 必须为 map');
        }
        for (final e in (a['htmlAttrs'] as Map).entries) {
          if (e.value is! String ||
              !RegExp(r'^[a-zA-Z][a-zA-Z0-9:-]*$').hasMatch(e.key as String) ||
              (e.key as String).toLowerCase().startsWith('on')) {
            throw const SemanticCodecUnsupported('不安全 HTML attrs');
          }
        }
      }
      if (a['wrapInline'] == true) {
        for (final entry in a.entries.where((e) => e.key.startsWith('data-'))) {
          if (!RegExp(r'^data-[a-zA-Z0-9_-]+$').hasMatch(entry.key) ||
              entry.value is! String ||
              _bbControlCharsRe.hasMatch(entry.value as String)) {
            throw const SemanticCodecUnsupported('非法行内 wrap 属性');
          }
        }
      }
    }
    if (n.type == 'image') {
      _fields(
        a,
        strings: {'src', 'alt', 'title', 'data-orig-src', 'extras'},
        numbers: {
          'width',
          'height',
          'scale',
          'origWidth',
          'origHeight',
          'naturalWidth',
          'naturalHeight',
        },
        booleans: {'rawHtmlImg'},
      );
      _required(a, 'src');
      if (a['extras'] is String && _lineBreakRe.hasMatch(a['extras'] as String)) {
        throw const SemanticCodecUnsupported('图片 extras 包含换行');
      }
    }
    if (n.type == 'emoji') {
      _required(a, 'name');
      _required(a, 'url');
    }
    if (n.type == 'mention') {
      _required(a, 'username');
      _required(a, 'href');
    }
    if (n.type == 'local_date') {
      _required(a, 'date');
      _fields(
        a,
        strings: {
          'date',
          'time',
          'timezone',
          'format',
          'endDate',
          'endTime',
          'displayedTimezone',
          'recurring',
          'countdownRaw',
          'fallbackText',
          'range',
        },
        booleans: {'countdown'},
      );
      for (final key in [
        'date',
        'time',
        'timezone',
        'format',
        'endDate',
        'endTime',
        'displayedTimezone',
        'recurring',
        'countdownRaw',
      ]) {
        final value = a[key];
        if (value is String && _bbControlCharsRe.hasMatch(value)) {
          throw SemanticCodecUnsupported('local_date 属性 $key 包含控制语法');
        }
      }
      if (a['timezones'] != null &&
          (a['timezones'] is! List ||
              (a['timezones'] as List).any(
                (v) => v is! String || _bbControlCharsRe.hasMatch(v),
              ))) {
        throw const SemanticCodecUnsupported('timezones 必须为不含控制语法的字符串数组');
      }
    }
    if (n.type == 'graphviz') {
      _fields(a, strings: {'data-engine', 'rawMarkdown'});
    }
    if (n.type == 'code_block') {
      _fields(
        a,
        strings: {'params', 'aiFenceOptions', 'fence'},
        booleans: {'emptyLine'},
      );
      if (a['fence'] != null && !{'`', '~'}.contains(a['fence'])) {
        throw const SemanticCodecUnsupported('非法代码块围栏字符');
      }
      for (final key in ['params', 'aiFenceOptions']) {
        final value = a[key];
        if (value is String && _lineBreakRe.hasMatch(value)) {
          throw SemanticCodecUnsupported('code_block $key 包含换行');
        }
      }
    }
    if ({'details', 'quote', 'blockquote'}.contains(n.type)) _fields(a, booleans: {'ai'});
    if (n.type == 'hard_break') _fields(a, booleans: {'soft'});
    if (n.type == 'details') _fields(a, booleans: {'open'});
    var rank = -1;
    for (final m in n.marks) {
      _checkMark(m);
      final next = markOrder.indexOf(m.type);
      if (next <= rank || !inlines.contains(n.type)) {
        throw const SemanticCodecUnsupported('非法 mark 顺序或位置');
      }
      rank = next;
    }
    for (final child in n.content) {
      check(
        child,
        strictFootnotes: false,
        skipNodes: skipNodes,
        allowOpaqueBlocks: allowOpaqueBlocks,
      );
    }
  }
}
