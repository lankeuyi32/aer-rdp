import 'package:aer_rdp/models/shortcut_config.dart';
import 'package:aer_rdp/models/shortcut_presets.dart';
import 'package:aer_rdp/services/scancode_mapper.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('each row count offers three editable, serializable presets', () {
    for (final rows in [1, 2]) {
      final presets = ShortcutPreset.values.where((item) => item.dockRows == rows);
      expect(presets.map((item) => item.label), ['常用', '办公', '终端']);
      for (final preset in presets) {
        final layout = preset.applyTo(ShortcutLayout.defaults().items);
        expect(layout.dockRows, rows);
        expect(layout.dockItems.length, lessThanOrEqualTo(ShortcutLayout.maxDockItems));
        for (var row = 0; row < rows; row++) {
          final items = layout.dockItemsForRow(row);
          expect(items, isNotEmpty);
          expect(items.length, lessThanOrEqualTo(ShortcutLayout.maxDockItemsPerRow));
        }
        expect(layout.dockItemsForRow(1).isEmpty, rows == 1);
        expect(ShortcutLayout.fromJson(layout.toJson()).toJson(), layout.toJson());
        expect(preset.applyTo(layout.items).toJson(), layout.toJson());
      }
    }
  });

  test('reapplying keeps moved keys, custom labels and tray order intact', () {
    const preset = ShortcutPreset.commonDouble;
    final first = preset.applyTo(ShortcutLayout.defaults().items);
    final moved = first.dockItems.first.copyWith(
      placement: ShortcutPlacement.tray,
      label: '自定义',
    );
    final tray = [moved, ...first.trayItems];
    final second = preset.applyTo(tray);
    expect(second.trayItems, tray);
    expect(second.dockItems.first.id, isNot(moved.id));
    expect(second.dockItems.first.label, 'Esc');
    expect(ShortcutPreset.terminal.applyTo(second.items).trayItems, tray);
  });

  test('office combinations and terminal navigation use the expected keys', () {
    final office = ShortcutPreset.office.applyTo([]).dockItems;
    expect(office.first.keys, [StickyModifier.ctrl.scancode, const ScancodeSpec(0x2E)]);
    expect(office[1].keys, [StickyModifier.ctrl.scancode, const ScancodeSpec(0x2F)]);
    final terminal = ShortcutPreset.terminalDouble.applyTo([]).dockItems;
    expect(terminal.firstWhere((item) => item.label == 'Ctrl').stickyModifier,
        StickyModifier.ctrl);
    expect(terminal.firstWhere((item) => item.label == '↑').keys.single,
        const ScancodeSpec(0x48, extended: true));
  });
}
