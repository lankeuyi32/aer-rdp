import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../models/shortcut_config.dart';
import '../../models/shortcut_presets.dart';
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
  late int _dockRows = widget.shortcutStore.layout.dockRows;
  final _labelController = TextEditingController();
  final _trayScrollController = ScrollController();
  final _dockScrollController = ScrollController();
  ShortcutItem? _selected;
  ({ShortcutItem item, String? previous, String? next})? _deleted;
  bool _expanded = true;
  bool _saving = false;
  bool _saveFailed = false;

  @override
  void initState() {
    super.initState();
    if (_dockRows == 2) {
      _ensureExplicitDockRows();
    }
  }

  @override
  void dispose() {
    _labelController.dispose();
    _trayScrollController.dispose();
    _dockScrollController.dispose();
    super.dispose();
  }

  void _ensureExplicitDockRows() {
    final dock = _draft
        .where((item) => item.placement == ShortcutPlacement.dock)
        .toList();
    if (dock.length <= 1 || dock.any((item) => item.dockRow == 1)) {
      return;
    }
    final splitIndex = (dock.length + 1) ~/ 2;
    final row2Ids = {for (final item in dock.skip(splitIndex)) item.id};
    _draft = [
      for (final item in _draft)
        if (row2Ids.contains(item.id)) item.copyWith(dockRow: 1) else item,
    ];
    if (_selected case final selected? when row2Ids.contains(selected.id)) {
      _selected = _draft.firstWhere((item) => item.id == selected.id);
    }
  }

  List<ShortcutItem> _visibleItemsFor(
    ShortcutPlacement placement,
    int dockRow,
  ) {
    if (placement == ShortcutPlacement.tray) {
      return _draft
          .where((entry) => entry.placement == ShortcutPlacement.tray)
          .toList();
    }
    if (_dockRows == 2) {
      final (row1, row2) = ShortcutLayout(
        items: _draft,
        dockRows: 2,
      ).dockRowPartition;
      return dockRow == 1 ? row2 : row1;
    }
    return _draft
        .where((entry) => entry.placement == ShortcutPlacement.dock)
        .toList();
  }

  int _capacityLimitFor(ShortcutPlacement placement) {
    if (placement == ShortcutPlacement.tray) {
      return ShortcutLayout.maxTrayItems;
    }
    return _dockRows == 2
        ? ShortcutLayout.maxDockItemsPerRow
        : ShortcutLayout.maxDockItems;
  }

  bool _isFull(ShortcutPlacement placement, {int dockRow = 0}) =>
      _visibleItemsFor(placement, dockRow).length >=
      _capacityLimitFor(placement);

  bool _canAcceptMove(
    String id,
    ShortcutPlacement placement, {
    int? dockRow,
    ShortcutItem? target,
  }) {
    final from = _draft.indexWhere((item) => item.id == id);
    if (from < 0) return false;
    final item = _draft[from];
    final targetRow = placement == ShortcutPlacement.dock
        ? (dockRow ?? target?.dockRow ?? item.dockRow)
        : 0;
    final sameSlot =
        item.placement == placement &&
        (placement == ShortcutPlacement.tray ||
            _dockRows != 2 ||
            item.dockRow == targetRow);
    if (sameSlot) return true;
    return !_isFull(placement, dockRow: targetRow);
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

  void _add(ShortcutPlacement placement, {int dockRow = 0}) {
    if (_isFull(placement, dockRow: dockRow)) return;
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
      dockRow: placement == ShortcutPlacement.dock ? dockRow : 0,
    );
    FocusScope.of(context).unfocus();
    setState(() {
      _draft.add(item);
      _selected = item;
      _labelController.text = '';
    });
    _revealLastKey(placement);
  }

  void _updateSelected(List<ScancodeSpec> keys) {
    final item = _selected!;
    final label = _labelController.text.trim();
    final updated = item.copyWith(
      label: label.isEmpty ? _comboLabel(keys) : label,
      keys: keys,
    );
    setState(() {
      _draft[_draft.indexOf(item)] = updated;
      _selected = updated;
    });
  }

  void _toggleModifier(ShortcutItem item, StickyModifier modifier, bool on) {
    final prefix = item.keys.take(item.keys.length - 1).toList();
    if (on) {
      if (item.keys.last == modifier.scancode ||
          prefix.contains(modifier.scancode)) {
        return;
      }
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
      final prefix = _selected!.keys
          .take(_selected!.keys.length - 1)
          .where((key) => key != picked);
      _updateSelected([...prefix, picked]);
    }
  }

  void _move(
    String id,
    ShortcutPlacement placement, {
    int? dockRow,
    ShortcutItem? target,
    bool after = false,
  }) {
    final from = _draft.indexWhere((item) => item.id == id);
    if (_saving || from < 0 || target?.id == id) return;
    if (!_canAcceptMove(id, placement, dockRow: dockRow, target: target)) {
      return;
    }
    final item = _draft[from];
    final targetRow = placement == ShortcutPlacement.dock
        ? (dockRow ?? target?.dockRow ?? item.dockRow)
        : 0;
    _select(item);
    setState(() {
      _draft.removeAt(from);
      final to = target == null
          ? _draft.length
          : _draft.indexOf(target) + (after ? 1 : 0);
      final moved = item.copyWith(placement: placement, dockRow: targetRow);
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
          candidate.id == id &&
          candidate.placement == item.placement &&
          (item.placement == ShortcutPlacement.tray ||
              _dockRows != 2 ||
              candidate.dockRow == item.dockRow),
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

  void _replaceDraft(ShortcutLayout layout) {
    FocusScope.of(context).unfocus();
    setState(() {
      _draft = layout.items.toList();
      _dockRows = layout.dockRows;
      _selected = null;
      _deleted = null;
      _expanded = true;
      _saveFailed = false;
    });
    if (_dockScrollController.hasClients) _dockScrollController.jumpTo(0);
  }

  Future<void> _choosePreset() async {
    FocusScope.of(context).unfocus();
    final preset = await showDialog<ShortcutPreset>(
      context: context,
      builder: (context) {
        final theme = Theme.of(context);
        return AdaptiveDialogShell(
          title: const Text('快捷键模板'),
          maxWidth: 520,
          heightFactor: 0.85,
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: const Text('返回'),
            ),
          ],
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Text('只替换常驻底栏，保留展开面板。选好后可继续编辑，保存后生效。'),
              for (final rows in [_dockRows, 3 - _dockRows]) ...[
                const SizedBox(height: 12),
                Text(
                  rows == 1 ? '单排' : '双排',
                  style: theme.textTheme.titleSmall?.copyWith(
                    color: theme.colorScheme.primary,
                  ),
                ),
                for (final option in ShortcutPreset.values.where(
                  (item) => item.dockRows == rows,
                ))
                  ListTile(
                    key: ValueKey(option),
                    contentPadding: EdgeInsets.zero,
                    title: Text(option.label),
                    subtitle: Text(option.preview),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => Navigator.pop(context, option),
                  ),
              ],
            ],
          ),
        );
      },
    );
    if (mounted && preset != null) _replaceDraft(preset.applyTo(_draft));
  }

  Future<void> _save() async {
    if (_saving) return;
    FocusScope.of(context).unfocus();
    setState(() {
      _saving = true;
      _saveFailed = false;
    });
    try {
      await widget.shortcutStore.saveLayout(
        ShortcutLayout(items: _draft, dockRows: _dockRows),
      );
      if (mounted) Navigator.of(context).pop();
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _saveFailed = true;
      });
    }
  }

  Widget _previewKey(ShortcutItem item, {bool compact = false}) {
    final inTray = item.placement == ShortcutPlacement.tray;
    final combo = _comboLabel(item.keys);
    Widget keycap({
      bool highlighted = false,
      double? fixedWidth,
      VoidCallback? onTap,
    }) => ShortcutKeycap(
      label: item.label,
      tooltip: item.label == combo ? combo : '${item.label} · $combo',
      tooltipTriggerMode: TooltipTriggerMode.manual,
      inTray: inTray,
      compact: compact,
      fixedWidth: fixedWidth,
      isStickyIndicator: item.stickyModifier != null,
      selected: _selected?.id == item.id,
      highlighted: highlighted || _selected?.id == item.id,
      onTap: onTap,
    );

    return DragTarget<String>(
      key: AerKeys.shortcutItemRow(item.id),
      onWillAcceptWithDetails: (details) =>
          !_saving &&
          details.data != item.id &&
          _canAcceptMove(
            details.data,
            item.placement,
            dockRow: item.dockRow,
            target: item,
          ),
      onAcceptWithDetails: (details) {
        final draggedIndex = _draft.indexWhere(
          (entry) => entry.id == details.data,
        );
        final bool after;
        if (draggedIndex >= 0 &&
            _draft[draggedIndex].placement == item.placement &&
            (item.placement == ShortcutPlacement.tray ||
                _dockRows != 2 ||
                _draft[draggedIndex].dockRow == item.dockRow)) {
          final visible = _visibleItemsFor(item.placement, item.dockRow);
          final fromVisible = visible.indexWhere(
            (entry) => entry.id == details.data,
          );
          final targetVisible = visible.indexWhere(
            (entry) => entry.id == item.id,
          );
          after = fromVisible >= 0 && fromVisible < targetVisible;
        } else {
          after = false;
        }
        _move(
          details.data,
          item.placement,
          dockRow: item.dockRow,
          target: item,
          after: after,
        );
      },
      builder: (context, candidates, _) {
        final feedbackWidth = compact && !inTray
            ? CompactDockGrid.widthFor(context, label: item.label)
            : null;
        final keycapWidget = keycap(
          highlighted: candidates.isNotEmpty,
          onTap: _saving ? null : () => _select(item),
        );
        return LongPressDraggable<String>(
          data: item.id,
          delay: const Duration(milliseconds: 180),
          maxSimultaneousDrags: _saving ? 0 : 1,
          onDragStarted: () {
            HapticFeedback.mediumImpact();
            _select(item);
          },
          feedback: Material(
            type: MaterialType.transparency,
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: feedbackWidth ?? 112,
              ),
              child: keycap(
                highlighted: true,
                fixedWidth: feedbackWidth,
              ),
            ),
          ),
          childWhenDragging: Opacity(opacity: 0.4, child: keycap()),
          child: keycapWidget,
        );
      },
    );
  }

  Widget Function(BuildContext context, Widget child) _dropZoneBuilder(
    ShortcutPlacement placement, {
    int dockRow = 0,
  }) => (context, child) {
    final colors = Theme.of(context).colorScheme;
    final radius = BorderRadius.circular(
      placement == ShortcutPlacement.tray ? 12 : 10,
    );
    return DragTarget<String>(
      hitTestBehavior: HitTestBehavior.translucent,
      onWillAcceptWithDetails: (details) =>
          !_saving && _canAcceptMove(details.data, placement, dockRow: dockRow),
      onAcceptWithDetails: (details) =>
          _move(details.data, placement, dockRow: dockRow),
      builder: (context, candidates, _) {
        final active = candidates.isNotEmpty;
        return Stack(
          fit: StackFit.passthrough,
          children: [
            child,
            if (active)
              Positioned.fill(
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: colors.primaryContainer.withValues(alpha: 0.35),
                      borderRadius: radius,
                      border: Border.all(color: colors.primary, width: 1.5),
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  };

  Widget _addKey(
    ShortcutPlacement placement, {
    int dockRow = 0,
    bool compact = false,
  }) {
    final inTray = placement == ShortcutPlacement.tray;
    final key = inTray
        ? AerKeys.shortcutEditorAddButton
        : dockRow == 1
        ? AerKeys.shortcutEditorAddDockRow2Button
        : AerKeys.shortcutEditorAddDockButton;
    final targetLabel = inTray || _dockRows != 2
        ? placement.label
        : '第${dockRow + 1}排';
    final full = _isFull(placement, dockRow: dockRow);
    final limit = _capacityLimitFor(placement);
    return DragTarget<String>(
      onWillAcceptWithDetails: (details) =>
          !_saving && _canAcceptMove(details.data, placement, dockRow: dockRow),
      onAcceptWithDetails: (details) =>
          _move(details.data, placement, dockRow: dockRow),
      builder: (context, candidates, _) => ShortcutKeycap(
        key: key,
        icon: Icons.add,
        inTray: inTray,
        compact: compact,
        dimmed: full,
        tooltip: full
            ? '已达上限（$limit 个）'
            : candidates.isEmpty
            ? '添加到$targetLabel'
            : '移至$targetLabel末尾',
        highlighted: candidates.isNotEmpty,
        onTap: _saving || full
            ? null
            : () => _add(placement, dockRow: dockRow),
      ),
    );
  }

  Widget _properties(ShortcutItem item, List<ShortcutItem> items) {
    final index = items.indexOf(item);
    final previous = index > 0 ? items[index - 1] : null;
    final next = index + 1 < items.length ? items[index + 1] : null;
    final inTray = item.placement == ShortcutPlacement.tray;
    final prefix = item.keys.take(item.keys.length - 1);
    final isTwoRowDock = _dockRows == 2 && !inTray;
    final otherRow = item.dockRow == 0 ? 1 : 0;
    final otherRowFull =
        isTwoRowDock && _isFull(ShortcutPlacement.dock, dockRow: otherRow);
    final otherPlacement = item.placement.other;
    final otherPlacementRow =
        otherPlacement == ShortcutPlacement.dock && _dockRows == 2
        ? (_isFull(ShortcutPlacement.dock, dockRow: 0) ? 1 : 0)
        : 0;
    final otherPlacementFull = _isFull(
      otherPlacement,
      dockRow: otherPlacementRow,
    );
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
                onSelected: _saving || item.keys.last == modifier.scancode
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
                  : () => _move(
                      item.id,
                      item.placement,
                      dockRow: item.dockRow,
                      target: previous,
                    ),
              icon: const Icon(Icons.arrow_back, size: 16),
              label: Text(inTray ? '前移' : '左移'),
            ),
            TextButton.icon(
              onPressed: _saving || next == null
                  ? null
                  : () => _move(
                      item.id,
                      item.placement,
                      dockRow: item.dockRow,
                      target: next,
                      after: true,
                    ),
              icon: const Icon(Icons.arrow_forward, size: 16),
              label: Text(inTray ? '后移' : '右移'),
            ),
            if (isTwoRowDock)
              TextButton(
                onPressed: _saving || otherRowFull
                    ? null
                    : () => _move(
                        item.id,
                        ShortcutPlacement.dock,
                        dockRow: otherRow,
                      ),
                child: Text('移至第${otherRow + 1}排'),
              ),
            TextButton(
              onPressed: _saving || otherPlacementFull
                  ? null
                  : () => _move(
                      item.id,
                      otherPlacement,
                      dockRow: otherPlacementRow,
                    ),
              child: Text('移至${otherPlacement.label}'),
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
    final (row1, row2) = _dockRows == 2
        ? ShortcutLayout(items: _draft, dockRows: 2).dockRowPartition
        : (dock, const <ShortcutItem>[]);
    final trayHeight = (MediaQuery.sizeOf(context).height * 0.84 - 180).clamp(
      68.0,
      SpecialKeyBar.expandedPanelHeight,
    );
    final selected = _selected;
    final selectedRowItems = selected == null
        ? const <ShortcutItem>[]
        : selected.placement == ShortcutPlacement.tray
        ? tray
        : _dockRows == 2
        ? (selected.dockRow == 1 ? row2 : row1)
        : dock;
    return PopScope(
      canPop: !_saving,
      child: AdaptiveDialogShell(
        key: AerKeys.shortcutEditorDialog,
        maxWidth: 620,
        heightFactor: 0.84,
        title: const Text('快捷键编辑'),
        titleTrailing: TextButton.icon(
          onPressed: _saving ? null : _choosePreset,
          icon: const Icon(Icons.dashboard_customize_outlined, size: 18),
          label: const Text('模板'),
        ),
        actions: [
          TextButton(
            key: AerKeys.shortcutEditorResetButton,
            onPressed: _saving
                ? null
                : () => _replaceDraft(ShortcutLayout.defaults()),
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
            Row(
              children: [
                const Text('常驻底栏行数'),
                const Spacer(),
                SegmentedButton<int>(
                  key: AerKeys.shortcutEditorDockRowsToggle,
                  showSelectedIcon: false,
                  style: const ButtonStyle(
                    visualDensity: VisualDensity.compact,
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  segments: const [
                    ButtonSegment<int>(value: 1, label: Text('1 排')),
                    ButtonSegment<int>(value: 2, label: Text('2 排')),
                  ],
                  selected: {_dockRows},
                  onSelectionChanged: _saving
                      ? null
                      : (selection) {
                          if (selection.isEmpty) return;
                          final nextRows = selection.first;
                          setState(() {
                            _dockRows = nextRows;
                            if (nextRows == 2) {
                              _ensureExplicitDockRows();
                            }
                          });
                        },
                ),
              ],
            ),
            const SizedBox(height: 8),
            ShortcutBarSurface(
              expanded: _expanded,
              dockRows: _dockRows,
              trayHeight: trayHeight,
              trayScrollController: _trayScrollController,
              dockScrollController: _dockScrollController,
              trayAddKey: _addKey(ShortcutPlacement.tray),
              trayChildren: tray.map(_previewKey).toList(),
              dockKeys: _dockRows == 2
                  ? [for (final item in row1) _previewKey(item, compact: true)]
                  : dock.map(_previewKey).toList(),
              dockAddKey: _addKey(
                ShortcutPlacement.dock,
                dockRow: 0,
                compact: _dockRows == 2,
              ),
              dockRow2Keys: _dockRows == 2
                  ? [for (final item in row2) _previewKey(item, compact: true)]
                  : null,
              dockRow2AddKey: _dockRows == 2
                  ? _addKey(ShortcutPlacement.dock, dockRow: 1, compact: true)
                  : null,
              dockRow1Units: _dockRows == 2
                  ? row1.fold<int>(
                      1,
                      (sum, item) =>
                          sum + ShortcutKeycap.spanFor(label: item.label),
                    )
                  : null,
              dockRow2Units: _dockRows == 2
                  ? row2.fold<int>(
                      1,
                      (sum, item) =>
                          sum + ShortcutKeycap.spanFor(label: item.label),
                    )
                  : null,
              trayDropZoneBuilder: _dropZoneBuilder(ShortcutPlacement.tray),
              dockRow1DropZoneBuilder: _dropZoneBuilder(
                ShortcutPlacement.dock,
                dockRow: 0,
              ),
              dockRow2DropZoneBuilder: _dockRows == 2
                  ? _dropZoneBuilder(ShortcutPlacement.dock, dockRow: 1)
                  : null,
              showKeyboard: true,
              onToggleExpanded: () => setState(() => _expanded = !_expanded),
            ),
            const SizedBox(height: 12),
            if (selected != null)
              _properties(selected, selectedRowItems)
            else
              const Text('点按键帽编辑，按住拖动到任意按键或空白排位即可调整。'),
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
    for (final modifier in StickyModifier.values)
      modifier.scancode: modifier.label,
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
