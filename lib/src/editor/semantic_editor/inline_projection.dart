part of 'semantic_editor.dart';

/// 正式语义属性映射；未映射的字段继续保存在不可变来源节点中。
/// 图片尺寸对应 ImageRun；title 无独立接口，留在原树属性中保真。
/// 日期用 date/time/timezone/endDate/endTime。
// 只校验已知字段；扩展属性留在来源树，不做有损白名单过滤。
bool _validSemanticAttrs(
  Map<String, dynamic> attrs, {
  Set<String> strings = const {},
  Set<String> numbers = const {},
  Set<String> booleans = const {},
  Set<String> stringLists = const {},
}) {
  for (final entry in attrs.entries) {
    final value = entry.value;
    if (value == null) continue;
    if (strings.contains(entry.key) && value is! String) return false;
    if (numbers.contains(entry.key) && (value is! num || !value.isFinite)) {
      return false;
    }
    if (booleans.contains(entry.key) && value is! bool) return false;
    if (stringLists.contains(entry.key) &&
        (value is! List || value.any((v) => v is! String))) {
      return false;
    }
  }
  return true;
}

bool _validSemanticLinkAttrs(Map<String, dynamic> attrs) {
  if (!_validSemanticAttrs(
    attrs,
    strings: {'href', 'filename', 'data-orig-href', 'title', 'markup'},
    booleans: {
      'attachment',
      'isAtom',
      'editorLinkSourcePresent',
      'editorIsAutoLink',
    },
  )) {
    return false;
  }
  for (final key in ['href', 'data-orig-href']) {
    final value = attrs[key];
    if (value == null) continue;
    if (value is! String || !isSafeSemanticUrl(value)) return false;
  }
  return true;
}

/// 正式 codec 将软硬换行统一为 hard_break；换行占一个文本坐标而非 atom。
bool _semanticInlineBreak(SemanticNode node) =>
    node.type == 'hard_break' &&
    node.text == null &&
    node.content.isEmpty &&
    _validSemanticAttrs(node.attrs, booleans: {'soft'});

int _semanticInlineLength(SemanticNode node) =>
    node.type == 'html_inline'
    ? node.content.fold(0, (sum, child) => sum + _semanticInlineLength(child))
    : _semanticInlineBreak(node) || _semanticInlineAtom(node) != null
    ? 1
    : node.text!.length;

/// 同类重复 mark 无法投影到格式开关；特殊链接的 link 由 atom 自身承载。
bool _validSemanticInlineMarks(SemanticNode node) {
  final types = <String>{};
  for (final mark in node.marks) {
    if (!_kinds.containsKey(mark.type) || !types.add(mark.type)) return false;
    if (mark.type == 'link' &&
        (!_validSemanticLinkAttrs(mark.attrs) ||
            mark.attrs['href'] is! String ||
            (node.type != 'text' &&
                (mark.attrs['attachment'] == true ||
                    mark.attrs['markup'] != null ||
                    mark.attrs['filename'] != null)))) {
      return false;
    }
  }
  return true;
}

InlineNode? _semanticInlineAtom(SemanticNode node) {
  final a = node.attrs;
  if (!_validSemanticInlineMarks(node)) return null;
  switch (node.type) {
    case 'check':
      if (!_validSemanticAttrs(a, booleans: {'checked', 'permanent'})) {
        return null;
      }
      final permanent = a['permanent'] == true;
      return ChecklistRun(
        checked: permanent || a['checked'] == true,
        permanent: permanent,
      );
    case 'math_inline':
      if (a['content'] is! String ||
          !{null, 'tex', 'asciimath'}.contains(a['mathType'])) {
        return null;
      }
      return MathInlineRun(a['content']);
    case 'footnote_ref':
      if (a['id'] is! int || a['id'] < 0 ||
          !_validSemanticAttrs(a, strings: {'label', 'contentHtml'})) {
        return null;
      }
      return FootnoteRefRun(number: '${(a['id'] as int) + 1}',
        fnId: 'fn:${(a['id'] as int) + 1}',
        markdownLabel: a['label'] as String?, contentHtml: a['contentHtml'] as String?);
    case 'image':
      if (!_validMediaFields({
            'src': a['src'],
            'origSrc': a['data-orig-src'],
            'poster': a['lightboxUrl'],
            'width': a['width'],
            'height': a['height'],
          }) ||
          a['src'] is! String ||
          !_validSemanticAttrs(
            a,
            strings: {
              'src',
              'alt',
              'data-orig-src',
              'title',
              'filename',
              'lightboxUrl',
              'fileSizeText',
            },
            numbers: {
              'width',
              'height',
              'origWidth',
              'origHeight',
              'naturalWidth',
              'naturalHeight',
              'scale',
            },
          )) {
        return null;
      }
      return ImageRun(
        src: a['src'],
        alt: a['alt'] as String? ?? '',
        width: (a['width'] as num?)?.toDouble(),
        height: (a['height'] as num?)?.toDouble(),
        origWidth: (a['origWidth'] as num?)?.toDouble(),
        origHeight: (a['origHeight'] as num?)?.toDouble(),
        naturalWidth: (a['naturalWidth'] as num?)?.toDouble(),
        naturalHeight: (a['naturalHeight'] as num?)?.toDouble(),
        filename: a['filename'] as String?,
        lightboxUrl: a['lightboxUrl'] as String?,
        fileSizeText: a['fileSizeText'] as String?,
        origSrc: a['data-orig-src'] as String?,
        scale: (a['scale'] as num?)?.toDouble(),
      );
    case 'emoji':
      if (!_validMediaFields({'src': a['url']}) ||
          a['name'] is! String ||
          a['url'] is! String ||
          !_validSemanticAttrs(a, booleans: {'isOnlyEmoji'})) {
        return null;
      }
      return EmojiRun(
        name: a['name'],
        url: a['url'],
        isOnlyEmoji: a['isOnlyEmoji'] == true,
      );
    case 'hashtag':
      if (a['ref'] is! String ||
          !_validSemanticAttrs(a, strings: {'ref', 'href'}) ||
          (a['href'] is String &&
              !isSafeSemanticUrl(a['href'] as String, allowEmpty: true))) {
        return null;
      }
      return LinkRun(href: a['href'] as String? ?? '',
        hashtagRef: a['ref'], children: [TextRun('#${a['ref']}')]);
    case 'mention':
      if (a['username'] is! String ||
          a['href'] is! String ||
          !isSafeSemanticUrl(a['href'] as String)) {
        return null;
      }
      return MentionRun(username: a['username'], href: a['href']);
    case 'onebox_inline':
      if (a['url'] is! String ||
          (a['url'] as String).isEmpty ||
          !isSafeSemanticUrl(a['url'] as String) ||
          a['title'] is! String ||
          (a['title'] as String).isEmpty ||
          !_validSemanticAttrs(a, strings: {'url', 'title', 'cssClass'}) ||
          node.marks.any((m) => m.type == 'link' || m.type == 'code')) {
        return null;
      }
      return LinkRun(
        href: a['url'] as String,
        children: [TextRun(a['title'] as String)],
        isOneboxLink: true,
      );
    case 'local_date':
      if (a['date'] is! String ||
          !_validSemanticAttrs(
            a,
            strings: {
              'fallbackText',
              'time',
              'timezone',
              'format',
              'displayedTimezone',
              'countdownRaw',
              'recurring',
              'endDate',
              'endTime',
              'range',
            },
            booleans: {'countdown'},
            stringLists: {'timezones'},
          )) {
        return null;
      }
      return LocalDateRun(
        date: a['date'],
        fallbackText: a['fallbackText'] as String? ?? node.textContent,
        time: a['time'] as String?,
        timezone: a['timezone'] as String?,
        timezones: (a['timezones'] as List?)?.cast<String>() ?? const [],
        format: a['format'] as String?,
        displayedTimezone: a['displayedTimezone'] as String?,
        countdown: a['countdown'] == true,
        countdownRaw: a['countdownRaw'] as String?,
        recurring: a['recurring'] as String?,
        endDate: a['endDate'] as String?,
        endTime: a['endTime'] as String?,
        range: a['range'] as String?,
      );
    case 'text':
      final link = node.marks.where((m) => m.type == 'link').firstOrNull;
      if (link == null || node.text == null || node.content.isNotEmpty) {
        return null;
      }
      final l = link.attrs;
      // 裸自动链接保留逐字编辑坐标；若压成一个哨兵而仍渲染完整 URL，
      // 链接及后续正文的命中位置就会与编辑偏移错位。
      // 显式原子、附件和带特殊来源的链接继续保留原子协议。
      if (!_validSemanticLinkAttrs(l) ||
          l['href'] is! String ||
          !(l['isAtom'] == true || l['attachment'] == true ||
              (l['markup'] != null &&
                  (!{'linkify', 'bare'}.contains(l['markup']) ||
                      l['title'] != null)) ||
              l['filename'] != null)) {
        return null;
      }
      if (!{null, 'autolink', 'linkify', '<>', 'bare'}.contains(l['markup'])) {
        return null;
      }
      return LinkRun(
        href: l['href'],
        children: [TextRun(node.text!)],
        isAttachment: l['attachment'] == true,
        filename: l['filename'] as String? ?? node.text!,
        origHref: l['data-orig-href'] as String?,
        editorLinkTitle: l['title'] as String?,
        editorAngleLink: {'autolink', '<>'}.contains(l['markup']),
        editorLinkSource: l.containsKey('editorLinkSourcePresent')
            ? (l['editorLinkSourcePresent'] == true
                ? (isAutoLink: l['editorIsAutoLink'] as bool?)
                : null)
            : (isAutoLink: {'linkify', 'bare'}.contains(l['markup'])),
      );
  }
  return null;
}

Map<String, dynamic> _semanticAtomAttrs(InlineNode atom) => switch (atom) {
  ChecklistRun a => {'checked': a.checked, 'permanent': a.permanent},
  MathInlineRun a => {'content': a.latex},
  FootnoteRefRun a => {'id': int.tryParse(a.number) == null ? null : int.parse(a.number) - 1,
    'label': a.markdownLabel, 'contentHtml': a.contentHtml},
  ImageRun a => {
    'src': a.src,
    'alt': a.alt,
    'width': a.width,
    'height': a.height,
    'data-orig-src': a.origSrc,
    'scale': a.scale,
    'origWidth': a.origWidth,
    'origHeight': a.origHeight,
    'naturalWidth': a.naturalWidth,
    'naturalHeight': a.naturalHeight,
    'filename': a.filename,
    'lightboxUrl': a.lightboxUrl,
    'fileSizeText': a.fileSizeText,
  },
  EmojiRun a => {'name': a.name, 'url': a.url, 'isOnlyEmoji': a.isOnlyEmoji},
  MentionRun a => {'username': a.username, 'href': a.href},
  LocalDateRun a => {
    'date': a.date,
    'fallbackText': a.fallbackText,
    'time': a.time,
    'timezone': a.timezone,
    'timezones': a.timezones,
    'format': a.format,
    'displayedTimezone': a.displayedTimezone,
    'countdown': a.countdown,
    'countdownRaw': a.countdownRaw,
    'recurring': a.recurring,
    'endDate': a.endDate,
    'endTime': a.endTime,
    'range': a.range,
  },
  LinkRun a when a.isOneboxLink => {
    'url': a.href,
    'title': a.children.every((c) => c is TextRun)
        ? a.children.cast<TextRun>().map((c) => c.text).join()
        : null,
  },
  LinkRun a => {
    'ref': a.hashtagRef,
    'href': a.href,
    'attachment': a.isAttachment,
    'filename': a.filename,
    'data-orig-href': a.origHref,
    'title': a.editorLinkTitle,
    'markup': a.editorAngleLink ? 'autolink'
        : a.editorLinkSource?.isAutoLink == true ? 'linkify' : null,
    'editorLinkSourcePresent': a.editorLinkSource != null,
    'editorIsAutoLink': a.editorLinkSource?.isAutoLink,
  },
  _ => throw const SemanticEditorUnsupported('未知 atom 类型'),
};

final _linkifySchemeUrlRe = RegExp(r'^[a-zA-Z][a-zA-Z0-9+.-]*://[^\s/][^\s]*$');
final _linkifyEmailRe = RegExp(
  r'^(?:mailto:)?[^\s@]+@[^\s@]+\.[^\s@]+$',
  caseSensitive: false,
);
final _linkifyBareDomainRe = RegExp(
  r'^[^\s./:@?#]+(?:\.[^\s./:@?#]+)+(?::\d+)?(?:[/?#][^\s]*)?$',
);

/// 校验文本与目标是否仍满足裸自动链接（`linkify` / `bare`）导出条件。
///
/// 文本含空白或不再匹配合法 URL/邮箱形态时返回 false，避免导出断链。
bool _isLinkifiableBareLink(String text, String? href) {
  if (text.isEmpty ||
      href == null ||
      href.isEmpty ||
      text.contains(kAtomChar) ||
      RegExp(r'\s').hasMatch(text)) {
    return false;
  }
  final validShape = _linkifySchemeUrlRe.hasMatch(text) ||
      _linkifyEmailRe.hasMatch(text) ||
      _linkifyBareDomainRe.hasMatch(text);
  if (!validShape) return false;
  bool matchesTarget(String candidate) {
    if (text == candidate) return true;
    try {
      return text == Uri.decodeFull(candidate);
    } on ArgumentError {
      return false;
    }
  }
  if (matchesTarget(href)) return true;
  for (final scheme in const ['http://', 'mailto:']) {
    if (href.startsWith(scheme) && matchesTarget(href.substring(scheme.length))) {
      return true;
    }
  }
  return false;
}

SemanticNode _rewriteSemanticAtom(SemanticNode source, InlineNode next) {
  final old = _semanticInlineAtom(source)!;
  if (old == next) return source;
  if (old.runtimeType != next.runtimeType) {
    throw const SemanticEditorUnsupported('不能跨类型替换 atom');
  }
  final before = _semanticAtomAttrs(old), after = _semanticAtomAttrs(next);
  final attrs = {
    ...(old is LinkRun &&
            source.type != 'hashtag' &&
            source.type != 'onebox_inline'
        ? source.marks.firstWhere((m) => m.type == 'link').attrs
        : source.attrs),
  };
  for (final key in after.keys) {
    if (before[key] != after[key] &&
        !(before[key] is List &&
            after[key] is List &&
            listEquals(before[key] as List, after[key] as List))) {
      attrs[key] = after[key];
    }
  }
  SemanticNode result;
  if (source.type == 'hashtag' && next is LinkRun) {
    // 仅更新映射字段，来源 token 扩展属性保持不变。
    result = source.copy(attrs: attrs);
  } else if (source.type == 'onebox_inline' && next is LinkRun) {
    if (!next.isOneboxLink || next.children.any((c) => c is! TextRun)) {
      throw const SemanticEditorUnsupported('行内预览属性无法无损表达');
    }
    result = source.copy(attrs: attrs);
  } else if (next is LinkRun && old is LinkRun) {
    if (next.children.any((c) => c is! TextRun)) {
      throw const SemanticEditorUnsupported('链接子树编辑有歧义');
    }
    final newText = next.children.cast<TextRun>().map((c) => c.text).join();
    if ({'linkify', 'bare'}.contains(attrs['markup']) &&
        !_isLinkifiableBareLink(newText, attrs['href'] as String?)) {
      // 裸自动链接编辑后含空白或不再满足可 linkify 形态时清除 markup，
      // 防止序列化导出断链，并保持原子来源字段确保回投影一致。
      attrs.remove('markup');
      attrs['isAtom'] = true;
      if (!attrs.containsKey('editorLinkSourcePresent')) {
        attrs['editorLinkSourcePresent'] = next.editorLinkSource != null;
        attrs['editorIsAutoLink'] = next.editorLinkSource?.isAutoLink;
      }
    }
    // markup 与来源三态由属性差量共同维护，避免切换尖括号时丢失裸链来源。
    result = SemanticNode(
      source.type,
      attrs: source.attrs,
      content: source.content,
      text: newText,
      marks: [
        for (final mark in source.marks)
          mark.type == 'link' ? SemanticMark('link', attrs) : mark,
      ],
    );
  } else {
    result = source.copy(attrs: attrs);
  }
  if (_semanticInlineAtom(result) != next) {
    throw const SemanticEditorUnsupported('atom 包含未映射编辑属性');
  }
  return result;
}

void _validateSemanticAtomEdit(
  EditableTextContent old,
  EditableTextContent next,
) {
  for (var i = 0; i < next.length; i++) {
    if ((next.text[i] == kAtomChar) != next.atoms.containsKey(i)) {
      throw const SemanticEditorUnsupported('atom 哨兵与来源不一致');
    }
    if (next.atoms.containsKey(i)) {
      final spans = next.marks.where((m) => m.start <= i && i < m.end);
      final kinds = <MarkKind>{};
      for (final span in spans) {
        if (!_kinds.containsValue(span.kind) ||
            !kinds.add(span.kind) ||
            (span.kind == MarkKind.link &&
                (span.attr == null ||
                    span.isAutoLink == true ||
                    next.atoms[i] is LinkRun))) {
          throw const SemanticEditorUnsupported('atom 外层 mark 无法无损表达');
        }
      }
    }
  }
  if (next.atoms.keys.any((i) => i < 0 || i >= next.length)) {
    throw const SemanticEditorUnsupported('atom 坐标越界');
  }
}

// HTML 样式只参与显示；嵌套关系和未知属性始终由来源树承担。
const _semanticHtmlStyles = <String, MarkKind>{
  'small': MarkKind.smallStyle,
  'big': MarkKind.bigStyle,
  'mark': MarkKind.markStyle,
  'sup': MarkKind.superscript,
  'sub': MarkKind.subscript,
  'kbd': MarkKind.kbd,
  'u': MarkKind.underline,
  's': MarkKind.lineThrough,
  'strike': MarkKind.lineThrough,
};

EditableTextContent? _projectSemanticHtml(SemanticNode node) {
  if (node.attrs['tag'] is! String || !_validSemanticInlineMarks(node)) {
    return null;
  }
  final content = SemanticEditorProjection._inline(node);
  if (content == null) return null;
  final style = _semanticHtmlStyles[node.attrs['tag']];
  final inherited = <MarkSpan>[
    if (style != null && content.length > 0)
      MarkSpan(start: 0, end: content.length, kind: style),
    for (final mark in node.marks)
      MarkSpan(start: 0, end: content.length, kind: _kinds[mark.type]!,
        attr: mark.type == 'link' ? mark.attrs['href'] as String : null,
        isAutoLink: mark.type == 'link' ? false : null),
  ];
  return EditableTextContent(text: content.text,
    marks: [...inherited, ...content.marks], atoms: content.atoms,
    softBreaks: content.softBreaks);
}

bool _sameMarksAtOffset(
  EditableTextContent a,
  int offsetA,
  EditableTextContent b,
  int offsetB,
) {
  final ma = [
    for (final m in a.marks)
      if (m.start <= offsetA && offsetA < m.end)
        (m.kind, m.attr, m.isAutoLink),
  ];
  final mb = [
    for (final m in b.marks)
      if (m.start <= offsetB && offsetB < m.end)
        (m.kind, m.attr, m.isAutoLink),
  ];
  if (ma.length != mb.length) return false;
  for (final item in ma) {
    if (!mb.remove(item)) return false;
  }
  return true;
}

bool _isPureStyleHtmlSubtree(SemanticNode node) {
  if (node.type != 'html_inline') return false;
  if (!_semanticHtmlStyles.containsKey(node.attrs['tag'])) return false;
  if (node.attrs.keys.any((k) => k != 'tag')) return false;
  return node.content.every(
    (c) => c.type != 'html_inline' || _isPureStyleHtmlSubtree(c),
  );
}

List<MarkSpan> _htmlWrapperMarks(SemanticNode child) {
  final inner = SemanticEditorProjection._inline(child)!;
  final wrapper = _projectSemanticHtml(child)!;
  return wrapper.marks.take(wrapper.marks.length - inner.marks.length).toList();
}

bool _contentHasWrapperMarks(
  EditableTextContent content,
  List<MarkSpan> wrapperMarks,
) {
  if (content.length == 0) return true;
  for (final mark in wrapperMarks) {
    final covered = content.marks.any(
      (m) =>
          m.kind == mark.kind &&
          m.attr == mark.attr &&
          m.start == 0 &&
          m.end == content.length,
    );
    if (!covered) return false;
  }
  return true;
}

/// 逐层按原始路径分配编辑，不以扁平 mark 重建 HTML 树。
/// 跨 HTML 边界的替换没有唯一父节点，必须在提交前拒绝。
List<SemanticNode> _rewriteSemanticNested(SemanticNode parent,
    EditableTextContent old, EditableTextContent next, {bool allowNewAtoms = false}) {
  // prefix/suffix 同时比对文本字符、softBreak、atom 与位置 marks，
  // 防止同字异样式（如 `<mark>重点</mark>` 段首输入普通 `"重"`）误落入标签内部。
  bool samePos(int a, int b) {
    if (old.text[a] != next.text[b]) return false;
    if (old.softBreaks.contains(a) != next.softBreaks.contains(b)) return false;
    final oldAtom = old.atoms[a];
    final nextAtom = next.atoms[b];
    if (oldAtom != null || nextAtom != null) {
      if (oldAtom == null || nextAtom == null) return false;
      if (old.atoms.values.any((v) => identical(v, nextAtom))) {
        if (!identical(oldAtom, nextAtom)) return false;
      } else if (oldAtom != nextAtom) {
        return false;
      }
    }
    return _sameMarksAtOffset(old, a, next, b);
  }

  var prefix = 0;
  while (prefix < old.length && prefix < next.length && samePos(prefix, prefix)) {
    prefix++;
  }
  var suffix = 0;
  while (suffix < old.length - prefix &&
      suffix < next.length - prefix &&
      samePos(old.length - suffix - 1, next.length - suffix - 1)) {
    suffix++;
  }
  final oldEditEnd = old.length - suffix;
  final delta = next.length - old.length;
  final isPureInsert = delta > 0 && prefix == oldEditEnd;

  final children = parent.content;
  final projectedList = <EditableTextContent>[];
  final starts = <int>[];
  final ends = <int>[];
  var cursor = 0;
  for (final child in children) {
    final proj = SemanticEditorProjection._inline(
      SemanticNode('paragraph', content: [child]),
    )!;
    projectedList.add(proj);
    starts.add(cursor);
    cursor += proj.length;
    ends.add(cursor);
  }

  bool canAbsorbBoundaryInsert(
    SemanticNode child,
    EditableTextContent inserted,
  ) {
    if (_semanticInlineBreak(child) || _semanticInlineAtom(child) != null) {
      return false;
    }
    if (child.type == 'html_inline') {
      final wm = _htmlWrapperMarks(child);
      return wm.isNotEmpty && _contentHasWrapperMarks(inserted, wm);
    }
    return !inserted.marks.any((m) => !_kinds.containsValue(m.kind));
  }

  int? insertOwnerIndex;
  int? insertSiblingBeforeIndex;
  if (isPureInsert) {
    final inserted = next.slice(prefix, prefix + delta);
    for (var i = 0; i < children.length; i++) {
      if (starts[i] < prefix && prefix < ends[i]) {
        insertOwnerIndex = i;
        break;
      }
    }
    if (insertOwnerIndex == null) {
      int? leftIdx;
      int? rightIdx;
      for (var i = 0; i < children.length; i++) {
        if (ends[i] == prefix && starts[i] < ends[i]) leftIdx = i;
        if (starts[i] == prefix && starts[i] < ends[i] && rightIdx == null) {
          rightIdx = i;
        }
      }
      if (leftIdx != null &&
          canAbsorbBoundaryInsert(children[leftIdx], inserted)) {
        insertOwnerIndex = leftIdx;
      } else if (rightIdx != null &&
          canAbsorbBoundaryInsert(children[rightIdx], inserted)) {
        insertOwnerIndex = rightIdx;
      } else {
        insertSiblingBeforeIndex =
            rightIdx ?? (leftIdx != null ? leftIdx + 1 : children.length);
      }
    }
  }

  if (insertSiblingBeforeIndex != null) {
    final inserted = next.slice(prefix, prefix + delta);
    final siblingNodes = SemanticEditorProjection._rewrite(
      SemanticNode('paragraph'),
      EditableTextContent.empty,
      inserted,
      allowNewAtoms: allowNewAtoms,
    );
    final result = <SemanticNode>[];
    for (var i = 0; i < children.length; i++) {
      if (i == insertSiblingBeforeIndex) result.addAll(siblingNodes);
      result.add(children[i]);
    }
    if (insertSiblingBeforeIndex == children.length) {
      result.addAll(siblingNodes);
    }
    return result;
  }

  final result = <SemanticNode>[];
  var assigned = false;
  for (var i = 0; i < children.length; i++) {
    final child = children[i];
    final projected = projectedList[i];
    final offset = starts[i];
    final end = ends[i];
    final owns = isPureInsert
        ? i == insertOwnerIndex
        : (!assigned &&
            delta != 0 &&
            prefix >= offset &&
            prefix <= end &&
            oldEditEnd <= end);
    if (!isPureInsert && delta != 0 && prefix < end && oldEditEnd > end) {
      throw const SemanticEditorUnsupported('跨 HTML 子树的替换来源不明确');
    }
    final startNext = offset + (assigned ? delta : 0);
    final endNext = end + ((assigned || owns) ? delta : 0);
    if (startNext < 0 || endNext > next.length || endNext < startNext) {
      throw const SemanticEditorUnsupported('HTML 来源坐标不一致');
    }
    final piece = next.slice(startNext, endNext);
    if (_sameEditableContent(piece, projected)) {
      result.add(child);
    } else if (child.type == 'html_inline') {
      if (piece.length == 0 &&
          (parent.type != 'html_inline' || children.length > 1) &&
          _isPureStyleHtmlSubtree(child)) {
        // 删空纯样式 html_inline 直接移除，避免残留幽灵空壳标签（如 <kbd></kbd>）。
      } else {
        final inner = SemanticEditorProjection._inline(child)!;
        // 去除此层施加的显示样式，子层保留；禁止静默丢弃样式编辑。
        final wrapperMarks = _htmlWrapperMarks(child);
        if (child.marks.isEmpty &&
            _isPureStyleHtmlSubtree(child) &&
            !_contentHasWrapperMarks(piece, wrapperMarks)) {
          // 取消全部或部分纯样式，保留其内部的链接、文字与其他样式。
          result.addAll(
            SemanticEditorProjection._rewrite(
              child,
              inner,
              piece,
              allowNewAtoms: allowNewAtoms,
            ),
          );
          assigned = assigned || owns;
          continue;
        }
        final remaining = [...piece.marks];
        for (final mark in wrapperMarks) {
          final index = remaining.indexWhere((m) => m.kind == mark.kind &&
            m.attr == mark.attr && m.start == 0 && m.end == piece.length);
          if (index < 0 && piece.length > 0) {
            throw const SemanticEditorUnsupported('HTML 外层样式必须保留');
          }
          if (index >= 0) {
            remaining.removeAt(index);
            // 编辑模型在单层合并同类 marks 时，嵌套同标签由原树补回内层一份。
            final stillHas = remaining.any((m) => m.kind == mark.kind &&
              m.attr == mark.attr && m.start == 0 && m.end == piece.length);
            if (!stillHas &&
                inner.marks.any((m) => m.kind == mark.kind &&
                  m.attr == mark.attr && m.start == 0 && m.end == inner.length)) {
              remaining.add(MarkSpan(start: 0, end: piece.length,
                kind: mark.kind, attr: mark.attr, isAutoLink: mark.isAutoLink));
            }
          }
        }
        final updated = EditableTextContent(text: piece.text, marks: remaining,
          atoms: piece.atoms, softBreaks: piece.softBreaks);
        result.add(child.copy(content: SemanticEditorProjection._rewrite(child, inner, updated, allowNewAtoms: allowNewAtoms)));
      }
    } else {
      result.addAll(SemanticEditorProjection._rewrite(
        SemanticNode('paragraph', content: [child]), projected, piece, allowNewAtoms: allowNewAtoms));
    }
    assigned = assigned || owns;
  }
  if (delta != 0 && !assigned) {
    throw const SemanticEditorUnsupported('HTML 插入没有唯一来源');
  }
  return result;
}

/// 仅显式 insertAtom 命令可以创建没有旧来源的原子。
SemanticNode _newSemanticAtom(InlineNode atom) {
  if (atom is LinkRun && atom.hashtagRef != null) {
    final node = SemanticNode('hashtag', attrs: _semanticAtomAttrs(atom));
    if (_semanticInlineAtom(node) != atom) {
      throw const SemanticEditorUnsupported('新增 hashtag 属性无法完整表达');
    }
    return node;
  }
  if (atom is LinkRun && atom.isOneboxLink) {
    if (atom.children.length != 1 || atom.children.single is! TextRun) {
      throw const SemanticEditorUnsupported('新增行内预览标题无法无损表达');
    }
    final node = SemanticNode(
      'onebox_inline',
      attrs: {
        'url': atom.href,
        'title': (atom.children.single as TextRun).text,
      },
    );
    if (_semanticInlineAtom(node) != atom) {
      throw const SemanticEditorUnsupported('新增行内预览属性无法完整表达');
    }
    return node;
  }
  if (atom is LinkRun) {
    // 原子链接仅接受单个纯文本子节点；不能悄悄展平样式或未知 inline。
    if (atom.children.length != 1 || atom.children.single is! TextRun) {
      throw const SemanticEditorUnsupported('新增链接子树无法无损表达');
    }
    final node = SemanticNode('text',
      text: (atom.children.single as TextRun).text,
      marks: [SemanticMark('link', {
        ..._semanticAtomAttrs(atom),
        'isAtom': true,
      })]);
    if (_semanticInlineAtom(node) != atom) {
      throw const SemanticEditorUnsupported('新增链接属性无法完整表达');
    }
    return node;
  }
  final type = switch (atom) {
    ImageRun() => 'image', EmojiRun() => 'emoji', MentionRun() => 'mention',
    ChecklistRun() => 'check',
    LocalDateRun() => 'local_date', MathInlineRun() => 'math_inline',
    FootnoteRefRun() => 'footnote_ref',
    _ => throw const SemanticEditorUnsupported('新增 atom 类型尚未声明'),
  };
  final node = SemanticNode(type, attrs: _semanticAtomAttrs(atom));
  if (_semanticInlineAtom(node) != atom) {
    throw const SemanticEditorUnsupported('新增 atom 属性无法完整表达');
  }
  return node;
}
