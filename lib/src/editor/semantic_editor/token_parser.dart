import 'dart:convert';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html;
import 'document.dart';
import '../model/raw_media_html.dart' show importRawMediaHtml;
import '../model/link_text.dart' show displayLinkText;
import '../model/poll_codec.dart' show importSemanticPollTokenNode;
import 'document_codec.dart';

class _Frame {
  final String type;
  final Map<String, dynamic> attrs;
  final List<SemanticNode> content = [];
  final List<SemanticMark> marks = [];
  _Frame(this.type, this.attrs);
}

/// 官方 tokenizer DTO 的生产子集；未知 token 明确拒绝，不自动补全结构。
class SemanticTokenParser {
  final schema = SemanticSchema();
  List<_Frame> _stack = [];
  _Frame get _top => _stack.last;
  void _open(String type, [Map<String, dynamic> attrs = const {}]) =>
      _stack.add(_Frame(type, attrs));
  void _push(SemanticNode node) {
    if (_stack.isNotEmpty) _top.content.add(node);
  }

  SemanticNode _close() {
    final frame = _stack.removeLast();
    if (frame.marks.isNotEmpty) throw SemanticCodecUnsupported('mark 未闭合');
    // 空引用的落点不序列化成虚构正文，仍可直接输入。
    if ({
          'quote',
          'blockquote',
          'list_item',
          'spoiler',
          'callout',
        }.contains(frame.type) &&
        frame.content.isEmpty) {
      frame.content.add(SemanticNode('paragraph'));
    }
    if (frame.type == 'details') {
      if (frame.content.isEmpty) frame.content.add(SemanticNode('summary'));
      if (frame.content.length == 1) {
        frame.content.add(SemanticNode('paragraph'));
      }
    }
    if (frame.type == 'blockquote' && frame.attrs['ai'] != true &&
        frame.content.isNotEmpty &&
        frame.content.first.type == 'paragraph') {
      final paragraph = frame.content.first;
      final runs = paragraph.content;
      final first = runs.firstOrNull;
      final callout = first?.type == 'text' && first!.marks.isEmpty
          ? RegExp(
              r'^\[!([a-zA-Z]+)\]([+-])?(?:\s+(.*))?$',
            ).firstMatch(first.text!)
          : null;
      if (callout != null &&
          (runs.length == 1 ||
              runs[1].type == 'hard_break' && runs[1].attrs['soft'] == true)) {
        final separated = runs.length == 1 && frame.content.length > 1;
        final node = schema.create(
          'callout',
          attrs: {
            ...frame.attrs,
            'typeRaw': callout[1]!,
            'title': callout[3],
            'foldable': callout[2] == null ? null : callout[2] == '+',
            if (separated) 'separated': true,
          },
          content: [
            if (runs.length <= 2 && frame.content.length == 1)
              SemanticNode('paragraph'),
            if (runs.length > 2) paragraph.copy(content: runs.sublist(2)),
            ...frame.content.skip(1),
          ],
        );
        _push(node);
        return node;
      }
    }
    final node = schema.create(
      frame.type,
      attrs: frame.attrs,
      content: frame.content,
      marks: _stack.isEmpty ? [] : _top.marks,
    );
    _push(node);
    return node;
  }

  void _text(String text, [Map<String, dynamic> attrs = const {}]) {
    if (text.isEmpty) return;
    final nodes = _top.content;
    if (nodes.isNotEmpty &&
        nodes.last.type == 'text' &&
        jsonEncode(nodes.last.attrs) == jsonEncode(attrs) &&
        sameSemanticMarks(nodes.last.marks, _top.marks)) {
      nodes[nodes.length - 1] = nodes.last.copy(text: nodes.last.text! + text);
    } else {
      nodes.add(
        schema.create('text', text: text, attrs: attrs, marks: _top.marks),
      );
    }
  }

  void _mark(String type, bool open, [Map<String, dynamic> attrs = const {}]) {
    final exists = _top.marks.any((m) => m.type == type);
    if (exists == open) throw SemanticCodecUnsupported('mark 开闭不匹配 $type');
    _top.marks.removeWhere((m) => m.type == type);
    if (open) {
      _top.marks.add(schema.mark(type, attrs));
      _top.marks.sort(
        (a, b) => SemanticSchema.markOrder
            .indexOf(a.type)
            .compareTo(SemanticSchema.markOrder.indexOf(b.type)),
      );
    }
  }

  SemanticNode parseTokens(List<dynamic> tokens) {
    _stack = [_Frame('doc', {})];
    // 附件标签局部归一化；不修改调用方 DTO。
    _parse(jsonDecode(jsonEncode(tokens)) as List);
    if (_stack.length != 1) throw SemanticCodecUnsupported('token 未闭合');
    final result = _close();
    schema.check(result);
    return result;
  }

  dynamic _attr(Map t, String name) {
    for (final pair in t['attrs'] as List? ?? []) {
      if (pair[0] == name) return pair[1];
    }
    return null;
  }

  Map<String, dynamic> _sourceAttrs(Map t) {
    final result = <String, dynamic>{};
    final attrs = t['attrs'];
    if (attrs != null && attrs is! List) {
      throw SemanticCodecUnsupported('attrs 必须为键值对');
    }
    for (final pair in attrs as List? ?? []) {
      if (pair is! List || pair.length != 2 || pair[0] is! String) {
        throw SemanticCodecUnsupported('非法 token attrs');
      }
      result[pair[0] as String] = pair[1];
    }
    if (t['meta'] != null) result['_tokenMeta'] = t['meta'];
    return result;
  }

  void _parse(List tokens) {
    for (var i = 0; i < tokens.length; i++) {
      final t = tokens[i] as Map;
      final type = t['type'] as String;
      final value = t['content'] as String? ?? '';
      if (type == 'math_inline') {
        _push(
          schema.create(
            'math_inline',
            attrs: {
              ..._sourceAttrs(t),
              'content': value,
              'mathType': (t['meta'] as Map?)?['mathType'] ?? 'tex',
            },
            marks: _top.marks,
          ),
        );
        continue;
      }
      if (type == 'footnote_ref') {
        _push(
          schema.create(
            'footnote_ref',
            attrs: {
              ..._sourceAttrs(t),
              ...Map<String, dynamic>.from(t['meta'] as Map? ?? {}),
            },
            marks: _top.marks,
          ),
        );
        continue;
      }
      if (type == 'footnote_anchor') {
        final footnote = _stack.where((f) => f.type == 'footnote').lastOrNull;
        if (footnote == null ||
            (t['meta'] as Map?)?['id'] != footnote.attrs['id'] ||
            value.isNotEmpty ||
            (t['children'] as List? ?? []).isNotEmpty) {
          throw SemanticCodecUnsupported('非法脚注回链');
        }
        continue;
      }
      if (type == 'check_open') {
        final classes = (_attr(t, 'class') as String? ?? '').split(' ');
        if (!classes.contains('chcklst-box') ||
            i + 1 >= tokens.length ||
            tokens[i + 1]['type'] != 'check_close') {
          throw SemanticCodecUnsupported('非法 check');
        }
        _push(
          schema.create(
            'check',
            attrs: {
              ..._sourceAttrs(t),
              'checked': classes.contains('checked'),
              'permanent': classes.contains('permanent'),
            },
            marks: _top.marks,
          ),
        );
        i++;
        continue;
      }
      if (type == 'poll_open') {
        var depth = 1;
        var end = i + 1;
        for (; end < tokens.length; end++) {
          if (tokens[end]['type'] == 'poll_open') depth++;
          if (tokens[end]['type'] == 'poll_close') {
            depth--;
            if (depth == 0) break;
          }
        }
        if (end == tokens.length) throw SemanticCodecUnsupported('投票未闭合');
        final poll = importSemanticPollTokenNode(tokens.sublist(i, end + 1));
        if (poll == null) throw SemanticCodecUnsupported('投票结构不支持');
        _push(
          schema.create(
            'poll',
            attrs: {
              ..._sourceAttrs(t),
              'rawHtml': poll.rawHtml,
              'pollName': poll.pollName,
              'title': poll.title,
            },
          ),
        );
        i = end;
        continue;
      }
      if (type == 'wrap_open' ||
          type == 'wrap_close' ||
          type == 'bbcode_open' &&
              (t['tag'] == 'div' || t['tag'] == 'span') &&
              (_attr(t, 'class') as String? ?? '')
                  .split(' ')
                  .contains('d-wrap') ||
          type == 'bbcode_close' &&
              ((t['tag'] == 'div' && _top.type == 'wrap') ||
                  (t['tag'] == 'span' &&
                      _top.type == 'html_inline' &&
                      _top.attrs['wrapInline'] == true))) {
        final isInlineWrap = t['tag'] == 'span';
        if (type.endsWith('_open')) {
          final sourceAttrs = _sourceAttrs(t);
          if (isInlineWrap) {
            final htmlAttrs = <String, dynamic>{
              for (final e in sourceAttrs.entries)
                if (e.key != '_tokenMeta' && e.value is String) e.key: e.value,
            };
            _open('html_inline', {
              ...sourceAttrs,
              'tag': 'span',
              'htmlAttrs': htmlAttrs,
              'wrapInline': true,
            });
          } else {
            _open('wrap', sourceAttrs);
          }
        } else {
          final matched = isInlineWrap
              ? _top.type == 'html_inline' && _top.attrs['wrapInline'] == true
              : _top.type == 'wrap';
          if (!matched) {
            throw SemanticCodecUnsupported('wrap 开闭不匹配');
          }
          _close();
        }
        continue;
      }
      if (type == 'wrap_bbcode') {
        if (t['nesting'] == 1) {
          final kind = _attr(t, 'class');
          if (kind != 'spoiler' && kind != 'excerpt') {
            throw SemanticCodecUnsupported('未知 wrap_bbcode');
          }
          _open(kind as String, _sourceAttrs(t));
        } else if (t['nesting'] == -1 &&
            (_top.type == 'spoiler' || _top.type == 'excerpt')) {
          _close();
        } else {
          throw SemanticCodecUnsupported('BBCode 容器开闭不匹配');
        }
        continue;
      }
      if (type == 'text') {
        _text(value, _sourceAttrs(t));
        continue;
      }
      if (type == 'image' || type == 'emoji') {
        final a = _sourceAttrs(t);
        if (type == 'emoji') {
          a['name'] = (a['alt'] as String? ?? '').replaceAll(':', '');
          a['url'] = a['src'];
          a['isOnlyEmoji'] = (a['class'] as String? ?? '').contains(
            'only-emoji',
          );
          // 只保留分词器已识别的紧邻关系，编辑后还要核对前一个节点。
          final previous = i > 0 ? tokens[i - 1] : null;
          if (previous?['type'] == 'mention_close') {
            a['joinedAfter'] = 'mention';
          } else if (previous?['type'] == 'text') {
            final before = previous['content'] as String? ?? '';
            if (before.isNotEmpty && !isInlineBoundaryRune(before.runes.last)) {
              a['joinedAfter'] = 'text';
            }
          }
        } else {
          final dimMatch = RegExp(
            r'^(.*?)\|(\d+)x(\d+)(?:,\s*(\d+)%)?(?:\|([^|]+))?$',
          ).firstMatch(value);
          String rawAlt;
          if (dimMatch != null) {
            rawAlt = dimMatch[1]!;
            a['origWidth'] = int.parse(dimMatch[2]!);
            a['origHeight'] = int.parse(dimMatch[3]!);
            if (dimMatch[4] != null) a['scale'] = int.parse(dimMatch[4]!);
            final scale = dimMatch[4] == null ? 100 : int.parse(dimMatch[4]!);
            a['width'] = (a['origWidth'] * scale / 100).floor();
            a['height'] = (a['origHeight'] * scale / 100).floor();
            if (dimMatch[5] != null && dimMatch[5]!.isNotEmpty) {
              a['extras'] = dimMatch[5]!;
            }
          } else {
            final extraMatch = RegExp(
              r'^(.*?)\|(thumbnail|video|audio)$',
            ).firstMatch(value);
            if (extraMatch != null &&
                _hasEvenTrailingBackslashes(extraMatch[1]!)) {
              rawAlt = extraMatch[1]!;
              a['extras'] = extraMatch[2]!;
            } else {
              rawAlt = value;
            }
          }
          a['alt'] = _unescapeImageAlt(rawAlt);
          for (final key in ['width', 'height', 'scale']) {
            if (a[key] is String) {
              final parsed = num.tryParse(a[key]);
              if (parsed == null) throw SemanticCodecUnsupported('非法图片数值 $key');
              a[key] = parsed;
            }
          }
          if (a['data-orig-src'] != null) a['src'] = a['data-orig-src'];
        }
        _push(schema.create(type, attrs: a, marks: _top.marks));
        continue;
      }
      if (type == 'link_open' &&
          (_attr(t, 'class') as String? ?? '')
              .split(' ')
              .contains('hashtag-cooked')) {
        var depth = 1;
        var end = i + 1;
        for (; end < tokens.length; end++) {
          final kind = tokens[end]['type'] as String;
          if (kind == 'link_open') depth++;
          if (kind == 'link_close') {
            depth--;
            if (depth == 0) break;
          }
        }
        if (end == tokens.length) {
          throw SemanticCodecUnsupported('hashtag-cooked 未闭合');
        }
        final a = _sourceAttrs(t);
        final innerText = tokens
            .sublist(i + 1, end)
            .where((v) => v['type'] == 'text')
            .map((v) => v['content'] as String? ?? '')
            .join()
            .trim();
        final ref = (a['data-ref'] as String?) ??
            (a['data-slug'] as String?) ??
            innerText.replaceFirst(RegExp(r'^#'), '');
        if (ref.isEmpty) {
          throw SemanticCodecUnsupported('非法 hashtag-cooked 引用');
        }
        _push(
          schema.create(
            'hashtag',
            attrs: {...a, 'ref': ref, 'href': a['href'] ?? ''},
            marks: _top.marks,
          ),
        );
        i = end;
        continue;
      }
      if (type == 'mention_open' || type == 'span_open') {
        var end = tokens.indexWhere(
          (v) => v['type'] == type.replaceFirst('_open', '_close'),
          i + 1,
        );
        if (end < 0 ||
            tokens.sublist(i + 1, end).any((v) => v['type'] != 'text')) {
          throw SemanticCodecUnsupported('原子内容不受支持');
        }
        final label = tokens
            .sublist(i + 1, end)
            .map((v) => v['content'])
            .join();
        final a = _sourceAttrs(t);
        if (type == 'span_open' &&
            (a['class'] as String? ?? '').split(' ').contains('hashtag-raw')) {
          if (!label.startsWith('#') || label.length == 1) {
            throw SemanticCodecUnsupported('非法 hashtag 引用');
          }
          _push(
            schema.create(
              'hashtag',
              attrs: {...a, 'ref': label.substring(1), 'href': a['href'] ?? ''},
              marks: _top.marks,
            ),
          );
          i = end;
          continue;
        }
        if (type == 'mention_open') {
          a['username'] = label.replaceFirst(RegExp(r'^@'), '');
          a['href'] ??= '/u/${a['username']}';
          _push(schema.create('mention', attrs: a, marks: _top.marks));
        } else {
          if (a['class'] != 'discourse-local-date') {
            throw SemanticCodecUnsupported('不支持 span');
          }
          if (a['data-range'] == 'from') {
            final next = end + 2;
            if (next >= tokens.length ||
                tokens[end + 1]['type'] != 'text' ||
                tokens[end + 1]['content'] != '→' ||
                tokens[next]['type'] != 'span_open') {
              throw SemanticCodecUnsupported('日期范围未闭合');
            }
            final to = _sourceAttrs(tokens[next] as Map);
            final stop = tokens.indexWhere(
              (v) => v['type'] == 'span_close',
              next + 1,
            );
            if (to['class'] != 'discourse-local-date' ||
                to['data-range'] != 'to' ||
                stop < 0 ||
                tokens
                    .sublist(next + 1, stop)
                    .any((v) => v['type'] != 'text')) {
              throw SemanticCodecUnsupported('日期范围终点非法');
            }
            for (final key in {...a.keys, ...to.keys}) {
              if (!{
                    'data-date',
                    'data-time',
                    'data-email-preview',
                    'data-range',
                    '_tokenMeta',
                  }.contains(key) &&
                  a[key] != to[key]) {
                throw SemanticCodecUnsupported('日期范围属性不一致');
              }
            }
            a['endDate'] = to['data-date'];
            a['endTime'] = to['data-time'];
            a['_rangeEndAttrs'] = to;
            end = stop;
          } else if (a['data-range'] != null) {
            throw SemanticCodecUnsupported('孤立日期范围终点');
          }
          for (final key in [
            'date',
            'time',
            'timezone',
            'format',
            'recurring',
          ]) {
            if (a['data-$key'] != null) a[key] = a['data-$key'];
          }
          a['displayedTimezone'] = a['data-displayed-timezone'];
          a['timezones'] =
              (a['data-timezones'] as String?)?.split('|') ?? <String>[];
          a['countdownRaw'] = a['data-countdown'];
          a['countdown'] =
              a['data-countdown'] != null && a['data-countdown'] != 'false';
          a['fallbackText'] = label;
          if (i > 0 &&
              tokens[i - 1]['type'] == 'link_close' &&
              tokens[i - 1]['markup'] == 'linkify') {
            a['joinedAfter'] = 'linkify';
          }
          if (end + 1 < tokens.length &&
              tokens[end + 1]['type'] == 'link_open' &&
              tokens[end + 1]['markup'] == 'linkify') {
            a['joinedBefore'] = 'linkify';
          }
          _push(schema.create('local_date', attrs: a, marks: _top.marks));
        }
        i = end;
        continue;
      }
      if (type == 'inline') {
        if (_top.type == 'paragraph' &&
            _top.content.isEmpty &&
            (t['children'] as List? ?? []).any(
              (c) => c['type'] == 'html_inline',
            ) &&
            (importRawMediaHtml(value.trim(), 'semantic_media') != null ||
                RegExp(
                  r'^\s*<(?:video|audio)(?=\s|>)',
                  caseSensitive: false,
                ).hasMatch(value))) {
          // bundle 会把完整媒体及其尾部解析成 inline；这里只保留整段源。
          // 是否可播放由媒体投影的安全校验决定，不能在这里丢弃不安全源。
          final frame = _stack.removeLast();
          _stack.add(_Frame('html_block', frame.attrs));
          _text(value.trim());
          continue;
        }
        final children = t['children'] as List? ?? [];
        if (children.isNotEmpty &&
            children.every(
              (c) => c['type'] == 'text' || c['type'] == 'softbreak',
            )) {
          // 仅当某逻辑行恰好为单个未反转义 text 且逐行与原始源码一致时才挂 literalSource，
          // 避免 \*text\*、实体反转义等多行文本在导出时被跳过转义。
          final rawLines = value
              .replaceAll('\r\n', '\n')
              .replaceAll('\r', '\n')
              .split('\n');
          final groups = <List<Map>>[<Map>[]];
          for (final child in children) {
            final c = child as Map;
            if (c['type'] == 'softbreak') {
              groups.add(<Map>[]);
            } else {
              groups.last.add(c);
            }
          }
          final aligned = groups.length == rawLines.length;
          for (var lineIdx = 0; lineIdx < groups.length; lineIdx++) {
            if (lineIdx > 0) {
              _push(
                schema.create(
                  'hard_break',
                  attrs: {'soft': true},
                  marks: _top.marks,
                ),
              );
            }
            final group = groups[lineIdx];
            final singleLine = aligned && group.length == 1;
            for (final c in group) {
              final line = c['content'] as String? ?? '';
              if (line.isEmpty) continue;
              final attrs = _sourceAttrs(c);
              if (singleLine &&
                  line == rawLines[lineIdx] &&
                  !line.contains(RegExp(r'[<>\r\n]'))) {
                attrs['literalSource'] = line;
              }
              _text(line, attrs);
            }
          }
        } else {
          // 保留抑制块级 onebox 展开的前导空格（对齐 Discourse onebox.js parse.inline）。
          final inlineLeadingSpace = t['leading_space'] == true;
          final expanded = <dynamic>[];
          for (var j = 0; j < children.length; j++) {
            final child = children[j] as Map;
            final isLinkifyOpen =
                child['type'] == 'link_open' &&
                child['markup'] == 'linkify' &&
                child['info'] == 'auto';
            final hasLeadingSpace = j == 0
                ? inlineLeadingSpace
                : (children[j - 1] as Map)['tag'] == 'br' &&
                    (children[j - 1] as Map)['leading_space'] == true;
            if (isLinkifyOpen && hasLeadingSpace) {
              expanded.add(<String, dynamic>{'type': 'text', 'content': ' '});
            }
            expanded.add(child);
          }
          _parse(expanded);
        }
        continue;
      }
      if (type == 'softbreak' || type == 'hardbreak') {
        _push(
          schema.create(
            'hard_break',
            attrs: {'soft': type == 'softbreak'},
            marks: _top.marks,
          ),
        );
        continue;
      }
      if (type == 'hr') {
        _push(schema.create('horizontal_rule'));
        continue;
      }
      if (type == 'code_inline') {
        _mark('code', true);
        _text(_stripNewline(value));
        _mark('code', false);
        continue;
      }
      if (type == 'graphviz') {
        _open(type, _sourceAttrs(t));
        _text(value);
        _close();
        continue;
      }
      // 只配对工具生成的独立目录标记，嵌套 HTML 和不完整标签维持原样。
      if (type == 'html_block' && _top.type == 'doc' &&
          value.trim() == '<div data-theme-toc="true">') {
        final end = tokens.indexWhere((item) => item['type'] == 'html_block', i + 1);
        if (end > i + 1 && (tokens[end]['content'] as String?)?.trim() == '</div>') {
          _open('toc');
          _parse(tokens.sublist(i + 1, end));
          _close();
          i = end;
          continue;
        }
      }
      if (type == 'code_block' ||
          type == 'fence' ||
          type == 'html_block' ||
          type == 'math_block') {
        final isTildeFence =
            type == 'fence' && (t['markup'] as String? ?? '').startsWith('~');
        _open(
          {'html_block', 'math_block'}.contains(type) ? type : 'code_block',
          {
            ..._sourceAttrs(t),
            if (type == 'fence') 'params': t['info'] ?? '',
            if (isTildeFence) 'fence': '~',
            if (type == 'fence' && value == '\n') 'emptyLine': true,
          },
        );
        _text(_stripNewline(value));
        _close();
        continue;
      }
      if (type == 'html_inline') {
        _html(value);
        continue;
      }
      if (type == 'quote_header_open' || type == 'quote_controls_open') {
        final close = type.replaceFirst('_open', '_close');
        final end = tokens.indexWhere((v) => v['type'] == close, i + 1);
        if (end < 0) throw SemanticCodecUnsupported('引用标题未闭合');
        const generatedHeader = {
          'quote_header_open',
          'quote_header_close',
          'quote_controls_open',
          'quote_controls_close',
          'text',
          'link_open',
          'link_close',
          'image',
          'html_inline',
        };
        if (tokens
            .sublist(i + 1, end)
            .any((token) => !generatedHeader.contains(token['type']))) {
          throw SemanticCodecUnsupported('引用标题存在未知 token');
        }
        i = end;
        continue;
      }
      if (type == 'bbcode_open' || type == 'bbcode_close') {
        final tag = t['tag'];
        if (tag == 'blockquote') {
          if (_top.type != 'quote') {
            throw SemanticCodecUnsupported('引用正文包裹位置非法');
          }
          if (type == 'bbcode_open' && _attr(t, 'data-ai-generated') == 'true') {
            _top.attrs['ai'] = true;
            // 上游在引用正文前插入一个仅用于显示标识的空 span。
            final badge = i + 1 < tokens.length ? tokens[i + 1] : null;
            if (badge?['type'] == 'html_inline') {
              final span = html.parseFragment(badge['content'] as String).nodes.singleOrNull;
              if (span is dom.Element && span.localName == 'span' &&
                  span.classes.contains('ai-badge') && span.nodes.isEmpty) {
                i++;
              }
            }
          }
          continue;
        }
        if (tag == 'div' &&
            _attr(t, 'class') == 'd-image-grid' &&
            type.endsWith('_open')) {
          _open('image_grid', _sourceAttrs(t));
          continue;
        }
        if (tag == 'div' &&
            type.endsWith('_close') &&
            _top.type == 'image_grid') {
          _close();
          continue;
        }
        if (!{'aside', 'details', 'summary'}.contains(tag)) {
          throw SemanticCodecUnsupported('不支持 bbcode $tag');
        }
        if (type.endsWith('_close')) {
          if (_top.type != (tag == 'aside' ? 'quote' : tag)) {
            throw SemanticCodecUnsupported('bbcode 闭合类型不匹配');
          }
          _close();
          continue;
        }
        if (tag == 'aside') {
          _open('quote', {
            ..._sourceAttrs(t),
            'username': _attr(t, 'data-username'),
            'displayName': _attr(t, 'data-display-name'),
            'postNumber': _quoteInteger(_attr(t, 'data-post')),
            'topicId': _quoteInteger(_attr(t, 'data-topic')),
            'full': _quoteBoolean(_attr(t, 'data-full')),
          });
        } else {
          _open(tag as String, {
            ..._sourceAttrs(t),
            if (tag == 'details' && _attr(t, 'class') == 'ai-quote') 'ai': true,
            if (tag == 'details' && _attr(t, 'open') != null) 'open': true,
          });
        }
        continue;
      }
      final match = RegExp(r'^(.*)_(open|close)$').firstMatch(type);
      if (match != null) {
        var base = match[1]!;
        final open = match[2] == 'open';
        if (base == 'bbcode_b') base = 'strong';
        if (base == 'bbcode_i') base = 'em';
        base =
            const {
              'bbcode_u': 'underline',
              'bbcode_s': 'strikethrough',
              'u': 'underline',
              's': 'strikethrough',
              'bbcode_spoiler': 'spoiler',
              'thead': 'table_head',
              'tbody': 'table_body',
              'tr': 'table_row',
              'th': 'table_cell',
              'td': 'table_cell',
            }[base] ??
            base;
        if (SemanticSchema.markOrder.contains(base)) {
          final attrs = _sourceAttrs(t);
          if (open && type.startsWith('bbcode_')) {
            attrs['syntax'] = type.substring(7, type.length - 5);
          }
          if (base == 'link' && open) {
            var attachment = false;
            var closeIdx = i + 1;
            for (
              ;
              closeIdx < tokens.length && tokens[closeIdx]['type'] != 'link_close';
              closeIdx++
            ) {
              if (!attachment &&
                  tokens[closeIdx]['type'] == 'text' &&
                  (tokens[closeIdx]['content'] as String).endsWith(
                    '|attachment',
                  )) {
                final s = tokens[closeIdx]['content'] as String;
                tokens[closeIdx]['content'] = s.substring(0, s.length - 11);
                attachment = true;
              }
            }
            if (attachment) {
              final hasVisibleContent = tokens
                  .sublist(i + 1, closeIdx)
                  .any(
                    (tok) =>
                        tok['type'] != 'text'
                            ? !(tok['type'] as String).endsWith('_open') &&
                                !(tok['type'] as String).endsWith('_close')
                            : (tok['content'] as String).isNotEmpty,
                  );
              if (!hasVisibleContent) {
                throw const SemanticCodecUnsupported('空附件名不受支持');
              }
            }
            // 官方 normalizeLinkText 会把非法 UTF-8 换成替代字符，也会
            // 解码空白。编辑文本必须可再次 linkify，不能从有损标签重建 URL。
            if ((t['markup'] == 'linkify' || t['markup'] == 'autolink') &&
                i + 2 < tokens.length &&
                tokens[i + 1]['type'] == 'text' &&
                tokens[i + 2]['type'] == 'link_close') {
              final href = _attr(t, 'href') as String;
              final label = tokens[i + 1]['content'] as String;
              var source = href;
              for (final scheme in ['http://', 'mailto:']) {
                if (href.startsWith(scheme) && !label.startsWith(scheme)) {
                  source = href.substring(scheme.length);
                  break;
                }
              }
              tokens[i + 1]['content'] = displayLinkText(source);
            }
            attrs.addAll({
              'href': _attr(t, 'href'),
              'title': _attr(t, 'title'),
              'markup': t['markup'] == '' ? null : t['markup'],
              'attachment': attachment,
              'data-orig-href': _attr(t, 'data-orig-href'),
            });
          }
          _mark(base, open, attrs);
          continue;
        }
        if ({
          'footnote_block',
          'footnote',
          'table',
          'table_head',
          'table_body',
          'table_row',
          'table_cell',
          'paragraph',
          'heading',
          'blockquote',
          'bullet_list',
          'ordered_list',
          'list_item',
        }.contains(base)) {
          if (!open) {
            if (_top.type != base &&
                !(base == 'paragraph' && _top.type == 'html_block')) {
              throw SemanticCodecUnsupported('token 闭合类型不匹配');
            }
            _close();
            continue;
          }
          final attrs = _sourceAttrs(t);
          if (base == 'blockquote' && _attr(t, 'data-ai-generated') == 'true') {
            attrs['ai'] = true;
          }
          if (base == 'footnote') {
            attrs.addAll(Map<String, dynamic>.from(t['meta'] as Map? ?? {}));
          }
          if (base == 'table_cell') attrs['header'] = t['tag'] == 'th';
          if (base == 'heading') {
            attrs['level'] = int.parse((t['tag'] as String).substring(1));
          }
          if (base.endsWith('_list')) {
            var depth = 0;
            var tight = true;
            for (var j = i + 1; j < tokens.length; j++) {
              final kind = tokens[j]['type'];
              if (kind == '${base}_close' && depth == 0) break;
              if (kind == 'paragraph_open' &&
                  depth == 1 &&
                  tokens[j]['hidden'] != true) {
                tight = false;
              }
              if (kind.endsWith('_open')) depth++;
              if (kind.endsWith('_close')) depth--;
            }
            attrs['tight'] = tight;
            if (base == 'bullet_list' && {'*', '-', '+'}.contains(t['markup'])) {
              attrs['bullet'] = t['markup'];
            }
            if (base == 'ordered_list') {
              attrs['order'] = int.tryParse('${_attr(t, 'start')}') ?? 1;
              if ({'.', ')'}.contains(t['markup'])) {
                attrs['marker'] = t['markup'];
              }
            }
          }
          _open(base, attrs);
          continue;
        }
      }
      throw SemanticCodecUnsupported('不支持 token $type');
    }
  }

  int? _quoteInteger(Object? value) {
    if (value == null || value is int) return value as int?;
    if (value is String && RegExp(r'^\d+$').hasMatch(value)) {
      return int.parse(value);
    }
    throw SemanticCodecUnsupported('引用数字格式非法');
  }

  bool? _quoteBoolean(Object? value) {
    if (value == null || value is bool) return value as bool?;
    if (value == 'true') return true;
    if (value == 'false') return false;
    throw SemanticCodecUnsupported('引用布尔格式非法');
  }

  bool _hasEvenTrailingBackslashes(String s) {
    var count = 0;
    for (var i = s.length - 1; i >= 0 && s[i] == '\\'; i--) {
      count++;
    }
    return count.isEven;
  }

  /// 仅反转义图片 alt 受管字符 `[` `]` `` ` `` `|` 及其前导配对反斜杠，
  /// 严禁反转义 `\_` `\*` `\~` 以免破坏原帖 `![\_test\_]` 往返。
  String _unescapeImageAlt(String raw) => raw.replaceAllMapped(
    RegExp(r'(\\+)([[\]`|]|$)'),
    (m) {
      final bs = m[1]!;
      final ch = m[2]!;
      if (ch.isEmpty) return '\\' * ((bs.length + 1) ~/ 2);
      return '${'\\' * (bs.length ~/ 2)}$ch';
    },
  );

  String _stripNewline(String s) =>
      s.endsWith('\n') ? s.substring(0, s.length - 1) : s;
  void _html(String value) {
    // 行内 HTML 注释在 Discourse cook 输出中会被移除，跳过可避免模板中的提示注释阻断导入。
    if (RegExp(r'^<!--[\s\S]*?-->$').hasMatch(value)) {
      return;
    }
    final opening = RegExp(
      r'^<([a-z]+)(\s[^>]*)?(/?)>$',
      caseSensitive: false,
    ).firstMatch(value);
    final closing = RegExp(
      r'^</([a-z]+)>$',
      caseSensitive: false,
    ).firstMatch(value);
    if (opening == null && closing == null) {
      throw SemanticCodecUnsupported('不支持 HTML inline');
    }
    final tag = (opening ?? closing)![1]!.toLowerCase();
    final isOpen = opening != null;
    final isSelfClosing = opening != null && opening[3] == '/';
    if (tag == 'br') {
      if (!isOpen) throw const SemanticCodecUnsupported('不支持闭合 br');
      _push(schema.create('hard_break', marks: _top.marks));
      return;
    }
    const marks = {
      'strong': 'strong',
      'b': 'strong',
      'em': 'em',
      'i': 'em',
      'code': 'code',
      'u': 'underline',
      's': 'strikethrough',
      'strike': 'strikethrough',
    };
    if (marks.containsKey(tag)) {
      if (isSelfClosing) {
        throw SemanticCodecUnsupported('非 void HTML 标签 $tag 不支持自闭合');
      }
      _mark(marks[tag]!, isOpen, {'htmlTag': tag});
      return;
    }
    final element = isOpen
        ? html.parseFragment(value).children.firstOrNull
        : null;
    if (tag == 'a') {
      if (isSelfClosing) {
        throw const SemanticCodecUnsupported('非 void HTML 标签 a 不支持自闭合');
      }
      if (!isOpen) {
        _mark('link', false);
      } else if (element?.attributes['href'] != null) {
        _mark('link', true, {
          ...Map<String, dynamic>.from(element!.attributes),
          'href': element.attributes['href'],
          'title': element.attributes['title'],
        });
      } else {
        throw SemanticCodecUnsupported('HTML a 缺少 href');
      }
      return;
    }
    if (tag == 'img') {
      if (!isOpen) throw const SemanticCodecUnsupported('不支持闭合 img');
      if (element == null) throw const SemanticCodecUnsupported('非法 img 标签');
      final attrs = Map<String, dynamic>.from(element.attributes);
      for (final key in ['width', 'height']) {
        if (attrs[key] is String) {
          final parsed = num.tryParse(attrs[key] as String);
          if (parsed == null) throw SemanticCodecUnsupported('非法图片数值 $key');
          attrs[key] = parsed;
        }
      }
      if ((attrs['width'] != null) != (attrs['height'] != null)) {
        attrs['rawHtmlImg'] = true;
      }
      _push(schema.create('image', attrs: attrs, marks: _top.marks));
      return;
    }
    const allowed = {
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
    };
    if (!allowed.contains(tag)) {
      throw SemanticCodecUnsupported('不支持 HTML tag $tag');
    }
    if (isSelfClosing) {
      throw SemanticCodecUnsupported('非 void HTML 标签 $tag 不支持自闭合');
    }
    if (!isOpen) {
      if (_top.type != 'html_inline' || _top.attrs['tag'] != tag) {
        throw SemanticCodecUnsupported('HTML 闭合类型不匹配');
      }
      _close();
      return;
    }
    final htmlAttrs = element == null
        ? <String, dynamic>{}
        : Map<String, dynamic>.from(element.attributes);
    _open('html_inline', {'tag': tag, 'htmlAttrs': htmlAttrs});
  }
}
