import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../models/shortcut_config.dart';
import '../../services/scancode_mapper.dart';
import '../../services/shortcut_store.dart';
import '../aer_keys.dart';
import '../common/adaptive_dialog.dart';
import '../session/special_key_bar.dart';

extension on ShortcutPlacement {
  String get label => this == ShortcutPlacement.dock ? '常驻底栏' : '展开面板';
  ShortcutPlacement get other => this == ShortcutPlacement.dock
      ? ShortcutPlacement.tray
      : ShortcutPlacement.dock;
}

class ShortcutEditorDialog extends StatefulWidget {
  const ShortcutEditorDialog({super.key, required this.shortcutStore});

  final ShortcutStore shortcutStore;

  @override
  State<ShortcutEditorDialog> createState() => _ShortcutEditorDialogState();
}

class _ShortcutEditorDialogState extends State<ShortcutEditorDialog> {
  late List<ShortcutItem> _draft = widget.shortcutStore.layout.items.toList();
  final _labelController = TextEditingController();
  final _trayScrollController = ScrollController();
  final _dockScrollController = ScrollController();
  ShortcutItem? _selected;
  ({ShortcutItem item, String? previous, String? next})? _deleted;
  bool _expanded = true;
  bool _saving = false;
  bool _saveFailed = false;

  @override
  void dispose() {
    _labelController.dispose();
    _trayScrollController.dispose();
    _dockScrollController.dispose();
    super.dispose();
  }

  void _revealLastKey(ShortcutPlacement placement) {
    final controller = placement == ShortcutPlacement.tray
        ? _trayScrollController
        : _dockScrollController;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !controller.hasClients) return;
      controller.jumpTo(controller.position.maxScrollExtent);
    });
  }

  void _select(ShortcutItem item) {
    if (_selected?.id == item.id) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _selected = item;
      _labelController.text = item.label == _comboLabel(item.keys)
          ? ''
          : item.label;
    });
  }

  void _add(ShortcutPlacement placement) {
    var timestamp = DateTime.now().microsecondsSinceEpoch;
    var id = 'custom-$timestamp';
    while (_draft.any((item) => item.id == id) || _deleted?.item.id == id) {
      id = 'custom-${++timestamp}';
    }
    final keys = [ScancodeMapper.mapLogicalKey(LogicalKeyboardKey.enter)!];
    final item = ShortcutItem(
      id: id,
      label: _comboLabel(keys),
      keys: keys,
      placement: placement,
    );
    _draft.add(item);
    _select(item);
    _revealLastKey(placement);
  }

  void _updateSelected(List<ScancodeSpec> keys) {
    final item = _selected!;
    final label = _labelController.text.trim();
    final updated = ShortcutItem(
      id: item.id,
      label: label.isEmpty ? _comboLabel(keys) : label,
      keys: keys,
      placement: item.placement,
    );
    setState(() {
      _draft[_draft.indexOf(item)] = updated;
      _selected = updated;
    });
  }

  void _toggleModifier(ShortcutItem item, StickyModifier modifier, bool on) {
    final prefix = item.keys.take(item.keys.length - 1).toList();
    if (on) {
      final following = StickyModifier.values.skip(modifier.index + 1);
      final index = prefix.indexWhere(
        (key) => following.any((next) => next.scancode == key),
      );
      prefix.insert(index < 0 ? prefix.length : index, modifier.scancode);
    } else {
      prefix.removeWhere((key) => key == modifier.scancode);
    }
    _updateSelected([...prefix, item.keys.last]);
  }

  Future<void> _pickMainKey(ShortcutItem item) async {
    FocusScope.of(context).unfocus();
    final picked = await showDialog<ScancodeSpec>(
      context: context,
      builder: (context) => AdaptiveDialogShell(
        key: AerKeys.shortcutKeyPickerDialog,
        maxWidth: 440,
        title: const Text('选择主键'),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('取消'),
          ),
        ],
        child: Wrap(
          spacing: 8,
          runSpacing: 4,
          children: [
            for (final entry in _pickerKeys.entries)
              ChoiceChip(
                label: Text(entry.value),
                selected: item.keys.last == entry.key,
                onSelected: (_) => Navigator.of(context).pop(entry.key),
              ),
          ],
        ),
      ),
    );
    if (mounted && picked != null && _selected?.id == item.id && !_saving) {
      final keys = _selected!.keys;
      _updateSelected([...keys.take(keys.length - 1), picked]);
    }
  }

  void _move(
    String id,
    ShortcutPlacement placement, {
    ShortcutItem? target,
    bool after = false,
  }) {
    final from = _draft.indexWhere((item) => item.id == id);
    if (_saving || from < 0 || target?.id == id) return;
    final item = _draft[from];
    _select(item);
    setState(() {
      _draft.removeAt(from);
      final to = target == null
          ? _draft.length
          : _draft.indexOf(target) + (after ? 1 : 0);
      final moved = ShortcutItem(
        id: item.id,
        label: item.label,
        keys: item.keys,
        placement: placement,
      );
      _draft.insert(to, moved);
      _selected = moved;
      if (placement == ShortcutPlacement.tray) _expanded = true;
    });
    if (target == null) _revealLastKey(placement);
  }

  void _delete(ShortcutItem item, ShortcutItem? previous, ShortcutItem? next) {
    FocusScope.of(context).unfocus();
    setState(() {
      _deleted = (item: item, previous: previous?.id, next: next?.id);
      _draft.remove(item);
      _selected = null;
    });
  }

  void _undoDelete() {
    final deleted = _deleted!;
    final item = deleted.item;
    int findNeighbor(String? id) => _draft.indexWhere(
      (candidate) =>
          candidate.id == id && candidate.placement == item.placement,
    );
    final next = findNeighbor(deleted.next);
    final previous = findNeighbor(deleted.previous);
    setState(() {
      _draft.insert(
        next >= 0 ? next : (previous >= 0 ? previous + 1 : _draft.length),
        item,
      );
      _deleted = null;
      if (item.placement == ShortcutPlacement.tray) _expanded = true;
    });
    _select(item);
  }

  Future<void> _save() async {
    if (_saving) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _saving = true;
      _saveFailed = false;
    });
    try {
      await widget.shortcutStore.saveLayout(ShortcutLayout(items: _draft));
      if (mounted) Navigator.of(context).pop();
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _saveFailed = true;
      });
    }
  }

  Widget _previewKey(ShortcutItem item) {
    final inTray = item.placement == ShortcutPlacement.tray;
    final combo = _comboLabel(item.keys);
    Widget keycap({bool highlighted = false, VoidCallback? onTap}) =>
        ShortcutKeycap(
          label: item.label,
          tooltip: item.label == combo ? combo : '${item.label} · $combo',
          tooltipTriggerMode: TooltipTriggerMode.manual,
          inTray: inTray,
          selected: _selected?.id == item.id,
          highlighted: highlighted || _selected?.id == item.id,
          onTap: onTap,
        );

    return DragTarget<String>(
      key: AerKeys.shortcutItemRow(item.id),
      onWillAcceptWithDetails: (details) => !_saving && details.data != item.id,
      onAcceptWithDetails: (details) {
        final from = _draft.indexWhere((entry) => entry.id == details.data);
        final targetIndex = _draft.indexOf(item);
        _move(
          details.data,
          item.placement,
          target: item,
          after:
              from >= 0 &&
              from < targetIndex &&
              _draft[from].placement == item.placement,
        );
      },
      builder: (context, candidates, _) => LongPressDraggable<String>(
        data: item.id,
        maxSimultaneousDrags: _saving ? 0 : 1,
        feedback: Material(
          type: MaterialType.transparency,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 112),
            child: keycap(highlighted: true),
          ),
        ),
        childWhenDragging: Opacity(opacity: 0.4, child: keycap()),
        child: keycap(
          highlighted: candidates.isNotEmpty,
          onTap: _saving ? null : () => _select(item),
        ),
      ),
    );
  }

  Widget _addKey(ShortcutPlacement placement) {
    final inTray = placement == ShortcutPlacement.tray;
    return DragTarget<String>(
      onWillAcceptWithDetails: (_) => !_saving,
      onAcceptWithDetails: (details) => _move(details.data, placement),
      builder: (context, candidates, _) => ShortcutKeycap(
        key: inTray
            ? AerKeys.shortcutEditorAddButton
            : AerKeys.shortcutEditorAddDockButton,
        icon: Icons.add,
        inTray: inTray,
        tooltip: candidates.isEmpty
            ? '添加到${placement.label}'
            : '移至${placement.label}末尾',
        highlighted: candidates.isNotEmpty,
        onTap: _saving ? null : () => _add(placement),
      ),
    );
  }

  Widget _properties(ShortcutItem item, List<ShortcutItem> items) {
    final index = items.indexOf(item);
    final previous = index > 0 ? items[index - 1] : null;
    final next = index + 1 < items.length ? items[index + 1] : null;
    final inTray = item.placement == ShortcutPlacement.tray;
    final prefix = item.keys.take(item.keys.length - 1);
    return Column(
      key: AerKeys.shortcutItemDialog,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TextField(
          key: AerKeys.shortcutItemLabel,
          controller: _labelController,
          enabled: !_saving,
          decoration: InputDecoration(
            labelText: '名称（选填）',
            hintText: _comboLabel(item.keys),
            border: const OutlineInputBorder(),
          ),
          onChanged: (_) => _updateSelected(item.keys),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            for (final modifier in StickyModifier.values)
              FilterChip(
                label: Text(modifier.label),
                selected: prefix.contains(modifier.scancode),
                onSelected: _saving
                    ? null
                    : (on) => _toggleModifier(item, modifier, on),
              ),
            OutlinedButton.icon(
              key: AerKeys.shortcutItemMainKey,
              onPressed: _saving ? null : () => _pickMainKey(item),
              icon: const Icon(Icons.keyboard_outlined, size: 20),
              label: Text('主键 ${_keyLabel(item.keys.last)}'),
            ),
          ],
        ),
        Wrap(
          spacing: 4,
          children: [
            TextButton.icon(
              onPressed: _saving || previous == null
                  ? null
                  : () => _move(item.id, item.placement, target: previous),
              icon: const Icon(Icons.arrow_back, size: 16),
              label: Text(inTray ? '前移' : '左移'),
            ),
            TextButton.icon(
              onPressed: _saving || next == null
                  ? null
                  : () => _move(
                      item.id,
                      item.placement,
                      target: next,
                      after: true,
                    ),
              icon: const Icon(Icons.arrow_forward, size: 16),
              label: Text(inTray ? '后移' : '右移'),
            ),
            TextButton(
              onPressed: _saving
                  ? null
                  : () => _move(item.id, item.placement.other),
              child: Text('移至${item.placement.other.label}'),
            ),
            TextButton.icon(
              onPressed: _saving ? null : () => _delete(item, previous, next),
              icon: const Icon(Icons.delete_outline, size: 18),
              label: const Text('删除'),
            ),
          ],
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final dock = _draft
        .where((item) => item.placement == ShortcutPlacement.dock)
        .toList();
    final tray = _draft
        .where((item) => item.placement == ShortcutPlacement.tray)
        .toList();
    final trayHeight = (MediaQuery.sizeOf(context).height * 0.84 - 180).clamp(
      68.0,
      SpecialKeyBar.expandedPanelHeight,
    );
    final selected = _selected;
    return PopScope(
      canPop: !_saving,
      child: AdaptiveDialogShell(
        key: AerKeys.shortcutEditorDialog,
        maxWidth: 620,
        heightFactor: 0.84,
        title: const Text('快捷键编辑'),
        actions: [
          TextButton(
            key: AerKeys.shortcutEditorResetButton,
            onPressed: _saving
                ? null
                : () {
                    FocusScope.of(context).unfocus();
                    setState(() {
                      _draft = ShortcutLayout.defaults().items.toList();
                      _selected = null;
                      _deleted = null;
                      _expanded = true;
                      _saveFailed = false;
                    });
                  },
            child: const Text('恢复默认'),
          ),
          TextButton(
            key: AerKeys.shortcutEditorCancelButton,
            onPressed: _saving ? null : () => Navigator.of(context).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            key: AerKeys.shortcutEditorSaveButton,
            onPressed: _saving ? null : _save,
            child: Text(_saving ? '保存中…' : '保存'),
          ),
        ],
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (_saveFailed)
              Text(
                '保存失败，请重试。',
                style: TextStyle(color: theme.colorScheme.error),
              ),
            ShortcutBarSurface(
              expanded: _expanded,
              trayHeight: trayHeight,
              trayScrollController: _trayScrollController,
              dockScrollController: _dockScrollController,
              trayAddKey: _addKey(ShortcutPlacement.tray),
              trayChildren: tray.map(_previewKey).toList(),
              dockKeys: dock.map(_previewKey).toList(),
              dockAddKey: _addKey(ShortcutPlacement.dock),
              modifierKeys: [
                for (final modifier in StickyModifier.values)
                  ShortcutKeycap(
                    label: modifier.label,
                    isStickyIndicator: true,
                    dimmed: true,
                    onTap: null,
                  ),
              ],
              showKeyboard: true,
              onToggleExpanded: () => setState(() => _expanded = !_expanded),
            ),
            const SizedBox(height: 12),
            if (selected != null)
              _properties(
                selected,
                selected.placement == ShortcutPlacement.tray ? tray : dock,
              )
            else
              const Text('点按键帽编辑，长按拖动调整位置。'),
            if (_deleted case final deleted?)
              Semantics(
                liveRegion: true,
                child: Wrap(
                  spacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text('已删除 ${deleted.item.label}'),
                    TextButton(
                      onPressed: _saving ? null : _undoDelete,
                      child: const Text('撤销'),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

final _pickerKeys = _buildPickerKeys();

Map<ScancodeSpec, String> _buildPickerKeys() {
  final keys = <ScancodeSpec, String>{
    for (final key in ScancodeMapper.specialKeys) key.spec: key.label,
    ScancodeMapper.mapLogicalKey(LogicalKeyboardKey.enter)!: 'Enter',
    ScancodeMapper.mapLogicalKey(LogicalKeyboardKey.space)!: 'Space',
    ScancodeMapper.mapLogicalKey(LogicalKeyboardKey.pageUp)!: 'PgUp',
    ScancodeMapper.mapLogicalKey(LogicalKeyboardKey.pageDown)!: 'PgDn',
  };
  for (final key in ScancodeMapper.supportedLogicalKeys) {
    if (!ScancodeMapper.isModifierKey(key)) {
      keys.putIfAbsent(ScancodeMapper.mapLogicalKey(key)!, () => key.keyLabel);
    }
  }
  return keys;
}

String _comboLabel(Iterable<ScancodeSpec> keys) =>
    keys.map(_keyLabel).join('+');

String _keyLabel(ScancodeSpec key) {
  for (final modifier in StickyModifier.values) {
    if (modifier.scancode == key) return modifier.label;
  }
  return _pickerKeys[key] ??
      '${key.extended ? 'E0 ' : ''}0x${key.code.toRadixString(16).toUpperCase()}';
}
