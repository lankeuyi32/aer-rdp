import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../services/scancode_mapper.dart';

enum ShortcutPlacement { dock, tray }

@immutable
class ShortcutItem {
  ShortcutItem({
    required this.id,
    required this.label,
    required Iterable<ScancodeSpec> keys,
    required this.placement,
    this.dockRow = 0,
  }) : keys = List.unmodifiable(keys) {
    if (id.trim().isEmpty || label.trim().isEmpty || this.keys.isEmpty) {
      throw ArgumentError('A shortcut requires an ID, a label, and a key.');
    }
    if (this.keys.any((key) => key.code < 0 || key.code > 0xFF)) {
      throw ArgumentError('Shortcut scancodes must fit in one byte.');
    }
    if (dockRow < 0 || dockRow > 1) {
      throw ArgumentError.value(dockRow, 'dockRow', 'Must be 0 or 1.');
    }
  }

  final String id;
  final String label;
  final List<ScancodeSpec> keys;
  final ShortcutPlacement placement;
  final int dockRow;

  /// Returns the matching [StickyModifier] when this item represents a single
  /// sticky modifier key (Ctrl, Alt, Shift, or Win), or `null` otherwise.
  StickyModifier? get stickyModifier => stickyModifierFor(this);

  static StickyModifier? stickyModifierFor(ShortcutItem item) {
    if (item.keys.length != 1) return null;
    final single = item.keys.single;
    for (final modifier in StickyModifier.values) {
      if (modifier.scancode == single) return modifier;
    }
    return null;
  }

  ShortcutItem copyWith({
    String? id,
    String? label,
    Iterable<ScancodeSpec>? keys,
    ShortcutPlacement? placement,
    int? dockRow,
  }) => ShortcutItem(
    id: id ?? this.id,
    label: label ?? this.label,
    keys: keys ?? this.keys,
    placement: placement ?? this.placement,
    dockRow: dockRow ?? this.dockRow,
  );

  factory ShortcutItem.fromJson(Map<String, Object?> json) {
    final id = json['id'];
    final label = json['label'];
    final keys = json['keys'];
    final placement = switch (json['placement']) {
      'dock' => ShortcutPlacement.dock,
      'tray' => ShortcutPlacement.tray,
      _ => throw const FormatException('Invalid shortcut placement'),
    };
    final rawDockRow = json['dockRow'];
    final int dockRow;
    if (rawDockRow == null) {
      dockRow = 0;
    } else if (rawDockRow is int && (rawDockRow == 0 || rawDockRow == 1)) {
      dockRow = rawDockRow;
    } else {
      throw const FormatException('Invalid dockRow');
    }
    if (id is! String || label is! String || keys is! List<Object?>) {
      throw const FormatException('Invalid shortcut item');
    }
    try {
      return ShortcutItem(
        id: id,
        label: label,
        keys: keys.map((key) {
          if (key case {
            'code': final int code,
            'extended': final bool extended,
          }) {
            return ScancodeSpec(code, extended: extended);
          }
          throw const FormatException('Invalid shortcut scancode');
        }),
        placement: placement,
        dockRow: dockRow,
      );
    } on ArgumentError catch (error) {
      throw FormatException(error.message.toString());
    }
  }

  Map<String, Object?> toJson() => {
    'id': id,
    'label': label,
    'keys': [
      for (final key in keys) {'code': key.code, 'extended': key.extended},
    ],
    'placement': placement.name,
    'dockRow': dockRow,
  };
}

@immutable
class ShortcutLayout {
  ShortcutLayout({required Iterable<ShortcutItem> items, this.dockRows = 1})
    : items = List.unmodifiable(items) {
    if (dockRows < 1 || dockRows > 2) {
      throw ArgumentError.value(dockRows, 'dockRows', 'Must be 1 or 2.');
    }
    if (this.items.map((item) => item.id).toSet().length != this.items.length) {
      throw ArgumentError('Shortcut IDs must be unique.');
    }
  }

  final List<ShortcutItem> items;
  final int dockRows;

  static const int maxDockItems = 24;
  static const int maxDockItemsPerRow = 12;
  static const int maxTrayItems = 36;

  List<ShortcutItem> get dockItems => _itemsAt(ShortcutPlacement.dock);
  List<ShortcutItem> get trayItems => _itemsAt(ShortcutPlacement.tray);

  List<ShortcutItem> dockItemsForRow(int row) => List.unmodifiable(
    items.where(
      (item) => item.placement == ShortcutPlacement.dock && item.dockRow == row,
    ),
  );

  /// Partitions [dockItems] into top (`row1`) and bottom (`row2`) rows for
  /// 2-row rendering. Falls back to an even split when no dock item has
  /// `dockRow == 1` yet (e.g. a legacy 1-row layout switched to 2 rows).
  (List<ShortcutItem> row1, List<ShortcutItem> row2) get dockRowPartition {
    final row1 = dockItemsForRow(0);
    final row2 = dockItemsForRow(1);
    if (row2.isEmpty && row1.length > 1) {
      final splitIndex = (row1.length + 1) ~/ 2;
      return (
        List.unmodifiable(row1.sublist(0, splitIndex)),
        List.unmodifiable(row1.sublist(splitIndex)),
      );
    }
    return (row1, row2);
  }

  List<ShortcutItem> _itemsAt(ShortcutPlacement placement) =>
      List.unmodifiable(items.where((item) => item.placement == placement));

  static ShortcutItem defaultModifierItem(
    StickyModifier modifier, {
    int? dockRow,
  }) => ShortcutItem(
    id: 'dock-${modifier.label}',
    label: modifier.label,
    keys: [modifier.scancode],
    placement: ShortcutPlacement.dock,
    dockRow:
        dockRow ??
        (modifier == StickyModifier.ctrl || modifier == StickyModifier.alt
            ? 0
            : 1),
  );

  factory ShortcutLayout.fromJson(Map<String, Object?> json) {
    final items = json['items'];
    if (items is! List<Object?>) {
      throw const FormatException('Invalid shortcut layout');
    }
    final rawDockRows = json['dockRows'];
    final int dockRows;
    if (rawDockRows == null) {
      dockRows = 1;
    } else if (rawDockRows is int && (rawDockRows == 1 || rawDockRows == 2)) {
      dockRows = rawDockRows;
    } else {
      throw const FormatException('Invalid dockRows');
    }
    final includesModifiers = json['includesModifiers'] == true;
    final hasExplicitDockRows = items.any(
      (item) => item is Map<String, Object?> && item.containsKey('dockRow'),
    );
    try {
      final parsed = [
        for (final item in items)
          if (item is Map<String, Object?>)
            ShortcutItem.fromJson(item)
          else
            throw const FormatException('Invalid shortcut item'),
      ];
      if (!includesModifiers) {
        final existingIds = {for (final item in parsed) item.id};
        final existingDockModifiers = {
          for (final item in parsed)
            if (item.placement == ShortcutPlacement.dock &&
                item.stickyModifier != null)
              item.stickyModifier!,
        };
        final missing = [
          for (final modifier in StickyModifier.values)
            if (!existingDockModifiers.contains(modifier) &&
                !existingIds.contains('dock-${modifier.label}'))
              defaultModifierItem(modifier),
        ];
        if (missing.isNotEmpty) {
          var dockSeen = 0;
          var insertIndex = 0;
          for (var i = 0; i < parsed.length; i++) {
            if (parsed[i].placement == ShortcutPlacement.dock) {
              dockSeen++;
              insertIndex = i + 1;
              if (dockSeen == 2) break;
            }
          }
          parsed.insertAll(insertIndex, missing);
        }
      }
      if (!hasExplicitDockRows) {
        var row0Count = 0;
        var row1Count = 0;
        for (var i = 0; i < parsed.length; i++) {
          final item = parsed[i];
          if (item.placement != ShortcutPlacement.dock) continue;
          final assignedRow =
              _defaultDockRowFor(item) ?? (row0Count <= row1Count ? 0 : 1);
          if (assignedRow == 0) {
            row0Count++;
          } else {
            row1Count++;
          }
          if (item.dockRow != assignedRow) {
            parsed[i] = item.copyWith(dockRow: assignedRow);
          }
        }
        final arrowItems = <ShortcutItem>[];
        for (final arrowKey in _trailingArrowOrder) {
          for (final item in parsed) {
            if (item.placement == ShortcutPlacement.dock &&
                item.keys.length == 1 &&
                item.keys.single == arrowKey) {
              arrowItems.add(item);
            }
          }
        }
        if (arrowItems.isNotEmpty) {
          final arrowIds = {for (final item in arrowItems) item.id};
          parsed.removeWhere((item) => arrowIds.contains(item.id));
          final lastDockIndex = parsed.lastIndexWhere(
            (item) => item.placement == ShortcutPlacement.dock,
          );
          parsed.insertAll(lastDockIndex + 1, arrowItems);
        }
      }
      return ShortcutLayout(items: parsed, dockRows: dockRows);
    } on ArgumentError catch (error) {
      throw FormatException(error.message.toString());
    }
  }

  static const List<ScancodeSpec> _trailingArrowOrder = [
    ScancodeSpec(0x4B, extended: true), // ← (row 1)
    ScancodeSpec(0x48, extended: true), // ↑ (row 0)
    ScancodeSpec(0x50, extended: true), // ↓ (row 1)
    ScancodeSpec(0x4D, extended: true), // → (row 1)
  ];

  static final Set<ScancodeSpec> _topRowSingleKeys = {
    const ScancodeSpec(0x01), // Esc
    const ScancodeSpec(0x0F), // Tab
    const ScancodeSpec(0x1D), // Ctrl
    const ScancodeSpec(0x38), // Alt
    const ScancodeSpec(0x48, extended: true), // ↑
    const ScancodeSpec(0x0E), // ⌫
    const ScancodeSpec(0x53, extended: true), // Del
  };

  static final Set<ScancodeSpec> _bottomRowSingleKeys = {
    const ScancodeSpec(0x2A), // Shift
    const ScancodeSpec(0x5B, extended: true), // Win
    const ScancodeSpec(0x1C), // ⏎
    const ScancodeSpec(0x4B, extended: true), // ←
    const ScancodeSpec(0x50, extended: true), // ↓
    const ScancodeSpec(0x4D, extended: true), // →
  };

  static int? _defaultDockRowFor(ShortcutItem item) {
    if (item.keys.length == 1) {
      final single = item.keys.single;
      if (_topRowSingleKeys.contains(single)) return 0;
      if (_bottomRowSingleKeys.contains(single)) return 1;
      return null;
    }
    if (item.keys.length == 3 &&
        item.keys[0] == StickyModifier.ctrl.scancode &&
        item.keys[1] == StickyModifier.alt.scancode &&
        item.keys[2] == const ScancodeSpec(0x53, extended: true)) {
      return 1;
    }
    return null;
  }

  Map<String, Object?> toJson() => {
    'items': [for (final item in items) item.toJson()],
    'dockRows': dockRows,
    'includesModifiers': true,
  };

  factory ShortcutLayout.defaults() => _defaults;

  static final ShortcutLayout _defaults = ShortcutLayout(
    items: [
      _defaultItem(
        ShortcutPlacement.dock,
        'Esc',
        LogicalKeyboardKey.escape,
        dockRow: 0,
      ),
      _defaultItem(
        ShortcutPlacement.dock,
        'Tab',
        LogicalKeyboardKey.tab,
        dockRow: 0,
      ),
      defaultModifierItem(StickyModifier.ctrl, dockRow: 0),
      defaultModifierItem(StickyModifier.alt, dockRow: 0),
      defaultModifierItem(StickyModifier.shift, dockRow: 1),
      defaultModifierItem(StickyModifier.win, dockRow: 1),
      _defaultItem(
        ShortcutPlacement.dock,
        'Ctrl+Alt+Del',
        LogicalKeyboardKey.delete,
        modifiers: const [StickyModifier.ctrl, StickyModifier.alt],
        dockRow: 1,
      ),
      _defaultItem(
        ShortcutPlacement.dock,
        'Del',
        LogicalKeyboardKey.delete,
        dockRow: 0,
      ),
      _defaultItem(
        ShortcutPlacement.dock,
        '⌫',
        LogicalKeyboardKey.backspace,
        dockRow: 0,
      ),
      _defaultItem(
        ShortcutPlacement.dock,
        '⏎',
        LogicalKeyboardKey.enter,
        dockRow: 1,
      ),
      _defaultItem(
        ShortcutPlacement.dock,
        '←',
        LogicalKeyboardKey.arrowLeft,
        dockRow: 1,
      ),
      _defaultItem(
        ShortcutPlacement.dock,
        '↑',
        LogicalKeyboardKey.arrowUp,
        dockRow: 0,
      ),
      _defaultItem(
        ShortcutPlacement.dock,
        '↓',
        LogicalKeyboardKey.arrowDown,
        dockRow: 1,
      ),
      _defaultItem(
        ShortcutPlacement.dock,
        '→',
        LogicalKeyboardKey.arrowRight,
        dockRow: 1,
      ),
      _defaultItem(
        ShortcutPlacement.tray,
        'Alt+Tab',
        LogicalKeyboardKey.tab,
        modifiers: const [StickyModifier.alt],
      ),
      _defaultItem(
        ShortcutPlacement.tray,
        'Win+D',
        LogicalKeyboardKey.keyD,
        modifiers: const [StickyModifier.win],
      ),
      _defaultItem(
        ShortcutPlacement.tray,
        'Win+E',
        LogicalKeyboardKey.keyE,
        modifiers: const [StickyModifier.win],
      ),
      _defaultItem(
        ShortcutPlacement.tray,
        'Ctrl+Alt+Del',
        LogicalKeyboardKey.delete,
        modifiers: const [StickyModifier.ctrl, StickyModifier.alt],
      ),
      _defaultItem(
        ShortcutPlacement.tray,
        'Ctrl+C',
        LogicalKeyboardKey.keyC,
        modifiers: const [StickyModifier.ctrl],
      ),
      _defaultItem(
        ShortcutPlacement.tray,
        'Ctrl+V',
        LogicalKeyboardKey.keyV,
        modifiers: const [StickyModifier.ctrl],
      ),
      _defaultItem(
        ShortcutPlacement.tray,
        'Ctrl+Z',
        LogicalKeyboardKey.keyZ,
        modifiers: const [StickyModifier.ctrl],
      ),
      _defaultItem(
        ShortcutPlacement.tray,
        '任务管理',
        LogicalKeyboardKey.escape,
        modifiers: const [StickyModifier.ctrl, StickyModifier.shift],
      ),
      for (final (label, key) in _trayKeys)
        _defaultItem(ShortcutPlacement.tray, label, key),
      for (final key in _functionKeys)
        _defaultItem(ShortcutPlacement.tray, key.keyLabel, key),
    ],
  );

  static ShortcutItem _defaultItem(
    ShortcutPlacement placement,
    String label,
    LogicalKeyboardKey key, {
    List<StickyModifier> modifiers = const [],
    int dockRow = 0,
  }) => ShortcutItem(
    id: '${placement.name}-$label',
    label: label,
    keys: [
      for (final modifier in modifiers) modifier.scancode,
      ScancodeMapper.mapLogicalKey(key)!,
    ],
    placement: placement,
    dockRow: dockRow,
  );

  static const _trayKeys = [
    ('Ins', LogicalKeyboardKey.insert),
    ('Del', LogicalKeyboardKey.delete),
    ('Home', LogicalKeyboardKey.home),
    ('End', LogicalKeyboardKey.end),
    ('PgUp', LogicalKeyboardKey.pageUp),
    ('PgDn', LogicalKeyboardKey.pageDown),
  ];

  static const _functionKeys = [
    LogicalKeyboardKey.f1,
    LogicalKeyboardKey.f2,
    LogicalKeyboardKey.f3,
    LogicalKeyboardKey.f4,
    LogicalKeyboardKey.f5,
    LogicalKeyboardKey.f6,
    LogicalKeyboardKey.f7,
    LogicalKeyboardKey.f8,
    LogicalKeyboardKey.f9,
    LogicalKeyboardKey.f10,
    LogicalKeyboardKey.f11,
    LogicalKeyboardKey.f12,
  ];
}
