import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../models/shortcut_config.dart';
import '../../services/scancode_mapper.dart';
import '../../services/shortcut_store.dart';
import '../aer_keys.dart';
import '../common/adaptive_dialog.dart';

extension on ShortcutPlacement {
  String get label => switch (this) {
    ShortcutPlacement.dock => '常驻底栏',
    ShortcutPlacement.tray => '展开面板',
  };
}

class ShortcutEditorDialog extends StatefulWidget {
  const ShortcutEditorDialog({super.key, required this.shortcutStore});

  final ShortcutStore shortcutStore;

  @override
  State<ShortcutEditorDialog> createState() => _ShortcutEditorDialogState();
}

class _ShortcutEditorDialogState extends State<ShortcutEditorDialog> {
  late List<ShortcutItem> _draft = widget.shortcutStore.layout.items.toList();
  bool _saving = false;
  bool _saveFailed = false;

  Future<void> _editItem([int? index]) async {
    final existing = index == null ? null : _draft[index];
    final item = await showDialog<ShortcutItem>(
      context: context,
      builder: (_) => _ShortcutItemDialog(existing: existing),
    );
    if (!mounted || item == null) return;
    setState(() {
      if (index == null) {
        _draft.add(item);
      } else {
        _draft[index] = item;
      }
    });
  }

  void _swapItems(int first, int second) {
    setState(() {
      final item = _draft[first];
      _draft[first] = _draft[second];
      _draft[second] = item;
    });
  }

  Future<void> _save() async {
    if (_saving) return;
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

  Widget _buildSection(ShortcutPlacement placement) {
    final indices = [
      for (var index = 0; index < _draft.length; index++)
        if (_draft[index].placement == placement) index,
    ];
    final theme = Theme.of(context);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Text(placement.label, style: theme.textTheme.titleSmall),
        ),
        if (indices.isEmpty) const Text('暂无快捷键'),
        for (var position = 0; position < indices.length; position++)
          _buildItemRow(
            indices[position],
            previousIndex: position == 0 ? null : indices[position - 1],
            nextIndex: position + 1 == indices.length
                ? null
                : indices[position + 1],
          ),
      ],
    );
  }

  Widget _buildItemRow(int index, {int? previousIndex, int? nextIndex}) {
    final item = _draft[index];
    return Card(
      key: AerKeys.shortcutItemRow(item.id),
      elevation: 0,
      margin: const EdgeInsets.only(bottom: 6),
      child: ListTile(
        contentPadding: const EdgeInsets.symmetric(horizontal: 8),
        title: Text(item.label, maxLines: 1, overflow: TextOverflow.ellipsis),
        subtitle: Text(
          _comboLabel(item.keys),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            IconButton(
              visualDensity: VisualDensity.compact,
              icon: const Icon(Icons.keyboard_arrow_up),
              tooltip: '上移',
              onPressed: _saving || previousIndex == null
                  ? null
                  : () => _swapItems(index, previousIndex),
            ),
            IconButton(
              visualDensity: VisualDensity.compact,
              icon: const Icon(Icons.keyboard_arrow_down),
              tooltip: '下移',
              onPressed: _saving || nextIndex == null
                  ? null
                  : () => _swapItems(index, nextIndex),
            ),
            IconButton(
              visualDensity: VisualDensity.compact,
              icon: const Icon(Icons.edit_outlined, size: 18),
              tooltip: '编辑',
              onPressed: _saving ? null : () => _editItem(index),
            ),
            IconButton(
              visualDensity: VisualDensity.compact,
              icon: const Icon(Icons.delete_outline, size: 18),
              tooltip: '删除',
              onPressed: _saving
                  ? null
                  : () => setState(() => _draft.removeAt(index)),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return PopScope(
      canPop: !_saving,
      child: AdaptiveDialogShell(
        key: AerKeys.shortcutEditorDialog,
        maxWidth: 520,
        title: const Text('快捷键编辑'),
        titleTrailing: FilledButton.tonalIcon(
          key: AerKeys.shortcutEditorAddButton,
          onPressed: _saving ? null : _editItem,
          icon: const Icon(Icons.add, size: 18),
          label: const Text('新增'),
          style: FilledButton.styleFrom(visualDensity: VisualDensity.compact),
        ),
        actions: [
          TextButton(
            key: AerKeys.shortcutEditorResetButton,
            onPressed: _saving
                ? null
                : () => setState(() {
                    _draft = ShortcutLayout.defaults().items.toList();
                    _saveFailed = false;
                  }),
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
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            _buildSection(ShortcutPlacement.dock),
            const SizedBox(height: 8),
            _buildSection(ShortcutPlacement.tray),
          ],
        ),
      ),
    );
  }
}

class _ShortcutItemDialog extends StatefulWidget {
  const _ShortcutItemDialog({this.existing});

  final ShortcutItem? existing;

  @override
  State<_ShortcutItemDialog> createState() => _ShortcutItemDialogState();
}

class _ShortcutItemDialogState extends State<_ShortcutItemDialog> {
  late final _labelController = TextEditingController(
    text: widget.existing?.label,
  );
  late ShortcutPlacement _placement =
      widget.existing?.placement ?? ShortcutPlacement.tray;
  late ScancodeSpec? _mainKey = widget.existing?.keys.last;
  late final _originalPrefix = switch (widget.existing) {
    final item? => item.keys.take(item.keys.length - 1),
    null => const <ScancodeSpec>[],
  };
  late final _modifiers = {
    for (final modifier in StickyModifier.values)
      if (_originalPrefix.contains(modifier.scancode)) modifier,
  };
  bool _modifiersChanged = false;

  @override
  void dispose() {
    _labelController.dispose();
    super.dispose();
  }

  void _save() {
    final mainKey = _mainKey;
    if (mainKey == null) return;
    final keys = [
      if (_modifiersChanged) ...[
        for (final modifier in StickyModifier.values)
          if (_modifiers.contains(modifier)) modifier.scancode,
      ] else
        ..._originalPrefix,
      mainKey,
    ];
    final label = _labelController.text.trim();
    Navigator.of(context).pop(
      ShortcutItem(
        id:
            widget.existing?.id ??
            'custom-${DateTime.now().microsecondsSinceEpoch}',
        label: label.isEmpty ? _comboLabel(keys) : label,
        keys: keys,
        placement: _placement,
      ),
    );
  }

  Future<void> _pickMainKey() async {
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
                selected: _mainKey == entry.key,
                onSelected: (_) => Navigator.of(context).pop(entry.key),
              ),
          ],
        ),
      ),
    );
    if (mounted && picked != null) setState(() => _mainKey = picked);
  }

  @override
  Widget build(BuildContext context) {
    return AdaptiveDialogShell(
      key: AerKeys.shortcutItemDialog,
      maxWidth: 440,
      title: Text(widget.existing == null ? '新增快捷键' : '编辑快捷键'),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          key: AerKeys.shortcutItemSaveButton,
          onPressed: _mainKey == null ? null : _save,
          child: const Text('确定'),
        ),
      ],
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            key: AerKeys.shortcutItemLabel,
            controller: _labelController,
            decoration: const InputDecoration(
              labelText: '名称（选填）',
              border: OutlineInputBorder(),
            ),
          ),
          const SizedBox(height: 12),
          const Text('显示位置'),
          Wrap(
            spacing: 8,
            children: [
              for (final placement in ShortcutPlacement.values)
                ChoiceChip(
                  label: Text(placement.label),
                  selected: _placement == placement,
                  onSelected: (_) => setState(() => _placement = placement),
                ),
            ],
          ),
          const SizedBox(height: 12),
          const Text('修饰键'),
          Wrap(
            spacing: 8,
            children: [
              for (final modifier in StickyModifier.values)
                FilterChip(
                  label: Text(modifier.label),
                  selected: _modifiers.contains(modifier),
                  onSelected: (selected) => setState(() {
                    _modifiersChanged = true;
                    if (selected) {
                      _modifiers.add(modifier);
                    } else {
                      _modifiers.remove(modifier);
                    }
                  }),
                ),
            ],
          ),
          const SizedBox(height: 8),
          OutlinedButton.icon(
            key: AerKeys.shortcutItemMainKey,
            onPressed: _pickMainKey,
            icon: const Icon(Icons.keyboard_outlined, size: 20),
            label: Text(switch (_mainKey) {
              final key? => '主键：${_keyLabel(key)}',
              null => '选择主键',
            }),
          ),
        ],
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
