part of 'node.dart';

/// 对应站点扩展的块标签。正文的 policy 使用含签署状态的 PolicyNode。
enum PluginBlockKind { calendar, timezones, event, policy }

/// 一行静态日程，服务端把日期范围展开成两个时间标签。
typedef CalendarRow = ({String title, LocalDateRun start, LocalDateRun? end});

/// 编辑态保留原始标签。正文只有服务端生成的属性，正文子段落仍由解析器正常处理。
@immutable
class PluginBlockNode extends BlockNode {
  const PluginBlockNode({
    required super.id,
    required this.kind,
    required this.attributes,
    this.source,
    this.body = '',
    this.calendarRows = const [],
  });

  final PluginBlockKind kind;
  final Map<String, String> attributes;
  final String? source;
  final String body;
  final List<CalendarRow> calendarRows;

  static final _opening = RegExp(r'^\s*\[(\w+)([^\n]*)\][ \t]*\n');
  static final _attribute = RegExp(
    r'''\s+([\w-]+)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s\]]+))''',
  );
  static final _date = RegExp(r'\[date(?:=|-range\s)[^\]\n]*\]');

  static Iterable<RegExpMatch> dateTags(String line) => _date.allMatches(line);

  static Map<String, String> _attributes(String source) => {
    for (final m in _attribute.allMatches(source)) m[1]!: m[2] ?? m[3] ?? m[4]!,
  };

  // 富文本已由分词器确定为独立日历块。这里只取展示需要的字段，
  // 表单修改和导出仍保留原始正文、未知属性和用户排版。
  static Iterable<CalendarRow> _sourceRows(String body) sync* {
    for (final line in body.split('\n')) {
      final tags = dateTags(line).take(3).toList();
      if (tags.isEmpty || tags.length > 2) continue;
      final dates = <LocalDateRun>[];
      for (final tag in tags) {
        final raw = tag[0]!;
        final attrs = _attributes(' ${raw.substring(1, raw.length - 1)}');
        void add(String? value) {
          if (value == null || value.isEmpty) return;
          final parts = value.split('T');
          dates.add(
            LocalDateRun(
              date: parts.first,
              time: parts.elementAtOrNull(1) ?? attrs['time'],
              timezone: attrs['timezone'],
              recurring: attrs['recurring'],
              fallbackText: value,
            ),
          );
        }

        add(attrs['date'] ?? attrs['from']);
        add(attrs['to']);
      }
      if (dates.isEmpty || dates.length > 2) continue;
      yield (
        title: line
            .replaceAll(_date, '')
            .replaceFirst(RegExp(r'\s*→\s*$'), '')
            .trim(),
        start: dates.first,
        end: dates.elementAtOrNull(1),
      );
    }
  }

  /// 只对解析器已经确定范围的独立块做投影，不扫描段落或代码围栏。
  static PluginBlockNode? fromSource(String id, String raw) {
    final open = _opening.firstMatch(raw);
    if (open == null) return null;
    final kind = PluginBlockKind.values.asNameMap()[open[1]!.toLowerCase()];
    if (kind == null) return null;
    final close = RegExp(
      r'^[ \t]*\[/' + kind.name + r'\]\s*$',
      multiLine: true,
      caseSensitive: false,
    ).allMatches(raw, open.end).lastOrNull;
    if (close == null || raw.substring(close.end).trim().isNotEmpty) {
      return null;
    }
    final attributes = _attributes(open[2]!);
    final body = raw
        .substring(open.end, close.start)
        .replaceFirst(RegExp(r'\n$'), '');
    return PluginBlockNode(
      id: id,
      kind: kind,
      attributes: Map.unmodifiable(attributes),
      source: raw,
      body: body,
      calendarRows:
          kind == PluginBlockKind.calendar && attributes['type'] == 'static'
          ? List.unmodifiable(_sourceRows(body))
          : const [],
    );
  }

  /// 仅改表单实际编辑的字段，保留未知选项、原有引号、顺序和正文空行。
  String updateSource(Map<String, String?> changes, {String? body}) {
    final edits = {...changes}
      ..removeWhere((key, value) => attributes[key] == value);
    final raw = source!;
    if (edits.isEmpty && (body == null || body == this.body)) return raw;
    final open = _opening.firstMatch(raw)!;
    final header = open[2]!.replaceAllMapped(_attribute, (match) {
      final key = match[1]!;
      if (!edits.containsKey(key)) return match[0]!;
      final value = edits.remove(key);
      return value == null ? '' : ' $key="$value"';
    });
    final end = raw.lastIndexOf(']', open.end - 1);
    final suffix = body == null || body == this.body
        ? raw.substring(end)
        : ']\n${body.isEmpty ? '' : '$body\n'}[/${kind.name}]';
    final extra = [
      for (final entry in edits.entries)
        if (entry.value != null) ' ${entry.key}="${entry.value}"',
    ].join();
    return '${raw.substring(0, end - open[2]!.length)}$header$extra$suffix';
  }

  @override
  bool operator ==(Object other) =>
      other is PluginBlockNode &&
      other.kind == kind &&
      other.source == source &&
      other.body == body &&
      listEquals(other.calendarRows, calendarRows) &&
      mapEquals(other.attributes, attributes);

  @override
  int get hashCode => Object.hash(
    kind,
    source,
    body,
    Object.hashAll(calendarRows),
    Object.hashAllUnordered(
      attributes.entries.map((e) => Object.hash(e.key, e.value)),
    ),
  );
}
