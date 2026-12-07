import 'package:aer_rdp/models/shortcut_config.dart';
import 'package:aer_rdp/services/scancode_mapper.dart';
import 'package:aer_rdp/services/shortcut_store.dart';
import 'package:aer_rdp/ui/aer_keys.dart';
import 'package:aer_rdp/ui/connections/shortcut_editor_dialog.dart';
import 'package:aer_rdp/ui/session/special_key_bar.dart';
import 'package:flutter/gestures.dart' show kLongPressTimeout;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('Preview lays out the tray above the dock and fixed controls', (
    tester,
  ) async {
    await _openEditor(tester);

    final tray = find.byKey(AerKeys.specialKeyBarExpandedPanel);
    final bar = find.byKey(AerKeys.specialKeyBar);
    final keyboard = find.byKey(AerKeys.specialKeyBarKeyboardToggle);
    final chevron = find.byKey(AerKeys.specialKeyBarExpandToggle);
    final modifiers = find.descendant(
      of: bar,
      matching: find.byWidgetPredicate(
        (widget) => widget is ShortcutKeycap && widget.dimmed,
      ),
    );
    expect(
      tester
          .widgetList<ShortcutKeycap>(modifiers)
          .map((keycap) => keycap.label),
      ['Ctrl', 'Alt', 'Shift', 'Win'],
    );
    expect(
      tester
          .widgetList<ShortcutKeycap>(modifiers)
          .map((keycap) => keycap.onTap),
      everyElement(isNull),
    );
    expect(tester.widget<IconButton>(keyboard).onPressed, isNull);
    expect(
      tester.getBottomLeft(tray).dy,
      lessThan(tester.getCenter(_cap('dock-Esc')).dy),
    );
    expect(
      tester.getCenter(_cap('dock-Tab')).dx,
      lessThan(tester.getCenter(modifiers.first).dx),
    );
    expect(
      tester.getCenter(modifiers.last).dx,
      lessThan(tester.getCenter(_cap('dock-←')).dx),
    );
    expect(_inTray(_cap('tray-Alt+Tab')), findsOneWidget);

    await _tap(tester, chevron);
    expect(tray, findsNothing);
    expect(_cap('dock-Esc'), findsOneWidget);
    await _tap(tester, chevron);
    expect(_inTray(_cap('tray-Alt+Tab')), findsOneWidget);
  });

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
      '←',
    ]);

    await _tap(tester, find.byKey(AerKeys.shortcutEditorSaveButton));
    expect(store.layout.dockItems.map((item) => item.label), [
      'Tab',
      'Alt+Tab',
      'Esc',
      '←',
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
  await tester.ensureVisible(source);
  final gesture = await tester.startGesture(tester.getCenter(source));
  await tester.pump(kLongPressTimeout);
  await gesture.moveTo(tester.getCenter(target));
  await tester.pump();
  await gesture.up();
  await tester.pumpAndSettle();
}
