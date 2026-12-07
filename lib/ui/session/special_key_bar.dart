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
  });

  static const double barHeight = 42.0;
  static const double expandedPanelHeight = 204.0;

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

  ShortcutKeycap _keycap(ShortcutItem item, {bool inTray = false}) {
    return ShortcutKeycap(
      key: ValueKey(item.id),
      label: item.label,
      tooltip: inTray ? item.label : null,
      inTray: inTray,
      onTap: () => _sendShortcut(item),
    );
  }

  @override
  Widget build(BuildContext context) {
    final effectiveLayout = layout ?? ShortcutLayout.defaults();
    final media = MediaQuery.of(context);
    final trayHeight =
        (media.size.height -
                media.viewPadding.top -
                media.viewInsets.bottom -
                bottomSafeInset -
                barHeight)
            .clamp(0.0, expandedPanelHeight);

    return ShortcutBarSurface(
      docked: true,
      expanded: expanded,
      trayHeight: trayHeight,
      trayChildren: [
        if (expanded)
          for (final item in effectiveLayout.trayItems)
            _keycap(item, inTray: true),
      ],
      dockKeys: [for (final item in effectiveLayout.dockItems) _keycap(item)],
      modifierKeys: [
        for (final mod in StickyModifier.values)
          ShortcutKeycap(
            label: mod.label,
            selected: activeModifiers.contains(mod),
            isStickyIndicator: true,
            onTap: () => onToggleModifier(mod),
          ),
      ],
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
    required this.modifierKeys,
    this.docked = false,
    this.trayAddKey,
    this.dockAddKey,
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
  final bool docked;
  final Widget? trayAddKey;
  final Widget? dockAddKey;
  final ScrollController? trayScrollController;
  final ScrollController? dockScrollController;
  final bool keyboardVisible;
  final bool showKeyboard;
  final VoidCallback? onToggleKeyboard;
  final VoidCallback? onToggleExpanded;
  final double bottomSafeInset;

  Widget _buildTray() {
    final children = [?trayAddKey, ...trayChildren];
    return SizedBox(
      key: AerKeys.specialKeyBarExpandedPanel,
      height: trayHeight,
      child: children.isEmpty
          ? const Center(child: Text('展开面板中没有快捷键'))
          : LayoutBuilder(
              builder: (context, constraints) => GridView.builder(
                controller: trayScrollController,
                primary: false,
                padding: const EdgeInsets.all(8),
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: (constraints.maxWidth / 64)
                      .floor()
                      .clamp(1, 6)
                      .toInt(),
                  mainAxisExtent: ShortcutKeycap.height,
                  mainAxisSpacing: 6,
                  crossAxisSpacing: 6,
                ),
                itemCount: children.length,
                itemBuilder: (context, index) => children[index],
              ),
            ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final hasKeyboard = showKeyboard || onToggleKeyboard != null;
    return Opacity(
      opacity: docked ? 1.0 : 0.96,
      child: Material(
        key: AerKeys.specialKeyBar,
        color: colors.surfaceContainerHigh,
        elevation: 6,
        shadowColor: colors.shadow,
        borderRadius: docked ? BorderRadius.zero : BorderRadius.circular(24),
        clipBehavior: Clip.antiAlias,
        child: Padding(
          padding: EdgeInsets.only(bottom: bottomSafeInset),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (expanded) _buildTray(),
              SizedBox(
                height: SpecialKeyBar.barHeight,
                child: Row(
                  children: [
                    Expanded(
                      child: SingleChildScrollView(
                        controller: dockScrollController,
                        scrollDirection: Axis.horizontal,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          spacing: 5,
                          children: [
                            ...dockKeys.take(2),
                            ...modifierKeys,
                            ...dockKeys.skip(2),
                          ],
                        ),
                      ),
                    ),
                    ?dockAddKey,
                    if (hasKeyboard)
                      IconButton(
                        key: AerKeys.specialKeyBarKeyboardToggle,
                        icon: Icon(
                          keyboardVisible
                              ? Icons.keyboard_hide
                              : Icons.keyboard,
                          color: keyboardVisible ? colors.primary : null,
                        ),
                        iconSize: 20,
                        tooltip: onToggleKeyboard == null
                            ? '软键盘（固定控件）'
                            : keyboardVisible
                            ? '收起软键盘'
                            : '呼出软键盘',
                        visualDensity: VisualDensity.compact,
                        onPressed: onToggleKeyboard,
                      ),
                    if (onToggleExpanded != null)
                      IconButton(
                        key: AerKeys.specialKeyBarExpandToggle,
                        icon: Icon(
                          expanded
                              ? Icons.keyboard_arrow_down
                              : Icons.keyboard_arrow_up,
                          color: expanded ? colors.primary : null,
                        ),
                        iconSize: 20,
                        tooltip: expanded ? '收起更多快捷键' : '展开更多快捷键',
                        visualDensity: VisualDensity.compact,
                        onPressed: onToggleExpanded,
                      ),
                    if (hasKeyboard || onToggleExpanded != null)
                      const SizedBox(width: 4),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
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
    bool inTray = false,
    this.highlighted = false,
    this.dimmed = false,
    double? minWidth,
    double? horizontalPadding,
  }) : minWidth = minWidth ?? (inTray ? 0 : 36),
       horizontalPadding = horizontalPadding ?? (inTray ? 4 : 9),
       assert(label != null || icon != null);

  static const double height = 31;
  static const _borderRadius = BorderRadius.all(Radius.circular(16));

  final String? label;
  final IconData? icon;
  final String? tooltip;
  final TooltipTriggerMode? tooltipTriggerMode;
  final VoidCallback? onTap;
  final bool selected;
  final bool isStickyIndicator;
  final bool subtle;
  final bool highlighted;
  final bool dimmed;
  final double minWidth;
  final double horizontalPadding;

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

    final button = Semantics(
      button: onTap != null,
      selected: selected,
      child: Material(
        color: background,
        shape: RoundedRectangleBorder(
          borderRadius: _borderRadius,
          side: highlighted
              ? BorderSide(color: colors.primary, width: 2)
              : BorderSide.none,
        ),
        child: InkWell(
          borderRadius: _borderRadius,
          onTap: onTap,
          child: Container(
            height: height,
            constraints: BoxConstraints(minWidth: minWidth),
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
                  const SizedBox(width: 4),
                ],
                if (icon != null)
                  Icon(icon, size: 20, color: color)
                else
                  Flexible(
                    child: Text(
                      label!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        color: color,
                        fontSize: 12,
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
