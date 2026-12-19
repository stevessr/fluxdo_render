/// 波次 4 回归测试：E15 容器壳上下文热区（QuoteFrame 左侧 12px 透明热区、
/// QuoteCardFrame 标题行单击选中与长按/右键菜单、SpoilerFrame 标题行长按/右键菜单）。
library;

import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/editor.dart';
import 'package:fluxdo_render/fluxdo_render.dart';
import 'package:fluxdo_render/src/editor/widget/editor_container_shell.dart';
import 'package:material_ui/material_ui.dart';

Widget _wrap(Widget child) => MaterialApp(
  home: Scaffold(
    body: Padding(
      padding: const EdgeInsets.all(24),
      child: child,
    ),
  ),
);

void main() {
  group('E15 EditorContainerShell 热区与选中（P2-09）', () {
    testWidgets('QuoteFrame 左侧 12px 透明热区支持长按与右键触发 onContextMenu，且嵌套互不重叠', (
      tester,
    ) async {
      var outerMenus = 0;
      var innerMenus = 0;

      await tester.pumpWidget(
        _wrap(
          EditorContainerShell(
            frame: const QuoteFrame(groupId: 'q_outer'),
            onContextMenu: () => outerMenus++,
            children: [
              EditorContainerShell(
                frame: const QuoteFrame(groupId: 'q_inner'),
                onContextMenu: () => innerMenus++,
                children: const [Text('嵌套引用正文')],
              ),
            ],
          ),
        ),
      );

      final hotspots = find.byKey(const ValueKey('quote-frame-context-hotspot'));
      expect(hotspots, findsNWidgets(2));

      final rects = [
        tester.getRect(hotspots.at(0)),
        tester.getRect(hotspots.at(1)),
      ]..sort((a, b) => a.left.compareTo(b.left));
      final outerRect = rects[0];
      final innerRect = rects[1];
      expect(outerRect.width, 12);
      expect(innerRect.width, 12);
      expect(outerRect.right <= innerRect.left, isTrue, reason: '嵌套引用热区互不重叠');

      // 外层长按
      await tester.longPressAt(outerRect.center);
      await tester.pump();
      expect(outerMenus, 1);
      expect(innerMenus, 0);

      // 外层桌面右键
      await tester.tapAt(outerRect.center, buttons: kSecondaryMouseButton);
      await tester.pump();
      expect(outerMenus, 2);
      expect(innerMenus, 0);

      // 内层长按与右键
      await tester.longPressAt(innerRect.center);
      await tester.pump();
      await tester.tapAt(innerRect.center, buttons: kSecondaryMouseButton);
      await tester.pump();
      expect(outerMenus, 2);
      expect(innerMenus, 2);
    });

    testWidgets('QuoteCardFrame 标题行支持单击选中整卡（独立 onSelect 或回退 onContextMenu）与长按/右键菜单', (
      tester,
    ) async {
      var selected = 0;
      var menus = 0;

      await tester.pumpWidget(
        _wrap(
          EditorContainerShell(
            frame: const QuoteCardFrame(groupId: 'qc1', username: 'alice'),
            onSelect: () => selected++,
            onContextMenu: () => menus++,
            children: const [Text('引用正文')],
          ),
        ),
      );

      final titleRow = find.byKey(const ValueKey('quote-card-title-row'));
      expect(titleRow, findsOneWidget);

      // 单击标题行选中整卡
      await tester.tap(titleRow);
      await tester.pump();
      expect(selected, 1);
      expect(menus, 0);

      // 长按与右键唤出上下文菜单
      await tester.longPress(titleRow);
      await tester.pump();
      expect(menus, 1);

      await tester.tap(titleRow, buttons: kSecondaryMouseButton);
      await tester.pump();
      expect(menus, 2);

      // 未传 onSelect 时，单击回退复用 onContextMenu（与 FluxdoEditor 现有接线兼容）
      var fallbackMenus = 0;
      await tester.pumpWidget(
        _wrap(
          EditorContainerShell(
            frame: const QuoteCardFrame(groupId: 'qc2', displayName: 'Bob'),
            onContextMenu: () => fallbackMenus++,
            children: const [Text('引用正文二')],
          ),
        ),
      );
      await tester.tap(find.byKey(const ValueKey('quote-card-title-row')));
      await tester.pump();
      expect(fallbackMenus, 1);
    });

    testWidgets('SpoilerFrame 标题行接入长按/右键 onContextMenu，未设 onSelect 时轻点不误弹', (
      tester,
    ) async {
      var menus = 0;

      await tester.pumpWidget(
        _wrap(
          EditorContainerShell(
            frame: const SpoilerFrame(groupId: 'sp1'),
            onContextMenu: () => menus++,
            children: const [Text('隐藏剧透内容')],
          ),
        ),
      );

      final titleRow = find.byKey(const ValueKey('spoiler-frame-title-row'));
      expect(titleRow, findsOneWidget);

      // 轻点不触发 onContextMenu
      await tester.tap(titleRow);
      await tester.pump();
      expect(menus, 0);

      // 长按触发 onContextMenu
      await tester.longPress(titleRow);
      await tester.pump();
      expect(menus, 1);

      // 右键触发 onContextMenu
      await tester.tap(titleRow, buttons: kSecondaryMouseButton);
      await tester.pump();
      expect(menus, 2);
    });

    testWidgets('DetailsFrame 与 CalloutFrame 标题行支持单击改标题与长按/右键菜单', (
      tester,
    ) async {
      var detailsTaps = 0;
      var detailsMenus = 0;
      var calloutTaps = 0;
      var calloutMenus = 0;

      await tester.pumpWidget(
        _wrap(
          Column(
            children: [
              EditorContainerShell(
                frame: const DetailsFrame(groupId: 'd1', summary: '展开详情'),
                onTitleTap: () => detailsTaps++,
                onContextMenu: () => detailsMenus++,
                children: const [Text('详情内容')],
              ),
              const SizedBox(height: 12),
              EditorContainerShell(
                frame: const CalloutFrame(
                  groupId: 'c1',
                  kind: CalloutKind.tip,
                  typeRaw: 'tip',
                  title: '提示标题',
                ),
                onTitleTap: () => calloutTaps++,
                onContextMenu: () => calloutMenus++,
                children: const [Text('提示内容')],
              ),
            ],
          ),
        ),
      );

      await tester.tap(find.text('展开详情'));
      await tester.pump();
      await tester.tap(find.text('展开详情'), buttons: kSecondaryMouseButton);
      await tester.pump();
      expect(detailsTaps, 1);
      expect(detailsMenus, 1);

      await tester.tap(find.text('提示标题'));
      await tester.pump();
      await tester.tap(find.text('提示标题'), buttons: kSecondaryMouseButton);
      await tester.pump();
      expect(calloutTaps, 1);
      expect(calloutMenus, 1);
    });

    testWidgets('FluxdoEditor 集成：单击 QuoteCardFrame 标题行与长按 QuoteFrame 左热区均可选中整容器并请求菜单', (
      tester,
    ) async {
      final state = EditorState(
        blocks: [
          TextBlock(
            id: 'b_card',
            content: EditableTextContent(text: '引用卡片内容'),
            containers: const [QuoteCardFrame(groupId: 'g_card', username: 'neo')],
          ),
          TextBlock(
            id: 'b_quote',
            content: EditableTextContent(text: '普通引用内容'),
            containers: const [QuoteFrame(groupId: 'g_quote')],
          ),
        ],
      );
      addTearDown(state.dispose);

      EditorObjectSelection? selected;
      final menuTargets = <EditorObjectTarget>[];

      await tester.pumpWidget(
        _wrap(
          FluxdoEditor(
            state: state,
            onObjectSelectionChanged: (s) => selected = s,
            onObjectMenuRequested: (req) => menuTargets.add(req.target),
          ),
        ),
      );
      await tester.pump();

      // 单击 QuoteCardFrame 标题行选中整卡并唤出对象菜单
      await tester.tap(find.text('neo:'));
      await tester.pump();
      expect(selected?.target, isA<EditorContainerTarget>());
      expect((selected!.target as EditorContainerTarget).groupId, 'g_card');
      expect(
        menuTargets.whereType<EditorContainerTarget>().last.groupId,
        'g_card',
      );

      // 长按 QuoteFrame 左 12px 透明热区选中整块引用并唤出对象菜单
      final hotspot = find.byKey(const ValueKey('quote-frame-context-hotspot'));
      expect(hotspot, findsOneWidget);
      await tester.longPress(hotspot);
      await tester.pump();
      expect((selected!.target as EditorContainerTarget).groupId, 'g_quote');
      expect(
        menuTargets.whereType<EditorContainerTarget>().last.groupId,
        'g_quote',
      );
    });
  });
}
