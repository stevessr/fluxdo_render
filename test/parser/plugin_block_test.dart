import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/editor.dart';
import 'package:fluxdo_render/fluxdo_render.dart';

void main() {
  test('编辑日历仅更新指定选项，隐藏选项、正文和空行原样保留', () {
    const raw =
        '[calendar type=static hiddenDays="2,6" fullDay=true]\n'
        '\n[date=2026-12-25] 假期\n\n[/calendar]';
    final node = PluginBlockNode.fromSource('a', raw)!;
    expect(node.kind, PluginBlockKind.calendar);
    expect(node.attributes['type'], 'static');
    expect(node.body, '\n[date=2026-12-25] 假期\n');
    expect(serializeIslandNode(node), raw);
    expect(node.updateSource({'type': 'static'}, body: node.body), raw);
    expect(
      node.updateSource({'type': 'dynamic', 'weekends': 'false'}),
      raw
          .replaceFirst('type=static', 'type="dynamic"')
          .replaceFirst('fullDay=true', 'fullDay=true weekends="false"'),
    );
    expect(
      node.updateSource({'fullDay': null}),
      raw.replaceFirst(' fullDay=true', ''),
    );
  });

  test('完整的独立标签才能成为可编辑对象', () {
    for (final source in [
      '<pre>[calendar]\n[/calendar]</pre>',
      '[calendar]\n[/timezones]',
      '[calendar]\n[/calendar]\n正文',
      '[other]\n[/other]',
    ]) {
      expect(PluginBlockNode.fromSource('a', source), isNull);
    }
  });

  test('正文保留群组时区、日历属性和活动的富文本内容', () {
    const html =
        '<div class="group-timezones" data-size="auto" data-group="staff"></div>'
        '<div class="discourse-calendar-wrap"><div class="calendar" '
        'data-calendar-type="static" data-calendar-default-timezone="undefined" '
        'data-weekends="false" data-calendar-default-view="dayGridMonth"></div></div>'
        '<div class="discourse-post-event" data-name="例会" data-start="2026-12-15 11:00">'
        '<p><strong>讨论</strong></p></div>';
    final nodes = ParagraphParser().parse(html);
    final plugins = nodes.whereType<PluginBlockNode>().toList();
    expect(plugins.map((e) => e.kind), [
      PluginBlockKind.timezones,
      PluginBlockKind.calendar,
      PluginBlockKind.event,
    ]);
    expect(plugins.first.attributes, {'group': 'staff', 'size': 'auto'});
    expect(plugins[1].attributes, {
      'type': 'static',
      'weekends': 'false',
      'defaultView': 'dayGridMonth',
    });
    expect(plugins.last.attributes['name'], '例会');
    expect(islandSerializable(plugins.last), isFalse);
    expect(nodes.last, isA<ParagraphNode>());
  });
  test('静态日历按换行提取日期范围和标题，保留无日期的说明', () {
    const html =
        '<div class="calendar" data-calendar-type="static"><p>'
        '<b>例会</b> <span class="discourse-local-date" data-date="2026-12-16" '
        'data-time="08:00" data-timezone="Asia/Shanghai"></span> → '
        '<span class="discourse-local-date" data-date="2026-12-16" data-time="09:00"></span>'
        '<br>放假 <span class="discourse-local-date" data-date="2026-12-17"></span>'
        '<br>保留这行</p></div>';
    final nodes = ParagraphParser().parse(html);
    final rows = (nodes.first as PluginBlockNode).calendarRows;
    expect(rows.map((e) => e.title), ['例会', '放假']);
    expect(rows.first.start.timezone, 'Asia/Shanghai');
    expect(rows.first.end?.time, '09:00');
    expect(rows.last.start.date, '2026-12-17');
    expect(rows.last.end, isNull);
    expect(nodes.length, 2);
    expect(
      ((nodes.last as ParagraphNode).inlines.single as TextRun).text,
      '保留这行',
    );
  });
  test('富文本日历保留属性、独立时间、范围及原始标签', () {
    const text =
        '[calendar type="static"]\n'
        '早会 [date="2026-12-16" time=08:00 timezone="Asia/Shanghai"]\n'
        '假期 [date-range from=2026-12-17T01:00 to=2026-12-18T18:00]\n'
        '项目 [date=2026-12-20] → [date=2026-12-23]\n[/calendar]';
    final node = PluginBlockNode.fromSource('c', text)!;
    expect(node.calendarRows.map((row) => row.title), ['早会', '假期', '项目']);
    expect(node.calendarRows.first.start.timezone, 'Asia/Shanghai');
    expect(node.calendarRows[1].end?.time, '18:00');
    expect(node.calendarRows.last.end?.date, '2026-12-23');
    expect(serializeIslandNode(node), text);
  });
}
