import 'package:aer_rdp/models/shortcut_config.dart';
import 'package:aer_rdp/models/shortcut_presets.dart';
import 'package:aer_rdp/services/scancode_mapper.dart';
import 'package:aer_rdp/services/shortcut_store.dart';
import 'package:aer_rdp/ui/aer_keys.dart';
import 'package:aer_rdp/ui/connections/shortcut_editor_dialog.dart';
import 'package:aer_rdp/ui/session/special_key_bar.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('choosing a template only changes the dock after saving', (tester) async {
    final store = await _openEditor(tester);
    final original = store.layout;
    await _tap(tester, find.text('模板'));
    await _tap(tester, find.byKey(const ValueKey(ShortcutPreset.officeDouble)));
    expect(store.layout, same(original));
    expect(find.text('复制'), findsOneWidget);
    await _tap(tester, find.byKey(AerKeys.shortcutEditorCancelButton));
    expect(store.layout, same(original));
    await _tap(tester, find.text('Open'));
    await _tap(tester, find.text('模板'));
    await _tap(tester, find.byKey(const ValueKey(ShortcutPreset.terminalDouble)));
    await _tap(tester, find.byKey(AerKeys.shortcutEditorSaveButton));
    expect(store.layout.dockRows, 2);
    expect(store.layout.trayItems, original.trayItems);
    expect(store.layout.dockItemsForRow(1).first.label, '中断');
  });

  testWidgets(
    'Preview lays out the tray above editable dock keycaps including sticky modifiers',
    (tester) async {
      await _openEditor(
        tester,
        store: ShortcutStore.inMemory(ShortcutLayout.defaults()),
      );

      final tray = find.byKey(AerKeys.specialKeyBarExpandedPanel);
      final bar = find.byKey(AerKeys.specialKeyBar);
      final keyboard = find.byKey(AerKeys.specialKeyBarKeyboardToggle);
      final chevron = find.byKey(AerKeys.specialKeyBarExpandToggle);
      final dimmedKeycaps = find.descendant(
        of: bar,
        matching: find.byWidgetPredicate(
          (widget) => widget is ShortcutKeycap && widget.dimmed,
        ),
      );
      expect(dimmedKeycaps, findsNothing);

      for (final id in ['dock-Ctrl', 'dock-Alt', 'dock-Shift', 'dock-Win']) {
        final keycap = find.descendant(
          of: _cap(id),
          matching: find.byType(ShortcutKeycap),
        );
        final widget = tester.widget<ShortcutKeycap>(keycap);
        expect(widget.isStickyIndicator, isTrue);
        expect(widget.onTap, isNotNull);
      }

      expect(tester.widget<IconButton>(keyboard).onPressed, isNull);
      expect(
        tester.getBottomLeft(tray).dy,
        lessThan(tester.getCenter(_cap('dock-Esc')).dy),
      );
      expect(
        tester.getCenter(_cap('dock-Tab')).dx,
        lessThan(tester.getCenter(_cap('dock-Ctrl')).dx),
      );
      expect(_inTray(_cap('tray-Alt+Tab')), findsOneWidget);

      await _tap(tester, chevron);
      expect(tray, findsNothing);
      expect(_cap('dock-Esc'), findsOneWidget);
      await _tap(tester, chevron);
      expect(_inTray(_cap('tray-Alt+Tab')), findsOneWidget);
    },
  );

  testWidgets(
    'Selected keycap reflects inline label, key and placement edits',
    (tester) async {
      final store = await _openEditor(tester);
      final keycap = _cap('tray-Alt+Tab');
      await _tap(tester, keycap);
      expect(_details, findsOneWidget);
      final selected = find.descendant(
        of: keycap,
        matching: find.byType(ShortcutKeycap),
      );
      expect(tester.widget<ShortcutKeycap>(selected).highlighted, isTrue);

      final label = find.byKey(AerKeys.shortcutItemLabel);
      await tester.ensureVisible(label);
      await tester.enterText(label, 'Switch app');
      await tester.pumpAndSettle();
      expect(
        find.descendant(of: keycap, matching: find.text('Switch app')),
        findsOneWidget,
      );

      final modifier = find.descendant(
        of: _details,
        matching: find.text('Ctrl'),
      );
      await _tap(tester, modifier);
      expect(
        tester
            .widget<FilterChip>(
              find.ancestor(of: modifier, matching: find.byType(FilterChip)),
            )
            .selected,
        isTrue,
      );
      expect(
        tester.widget<ShortcutKeycap>(selected).tooltip,
        'Switch app · Ctrl+Alt+Tab',
      );
      await _tap(tester, find.byKey(AerKeys.shortcutItemMainKey));
      await _tap(
        tester,
        find.descendant(
          of: find.byKey(AerKeys.shortcutKeyPickerDialog),
          matching: find.text('Del'),
        ),
      );
      expect(
        tester.widget<ShortcutKeycap>(selected).tooltip,
        'Switch app · Ctrl+Alt+Del',
      );
      await _tap(tester, find.text('移至常驻底栏'));
      expect(_inTray(keycap), findsNothing);
      expect(keycap, findsOneWidget);
      expect(store.layout.trayItems.first.label, 'Alt+Tab');

      await _tap(tester, find.byKey(AerKeys.shortcutEditorSaveButton));
      expect(store.layout.dockItems.last.label, 'Switch app');
      expect(store.layout.dockItems.last.keys, [
        StickyModifier.ctrl.scancode,
        StickyModifier.alt.scancode,
        const ScancodeSpec(0x53, extended: true),
      ]);
    },
  );

  testWidgets('Narrow preview adds in either area and supports undo', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(320, 480);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final store = await _openEditor(tester);

    final trayAdd = find.byKey(AerKeys.shortcutEditorAddButton);
    final dockAdd = find.byKey(AerKeys.shortcutEditorAddDockButton);
    expect(_inTray(trayAdd), findsOneWidget);
    expect(_inTray(dockAdd), findsNothing);
    await _tap(tester, trayAdd);
    final label = find.byKey(AerKeys.shortcutItemLabel);
    await tester.ensureVisible(label);
    await tester.enterText(label, 'New tray');
    await tester.pumpAndSettle();
    expect(_inTray(find.text('New tray')), findsOneWidget);
    await _tap(tester, find.text('删除'));
    expect(_inTray(find.text('New tray')), findsNothing);
    await _tap(tester, find.text('撤销'));
    expect(_inTray(find.text('New tray')), findsOneWidget);

    await _tap(tester, dockAdd);
    await tester.ensureVisible(label);
    await tester.enterText(label, 'New dock');
    await tester.pumpAndSettle();
    await _tap(tester, find.byKey(AerKeys.shortcutEditorSaveButton));
    expect(store.layout.trayItems.last.label, 'New tray');
    expect(store.layout.dockItems.last.label, 'New dock');
  });

  testWidgets('Drag reorders keys and moves them across areas before saving', (
    tester,
  ) async {
    final store = await _openEditor(tester);
    final esc = _cap('dock-Esc');
    final tab = _cap('dock-Tab');
    final altTab = _cap('tray-Alt+Tab');

    await _drag(tester, tab, esc);
    expect(tester.getCenter(tab).dx, lessThan(tester.getCenter(esc).dx));
    await _drag(tester, altTab, esc);
    expect(_inTray(altTab), findsNothing);
    expect(store.layout.dockItems.map((item) => item.label), [
      'Esc',
      'Tab',
      'Ctrl',
    ]);

    await _tap(tester, find.byKey(AerKeys.shortcutEditorSaveButton));
    expect(store.layout.dockItems.map((item) => item.label), [
      'Tab',
      'Alt+Tab',
      'Esc',
      'Ctrl',
    ]);
    expect(store.layout.trayItems.single.label, 'Win+D');
  });

  testWidgets('Failed save leaves the draft available for retry', (
    tester,
  ) async {
    final store = await _openEditor(tester, store: _RetryStore());
    await _tap(tester, _cap('dock-Esc'));
    final label = find.byKey(AerKeys.shortcutItemLabel);
    await tester.ensureVisible(label);
    await tester.enterText(label, 'Exit');
    await tester.pumpAndSettle();

    final save = find.byKey(AerKeys.shortcutEditorSaveButton);
    await _tap(tester, save);
    expect(find.text('保存失败，请重试。'), findsOneWidget);
    expect(store.layout.dockItems.first.label, 'Esc');
    expect(
      find.descendant(of: _cap('dock-Esc'), matching: find.text('Exit')),
      findsOneWidget,
    );

    await _tap(tester, save);
    expect(find.byKey(AerKeys.shortcutEditorDialog), findsNothing);
    expect(store.layout.dockItems.first.label, 'Exit');
  });

  group('ShortcutLayout dockRows', () {
    test('validates dockRows and roundtrips JSON with backward compatibility', () {
      final defaults = ShortcutLayout.defaults();
      expect(defaults.dockRows, 1);

      final twoRow = ShortcutLayout(items: defaults.items, dockRows: 2);
      expect(twoRow.dockRows, 2);

      expect(
        () => ShortcutLayout(items: defaults.items, dockRows: 0),
        throwsArgumentError,
      );
      expect(
        () => ShortcutLayout(items: defaults.items, dockRows: 3),
        throwsArgumentError,
      );

      final json = twoRow.toJson();
      expect(json['dockRows'], 2);
      final restored = ShortcutLayout.fromJson(json);
      expect(restored.dockRows, 2);

      final legacyJson = Map<String, Object?>.from(json)..remove('dockRows');
      final fromLegacy = ShortcutLayout.fromJson(legacyJson);
      expect(fromLegacy.dockRows, 1);
    });

    testWidgets('Dock rows toggle saves 2排 and reset restores 1排', (
      tester,
    ) async {
      final store = await _openEditor(tester);
      expect(store.layout.dockRows, 1);

      final toggle = find.byKey(AerKeys.shortcutEditorDockRowsToggle);
      expect(toggle, findsOneWidget);
      await _tap(tester, find.descendant(of: toggle, matching: find.text('2 排')));
      await _tap(tester, find.byKey(AerKeys.shortcutEditorSaveButton));
      expect(store.layout.dockRows, 2);

      // Reopen editor, verify 2 排 is selected, then Reset restores 1 排.
      await _tap(tester, find.text('Open'));
      expect(
        tester.widget<SegmentedButton<int>>(toggle).selected,
        const {2},
      );
      await _tap(tester, find.byKey(AerKeys.shortcutEditorResetButton));
      expect(
        tester.widget<SegmentedButton<int>>(toggle).selected,
        const {1},
      );
      await _tap(tester, find.byKey(AerKeys.shortcutEditorSaveButton));
      expect(store.layout.dockRows, 1);
    });

    test('default inverted-T 2-row partition matches expected rows', () {
      final twoRow = ShortcutLayout(
        items: ShortcutLayout.defaults().items,
        dockRows: 2,
      );
      final (row1, row2) = twoRow.dockRowPartition;
      expect(
        row1.map((item) => item.label),
        ['Esc', 'Tab', 'Ctrl', 'Alt', 'Del', '⌫', '↑'],
      );
      expect(
        row2.map((item) => item.label),
        ['Shift', 'Win', 'Ctrl+Alt+Del', '⏎', '←', '↓', '→'],
      );
    });

    test('legacy JSON without includesModifiers auto-inserts sticky modifiers', () {
      final legacyJson = <String, Object?>{
        'items': [
          ShortcutItem(
            id: 'dock-Esc',
            label: 'Esc',
            keys: const [ScancodeSpec(0x01)],
            placement: ShortcutPlacement.dock,
          ).toJson(),
          ShortcutItem(
            id: 'dock-Tab',
            label: 'Tab',
            keys: const [ScancodeSpec(0x0F)],
            placement: ShortcutPlacement.dock,
          ).toJson(),
          ShortcutItem(
            id: 'dock-←',
            label: '←',
            keys: const [ScancodeSpec(0x4B, extended: true)],
            placement: ShortcutPlacement.dock,
          ).toJson(),
        ],
      };

      final migrated = ShortcutLayout.fromJson(legacyJson);
      expect(
        migrated.dockItems.map((item) => item.id),
        [
          'dock-Esc',
          'dock-Tab',
          'dock-Ctrl',
          'dock-Alt',
          'dock-Shift',
          'dock-Win',
          'dock-←',
        ],
      );
      expect(migrated.toJson()['includesModifiers'], isTrue);
    });

    test(
      'legacy JSON without dockRow or includesModifiers migrates to balanced 2-row inverted-T layout',
      () {
        Map<String, Object?> legacyDockItem(
          String id,
          String label,
          List<ScancodeSpec> keys,
        ) => {
          'id': id,
          'label': label,
          'keys': [
            for (final key in keys) {'code': key.code, 'extended': key.extended},
          ],
          'placement': 'dock',
        };

        final legacyJson = <String, Object?>{
          'dockRows': 2,
          'items': [
            legacyDockItem('dock-Esc', 'Esc', const [ScancodeSpec(0x01)]),
            legacyDockItem('dock-Tab', 'Tab', const [ScancodeSpec(0x0F)]),
            legacyDockItem(
              'dock-←',
              '←',
              const [ScancodeSpec(0x4B, extended: true)],
            ),
            legacyDockItem(
              'dock-↓',
              '↓',
              const [ScancodeSpec(0x50, extended: true)],
            ),
            legacyDockItem(
              'dock-↑',
              '↑',
              const [ScancodeSpec(0x48, extended: true)],
            ),
            legacyDockItem(
              'dock-→',
              '→',
              const [ScancodeSpec(0x4D, extended: true)],
            ),
            legacyDockItem(
              'dock-Del',
              'Del',
              const [ScancodeSpec(0x53, extended: true)],
            ),
            legacyDockItem('dock-⌫', '⌫', const [ScancodeSpec(0x0E)]),
            legacyDockItem('dock-⏎', '⏎', const [ScancodeSpec(0x1C)]),
            legacyDockItem('dock-Ctrl+Alt+Del', 'Ctrl+Alt+Del', [
              StickyModifier.ctrl.scancode,
              StickyModifier.alt.scancode,
              const ScancodeSpec(0x53, extended: true),
            ]),
          ],
        };

        final migrated = ShortcutLayout.fromJson(legacyJson);
        expect(migrated.dockRows, 2);
        final (row1, row2) = migrated.dockRowPartition;
        expect(
          row1.map((item) => item.label),
          ['Esc', 'Tab', 'Ctrl', 'Alt', 'Del', '⌫', '↑'],
        );
        expect(
          row2.map((item) => item.label),
          ['Shift', 'Win', '⏎', 'Ctrl+Alt+Del', '←', '↓', '→'],
        );
      },
    );

    testWidgets(
      'Dragging across rows and within rows in 2-row mode reorders predictably',
      (tester) async {
        final initial = ShortcutLayout(
          dockRows: 2,
          items: [
            ShortcutItem(
              id: 'dock-a',
              label: 'A',
              keys: const [ScancodeSpec(0x1E)],
              placement: ShortcutPlacement.dock,
              dockRow: 0,
            ),
            ShortcutItem(
              id: 'dock-b',
              label: 'B',
              keys: const [ScancodeSpec(0x30)],
              placement: ShortcutPlacement.dock,
              dockRow: 0,
            ),
            ShortcutItem(
              id: 'dock-c',
              label: 'C',
              keys: const [ScancodeSpec(0x2E)],
              placement: ShortcutPlacement.dock,
              dockRow: 1,
            ),
            ShortcutItem(
              id: 'dock-d',
              label: 'D',
              keys: const [ScancodeSpec(0x20)],
              placement: ShortcutPlacement.dock,
              dockRow: 1,
            ),
          ],
        );
        final store = await _openEditor(
          tester,
          store: ShortcutStore.inMemory(initial),
        );

        // Reorder within Row 1: drag A onto B -> [B, A]
        await _drag(tester, _cap('dock-a'), _cap('dock-b'));
        expect(
          tester.getCenter(_cap('dock-b')).dx,
          lessThan(tester.getCenter(_cap('dock-a')).dx),
        );

        // Move across rows: drag C from Row 2 onto B in Row 1 -> Row 1: [C, B, A], Row 2: [D]
        await _drag(tester, _cap('dock-c'), _cap('dock-b'));
        expect(
          tester.getCenter(_cap('dock-c')).dy,
          closeTo(tester.getCenter(_cap('dock-b')).dy, 1.0),
        );

        await _tap(tester, find.byKey(AerKeys.shortcutEditorSaveButton));
        final (row1, row2) = store.layout.dockRowPartition;
        expect(row1.map((item) => item.label), ['C', 'B', 'A']);
        expect(row2.map((item) => item.label), ['D']);
      },
    );

    testWidgets(
      'Sticky modifiers can be edited and deleted in editor and persist',
      (tester) async {
        final store = await _openEditor(
          tester,
          store: ShortcutStore.inMemory(ShortcutLayout.defaults()),
        );

        // Rename dock-Ctrl -> Control
        await _tap(tester, _cap('dock-Ctrl'));
        final label = find.byKey(AerKeys.shortcutItemLabel);
        await tester.ensureVisible(label);
        await tester.enterText(label, 'Control');
        await tester.pumpAndSettle();

        // Delete dock-Win
        await _tap(tester, _cap('dock-Win'));
        await _tap(tester, find.text('删除'));
        expect(_cap('dock-Win'), findsNothing);

        await _tap(tester, find.byKey(AerKeys.shortcutEditorSaveButton));
        final ctrl = store.layout.dockItems.firstWhere(
          (item) => item.id == 'dock-Ctrl',
        );
        expect(ctrl.label, 'Control');
        expect(ctrl.stickyModifier, StickyModifier.ctrl);
        expect(
          store.layout.items.any((item) => item.id == 'dock-Win'),
          isFalse,
        );
      },
    );

    testWidgets(
      'SpecialKeyBar in 2-row mode has compact height 63, vertical right controls, and active sticky modifiers',
      (tester) async {
        final toggled = <StickyModifier>[];
        final twoRowLayout = ShortcutLayout(
          items: ShortcutLayout.defaults().items,
          dockRows: 2,
        );
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              bottomNavigationBar: SpecialKeyBar(
                layout: twoRowLayout,
                activeModifiers: const {StickyModifier.ctrl},
                onToggleModifier: toggled.add,
                onPressSpecialKey: (_) {},
                onCtrlAltDel: () {},
                onToggleExpanded: () {},
                onToggleKeyboard: () {},
              ),
            ),
          ),
        );

        expect(SpecialKeyBar.dockHeightForRows(2), 63.0);
        final bar = find.byKey(AerKeys.specialKeyBar);
        expect(tester.getSize(bar).height, 63.0);

        final expand = find.byKey(AerKeys.specialKeyBarExpandToggle);
        final keyboard = find.byKey(AerKeys.specialKeyBarKeyboardToggle);
        expect(
          tester.getCenter(expand).dy,
          lessThan(tester.getCenter(keyboard).dy),
        );
        expect(
          tester.getCenter(expand).dx,
          closeTo(tester.getCenter(keyboard).dx, 1.0),
        );

        // Sticky modifier Ctrl is rendered as selected and toggles on tap.
        final ctrlKeycap = find.byKey(const ValueKey('dock-Ctrl'));
        expect(tester.widget<ShortcutKeycap>(ctrlKeycap).selected, isTrue);
        await tester.tap(ctrlKeycap);
        expect(toggled, [StickyModifier.ctrl]);

        // Grid-unit column alignment: ↑ sits directly above ↓ to the pixel.
        final upCenter = tester.getCenter(find.byKey(const ValueKey('dock-↑')));
        final downCenter = tester.getCenter(
          find.byKey(const ValueKey('dock-↓')),
        );
        expect((upCenter.dx - downCenter.dx).abs(), lessThan(0.5));
        expect(upCenter.dy, lessThan(downCenter.dy));
      },
    );

    testWidgets(
      'Editor disables + button when dock row (12) or tray (36) reaches capacity limit',
      (tester) async {
        final fullLayout = ShortcutLayout(
          dockRows: 2,
          items: [
            for (var i = 0; i < ShortcutLayout.maxDockItemsPerRow; i++)
              ShortcutItem(
                id: 'dock-r0-$i',
                label: 'K$i',
                keys: const [ScancodeSpec(0x1E)],
                placement: ShortcutPlacement.dock,
                dockRow: 0,
              ),
            ShortcutItem(
              id: 'dock-r1-0',
              label: 'R1',
              keys: const [ScancodeSpec(0x30)],
              placement: ShortcutPlacement.dock,
              dockRow: 1,
            ),
            for (var i = 0; i < ShortcutLayout.maxTrayItems; i++)
              ShortcutItem(
                id: 'tray-$i',
                label: 'T$i',
                keys: const [ScancodeSpec(0x2E)],
                placement: ShortcutPlacement.tray,
              ),
          ],
        );

        final store = await _openEditor(
          tester,
          store: ShortcutStore.inMemory(fullLayout),
        );

        final dockRow1Add = tester.widget<ShortcutKeycap>(
          find.byKey(AerKeys.shortcutEditorAddDockButton),
        );
        expect(dockRow1Add.onTap, isNull);
        expect(dockRow1Add.dimmed, isTrue);
        expect(dockRow1Add.tooltip, '已达上限（12 个）');

        final dockRow2Add = tester.widget<ShortcutKeycap>(
          find.byKey(AerKeys.shortcutEditorAddDockRow2Button),
        );
        expect(dockRow2Add.onTap, isNotNull);
        expect(dockRow2Add.dimmed, isFalse);

        final trayAdd = tester.widget<ShortcutKeycap>(
          find.byKey(AerKeys.shortcutEditorAddButton),
        );
        expect(trayAdd.onTap, isNull);
        expect(trayAdd.dimmed, isTrue);
        expect(trayAdd.tooltip, '已达上限（36 个）');

        // Tapping disabled + buttons does not add items.
        await tester.tap(find.byKey(AerKeys.shortcutEditorAddButton));
        await tester.pumpAndSettle();
        await _tap(tester, find.byKey(AerKeys.shortcutEditorSaveButton));
        expect(store.layout.dockItemsForRow(0).length, 12);
        expect(store.layout.trayItems.length, 36);
      },
    );

    testWidgets(
      'SpecialKeyBar 2-row mode dynamically fills full width on wide screens while keeping columns aligned',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(600, 800);
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final twoRowLayout = ShortcutLayout(
          items: ShortcutLayout.defaults().items,
          dockRows: 2,
        );
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              bottomNavigationBar: SpecialKeyBar(
                layout: twoRowLayout,
                activeModifiers: const {},
                onToggleModifier: (_) {},
                onPressSpecialKey: (_) {},
                onCtrlAltDel: () {},
                onToggleExpanded: () {},
                onToggleKeyboard: () {},
              ),
            ),
          ),
        );

        // Right controls are 1px divider + 36px column = 37px -> dock area is 563px.
        // With 6px padding each side, right edge of → (last key in 8-unit Row 1) should be at ~557px.
        final rightArrowRect = tester.getRect(
          find.byKey(const ValueKey('dock-→')),
        );
        final expandRect = tester.getRect(
          find.byKey(AerKeys.specialKeyBarExpandToggle),
        );
        expect(rightArrowRect.right, greaterThan(540));
        expect(expandRect.left - rightArrowRect.right, lessThan(10));

        // Columns stay pixel-aligned across both rows: ↑ sits directly above ↓.
        final upCenter = tester.getCenter(find.byKey(const ValueKey('dock-↑')));
        final downCenter = tester.getCenter(
          find.byKey(const ValueKey('dock-↓')),
        );
        expect((upCenter.dx - downCenter.dx).abs(), lessThan(0.5));
        expect(upCenter.dy, lessThan(downCenter.dy));
      },
    );

    testWidgets(
      'Editor accepts drag-and-drop onto empty space in dock rows and tray',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(640, 900);
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        final initial = ShortcutLayout(
          dockRows: 2,
          items: [
            ShortcutItem(
              id: 'dock-a',
              label: 'A',
              keys: const [ScancodeSpec(0x1E)],
              placement: ShortcutPlacement.dock,
              dockRow: 0,
            ),
            ShortcutItem(
              id: 'dock-b',
              label: 'B',
              keys: const [ScancodeSpec(0x30)],
              placement: ShortcutPlacement.dock,
              dockRow: 1,
            ),
            ShortcutItem(
              id: 'dock-c',
              label: 'C',
              keys: const [ScancodeSpec(0x2E)],
              placement: ShortcutPlacement.dock,
              dockRow: 1,
            ),
            ShortcutItem(
              id: 'dock-d',
              label: 'D',
              keys: const [ScancodeSpec(0x20)],
              placement: ShortcutPlacement.dock,
              dockRow: 1,
            ),
            ShortcutItem(
              id: 'tray-t1',
              label: 'T1',
              keys: const [ScancodeSpec(0x14)],
              placement: ShortcutPlacement.tray,
            ),
          ],
        );
        final store = await _openEditor(
          tester,
          store: ShortcutStore.inMemory(initial),
        );

        // Row 0 has [A, +] (2 units) while Row 1 has [B, C, D, +] (4 units),
        // leaving empty space on Row 0 directly above D.
        await _dragToPoint(
          tester,
          _cap('dock-d'),
          () => Offset(
            tester.getCenter(_cap('dock-d')).dx,
            tester.getCenter(_cap('dock-a')).dy,
          ),
        );

        // Drag B from Row 1 into empty space in the bottom-right corner of the tray.
        await _dragToPoint(
          tester,
          _cap('dock-b'),
          () {
            final trayRect = tester.getRect(
              find.byKey(AerKeys.specialKeyBarExpandedPanel),
            );
            return Offset(trayRect.right - 24, trayRect.bottom - 24);
          },
        );

        await _tap(tester, find.byKey(AerKeys.shortcutEditorSaveButton));
        final (row1, row2) = store.layout.dockRowPartition;
        expect(row1.map((item) => item.label), ['A', 'D']);
        expect(row2.map((item) => item.label), ['C']);
        expect(store.layout.trayItems.map((item) => item.label), ['T1', 'B']);
      },
    );
  });
}

final _details = find.byKey(AerKeys.shortcutItemDialog);

Finder _cap(String id) => find.byKey(AerKeys.shortcutItemRow(id));

Finder _inTray(Finder finder) => find.descendant(
  of: find.byKey(AerKeys.specialKeyBarExpandedPanel),
  matching: finder,
);

Future<ShortcutStore> _openEditor(
  WidgetTester tester, {
  ShortcutStore? store,
}) async {
  final shortcutStore = store ?? ShortcutStore.inMemory(_smallLayout());
  addTearDown(shortcutStore.dispose);
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => showDialog<void>(
              context: context,
              builder: (_) =>
                  ShortcutEditorDialog(shortcutStore: shortcutStore),
            ),
            child: const Text('Open'),
          ),
        ),
      ),
    ),
  );
  await _tap(tester, find.text('Open'));
  return shortcutStore;
}

ShortcutLayout _smallLayout() {
  final defaults = ShortcutLayout.defaults();
  return ShortcutLayout(
    items: [...defaults.dockItems.take(3), ...defaults.trayItems.take(2)],
  );
}

class _RetryStore extends ShortcutStore {
  _RetryStore() : super.inMemory(_smallLayout());

  bool _shouldFail = true;

  @override
  Future<void> saveLayout(ShortcutLayout layout) async {
    if (_shouldFail) {
      _shouldFail = false;
      throw StateError('Simulated save failure');
    }
    await super.saveLayout(layout);
  }
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

Future<void> _drag(WidgetTester tester, Finder source, Finder target) async {
  await _dragToPoint(tester, source, () => tester.getCenter(target));
}

Future<void> _dragToPoint(
  WidgetTester tester,
  Finder source,
  Offset Function() resolveTargetPoint,
) async {
  await tester.ensureVisible(source);
  final gesture = await tester.startGesture(tester.getCenter(source));
  await tester.pump(const Duration(milliseconds: 200));
  await gesture.moveTo(resolveTargetPoint());
  await tester.pump();
  await gesture.up();
  await tester.pumpAndSettle();
}
