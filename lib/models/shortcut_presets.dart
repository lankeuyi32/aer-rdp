import 'package:flutter/services.dart';

import '../services/scancode_mapper.dart';
import 'shortcut_config.dart';

enum ShortcutPreset {
  common('常用', [
    ['Esc', 'Tab', 'Ctrl', 'Alt', 'Shift', 'Win', '⌫', '⏎', '←', '↑', '↓', '→'],
  ]),
  office('办公', [
    ['复制', '粘贴', '撤销', '全选', '保存', '剪切', '查找', 'Ctrl', 'Shift', 'Tab', '⏎'],
  ]),
  terminal('终端', [
    ['Esc', 'Tab', 'Ctrl', '↑', '↓', '⏎', 'Alt', '←', '→', 'Home', 'End', '⌫'],
  ]),
  commonDouble('常用', [
    ['Esc', 'Tab', 'Ctrl', 'Alt', 'Del', '↑', '⌫', 'Home'],
    ['Shift', 'Win', 'Alt+Tab', '←', '↓', '→', 'End'],
  ]),
  officeDouble('办公', [
    ['复制', '粘贴', '剪切', '撤销', '重做', '全选', '保存', '查找'],
    ['Ctrl', 'Shift', 'Alt', 'Win', 'Tab', '⏎', '←', '→'],
  ]),
  terminalDouble('终端', [
    ['Esc', 'Tab', 'Ctrl', 'Alt', 'Home', '↑', 'End', 'PgUp'],
    ['中断', '粘贴', 'Shift', '⏎', '←', '↓', '→', 'PgDn'],
  ]);

  const ShortcutPreset(this.label, this._rows);

  final String label;
  final List<List<String>> _rows;
  int get dockRows => _rows.length;
  String get preview => _rows.map((row) => row.join('  ')).join('\n');

  static final _keys = <String, List<ScancodeSpec>>{
    for (final item in ShortcutLayout.defaults().items) item.label: item.keys,
    for (final (label, key) in const [
      ('复制', LogicalKeyboardKey.keyC),
      ('粘贴', LogicalKeyboardKey.keyV),
      ('剪切', LogicalKeyboardKey.keyX),
      ('撤销', LogicalKeyboardKey.keyZ),
      ('重做', LogicalKeyboardKey.keyY),
      ('全选', LogicalKeyboardKey.keyA),
      ('保存', LogicalKeyboardKey.keyS),
      ('查找', LogicalKeyboardKey.keyF),
      ('中断', LogicalKeyboardKey.keyC),
    ])
      label: [StickyModifier.ctrl.scancode, ScancodeMapper.mapLogicalKey(key)!],
  };

  ShortcutLayout applyTo(Iterable<ShortcutItem> current) {
    final tray = current
        .where((item) => item.placement == ShortcutPlacement.tray)
        .toList();
    final ids = {for (final item in tray) item.id};
    final dock = <ShortcutItem>[];
    for (final (row, labels) in _rows.indexed) {
      for (final keyLabel in labels) {
        final base = 'preset-$name-$keyLabel';
        var id = base;
        var suffix = 1;
        while (!ids.add(id)) {
          id = '$base-${suffix++}';
        }
        dock.add(ShortcutItem(
          id: id,
          label: keyLabel,
          keys: _keys[keyLabel]!,
          placement: ShortcutPlacement.dock,
          dockRow: row,
        ));
      }
    }
    return ShortcutLayout(dockRows: dockRows, items: [...dock, ...tray]);
  }
}
