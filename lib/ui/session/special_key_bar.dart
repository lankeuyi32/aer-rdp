import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

import '../../models/shortcut_config.dart';
import '../../services/scancode_mapper.dart';
import '../aer_keys.dart';

/// Bottom shortcut strip with sticky modifiers and an expandable tray.
class SpecialKeyBar extends StatelessWidget {
  const SpecialKeyBar({
    super.key,
    required this.activeModifiers,
    required this.onToggleModifier,
    required this.onPressSpecialKey,
    required this.onCtrlAltDel,
    this.onSendCombo,
    this.keyboardVisible = false,
    this.expanded = false,
    this.onToggleKeyboard,
    this.onToggleExpanded,
    this.bottomSafeInset = 0.0,
    this.layout,
    this.onDisconnect,
  });

  static const double singleRowHeight = 42.0;
  static const double twoRowHeight = 63.0;
  static const double barHeight = singleRowHeight;
  static const double expandedPanelHeight = 204.0;
  static const double splitBreakpoint = 720.0;
  static const double _trayHeaderHeight = 40.0;

  static double dockHeightForRows(int dockRows) =>
      dockRows == 2 ? twoRowHeight : barHeight;

  static double computeTrayHeight(
    BuildContext context, {
    required double bottomSafeInset,
    int dockRows = 1,
  }) {
    final media = MediaQuery.of(context);
    return (media.size.height -
            media.viewPadding.top -
            media.viewInsets.bottom -
            bottomSafeInset -
            dockHeightForRows(dockRows))
        .clamp(0.0, expandedPanelHeight);
  }

  final Set<StickyModifier> activeModifiers;
  final ValueChanged<StickyModifier> onToggleModifier;
  final ValueChanged<ScancodeSpec> onPressSpecialKey;
  final VoidCallback onCtrlAltDel;
  final ValueChanged<List<ScancodeSpec>>? onSendCombo;
  final bool keyboardVisible;
  final bool expanded;
  final VoidCallback? onToggleKeyboard;
  final VoidCallback? onToggleExpanded;
  final double bottomSafeInset;
  final ShortcutLayout? layout;
  final VoidCallback? onDisconnect;

  void _sendShortcut(ShortcutItem item) {
    final keys = item.keys;
    if (keys.length == 1) {
      onPressSpecialKey(keys.single);
    } else if (onSendCombo case final send?) {
      send(keys);
    } else if (keys.length == 3 &&
        keys[0] == StickyModifier.ctrl.scancode &&
        keys[1] == StickyModifier.alt.scancode &&
        keys[2] == const ScancodeSpec(0x53, extended: true)) {
      onCtrlAltDel();
    } else {
      onPressSpecialKey(keys.last);
    }
  }

  ShortcutKeycap _keycap(
    ShortcutItem item, {
    bool inTray = false,
    bool compact = false,
  }) {
    final sticky = item.stickyModifier;
    if (sticky != null) {
      return ShortcutKeycap(
        key: ValueKey(item.id),
        label: item.label,
        tooltip: inTray ? item.label : null,
        inTray: inTray,
        compact: compact,
        selected: activeModifiers.contains(sticky),
        isStickyIndicator: true,
        onTap: () => onToggleModifier(sticky),
      );
    }
    return ShortcutKeycap(
      key: ValueKey(item.id),
      label: item.label,
      tooltip: inTray ? item.label : null,
      inTray: inTray,
      compact: compact,
      onTap: () => _sendShortcut(item),
    );
  }

  Widget _buildTrayHeader(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      height: _trayHeaderHeight,
      padding: const EdgeInsets.symmetric(horizontal: 8),
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(
            color: colors.outlineVariant.withValues(alpha: 0.6),
          ),
        ),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.end,
        children: [
          Tooltip(
            message: '断开连接',
            child: InkWell(
              key: AerKeys.commandBarDisconnect,
              borderRadius: BorderRadius.circular(16),
              onTap: onDisconnect,
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 5,
                ),
                decoration: BoxDecoration(
                  color: colors.errorContainer.withValues(alpha: 0.7),
                  borderRadius: BorderRadius.circular(16),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.call_end, size: 16, color: colors.error),
                    const SizedBox(width: 4),
                    Text(
                      '挂断',
                      style: TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: colors.error,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final effectiveLayout = layout ?? ShortcutLayout.defaults();
    final dockRows = effectiveLayout.dockRows;
    final trayHeight = computeTrayHeight(
      context,
      bottomSafeInset: bottomSafeInset,
      dockRows: dockRows,
    );
    final List<Widget> dockKeys;
    final List<Widget>? dockRow2Keys;
    final int? dockRow1Units;
    final int? dockRow2Units;
    if (dockRows == 2) {
      final (row1, row2) = effectiveLayout.dockRowPartition;
      dockKeys = [for (final item in row1) _keycap(item, compact: true)];
      dockRow2Keys = [for (final item in row2) _keycap(item, compact: true)];
      dockRow1Units = row1.fold<int>(
        0,
        (sum, item) => sum + ShortcutKeycap.spanFor(label: item.label),
      );
      dockRow2Units = row2.fold<int>(
        0,
        (sum, item) => sum + ShortcutKeycap.spanFor(label: item.label),
      );
    } else {
      dockKeys = [for (final item in effectiveLayout.dockItems) _keycap(item)];
      dockRow2Keys = null;
      dockRow1Units = null;
      dockRow2Units = null;
    }

    return ShortcutBarSurface(
      docked: true,
      expanded: expanded,
      dockRows: dockRows,
      trayHeight: trayHeight,
      trayHeader: expanded && onDisconnect != null
          ? _buildTrayHeader(context)
          : null,
      trayChildren: [
        if (expanded)
          for (final item in effectiveLayout.trayItems)
            _keycap(item, inTray: true),
      ],
      dockKeys: dockKeys,
      dockRow2Keys: dockRow2Keys,
      dockRow1Units: dockRow1Units,
      dockRow2Units: dockRow2Units,
      keyboardVisible: keyboardVisible,
      onToggleKeyboard: onToggleKeyboard,
      onToggleExpanded: onToggleExpanded,
      bottomSafeInset: bottomSafeInset,
    );
  }
}

/// Visual layout shared by the live shortcut bar and its editor preview.
class ShortcutBarSurface extends StatelessWidget {
  const ShortcutBarSurface({
    super.key,
    required this.expanded,
    required this.trayHeight,
    required this.trayChildren,
    required this.dockKeys,
    this.modifierKeys = const [],
    this.dockRow2Keys,
    this.dockRow1Units,
    this.dockRow2Units,
    this.docked = false,
    this.dockRows = 1,
    this.trayHeader,
    this.trayAddKey,
    this.dockAddKey,
    this.dockRow2AddKey,
    this.trayDropZoneBuilder,
    this.dockRow1DropZoneBuilder,
    this.dockRow2DropZoneBuilder,
    this.trayScrollController,
    this.dockScrollController,
    this.keyboardVisible = false,
    this.showKeyboard = false,
    this.onToggleKeyboard,
    this.onToggleExpanded,
    this.bottomSafeInset = 0,
  });

  final bool expanded;
  final double trayHeight;
  final List<Widget> trayChildren;
  final List<Widget> dockKeys;
  final List<Widget> modifierKeys;
  final List<Widget>? dockRow2Keys;
  final int? dockRow1Units;
  final int? dockRow2Units;
  final bool docked;
  final int dockRows;
  final Widget? trayHeader;
  final Widget? trayAddKey;
  final Widget? dockAddKey;
  final Widget? dockRow2AddKey;
  final Widget Function(BuildContext context, Widget child)? trayDropZoneBuilder;
  final Widget Function(BuildContext context, Widget child)?
  dockRow1DropZoneBuilder;
  final Widget Function(BuildContext context, Widget child)?
  dockRow2DropZoneBuilder;
  final ScrollController? trayScrollController;
  final ScrollController? dockScrollController;
  final bool keyboardVisible;
  final bool showKeyboard;
  final VoidCallback? onToggleKeyboard;
  final VoidCallback? onToggleExpanded;
  final double bottomSafeInset;

  static int _unitForWidget(Widget widget) {
    if (widget is ShortcutKeycap) {
      return ShortcutKeycap.spanFor(label: widget.label, icon: widget.icon);
    }
    return 1;
  }

  static int _unitsForWidgets(List<Widget> widgets) {
    var units = 0;
    for (final widget in widgets) {
      units += _unitForWidget(widget);
    }
    return units;
  }

  static (List<Widget>, List<Widget>)? _splitBalanced(List<Widget> widgets) {
    if (widgets.length < 2) return null;
    final total = _unitsForWidgets(widgets);
    if (total < 2) return null;
    final target = total / 2.0;
    var acc = 0;
    var bestIndex = 1;
    var bestDiff = double.infinity;
    for (var i = 0; i < widgets.length - 1; i++) {
      acc += _unitForWidget(widgets[i]);
      final diff = (acc - target).abs();
      if (diff < bestDiff) {
        bestDiff = diff;
        bestIndex = i + 1;
      }
    }
    return (widgets.sublist(0, bestIndex), widgets.sublist(bestIndex));
  }

  static Set<int> _unitBoundaries(List<Widget> widgets) {
    final boundaries = <int>{};
    var acc = 0;
    for (final widget in widgets) {
      acc += _unitForWidget(widget);
      boundaries.add(acc);
    }
    return boundaries;
  }

  static (List<Widget>, List<Widget>) _sliceAtUnitColumn(
    List<Widget> widgets,
    int targetCol,
  ) {
    var acc = 0;
    var splitIndex = 0;
    while (splitIndex < widgets.length && acc < targetCol) {
      acc += _unitForWidget(widgets[splitIndex]);
      splitIndex++;
    }
    return (widgets.sublist(0, splitIndex), widgets.sublist(splitIndex));
  }

  /// Splits two rows at a shared grid-unit column boundary near the midpoint so
  /// vertically paired keys (such as ↑ and ↓) stay column-aligned.
  static (List<Widget>, List<Widget>, List<Widget>, List<Widget>)?
  _splitRowsAtSharedColumn(List<Widget> topRow, List<Widget> bottomRow) {
    final topTotal = _unitsForWidgets(topRow);
    final bottomTotal = _unitsForWidgets(bottomRow);
    final totalCols = math.max(topTotal, bottomTotal);
    if (totalCols < 2) return null;

    int? pickBest(Iterable<int> candidates) {
      int? chosen;
      var chosenDiff = double.infinity;
      final target = totalCols / 2.0;
      for (final col in candidates) {
        final diff = (col - target).abs();
        if (diff < chosenDiff) {
          chosenDiff = diff;
          chosen = col;
        }
      }
      return chosen;
    }

    int? bestCol;
    if (bottomRow.isEmpty) {
      bestCol = pickBest(_unitBoundaries(topRow).where((c) => c > 0 && c < topTotal));
    } else if (topRow.isEmpty) {
      bestCol = pickBest(
        _unitBoundaries(bottomRow).where((c) => c > 0 && c < bottomTotal),
      );
    } else {
      final minTotal = math.min(topTotal, bottomTotal);
      final shared = _unitBoundaries(
        topRow,
      ).intersection(_unitBoundaries(bottomRow)).where((c) => c > 0 && c < minTotal);
      bestCol = pickBest(shared);
      // If one row is much shorter than the other (e.g. 2 vs 8 units), splitting
      // strictly inside `minTotal` creates a heavily skewed dock; allow splitting
      // along the longer row's boundary (keeping the short row on the left).
      final target = totalCols / 2.0;
      if ((bestCol == null || (bestCol - target).abs() > totalCols * 0.25) &&
          minTotal < totalCols) {
        final longer = topTotal >= bottomTotal ? topRow : bottomRow;
        final fallbackCol = pickBest(
          _unitBoundaries(longer).where((c) => c >= minTotal && c < totalCols),
        );
        if (fallbackCol != null &&
            (bestCol == null ||
                (fallbackCol - target).abs() < (bestCol - target).abs())) {
          bestCol = fallbackCol;
        }
      }
      if (bestCol != null && (bestCol - target).abs() > totalCols * 0.35) {
        return null;
      }
    }
    if (bestCol == null) return null;

    final (topLeft, topRight) = _sliceAtUnitColumn(topRow, bestCol);
    final (bottomLeft, bottomRight) = _sliceAtUnitColumn(bottomRow, bestCol);
    return (topLeft, topRight, bottomLeft, bottomRight);
  }

  Widget _buildTray(BuildContext context) {
    final children = [?trayAddKey, ...trayChildren];
    final rawBody = children.isEmpty
        ? const Center(child: Text('展开面板中没有快捷键'))
        : LayoutBuilder(
            builder: (context, constraints) => GridView.builder(
              controller: trayScrollController,
              primary: false,
              padding: const EdgeInsets.all(8),
              gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                crossAxisCount: (constraints.maxWidth / 64)
                    .floor()
                    .clamp(1, 10)
                    .toInt(),
                mainAxisExtent: ShortcutKeycap.height,
                mainAxisSpacing: 6,
                crossAxisSpacing: 6,
              ),
              itemCount: children.length,
              itemBuilder: (context, index) => children[index],
            ),
          );
    final body = trayDropZoneBuilder?.call(context, rawBody) ?? rawBody;
    final header = trayHeader;
    return SizedBox(
      key: AerKeys.specialKeyBarExpandedPanel,
      height: trayHeight,
      child: header != null && trayHeight >= SpecialKeyBar._trayHeaderHeight
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                header,
                Expanded(child: body),
              ],
            )
          : body,
    );
  }

  Widget _buildDockItems(BuildContext context, double availableWidth) {
    if (dockRows != 2) {
      final allItems = modifierKeys.isEmpty
          ? dockKeys
          : [...dockKeys.take(2), ...modifierKeys, ...dockKeys.skip(2)];
      final row = ConstrainedBox(
        constraints: BoxConstraints(
          minWidth: availableWidth,
          minHeight: SpecialKeyBar.singleRowHeight,
        ),
        child: Align(
          alignment: Alignment.centerLeft,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: 5,
            children: allItems,
          ),
        ),
      );
      return dockRow1DropZoneBuilder?.call(context, row) ?? row;
    }

    final List<Widget> topRow;
    final List<Widget> bottomRow;
    if (dockRow2Keys case final row2?) {
      topRow = [...dockKeys, ?dockAddKey];
      bottomRow = [...row2, ?dockRow2AddKey];
    } else {
      final allItems = modifierKeys.isEmpty
          ? dockKeys
          : [...dockKeys.take(2), ...modifierKeys, ...dockKeys.skip(2)];
      final splitIndex = (allItems.length + 1) ~/ 2;
      topRow = [...allItems.sublist(0, splitIndex), ?dockAddKey];
      bottomRow = [...allItems.sublist(splitIndex), ?dockRow2AddKey];
    }

    final row1Units = dockRow1Units ?? _unitsForWidgets(topRow);
    final row2Units = dockRow2Units ?? _unitsForWidgets(bottomRow);
    final totalCols = math.max(1, math.max(row1Units, row2Units));
    final idealUnit =
        (availableWidth - (totalCols - 1) * ShortcutKeycap.compactSpacing) /
        totalCols;
    final unitWidth = math.max(ShortcutKeycap.compactUnitWidth, idealUnit);
    final contentWidth = math.max(
      availableWidth,
      totalCols * unitWidth + (totalCols - 1) * ShortcutKeycap.compactSpacing,
    );

    Widget buildRow(
      List<Widget> children,
      Widget Function(BuildContext, Widget)? dropZoneBuilder,
    ) {
      final row = ConstrainedBox(
        constraints: BoxConstraints(
          minWidth: contentWidth,
          minHeight: ShortcutKeycap.compactHeight,
        ),
        child: Align(
          alignment: Alignment.centerLeft,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            spacing: ShortcutKeycap.compactSpacing,
            children: children,
          ),
        ),
      );
      return dropZoneBuilder?.call(context, row) ?? row;
    }

    return CompactDockGrid(
      unitWidth: unitWidth,
      child: ConstrainedBox(
        constraints: BoxConstraints(minWidth: availableWidth),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            spacing: 3,
            children: [
              buildRow(topRow, dockRow1DropZoneBuilder),
              if (bottomRow.isNotEmpty || dockRow2DropZoneBuilder != null)
                buildRow(bottomRow, dockRow2DropZoneBuilder),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildKeyboardButton(ColorScheme colors, {required bool compact}) {
    final icon = Icon(
      keyboardVisible ? Icons.keyboard_hide : Icons.keyboard,
      color: keyboardVisible ? colors.primary : null,
    );
    final tooltip = onToggleKeyboard == null
        ? '软键盘（固定控件）'
        : keyboardVisible
        ? '收起软键盘'
        : '呼出软键盘';
    if (compact) {
      return IconButton(
        key: AerKeys.specialKeyBarKeyboardToggle,
        icon: icon,
        iconSize: 18,
        tooltip: tooltip,
        padding: EdgeInsets.zero,
        constraints: const BoxConstraints.tightFor(width: 36, height: 28),
        style: IconButton.styleFrom(
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
        onPressed: onToggleKeyboard,
      );
    }
    return IconButton(
      key: AerKeys.specialKeyBarKeyboardToggle,
      icon: icon,
      iconSize: 20,
      tooltip: tooltip,
      visualDensity: VisualDensity.compact,
      onPressed: onToggleKeyboard,
    );
  }

  Widget _buildExpandButton(ColorScheme colors, {required bool compact}) {
    final icon = Icon(
      expanded ? Icons.keyboard_arrow_down : Icons.keyboard_arrow_up,
      color: expanded ? colors.primary : null,
    );
    final tooltip = expanded ? '收起更多快捷键' : '展开更多快捷键';
    if (compact) {
      return IconButton(
        key: AerKeys.specialKeyBarExpandToggle,
        icon: icon,
        iconSize: 18,
        tooltip: tooltip,
        padding: EdgeInsets.zero,
        constraints: const BoxConstraints.tightFor(width: 36, height: 28),
        style: IconButton.styleFrom(
          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        ),
        onPressed: onToggleExpanded,
      );
    }
    return IconButton(
      key: AerKeys.specialKeyBarExpandToggle,
      icon: icon,
      iconSize: 20,
      tooltip: tooltip,
      visualDensity: VisualDensity.compact,
      onPressed: onToggleExpanded,
    );
  }

  List<Widget> _buildRightControlWidgets(
    ColorScheme colors, {
    required bool hasKeyboard,
    required bool hasExpand,
  }) {
    final hasRightControls = hasKeyboard || hasExpand;
    if (dockRows != 2) {
      return [
        ?dockAddKey,
        if (hasKeyboard) _buildKeyboardButton(colors, compact: false),
        if (hasExpand) _buildExpandButton(colors, compact: false),
        if (hasRightControls) const SizedBox(width: 4),
      ];
    }
    if (!hasRightControls) return const [];
    return [
      Container(
        width: 1,
        margin: const EdgeInsets.symmetric(vertical: 6),
        color: colors.outlineVariant.withValues(alpha: 0.6),
      ),
      SizedBox(
        width: 36,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          mainAxisSize: MainAxisSize.min,
          spacing: 2,
          children: [
            if (hasExpand) _buildExpandButton(colors, compact: true),
            if (hasKeyboard) _buildKeyboardButton(colors, compact: true),
          ],
        ),
      ),
    ];
  }

  Widget? _buildSplitDock(
    ColorScheme colors, {
    required double maxWidth,
    required bool hasKeyboard,
    required bool hasExpand,
  }) {
    final hasRightControls = hasKeyboard || hasExpand;
    final rightControls = _buildRightControlWidgets(
      colors,
      hasKeyboard: hasKeyboard,
      hasExpand: hasExpand,
    );

    Widget wrapCluster(Widget child, {required EdgeInsetsGeometry padding}) {
      final content = SizedBox(
        height: SpecialKeyBar.dockHeightForRows(dockRows),
        child: Padding(padding: padding, child: child),
      );
      if (expanded) return content;
      return Material(
        color: colors.surfaceContainerHigh,
        elevation: 4,
        shadowColor: colors.shadow,
        borderRadius: bottomSafeInset > 0
            ? BorderRadius.circular(14)
            : const BorderRadius.vertical(top: Radius.circular(14)),
        clipBehavior: Clip.antiAlias,
        child: content,
      );
    }

    final Widget leftScroll;
    final Widget rightScroll;
    final EdgeInsetsGeometry leftPadding;
    final EdgeInsetsGeometry rightPadding;
    final int leftFlex;
    final int rightFlex;

    if (dockRows != 2) {
      final allItems = modifierKeys.isEmpty
          ? dockKeys
          : [...dockKeys.take(2), ...modifierKeys, ...dockKeys.skip(2)];
      final split = _splitBalanced(allItems);
      if (split == null) return null;
      final (leftItems, rightItems) = split;
      leftFlex = math.max(1, _unitsForWidgets(leftItems));
      rightFlex =
          math.max(1, _unitsForWidgets(rightItems)) +
          (hasKeyboard ? 1 : 0) +
          (hasExpand ? 1 : 0);
      leftScroll = SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 5,
          children: leftItems,
        ),
      );
      rightScroll = SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          spacing: 5,
          children: rightItems,
        ),
      );
      leftPadding = const EdgeInsets.symmetric(horizontal: 10);
      rightPadding = EdgeInsets.only(left: 10, right: hasRightControls ? 2 : 10);
    } else {
      final List<Widget> topRow;
      final List<Widget> bottomRow;
      if (dockRow2Keys case final row2?) {
        topRow = dockKeys;
        bottomRow = row2;
      } else {
        final allItems = modifierKeys.isEmpty
            ? dockKeys
            : [...dockKeys.take(2), ...modifierKeys, ...dockKeys.skip(2)];
        final splitIndex = (allItems.length + 1) ~/ 2;
        topRow = allItems.sublist(0, splitIndex);
        bottomRow = allItems.sublist(splitIndex);
      }
      final split = _splitRowsAtSharedColumn(topRow, bottomRow);
      if (split == null) return null;
      final (topLeft, topRight, bottomLeft, bottomRight) = split;

      final row1Units = dockRow1Units ?? _unitsForWidgets(topRow);
      final row2Units = dockRow2Units ?? _unitsForWidgets(bottomRow);
      final totalCols = math.max(1, math.max(row1Units, row2Units));
      final reserved = (hasRightControls ? 37.0 : 0.0) + 48.0 + 32.0;
      final spacingTotal =
          math.max(0, totalCols - 2) * ShortcutKeycap.compactSpacing;
      final idealUnit =
          (math.max(0.0, maxWidth - reserved) - spacingTotal) / totalCols;
      final unitWidth = idealUnit.clamp(
        ShortcutKeycap.compactUnitWidth,
        ShortcutKeycap.maxCompactUnitWidth,
      );

      Widget buildTwoRowGroup(List<Widget> r1, List<Widget> r2) =>
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: CompactDockGrid(
              unitWidth: unitWidth,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  spacing: 3,
                  children: [
                    if (r1.isNotEmpty)
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        spacing: ShortcutKeycap.compactSpacing,
                        children: r1,
                      ),
                    if (r2.isNotEmpty)
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        spacing: ShortcutKeycap.compactSpacing,
                        children: r2,
                      ),
                  ],
                ),
              ),
            ),
          );

      leftScroll = buildTwoRowGroup(topLeft, bottomLeft);
      rightScroll = buildTwoRowGroup(topRight, bottomRight);
      leftFlex = math.max(
        1,
        math.max(_unitsForWidgets(topLeft), _unitsForWidgets(bottomLeft)),
      );
      rightFlex =
          math.max(
            1,
            math.max(_unitsForWidgets(topRight), _unitsForWidgets(bottomRight)),
          ) +
          (hasRightControls ? 1 : 0);
      leftPadding = const EdgeInsets.symmetric(horizontal: 8);
      rightPadding = EdgeInsets.only(left: 8, right: hasRightControls ? 2 : 8);
    }

    return Padding(
      padding: EdgeInsets.symmetric(horizontal: expanded ? 0.0 : 8.0),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Flexible(
            flex: leftFlex,
            child: wrapCluster(leftScroll, padding: leftPadding),
          ),
          const SizedBox(width: 24),
          Flexible(
            flex: rightFlex,
            child: wrapCluster(
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Flexible(child: rightScroll),
                  if (hasRightControls) ...rightControls,
                ],
              ),
              padding: rightPadding,
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final hasKeyboard = showKeyboard || onToggleKeyboard != null;
    final hasExpand = onToggleExpanded != null;
    final isEditing =
        dockAddKey != null ||
        dockRow2AddKey != null ||
        dockRow1DropZoneBuilder != null ||
        dockRow2DropZoneBuilder != null ||
        trayDropZoneBuilder != null;

    return LayoutBuilder(
      builder: (context, constraints) {
        final Widget? splitDock =
            docked &&
                !isEditing &&
                constraints.maxWidth >= SpecialKeyBar.splitBreakpoint
            ? _buildSplitDock(
                colors,
                maxWidth: constraints.maxWidth,
                hasKeyboard: hasKeyboard,
                hasExpand: hasExpand,
              )
            : null;
        final isFloatingSplit = splitDock != null && !expanded;

        return Opacity(
          opacity: docked ? 1.0 : 0.96,
          child: Material(
            key: AerKeys.specialKeyBar,
            color: isFloatingSplit
                ? Colors.transparent
                : colors.surfaceContainerHigh,
            elevation: isFloatingSplit ? 0 : 6,
            shadowColor: isFloatingSplit ? Colors.transparent : colors.shadow,
            borderRadius: docked ? BorderRadius.zero : BorderRadius.circular(24),
            clipBehavior: isFloatingSplit ? Clip.none : Clip.antiAlias,
            child: Padding(
              padding: EdgeInsets.only(bottom: bottomSafeInset),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (expanded)
                    isEditing ||
                            constraints.maxWidth < SpecialKeyBar.splitBreakpoint
                        ? _buildTray(context)
                        : Center(
                            child: ConstrainedBox(
                              constraints: const BoxConstraints(maxWidth: 920),
                              child: _buildTray(context),
                            ),
                          ),
                  SizedBox(
                    height: SpecialKeyBar.dockHeightForRows(dockRows),
                    child:
                        splitDock ??
                        Row(
                          children: [
                            Expanded(
                              child: LayoutBuilder(
                                builder: (context, innerConstraints) {
                                  final horizontalPadding =
                                      dockRows == 2 ? 6.0 : 8.0;
                                  final availableWidth = math.max(
                                    0.0,
                                    innerConstraints.maxWidth -
                                        horizontalPadding * 2,
                                  );
                                  return SingleChildScrollView(
                                    controller: dockScrollController,
                                    scrollDirection: Axis.horizontal,
                                    padding: EdgeInsets.symmetric(
                                      horizontal: horizontalPadding,
                                    ),
                                    child: _buildDockItems(
                                      context,
                                      availableWidth,
                                    ),
                                  );
                                },
                              ),
                            ),
                            ..._buildRightControlWidgets(
                              colors,
                              hasKeyboard: hasKeyboard,
                              hasExpand: hasExpand,
                            ),
                          ],
                        ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Supplies the dynamically computed grid unit width for 2-row compact keycaps.
class CompactDockGrid extends InheritedWidget {
  const CompactDockGrid({
    super.key,
    required this.unitWidth,
    required super.child,
  });

  final double unitWidth;

  static double unitWidthOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<CompactDockGrid>()?.unitWidth ??
      ShortcutKeycap.compactUnitWidth;

  static double widthFor(
    BuildContext context, {
    String? label,
    IconData? icon,
  }) {
    final unitWidth = unitWidthOf(context);
    final span = ShortcutKeycap.spanFor(label: label, icon: icon);
    return unitWidth * span + ShortcutKeycap.compactSpacing * (span - 1);
  }

  @override
  bool updateShouldNotify(CompactDockGrid oldWidget) =>
      unitWidth != oldWidget.unitWidth;
}

/// A compact, theme-aware shortcut or sticky modifier button.
class ShortcutKeycap extends StatelessWidget {
  const ShortcutKeycap({
    super.key,
    this.label,
    this.icon,
    this.tooltip,
    this.tooltipTriggerMode,
    required this.onTap,
    this.selected = false,
    this.isStickyIndicator = false,
    this.subtle = false,
    this.inTray = false,
    this.compact = false,
    this.highlighted = false,
    this.dimmed = false,
    this.fixedWidth,
    double? minWidth,
    double? horizontalPadding,
  }) : minWidth = minWidth ?? (inTray ? 0 : (compact ? compactUnitWidth : 36)),
       horizontalPadding = horizontalPadding ?? (inTray ? 4 : (compact ? 3 : 9)),
       assert(label != null || icon != null);

  static const double height = 31;
  static const double compactHeight = 26;
  static const double compactUnitWidth = 38.0;
  static const double maxCompactUnitWidth = 56.0;
  static const double compactSpacing = 4.0;
  static const _borderRadius = BorderRadius.all(Radius.circular(16));
  static const _compactBorderRadius = BorderRadius.all(Radius.circular(12));

  static int spanFor({String? label, IconData? icon}) {
    if (icon != null) return 1;
    final length = (label ?? '').length;
    if (length <= 5) return 1;
    if (length <= 12) return 2;
    return 3;
  }

  final String? label;
  final IconData? icon;
  final String? tooltip;
  final TooltipTriggerMode? tooltipTriggerMode;
  final VoidCallback? onTap;
  final bool selected;
  final bool isStickyIndicator;
  final bool subtle;
  final bool inTray;
  final bool compact;
  final bool highlighted;
  final bool dimmed;
  final double? fixedWidth;
  final double minWidth;
  final double horizontalPadding;

  double? _resolveCompactWidth(BuildContext context) {
    if (!compact || inTray) return null;
    if (fixedWidth != null) return fixedWidth;
    return CompactDockGrid.widthFor(context, label: label, icon: icon);
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final color = selected
        ? colors.onPrimaryContainer
        : dimmed
        ? colors.onSurfaceVariant.withValues(alpha: 0.55)
        : colors.onSurfaceVariant;
    final background = selected
        ? colors.primaryContainer
        : (subtle ? Colors.transparent : colors.surfaceContainerHighest);
    final keycapHeight = compact ? compactHeight : height;
    final borderRadius = compact ? _compactBorderRadius : _borderRadius;
    final resolvedWidth = _resolveCompactWidth(context);

    final button = Semantics(
      button: onTap != null,
      selected: selected,
      child: Material(
        color: background,
        shape: RoundedRectangleBorder(
          borderRadius: borderRadius,
          side: highlighted
              ? BorderSide(color: colors.primary, width: 2)
              : BorderSide.none,
        ),
        child: InkWell(
          borderRadius: borderRadius,
          onTap: onTap,
          child: Container(
            width: resolvedWidth,
            height: keycapHeight,
            constraints: resolvedWidth == null
                ? BoxConstraints(minWidth: minWidth)
                : null,
            padding: EdgeInsets.symmetric(horizontal: horizontalPadding),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                if (isStickyIndicator && selected) ...[
                  Container(
                    width: 5,
                    height: 5,
                    decoration: BoxDecoration(
                      color: color,
                      shape: BoxShape.circle,
                    ),
                  ),
                  SizedBox(width: compact ? 3 : 4),
                ],
                if (icon != null)
                  Icon(icon, size: compact ? 17 : 20, color: color)
                else if (resolvedWidth != null)
                  Flexible(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        label!,
                        maxLines: 1,
                        style: TextStyle(
                          color: color,
                          fontSize: 11.0,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                  )
                else
                  Flexible(
                    child: Text(
                      label!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: color,
                        fontSize: compact ? 11.0 : 12,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );

    final message = tooltip;
    return message != null && message.isNotEmpty
        ? Tooltip(
            message: message,
            triggerMode: tooltipTriggerMode,
            excludeFromSemantics: label != null && onTap != null,
            child: button,
          )
        : button;
  }
}
