import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// 整行统一下发列宽、扣除单元格内边距和垂直居中。每格内容只布局一次，
/// 不查询固有高度，允许内部使用 LayoutBuilder、图片和任意多段富文本。
class TableContentRow extends MultiChildRenderObjectWidget {
  const TableContentRow({
    super.key,
    required this.widths,
    required this.padding,
    required super.children,
  });

  final List<double> widths;
  final List<EdgeInsets> padding;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderTableContentRow(widths, padding, Directionality.of(context));

  @override
  void updateRenderObject(BuildContext context, RenderObject renderObject) {
    (renderObject as _RenderTableContentRow).configure(
      widths,
      padding,
      Directionality.of(context),
    );
  }
}

class _CellData extends ContainerBoxParentData<RenderBox> {}

class _RenderTableContentRow extends RenderBox
    with
        ContainerRenderObjectMixin<RenderBox, _CellData>,
        RenderBoxContainerDefaultsMixin<RenderBox, _CellData> {
  _RenderTableContentRow(this._widths, this._padding, this._direction);

  List<double> _widths;
  List<EdgeInsets> _padding;
  TextDirection _direction;

  void configure(
    List<double> widths,
    List<EdgeInsets> padding,
    TextDirection direction,
  ) {
    if (_direction == direction &&
        listEquals(_widths, widths) &&
        listEquals(_padding, padding)) {
      return;
    }
    _widths = widths;
    _padding = padding;
    _direction = direction;
    markNeedsLayout();
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! _CellData) child.parentData = _CellData();
  }

  Size _measure(BoxConstraints constraints, {required bool dry}) {
    var height = 0.0;
    var index = 0;
    for (var cell = firstChild; cell != null; cell = childAfter(cell)) {
      final padding = _padding[index];
      final inner = BoxConstraints.tightFor(
        width: _widths[index],
      ).deflate(padding);
      final Size content;
      if (dry) {
        content = cell.getDryLayout(inner);
      } else {
        cell.layout(inner, parentUsesSize: true);
        content = cell.size;
      }
      final extent = content.height + padding.vertical;
      if (extent > height) height = extent;
      index++;
    }
    // 缺列的行仍占满整表，不为尾部空列创建占位组件。
    return constraints.constrain(
      Size(_widths.fold<double>(0, (a, b) => a + b), height),
    );
  }

  @override
  Size computeDryLayout(BoxConstraints constraints) =>
      _measure(constraints, dry: true);

  @override
  void performLayout() {
    size = _measure(constraints, dry: false);
    final rtl = _direction == TextDirection.rtl;
    var x = rtl ? size.width : 0.0;
    var index = 0;
    for (var cell = firstChild; cell != null; cell = childAfter(cell)) {
      final padding = _padding[index];
      final width = _widths[index];
      if (rtl) x -= width;
      (cell.parentData! as _CellData).offset = Offset(
        x + padding.left,
        padding.top + (size.height - cell.size.height - padding.vertical) / 2,
      );
      if (!rtl) x += width;
      index++;
    }
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);

  @override
  void paint(PaintingContext context, Offset offset) =>
      defaultPaint(context, offset);
}
