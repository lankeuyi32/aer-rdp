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
  }) : keys = List.unmodifiable(keys) {
    if (id.trim().isEmpty || label.trim().isEmpty || this.keys.isEmpty) {
      throw ArgumentError('A shortcut requires an ID, a label, and a key.');
    }
    if (this.keys.any((key) => key.code < 0 || key.code > 0xFF)) {
      throw ArgumentError('Shortcut scancodes must fit in one byte.');
    }
  }

  final String id;
  final String label;
  final List<ScancodeSpec> keys;
  final ShortcutPlacement placement;

  factory ShortcutItem.fromJson(Map<String, Object?> json) {
    final id = json['id'];
    final label = json['label'];
    final keys = json['keys'];
    final placement = switch (json['placement']) {
      'dock' => ShortcutPlacement.dock,
      'tray' => ShortcutPlacement.tray,
      _ => throw const FormatException('Invalid shortcut placement'),
    };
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
  };
}

@immutable
class ShortcutLayout {
  ShortcutLayout({required Iterable<ShortcutItem> items})
    : items = List.unmodifiable(items) {
    if (this.items.map((item) => item.id).toSet().length != this.items.length) {
      throw ArgumentError('Shortcut IDs must be unique.');
    }
  }

  final List<ShortcutItem> items;

  List<ShortcutItem> get dockItems => _itemsAt(ShortcutPlacement.dock);
  List<ShortcutItem> get trayItems => _itemsAt(ShortcutPlacement.tray);

  List<ShortcutItem> _itemsAt(ShortcutPlacement placement) =>
      List.unmodifiable(items.where((item) => item.placement == placement));

  factory ShortcutLayout.fromJson(Map<String, Object?> json) {
    final items = json['items'];
    if (items is! List<Object?>) {
      throw const FormatException('Invalid shortcut layout');
    }
    try {
      return ShortcutLayout(
        items: items.map((item) {
          if (item is Map<String, Object?>) return ShortcutItem.fromJson(item);
          throw const FormatException('Invalid shortcut item');
        }),
      );
    } on ArgumentError catch (error) {
      throw FormatException(error.message.toString());
    }
  }

  Map<String, Object?> toJson() => {
    'items': [for (final item in items) item.toJson()],
  };

  factory ShortcutLayout.defaults() => _defaults;

  static final ShortcutLayout _defaults = ShortcutLayout(
    items: [
      for (final (label, key) in _dockKeys)
        _defaultItem(ShortcutPlacement.dock, label, key),
      _defaultItem(
        ShortcutPlacement.dock,
        'Ctrl+Alt+Del',
        LogicalKeyboardKey.delete,
        [StickyModifier.ctrl, StickyModifier.alt],
      ),
      _defaultItem(ShortcutPlacement.tray, 'Alt+Tab', LogicalKeyboardKey.tab, [
        StickyModifier.alt,
      ]),
      _defaultItem(ShortcutPlacement.tray, 'Win+D', LogicalKeyboardKey.keyD, [
        StickyModifier.win,
      ]),
      _defaultItem(ShortcutPlacement.tray, 'Win+E', LogicalKeyboardKey.keyE, [
        StickyModifier.win,
      ]),
      _defaultItem(
        ShortcutPlacement.tray,
        'Ctrl+Alt+Del',
        LogicalKeyboardKey.delete,
        [StickyModifier.ctrl, StickyModifier.alt],
      ),
      _defaultItem(ShortcutPlacement.tray, 'Ctrl+C', LogicalKeyboardKey.keyC, [
        StickyModifier.ctrl,
      ]),
      _defaultItem(ShortcutPlacement.tray, 'Ctrl+V', LogicalKeyboardKey.keyV, [
        StickyModifier.ctrl,
      ]),
      _defaultItem(ShortcutPlacement.tray, 'Ctrl+Z', LogicalKeyboardKey.keyZ, [
        StickyModifier.ctrl,
      ]),
      _defaultItem(ShortcutPlacement.tray, '任务管理', LogicalKeyboardKey.escape, [
        StickyModifier.ctrl,
        StickyModifier.shift,
      ]),
      for (final (label, key) in _trayKeys)
        _defaultItem(ShortcutPlacement.tray, label, key),
      for (final key in _functionKeys)
        _defaultItem(ShortcutPlacement.tray, key.keyLabel, key),
    ],
  );

  static ShortcutItem _defaultItem(
    ShortcutPlacement placement,
    String label,
    LogicalKeyboardKey key, [
    List<StickyModifier> modifiers = const [],
  ]) => ShortcutItem(
    id: '${placement.name}-$label',
    label: label,
    keys: [
      for (final modifier in modifiers) modifier.scancode,
      ScancodeMapper.mapLogicalKey(key)!,
    ],
    placement: placement,
  );

  static const _dockKeys = [
    ('Esc', LogicalKeyboardKey.escape),
    ('Tab', LogicalKeyboardKey.tab),
    ('←', LogicalKeyboardKey.arrowLeft),
    ('↓', LogicalKeyboardKey.arrowDown),
    ('↑', LogicalKeyboardKey.arrowUp),
    ('→', LogicalKeyboardKey.arrowRight),
    ('Del', LogicalKeyboardKey.delete),
    ('⌫', LogicalKeyboardKey.backspace),
    ('⏎', LogicalKeyboardKey.enter),
  ];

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
