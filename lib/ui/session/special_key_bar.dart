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
      minWidth: inTray ? 0 : 36,
      horizontalPadding: inTray ? 4 : 9,
      onTap: () => _sendShortcut(item),
    );
  }

  Widget _buildTray(List<ShortcutItem> items, double height) {
    return SizedBox(
      key: AerKeys.specialKeyBarExpandedPanel,
      height: height,
      child: items.isEmpty
          ? const Center(child: Text('展开面板中没有快捷键'))
          : LayoutBuilder(
              builder: (context, constraints) => GridView.builder(
                primary: false,
                padding: const EdgeInsets.all(8),
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: (constraints.maxWidth / 64)
                      .floor()
                      .clamp(1, 6)
                      .toInt(),
                  mainAxisExtent: ShortcutKeycap._height,
                  mainAxisSpacing: 6,
                  crossAxisSpacing: 6,
                ),
                itemCount: items.length,
                itemBuilder: (context, index) =>
                    _keycap(items[index], inTray: true),
              ),
            ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final effectiveLayout = layout ?? ShortcutLayout.defaults();
    final dockItems = effectiveLayout.dockItems;
    final media = MediaQuery.of(context);
    final trayHeight =
        (media.size.height -
                media.viewPadding.top -
                media.viewInsets.bottom -
                bottomSafeInset -
                barHeight)
            .clamp(0.0, expandedPanelHeight);

    final dockControls = [
      for (final item in dockItems.take(2)) _keycap(item),
      for (final mod in StickyModifier.values)
        ShortcutKeycap(
          label: mod.label,
          selected: activeModifiers.contains(mod),
          isStickyIndicator: true,
          onTap: () => onToggleModifier(mod),
        ),
      for (final item in dockItems.skip(2)) _keycap(item),
    ];

    return Opacity(
      opacity: 0.96,
      child: Material(
        key: AerKeys.specialKeyBar,
        color: colors.surfaceContainerHigh,
        elevation: 6,
        shadowColor: colors.shadow,
        borderRadius: BorderRadius.circular(24),
        clipBehavior: Clip.antiAlias,
        child: Padding(
          padding: EdgeInsets.only(bottom: bottomSafeInset),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (expanded) _buildTray(effectiveLayout.trayItems, trayHeight),
              SizedBox(
                height: barHeight,
                child: Row(
                  children: [
                    Expanded(
                      child: SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          spacing: 5,
                          children: dockControls,
                        ),
                      ),
                    ),
                    if (onToggleKeyboard != null)
                      IconButton(
                        key: AerKeys.specialKeyBarKeyboardToggle,
                        icon: Icon(
                          keyboardVisible
                              ? Icons.keyboard_hide
                              : Icons.keyboard,
                          color: keyboardVisible ? colors.primary : null,
                        ),
                        iconSize: 20,
                        tooltip: keyboardVisible ? '收起软键盘' : '呼出软键盘',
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
                    if (onToggleKeyboard != null || onToggleExpanded != null)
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
    required this.onTap,
    this.selected = false,
    this.isStickyIndicator = false,
    this.subtle = false,
    this.minWidth = 36.0,
    this.horizontalPadding = 9.0,
  }) : assert(label != null || icon != null);

  static const double _height = 31;
  static const _borderRadius = BorderRadius.all(Radius.circular(16));

  final String? label;
  final IconData? icon;
  final String? tooltip;
  final VoidCallback onTap;
  final bool selected;
  final bool isStickyIndicator;
  final bool subtle;
  final double minWidth;
  final double horizontalPadding;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final color = selected
        ? colors.onPrimaryContainer
        : colors.onSurfaceVariant;
    final background = selected
        ? colors.primaryContainer
        : (subtle ? Colors.transparent : colors.surfaceContainerHighest);

    final button = Semantics(
      button: true,
      selected: selected,
      child: Material(
        color: background,
        borderRadius: _borderRadius,
        child: InkWell(
          borderRadius: _borderRadius,
          onTap: onTap,
          child: Container(
            height: _height,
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
            excludeFromSemantics: label != null,
            child: button,
          )
        : button;
  }
}
