import 'package:flutter/widgets.dart';

import '../node/node.dart';

/// 宿主在表格正下方绘制的纯色底。只对指定的整表或行组有效，
/// 单元格中的嵌套表格、引用等不能假定自己也直接画在同一底色上。
class TableBackgroundScope extends InheritedWidget {
  const TableBackgroundScope({
    super.key,
    required this.table,
    required this.color,
    required super.child,
  });

  final TableNode table;
  final Color color;

  static Color? opaqueColorOf(BuildContext context, TableNode node) {
    final background = context
        .dependOnInheritedWidgetOfExactType<TableBackgroundScope>();
    if (background == null ||
        !identical(background.table, node) ||
        background.color.a != 1) {
      return null;
    }
    return background.color;
  }

  @override
  bool updateShouldNotify(TableBackgroundScope oldWidget) =>
      !identical(table, oldWidget.table) || color != oldWidget.color;
}
