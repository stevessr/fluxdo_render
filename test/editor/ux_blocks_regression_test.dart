/// 三大子编辑器块（表格、代码块、公式/Mermaid/HTML 双态块）交互与 UI 回归测试：
/// - #284 P0-2 / P0-4：表格单元格可控撤销/重做栈、`UndoTextIntent`/`RedoTextIntent` 与 `onUndoExhausted` 贯通；
/// - #284 P0-3 / P0-1：表格按提交代次识别异步回声（免疫 `<br>`/`\<br>`、首尾空格、行内格式规范化与扩表）；
/// - #284 P0-5：表格上下文同步发布与 `revision` 仅在结构变更时递增；
/// - #284 P1-7：`EditorPreviewSourceBlock` 撤销耗尽贯通 `onUndoExhausted`；
/// - #284 P1-8：三大子块全部退出路径明确归还焦点给主编辑器（消灭 `_ModalScopeState` 焦点黑洞）；
/// - #283 P1-6 / P1-7 / P1-9：表格四角圆角蓝框、把手/加条对比度、紧凑表格操作胶囊、窄屏横滑右侧渐隐、代码块顶栏与源码双态块卡片精修。
library;

import 'dart:async' show Completer;

import 'package:flutter/foundation.dart' show debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fluxdo_render/editor.dart';
import 'package:fluxdo_render/fluxdo_render.dart';
import 'package:fluxdo_render/src/editor/widget/editor_table_grid.dart';
import 'package:material_ui/material_ui.dart';

TableNode _buildTable({
  String id = 'tbl_ux',
  bool hasHeader = true,
  List<TextAlign?> alignments = const [],
  required List<List<String>> rows,
}) {
  final colCount = rows.isEmpty ? 0 : rows.first.length;
  return TableNode(
    id: id,
    columnCount: colCount,
    hasHeader: hasHeader,
    rowSourceIds: [for (var r = 0; r < rows.length; r++) 'row-$r'],
    rows: [
      for (var r = 0; r < rows.length; r++)
        [
          for (var c = 0; c < rows[r].length; c++)
            TableCellData(
              sourceId: 'cell-$r-$c',
              isHeader: hasHeader && r == 0,
              alignment: c < alignments.length ? alignments[c] : null,
              children: [
                ParagraphNode(
                  id: 'p-$r-$c',
                  inlines: rows[r][c].isEmpty ? const [] : [TextRun(rows[r][c])],
                ),
              ],
            ),
        ],
    ],
  );
}

Future<void> _sendPrimaryCombo(
  WidgetTester tester,
  LogicalKeyboardKey key, {
  bool mac = false,
  bool shift = false,
  bool alt = false,
}) async {
  final mod = mac
      ? LogicalKeyboardKey.metaLeft
      : LogicalKeyboardKey.controlLeft;
  await tester.sendKeyDownEvent(mod);
  if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
  if (alt) await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
  await tester.sendKeyDownEvent(key);
  await tester.sendKeyUpEvent(key);
  if (alt) await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
  if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
  await tester.sendKeyUpEvent(mod);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // =========================================================================
  // 1. #284 P0-2 & P0-4：表格格内可控撤销/重做栈与 Actions Intent 协议
  // =========================================================================
  group('#284 P0-2 / P0-4: 表格单元格格内撤销重做与主栈贯通', () {
    testWidgets('格内修改按 Ctrl+Z 先撤回输入，支持 Ctrl+Shift+Z / Ctrl+Y 重做，回到初始快照再贯通主栈', (
      tester,
    ) async {
      final committed = <String>[];
      var undoExhaustedCount = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: EditorTableGrid(
              node: _buildTable(
                rows: const [
                  ['H1', 'H2'],
                  ['C1', 'C2'],
                ],
              ),
              onChanged: committed.add,
              onUndoExhausted: () => undoExhaustedCount++,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('H1'));
      await tester.pumpAndSettle();

      EditableText currentField() =>
          tester.widget<EditableText>(find.byType(EditableText));

      // 修改内容：H1 -> H1-edited
      await tester.enterText(find.byType(EditableText), 'H1-edited');
      await tester.pump();
      expect(currentField().controller.text, 'H1-edited');

      // Shift+Enter 插入 <br> 作为独立一步撤销点
      currentField().controller.selection = TextSelection.collapsed(
        offset: currentField().controller.text.length,
      );
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pump();
      expect(currentField().controller.text, 'H1-edited<br>');

      // 第 1 次 Ctrl+Z：撤回 <br>
      await _sendPrimaryCombo(tester, LogicalKeyboardKey.keyZ);
      await tester.pump();
      expect(currentField().controller.text, 'H1-edited');
      expect(undoExhaustedCount, 0);

      // Ctrl+Shift+Z 重做回 H1-edited<br>
      await _sendPrimaryCombo(tester, LogicalKeyboardKey.keyZ, shift: true);
      await tester.pump();
      expect(currentField().controller.text, 'H1-edited<br>');

      // 再撤两次：先回 H1-edited，再回初始快照 H1
      await _sendPrimaryCombo(tester, LogicalKeyboardKey.keyZ);
      await tester.pump();
      expect(currentField().controller.text, 'H1-edited');

      // Ctrl+Y（非 macOS）同样可重做
      await _sendPrimaryCombo(tester, LogicalKeyboardKey.keyY);
      await tester.pump();
      expect(currentField().controller.text, 'H1-edited<br>');

      await _sendPrimaryCombo(tester, LogicalKeyboardKey.keyZ);
      await tester.pump();
      await _sendPrimaryCombo(tester, LogicalKeyboardKey.keyZ);
      await tester.pump();
      expect(currentField().controller.text, 'H1');
      expect(undoExhaustedCount, 0);
      expect(find.byType(EditableText), findsOneWidget);

      // 已回到初始快照，再按一次 Ctrl+Z：退出编辑态、不产生空提交、贯通主撤销栈
      await _sendPrimaryCombo(tester, LogicalKeyboardKey.keyZ);
      await tester.pumpAndSettle();
      expect(undoExhaustedCount, 1);
      expect(committed, isEmpty);
      expect(find.byType(EditableText), findsNothing);
    });

    testWidgets('Actions.maybeInvoke<UndoTextIntent/RedoTextIntent> 可衔接桌面工具栏撤销重做', (
      tester,
    ) async {
      var undoExhaustedCount = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: EditorTableGrid(
              node: _buildTable(
                rows: const [
                  ['A', 'B'],
                ],
              ),
              onChanged: (_) {},
              onUndoExhausted: () => undoExhaustedCount++,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('A'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(EditableText), 'A-modified');
      await tester.pump();

      final focusCtx = FocusManager.instance.primaryFocus!.context!;
      // 调用标准 UndoTextIntent：先撤格内修改，返回 true（非 null）
      final undoRes1 = Actions.maybeInvoke<UndoTextIntent>(
        focusCtx,
        const UndoTextIntent(SelectionChangedCause.keyboard),
      );
      await tester.pump();
      expect(undoRes1, isTrue);
      expect(
        tester.widget<EditableText>(find.byType(EditableText)).controller.text,
        'A',
      );
      expect(undoExhaustedCount, 0);

      // 调用标准 RedoTextIntent：重做回 A-modified
      final redoRes = Actions.maybeInvoke<RedoTextIntent>(
        FocusManager.instance.primaryFocus!.context!,
        const RedoTextIntent(SelectionChangedCause.keyboard),
      );
      await tester.pump();
      expect(redoRes, isTrue);
      expect(
        tester.widget<EditableText>(find.byType(EditableText)).controller.text,
        'A-modified',
      );

      // 连续两次 UndoTextIntent：第 1 次回初始快照，第 2 次退出并贯通 onUndoExhausted
      Actions.maybeInvoke<UndoTextIntent>(
        FocusManager.instance.primaryFocus!.context!,
        const UndoTextIntent(SelectionChangedCause.keyboard),
      );
      await tester.pump();
      expect(undoExhaustedCount, 0);

      final undoExhaustedRes = Actions.maybeInvoke<UndoTextIntent>(
        FocusManager.instance.primaryFocus!.context!,
        const UndoTextIntent(SelectionChangedCause.keyboard),
      );
      await tester.pumpAndSettle();
      expect(undoExhaustedRes, isTrue);
      expect(undoExhaustedCount, 1);
      expect(find.byType(EditableText), findsNothing);
    });
  });

  // =========================================================================
  // 2. #284 P0-3 & P0-1：按提交代次匹配异步回声（免疫规范化与连续切格/扩表）
  // =========================================================================
  group('#284 P0-3 / P0-1: 表格本地提交代次回声识别', () {
    testWidgets('Shift+Enter 插 <br> 后 Tab 切下一格，异步回声经 cook 规范化不踢出新格不丢稿', (
      tester,
    ) async {
      var node = _buildTable(
        rows: const [
          ['H1', 'H2'],
          ['C1', 'C2'],
        ],
      );
      final commitCompleter = Completer<bool>();
      late StateSetter hostSetState;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                hostSetState = setState;
                return EditorTableGrid(
                  node: node,
                  onChanged: (_) {},
                  commitEditing: (md) => commitCompleter.future,
                );
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // (0,0) 插 <br> 后按 Tab 切到 (0,1)
      await tester.tap(find.text('H1'));
      await tester.pumpAndSettle();
      final ctrl = tester
          .widget<EditableText>(find.byType(EditableText))
          .controller;
      ctrl.selection = TextSelection.collapsed(offset: ctrl.text.length);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.enter);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pump();
      expect(ctrl.text, 'H1<br>');

      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();

      // 用户已在新格 (0,1) 开始输入
      await tester.enterText(find.byType(EditableText), '正在写第二格');
      await tester.pump();

      // 模拟异步 cook 将 H1<br> 规范化重写为不同 Markdown 字符串（如 H1\<br> 且去空格）并回写节点
      hostSetState(() {
        node = _buildTable(
          rows: const [
            [r'H1\<br>', 'H2'],
            ['C1', 'C2'],
          ],
        );
      });
      commitCompleter.complete(true);
      await tester.pumpAndSettle();

      // 新格编辑态、焦点与草稿必须完好保留
      expect(find.byType(EditableText), findsOneWidget);
      final fieldAfterEcho = tester.widget<EditableText>(
        find.byType(EditableText),
      );
      expect(fieldAfterEcho.controller.text, '正在写第二格');
      expect(fieldAfterEcho.focusNode.hasFocus, isTrue);
    });

    testWidgets('连续快速两次提交，旧提交被版本淘汰返回 false 不回滚覆盖新提交，新提交回声正常保留焦点', (
      tester,
    ) async {
      var node = _buildTable(
        rows: const [
          ['H1', 'H2'],
          ['C1', 'C2'],
        ],
      );
      final completers = <Completer<bool>>[];
      late StateSetter hostSetState;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                hostSetState = setState;
                return EditorTableGrid(
                  node: node,
                  onChanged: (_) {},
                  commitEditing: (_) {
                    final c = Completer<bool>();
                    completers.add(c);
                    return c.future;
                  },
                );
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 改 (0,0) -> Tab 到 (0,1)（发起 commit #1）
      await tester.tap(find.text('H1'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(EditableText), '新H1');
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      expect(completers.length, 1);

      // 不等 #1 返回，立刻改 (0,1) -> Tab 到 (1,0)（发起 commit #2）
      await tester.enterText(find.byType(EditableText), '新H2');
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      expect(completers.length, 2);

      // 在 (1,0) 继续打字
      await tester.enterText(find.byType(EditableText), '正在写C1');
      await tester.pump();

      // commit #1 被宿主版本淘汰返回 false：绝不能回滚 _cells 或破坏 (1,0)
      completers[0].complete(false);
      await tester.pumpAndSettle();
      expect(find.text('新H1'), findsOneWidget);
      expect(find.text('新H2'), findsOneWidget);
      expect(
        tester.widget<EditableText>(find.byType(EditableText)).controller.text,
        '正在写C1',
      );

      // commit #2 异步回写规范化节点并返回 true：(1,0) 保持编辑态不丢稿
      hostSetState(() {
        node = _buildTable(
          rows: const [
            ['新H1', '新H2'],
            ['C1', 'C2'],
          ],
        );
      });
      completers[1].complete(true);
      await tester.pumpAndSettle();
      expect(find.byType(EditableText), findsOneWidget);
      expect(
        tester.widget<EditableText>(find.byType(EditableText)).controller.text,
        '正在写C1',
      );
    });

    testWidgets('单元格粘贴 TSV 扩表经异步 commitEditing 回写新尺寸 TableNode 后保留目标格编辑态并递增 revision', (
      tester,
    ) async {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.getData') {
            return {'text': 'A\tB\tC\nD\tE\tF'};
          }
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );

      var node = _buildTable(
        rows: const [
          ['H1', 'H2'],
          ['C1', 'C2'],
        ],
      );
      final commitCompleter = Completer<bool>();
      EditorTableContext? ctx;
      late StateSetter hostSetState;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                hostSetState = setState;
                return EditorTableGrid(
                  node: node,
                  onChanged: (_) {},
                  commitEditing: (_) => commitCompleter.future,
                  onEditingContextChanged: (v) => ctx = v,
                );
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('C2'));
      await tester.pumpAndSettle();
      final revBeforePaste = ctx!.revision;

      // 在 (1,1) 粘贴 2x3 TSV -> 扩成 3x4，落点 (2,3)
      await _sendPrimaryCombo(tester, LogicalKeyboardKey.keyV);
      await tester.pumpAndSettle();
      expect(ctx!.rows, 3);
      expect(ctx!.columns, 4);
      expect(ctx!.revision, greaterThan(revBeforePaste));
      expect(
        tester.widget<EditableText>(find.byType(EditableText)).controller.text,
        'F',
      );

      // 在回声到达前追加打字
      await tester.enterText(find.byType(EditableText), 'F-extra');
      await tester.pump();

      // 异步扩表回声到达
      hostSetState(() {
        node = _buildTable(
          rows: const [
            ['H1', 'H2', '', ''],
            ['C1', 'A', 'B', 'C'],
            ['', 'D', 'E', 'F'],
          ],
        );
      });
      commitCompleter.complete(true);
      await tester.pumpAndSettle();

      expect(find.byType(EditableText), findsOneWidget);
      expect(
        tester.widget<EditableText>(find.byType(EditableText)).controller.text,
        'F-extra',
      );
    });

    testWidgets('规范化后新旧节点完全相等未触发 didUpdateWidget，两帧后自动清理确认令牌不影响后续外部 Undo', (
      tester,
    ) async {
      var node = _buildTable(
        rows: const [
          ['H1', 'H2'],
        ],
      );
      late StateSetter hostSetState;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                hostSetState = setState;
                return EditorTableGrid(
                  node: node,
                  onChanged: (_) {},
                  // 模拟 cook 把 'H1 ' trim 回 'H1'，未更新 node 直接返回 true
                  commitEditing: (_) async => true,
                );
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('H1'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(EditableText), 'H1 ');
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      await tester.pump();
      await tester.pump();

      // 此时确认令牌已清理；后续真正的外部 Undo 替换节点必须退出编辑态并同步
      hostSetState(() {
        node = _buildTable(
          rows: const [
            ['旧H1', '旧H2'],
          ],
        );
      });
      await tester.pumpAndSettle();
      expect(find.byType(EditableText), findsNothing);
      expect(find.text('旧H1'), findsOneWidget);
    });
  });

  // =========================================================================
  // 3. #284 P0-5：上下文同步发布与纯打字不递增 revision
  // =========================================================================
  group('#284 P0-5: 表格上下文同步发布与结构 revision 契约', () {
    testWidgets('格内打字同步更新上下文且不递增 revision，紧接执行结构操作不报 stale', (
      tester,
    ) async {
      var node = _buildTable(
        rows: const [
          ['', ''],
          ['C1', 'C2'],
        ],
      );
      final published = <EditorTableContext?>[];
      late StateSetter hostSetState;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) {
                hostSetState = setState;
                return EditorTableGrid(
                  node: node,
                  onChanged: (_) {},
                  onNodeChanged: (next) => hostSetState(() => node = next),
                  commitEditing: (_) async => true,
                  onEditingContextChanged: published.add,
                );
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 点击空首格，立刻拿到初始上下文
      await tester.tap(find.text(' ').first);
      await tester.pumpAndSettle();
      final beforeTyping = published.last!;
      expect(beforeTyping.cell, (0, 0));
      expect(beforeTyping.rowHasContent, isFalse);

      // 格内打字：无需额外等待两帧，同步即可拿到最新 rowHasContent 且 revision 保持不变
      await tester.enterText(find.byType(EditableText), '新表头');
      final afterTyping = published.last!;
      expect(afterTyping.rowHasContent, isTrue);
      expect(
        afterTyping.revision,
        beforeTyping.revision,
        reason: '纯格内打字不得递增结构 revision',
      );

      // 紧接着用改字前持有的上下文快照执行下方插行，不得因 revision 漂移返回 stale
      final actionFuture = beforeTyping.execute(EditorTableAction.rowAfter);
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(await actionFuture, EditorTableActionResult.success);
      expect(node.rows.length, 3);
      expect(
        published.last!.revision,
        greaterThan(beforeTyping.revision),
        reason: '插行结构变更后 revision 必须递增',
      );
    });
  });

  // =========================================================================
  // 4. #284 P1-7：EditorPreviewSourceBlock 撤销耗尽贯通 onUndoExhausted
  // =========================================================================
  group('#284 P1-7: EditorPreviewSourceBlock 撤销耗尽贯通主撤销栈', () {
    testWidgets('未改动或回到初始快照按 Cmd/Ctrl+Z 退出并回调 onUndoExhausted，有修改/composing/Shift 时保护', (
      tester,
    ) async {
      final committed = <String>[];
      var undoExhaustedCount = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: EditorPreviewSourceBlock(
              title: '公式',
              language: 'latex',
              source: '\$\$\nE=mc^2\n\$\$',
              autoEdit: true,
              previewChild: const Text('公式预览'),
              onCommit: (src) async {
                committed.add(src);
                return true;
              },
              onUndoExhausted: () => undoExhaustedCount++,
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(find.byKey(kPreviewSourceTextFieldKey), findsOneWidget);

      // 1) autoEdit 进入编辑态未修改直接按 Ctrl+Z：退出编辑态、不提交、触发 onUndoExhausted
      await _sendPrimaryCombo(tester, LogicalKeyboardKey.keyZ);
      await tester.pumpAndSettle();
      expect(undoExhaustedCount, 1);
      expect(committed, isEmpty);
      expect(find.byKey(kPreviewSourceTextFieldKey), findsNothing);

      // 2) 重新进入编辑态修改源码后按 Ctrl+Z：未回初始态前不误触发 onUndoExhausted
      await tester.tap(find.byKey(kPreviewSourceEditButtonKey));
      await tester.pumpAndSettle();
      final fieldFinder = find.descendant(
        of: find.byKey(kPreviewSourceTextFieldKey),
        matching: find.byType(TextField),
      );
      await tester.enterText(fieldFinder, '\$\$\na^2+b^2=c^2\n\$\$');
      await tester.pump();
      await _sendPrimaryCombo(tester, LogicalKeyboardKey.keyZ);
      await tester.pump();
      expect(undoExhaustedCount, 1);
      expect(find.byKey(kPreviewSourceTextFieldKey), findsOneWidget);

      // 3) composing 态与 Ctrl+Shift+Z 保护
      final ctrl = tester.widget<TextField>(fieldFinder).controller!;
      ctrl.value = const TextEditingValue(
        text: '\$\$\nE=mc^2\n\$\$',
        selection: TextSelection.collapsed(offset: 12),
        composing: TextRange(start: 0, end: 2),
      );
      await _sendPrimaryCombo(tester, LogicalKeyboardKey.keyZ);
      await tester.pump();
      expect(undoExhaustedCount, 1);

      ctrl.value = const TextEditingValue(
        text: '\$\$\nE=mc^2\n\$\$',
        selection: TextSelection.collapsed(offset: 12),
      );
      await _sendPrimaryCombo(tester, LogicalKeyboardKey.keyZ, shift: true);
      await tester.pump();
      expect(undoExhaustedCount, 1);

      // 4) 回到初始快照且无 composing：按 Ctrl+Z 退出并触发 onUndoExhausted
      await _sendPrimaryCombo(tester, LogicalKeyboardKey.keyZ);
      await tester.pumpAndSettle();
      expect(undoExhaustedCount, 2);
      expect(committed, isEmpty);
      expect(find.byKey(kPreviewSourceTextFieldKey), findsNothing);
    });

    testWidgets('macOS Cmd+Z 在 EditorPreviewSourceBlock 同样触发 onUndoExhausted', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);

      var undoExhaustedCount = 0;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: EditorPreviewSourceBlock(
              title: '公式',
              language: 'latex',
              source: '\$\$\nx\n\$\$',
              autoEdit: true,
              onCommit: (_) async => true,
              onUndoExhausted: () => undoExhaustedCount++,
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      await _sendPrimaryCombo(tester, LogicalKeyboardKey.keyZ, mac: true);
      await tester.pumpAndSettle();
      expect(undoExhaustedCount, 1);
      expect(find.byKey(kPreviewSourceTextFieldKey), findsNothing);
    });
  });

  // =========================================================================
  // 5. #284 P1-8：三大子块全部退出路径明确归还焦点给主编辑器（消灭焦点黑洞）
  // =========================================================================
  group('#284 P1-8: 三大子块退出焦点归还主编辑器', () {
    testWidgets('表格 Esc 取消与 Enter 提交均将 primaryFocus 归还主编辑器而非 FocusScope', (
      tester,
    ) async {
      final editorFocus = FocusNode(debugLabel: 'HostEditor-Table');
      final state = EditorState(
        blocks: [
          TextBlock(id: 'p_top', content: EditableTextContent(text: '上文')),
          IslandBlock(
            id: 'isl_tbl',
            node: _buildTable(
              rows: const [
                ['H1', 'H2'],
                ['C1', 'C2'],
              ],
            ),
          ),
          TextBlock(id: 'p_bot', content: EditableTextContent(text: '下文')),
        ],
      );
      addTearDown(() {
        editorFocus.dispose();
        state.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: FluxdoEditor(
                state: state,
                focusNode: editorFocus,
                autofocus: true,
                onTableEdited: (_, _) {},
                onTableCommit: (block, md) async => true,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // (a) 点进首格改字后按 Esc 取消 -> 主编辑器重获 primaryFocus
      await tester.tap(find.text('H1'));
      await tester.pumpAndSettle();
      expect(editorFocus.hasPrimaryFocus, isFalse);

      await tester.enterText(find.byType(EditableText), '取消稿');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();

      expect(find.byType(EditableText), findsNothing);
      expect(
        editorFocus.hasPrimaryFocus,
        isTrue,
        reason: '表格 Esc 取消后焦点必须归还主编辑器',
      );
      expect(FocusManager.instance.primaryFocus, same(editorFocus));

      // (b) 再次点进首格改字后按 Enter 提交 -> 主编辑器重获 primaryFocus
      await tester.tap(find.text('H1'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(EditableText), 'H1-提交');
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();

      expect(find.byType(EditableText), findsNothing);
      expect(
        editorFocus.hasPrimaryFocus,
        isTrue,
        reason: '表格 Enter 提交后焦点必须归还主编辑器',
      );
      expect(FocusManager.instance.primaryFocus, same(editorFocus));
    });

    testWidgets('代码块 Esc 取消与语言框 Enter 提交（含改 mermaid 切双态块）均归还主编辑器焦点', (
      tester,
    ) async {
      final editorFocus = FocusNode(debugLabel: 'HostEditor-Code');
      final state = EditorState(
        blocks: [
          TextBlock(id: 'p_top', content: EditableTextContent(text: '上文')),
          const IslandBlock(
            id: 'isl_code',
            node: CodeBlockNode(
              id: 'n_code',
              code: 'graph TD;\n  A-->B;',
              language: 'dart',
            ),
          ),
        ],
      );
      addTearDown(() {
        editorFocus.dispose();
        state.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: FluxdoEditor(
                state: state,
                focusNode: editorFocus,
                autofocus: true,
                onCodeBlockEdited: (block, code, lang) {
                  state.updateIslandNode(
                    block.id,
                    CodeBlockNode(
                      id: block.node.id,
                      code: code,
                      language: lang,
                    ),
                  );
                },
                onPreviewSourceCommit: (_, _) async => true,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // (a) 代码块 Esc 取消 -> 焦点归还主编辑器
      await tester.tap(find.text('graph TD;\n  A-->B;'));
      await tester.pumpAndSettle();
      expect(editorFocus.hasPrimaryFocus, isFalse);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(
        editorFocus.hasPrimaryFocus,
        isTrue,
        reason: '代码块 Esc 取消后焦点必须归还主编辑器',
      );

      // (b) 语言框改为 mermaid 按 Enter 提交，代码块实时切换为 EditorPreviewSourceBlock -> 焦点归还主编辑器
      await tester.tap(find.text('graph TD;\n  A-->B;'));
      await tester.pumpAndSettle();
      final langField = find.byWidgetPredicate(
        (w) => w is TextField && w.controller?.text == 'dart',
      );
      await tester.tap(langField);
      await tester.pump();
      await tester.enterText(langField, 'mermaid');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();

      expect(find.byType(EditorCodeBlock), findsNothing);
      expect(find.byType(EditorPreviewSourceBlock), findsOneWidget);
      expect(
        editorFocus.hasPrimaryFocus,
        isTrue,
        reason: '代码块语言改 mermaid 切换为双态块后，焦点必须留在主编辑器而非 FocusScope',
      );
      expect(FocusManager.instance.primaryFocus, same(editorFocus));
    });

    testWidgets('公式双态块 Esc 取消、Ctrl+Enter 提交、点应用及空源码原子删块均归还主编辑器焦点，且外部点击不抢焦', (
      tester,
    ) async {
      final editorFocus = FocusNode(debugLabel: 'HostEditor-Preview');
      final externalTitleFocus = FocusNode(debugLabel: 'ExternalTitle');
      final state = EditorState(
        blocks: [
          TextBlock(id: 'p_top', content: EditableTextContent(text: '上文')),
          const IslandBlock(
            id: 'isl_math',
            node: MathBlockNode(id: 'n_math', latex: 'E=mc^2'),
          ),
          TextBlock(id: 'p_bot', content: EditableTextContent(text: '下文')),
        ],
      );
      addTearDown(() {
        editorFocus.dispose();
        externalTitleFocus.dispose();
        state.dispose();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: Column(
                children: [
                  TextField(
                    key: const ValueKey('external-title'),
                    focusNode: externalTitleFocus,
                  ),
                  FluxdoEditor(
                    state: state,
                    focusNode: editorFocus,
                    autofocus: true,
                    previewSourceExtractor: (block) => switch (block.node) {
                      MathBlockNode(:final latex) => latex,
                      _ => '',
                    },
                    onPreviewSourceCommit: (block, source) async {
                      if (source.trim().isEmpty) {
                        state.runAtomicEdit(() {
                          state.updateSelection(
                            EditorSelection(
                              base: EditorPosition(blockId: block.id, offset: 0),
                              extent: EditorPosition(
                                blockId: block.id,
                                offset: 1,
                              ),
                            ),
                          );
                          state.deleteSelection();
                        });
                        return true;
                      }
                      state.updateIslandNode(
                        block.id,
                        MathBlockNode(id: block.node.id, latex: source),
                      );
                      return true;
                    },
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // (a) Esc 取消 -> 焦点归还主编辑器
      await tester.tap(find.byKey(kPreviewSourceEditButtonKey));
      await tester.pumpAndSettle();
      expect(editorFocus.hasPrimaryFocus, isFalse);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(editorFocus.hasPrimaryFocus, isTrue);

      // (b) Ctrl+Enter 提交 -> 焦点归还主编辑器
      await tester.tap(find.byKey(kPreviewSourceEditButtonKey));
      await tester.pumpAndSettle();
      final sourceField = find.descendant(
        of: find.byKey(kPreviewSourceTextFieldKey),
        matching: find.byType(TextField),
      );
      await tester.enterText(sourceField, 'a+b=c');
      await tester.pump();
      await _sendPrimaryCombo(tester, LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.byKey(kPreviewSourceTextFieldKey), findsNothing);
      expect(editorFocus.hasPrimaryFocus, isTrue);

      // (c) 外部标题框主动请求焦点触发失焦提交：绝不可抢走外部标题框的焦点
      await tester.tap(find.byKey(kPreviewSourceEditButtonKey));
      await tester.pumpAndSettle();
      await tester.enterText(sourceField, 'x+y=z');
      await tester.pump();
      externalTitleFocus.requestFocus();
      await tester.pumpAndSettle();
      expect(find.byKey(kPreviewSourceTextFieldKey), findsNothing);
      expect(externalTitleFocus.hasPrimaryFocus, isTrue);
      expect(editorFocus.hasPrimaryFocus, isFalse);

      // (d) 清空源码点击「应用」原子删块 -> 组件已卸载，焦点仍准确归还主编辑器
      await tester.tap(find.byKey(kPreviewSourceEditButtonKey));
      await tester.pumpAndSettle();
      await tester.enterText(sourceField, '   ');
      await tester.pump();
      await tester.tap(find.byKey(kPreviewSourceApplyButtonKey));
      await tester.pumpAndSettle();

      expect(find.byType(EditorPreviewSourceBlock), findsNothing);
      expect(state.blocks.whereType<IslandBlock>(), isEmpty);
      expect(
        editorFocus.hasPrimaryFocus,
        isTrue,
        reason: '空源码点应用原子删块后焦点必须归还主编辑器',
      );
      expect(FocusManager.instance.primaryFocus, same(editorFocus));
    });
  });

  // =========================================================================
  // 6. #283 P1-6 / P1-7 / P1-9：三大块视觉、圆角、对比度与横滑渐隐
  // =========================================================================
  group('#283 P1-6 / P1-7 / P1-9: 三大子块 UI 视觉与横滑提示回归', () {
    testWidgets('表格四角聚焦蓝框匹配外圆角、紧凑表格操作胶囊、边缘加条描边与横滑右侧渐隐显隐规则', (
      tester,
    ) async {
      // 1) 窄屏 320px 渲染 4 列表格（531px > 320px）：右侧渐隐出现，滚至最右端后消失
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 320,
              child: EditorTableGrid(
                node: _buildTable(
                  rows: const [
                    ['H1', 'H2', 'H3', 'H4'],
                    ['C1', 'C2', 'C3', 'C4'],
                  ],
                ),
                selected: true,
                onChanged: (_) {},
                onContextMenu: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 表格操作紧凑胶囊高度 < 36px（不再是 48px 漂浮蓝字按钮）
      final capsuleFinder = find.byKey(const ValueKey('table-actions-capsule'));
      expect(capsuleFinder, findsOneWidget);
      expect(tester.getSize(capsuleFinder).height, lessThan(36));

      // 窄屏溢出时显示右侧渐隐提示
      expect(
        find.byKey(const ValueKey('table-horizontal-right-fade')),
        findsOneWidget,
      );

      // 点击首格 (0,0)：焦点蓝框左上角精确同步 radius(8)，其余三角为 Radius.zero
      await tester.tap(find.text('H1'));
      await tester.pumpAndSettle();
      final cellBox = tester.widget<Container>(
        find.byKey(const ValueKey('table-editing-cell-box')),
      );
      final shapeDec = cellBox.decoration as ShapeDecoration;
      final rse = shapeDec.shape as RoundedSuperellipseBorder;
      final br = rse.borderRadius.resolve(TextDirection.ltr);
      expect(br.topLeft, const Radius.circular(8));
      expect(br.topRight, Radius.zero);
      expect(br.bottomLeft, Radius.zero);
      expect(br.bottomRight, Radius.zero);

      // 边缘加行条带非零细描边
      final addRowDecorated = tester
          .widgetList<Container>(
            find.descendant(
              of: find.byKey(const ValueKey('table-edge-add-row')),
              matching: find.byType(Container),
            ),
          )
          .firstWhere((c) => c.decoration is ShapeDecoration);
      final addBarShape =
          (addRowDecorated.decoration as ShapeDecoration).shape
              as RoundedSuperellipseBorder;
      expect(addBarShape.side, isNot(BorderSide.none));

      // 横向滚到最右端：右侧渐隐提示消失
      final scroller = tester.widget<SingleChildScrollView>(
        find.byType(SingleChildScrollView).first,
      );
      scroller.controller!.jumpTo(scroller.controller!.position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('table-horizontal-right-fade')),
        findsNothing,
      );

      // 2) 桌面宽屏 800px 渲染 2 列表格（未溢出）：不显示右侧渐隐提示
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 800,
              child: EditorTableGrid(
                node: _buildTable(
                  rows: const [
                    ['H1', 'H2'],
                    ['C1', 'C2'],
                  ],
                ),
                onChanged: (_) {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('table-horizontal-right-fade')),
        findsNothing,
      );
    });

    testWidgets('代码块顶栏紧凑按钮尺寸与语言标签样式 + 双态预览块源码圆角区/FilledButton/预览提示对比度', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Column(
              children: [
                EditorCodeBlock(
                  node: const CodeBlockNode(
                    id: 'c_ui',
                    code: 'void main() {}',
                    language: 'dart',
                  ),
                  onChanged: (_, _) {},
                  onContextMenu: () {},
                ),
                EditorPreviewSourceBlock(
                  title: '公式',
                  language: 'latex',
                  source: '\$\$\nE=mc^2\n\$\$',
                  autoEdit: true,
                  previewChild: const Text('预览'),
                  onCommit: (_) async => true,
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 1) 代码块顶栏 more_horiz 紧凑尺寸 <= 36x32，语言标签 fontSize 12 & w600
      final codeMoreBtn = find.byTooltip('代码块操作');
      expect(codeMoreBtn, findsOneWidget);
      final btnSize = tester.getSize(codeMoreBtn);
      expect(btnSize.width, lessThanOrEqualTo(36));
      expect(btnSize.height, lessThanOrEqualTo(32));

      final langText = tester.widget<Text>(find.text('DART'));
      expect(langText.style?.fontSize, 12);
      expect(langText.style?.fontWeight, FontWeight.w600);

      // 2) 双态预览块：「应用」使用主色 FilledButton，源码输入区具 6px 圆角且关闭默认直角填充
      final applyBtn = tester.widget<FilledButton>(
        find.byKey(kPreviewSourceApplyButtonKey),
      );
      expect(applyBtn, isA<FilledButton>());

      final inputSurface = tester.widget<DecoratedBox>(
        find.byKey(const ValueKey('preview-source-input-surface')),
      );
      final inputShape =
          (inputSurface.decoration as ShapeDecoration).shape
              as RoundedSuperellipseBorder;
      expect(
        inputShape.borderRadius.resolve(TextDirection.ltr),
        const BorderRadius.all(Radius.circular(6)),
      );

      final sourceTf = tester.widget<TextField>(
        find.descendant(
          of: find.byKey(kPreviewSourceTextFieldKey),
          matching: find.byType(TextField),
        ),
      );
      expect(sourceTf.decoration?.filled, isFalse);

      // 「当前预览（应用后更新）」字号 11、alpha ~0.85
      final previewHint = tester.widget<Text>(find.text('当前预览（应用后更新）'));
      expect(previewHint.style?.fontSize, 11);
      expect(previewHint.style?.color?.a, closeTo(0.85, 0.02));

      // 编辑态外层蓝框必须在 foreground 层绘制，防止下半截被冻结预览区底色遮断
      final editingCardBorder = tester.widget<DecoratedBox>(
        find.byKey(const ValueKey('preview-source-editing-card')),
      );
      expect(editingCardBorder.position, DecorationPosition.foreground);
      final cardShape =
          (editingCardBorder.decoration as ShapeDecoration).shape
              as RoundedSuperellipseBorder;
      expect(cardShape.side.width, 1.5);
    });

    testWidgets('#298 P0 回归：onEditingContextChanged 非空且无 structureControlsBuilder、无 hover 指针时桌面把手与 + 条仍完整渲染', (
      tester,
    ) async {
      // 测试环境默认 mouseIsConnected == false（无外接鼠标/键盘直进桌面表格场景）
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 600,
              child: EditorTableGrid(
                node: _buildTable(
                  rows: const [
                    ['H1', 'H2'],
                    ['C1', 'C2'],
                  ],
                ),
                autoEdit: true,
                onChanged: (_) {},
                onEditingContextChanged: (_) {},
                onContextMenu: () {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 列把手、右加列条、下加行条全部完整渲染且处于可见激活态
      expect(find.byKey(const ValueKey('table-col-handles')), findsOneWidget);
      expect(find.byKey(const ValueKey('table-edge-add-col')), findsOneWidget);
      expect(find.byKey(const ValueKey('table-edge-add-row')), findsOneWidget);
      final addRowOpacity = tester
          .widget<AnimatedOpacity>(
            find
                .descendant(
                  of: find.byKey(const ValueKey('table-edge-add-row')),
                  matching: find.byType(AnimatedOpacity),
                )
                .first,
          )
          .opacity;
      expect(addRowOpacity, greaterThan(0.5));

      // 当宿主显式传入移动端 structureControlsBuilder 且无鼠标时，才隐藏内部把手交由外部控制条接管
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 390,
              child: EditorTableGrid(
                node: _buildTable(
                  rows: const [
                    ['H1', 'H2'],
                    ['C1', 'C2'],
                  ],
                ),
                autoEdit: true,
                onChanged: (_) {},
                onEditingContextChanged: (_) {},
                onContextMenu: () {},
                structureControlsBuilder: (_, _, _) =>
                    const SizedBox(key: ValueKey('mock-mobile-controls')),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('mock-mobile-controls')), findsOneWidget);
      expect(find.byKey(const ValueKey('table-col-handles')), findsNothing);
      expect(find.byKey(const ValueKey('table-edge-add-col')), findsNothing);
      expect(find.byKey(const ValueKey('table-edge-add-row')), findsNothing);
    });
  });
}
