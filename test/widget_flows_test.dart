import 'dart:async';
import 'dart:ui' as ui;

import 'package:aer_rdp/main.dart';
import 'package:aer_rdp/models/connection_profile.dart';
import 'package:aer_rdp/models/session_models.dart';
import 'package:aer_rdp/models/shortcut_config.dart';
import 'package:aer_rdp/services/cert_trust_store.dart';
import 'package:aer_rdp/services/credential_vault.dart';
import 'package:aer_rdp/services/demo_rdp_session_client.dart';
import 'package:aer_rdp/services/profile_store.dart';
import 'package:aer_rdp/services/quick_connect_history_store.dart';
import 'package:aer_rdp/services/rdp_session_client.dart';
import 'package:aer_rdp/services/saved_credential_store.dart';
import 'package:aer_rdp/services/scancode_mapper.dart';
import 'package:aer_rdp/services/shortcut_store.dart';
import 'package:aer_rdp/ui/aer_keys.dart';
import 'package:aer_rdp/ui/connections/connection_center_page.dart';
import 'package:aer_rdp/ui/connections/profile_form_dialog.dart';
import 'package:aer_rdp/ui/session/command_bar_pill.dart';
import 'package:aer_rdp/ui/session/session_canvas.dart';
import 'package:aer_rdp/ui/session/session_page.dart';
import 'package:aer_rdp/ui/session/session_resolution.dart';
import 'package:aer_rdp/ui/session/special_key_bar.dart';
import 'package:aer_rdp/ui/session/viewport_controller.dart';
import 'package:flutter/foundation.dart' show debugDefaultTargetPlatformOverride;
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('Shortcut editor commits drafts only on Save', (tester) async {
    final profileStore = ProfileStore.inMemory();
    final trustStore = CertTrustStore.inMemory();
    final defaults = ShortcutLayout.defaults();
    final store = ShortcutStore.inMemory(
      ShortcutLayout(items: defaults.dockItems.take(2)),
    );
    addTearDown(profileStore.dispose);
    addTearDown(trustStore.dispose);
    addTearDown(store.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: ConnectionCenterPage(
          profileStore: profileStore,
          credentialVault: CredentialVault.inMemory(),
          certTrustStore: trustStore,
          shortcutStore: store,
          engineStatus: 'Ready',
          onConnect: (_, {explicitPassword, required ephemeral}) {},
        ),
      ),
    );

    Future<void> tap(Finder finder) async {
      await tester.ensureVisible(finder);
      await tester.tap(finder);
      await tester.pumpAndSettle();
    }

    final open = find.byKey(AerKeys.shortcutEditorButton);
    await tap(open);
    await tap(find.byKey(AerKeys.shortcutEditorResetButton));
    await tap(find.byKey(AerKeys.shortcutEditorCancelButton));
    expect(store.layout.items, hasLength(2));

    await tap(open);
    final escKeycap = find.byKey(
      AerKeys.shortcutItemRow(defaults.dockItems.first.id),
    );
    await tap(escKeycap);
    final label = find.byKey(AerKeys.shortcutItemLabel);
    await tester.ensureVisible(label);
    await tester.enterText(label, 'Exit');
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: escKeycap, matching: find.text('Exit')),
      findsOneWidget,
    );
    expect(store.layout.dockItems.first.label, 'Esc');
    await tap(find.byKey(AerKeys.shortcutEditorSaveButton));

    expect(store.layout.dockItems.map((item) => item.label), ['Exit', 'Tab']);
    expect(find.byKey(AerKeys.shortcutEditorDialog), findsNothing);
  });

  testWidgets(
    'Custom shortcut tray scrolls within its height and dispatches keys',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 420);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      const key = ScancodeSpec(0x4B, extended: true);
      final combo = [StickyModifier.win.scancode, key];
      final layout = ShortcutLayout(
        items: [
          ShortcutItem(
            id: 'dock',
            label: 'Dock key',
            placement: ShortcutPlacement.dock,
            keys: [key],
          ),
          for (var index = 0; index < 80; index++)
            ShortcutItem(
              id: 'tray-$index',
              label: 'Tray $index',
              placement: ShortcutPlacement.tray,
              keys: combo,
            ),
        ],
      );
      final keysSent = <ScancodeSpec>[];
      final combosSent = <List<ScancodeSpec>>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            bottomNavigationBar: SpecialKeyBar(
              layout: layout,
              expanded: true,
              activeModifiers: const {},
              onToggleModifier: (_) {},
              onPressSpecialKey: keysSent.add,
              onCtrlAltDel: () {},
              onSendCombo: combosSent.add,
            ),
          ),
        ),
      );
      final tray = find.byKey(AerKeys.specialKeyBarExpandedPanel);
      expect(tester.getSize(tray).height, SpecialKeyBar.expandedPanelHeight);
      await tester.tap(find.text('Dock key'));
      expect(keysSent, [key]);
      final last = find.text('Tray 79');
      await tester.scrollUntilVisible(
        last,
        140,
        scrollable: find.descendant(
          of: tray,
          matching: find.byType(Scrollable),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(last);
      expect(combosSent, [combo]);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('Export preview is non-modal and Import rejects plaintext secret',
      (WidgetTester tester) async {
    final store = ProfileStore.inMemory(<ConnectionProfile>[
      const ConnectionProfile(
        id: 'p1',
        name: 'Desktop',
        host: '10.0.0.10',
        authMode: AuthMode.saved,
      ),
    ]);
    final vault = CredentialVault.inMemory();
    await vault.savePassword('p1', 'TopSecret99!');
    final trust = CertTrustStore.inMemory();

    await tester.pumpWidget(
      AerRdpApp(
        profileStore: store,
        credentialVault: vault,
        certTrustStore: trust,
        sessionClient: const DemoRdpSessionClient(),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(AerKeys.exportProfilesButton));
    await tester.pumpAndSettle();
    expect(find.textContaining('TopSecret99!'), findsNothing);

    // Non-modal export allows immediate tap on import without dismissing a barrier.
    await tester.tap(find.byKey(AerKeys.importProfilesButton));
    await tester.pumpAndSettle();

    const leakyJson =
        '{"version":1,"profiles":[{"id":"x","name":"X","host":"1.2.3.4","port":3389,"username":"u","domain":"","password":"bad","authMode":"prompt","securityMode":"auto","displayConfig":{"mode":"matchDevice","width":1280,"height":720,"scale":1.0,"orientationLock":"auto"},"audioConfig":{"mode":"local"},"inputConfig":{"defaultMode":"directTouch","swapButtons":false,"textInputMode":"scancode"},"favorite":false,"lastConnectedAt":null}]}';
    await tester.enterText(
      find.descendant(of: find.byType(Dialog), matching: find.byType(TextField)),
      leakyJson,
    );
    await tester.tap(find.text('Import'));
    await tester.pumpAndSettle();

    expect(find.textContaining('Invalid'), findsWidgets);
    expect(store.byId('x'), isNull);
  });

  testWidgets('Certificate mismatch displays warning banner',
      (WidgetTester tester) async {
    final store = ProfileStore.inMemory(<ConnectionProfile>[
      const ConnectionProfile(
        id: 'm1',
        name: 'PinnedBox',
        host: '127.0.0.1',
        authMode: AuthMode.saved,
      ),
    ]);
    final vault = CredentialVault.inMemory();
    await vault.savePassword('m1', 'pw');
    final trust = CertTrustStore.inMemory(<String, String>{
      '127.0.0.1:3389':
          '0000000000000000000000000000000000000000000000000000000000000000',
    });

    await tester.pumpWidget(
      AerRdpApp(
        profileStore: store,
        credentialVault: vault,
        certTrustStore: trust,
        sessionClient: const DemoRdpSessionClient(),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('PinnedBox'));
    await tester.pumpAndSettle();

    expect(find.byKey(AerKeys.certTrustDialog), findsOneWidget);
    expect(find.textContaining('WARNING:'), findsOneWidget);

    await tester.tap(find.byKey(AerKeys.certReject));
    await tester.pumpAndSettle();
    expect(find.byKey(AerKeys.connectionCenterPage), findsOneWidget);
  });

  testWidgets('SessionPage handles AppLifecycleState paused and resumed cleanly',
      (WidgetTester tester) async {
    final store = ProfileStore.inMemory(<ConnectionProfile>[
      const ConnectionProfile(
        id: 'lc1',
        name: 'LifecycleHost',
        host: '127.0.0.1',
        authMode: AuthMode.saved,
      ),
    ]);
    final vault = CredentialVault.inMemory();
    await vault.savePassword('lc1', 'pw');
    final trust = CertTrustStore.inMemory(<String, String>{
      '127.0.0.1:3389': DemoRdpSessionClient.defaultDemoFingerprint,
    });

    await tester.pumpWidget(
      AerRdpApp(
        profileStore: store,
        credentialVault: vault,
        certTrustStore: trust,
        sessionClient: const DemoRdpSessionClient(),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('LifecycleHost'));
    await tester.pumpAndSettle();
    expect(find.byKey(AerKeys.sessionPage), findsOneWidget);

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    await tester.pump();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  for (final disconnectAfterResume in [false, true]) {
    testWidgets(
      'Android retries a lost session once '
      '(${disconnectAfterResume ? 'just after resume' : 'in the background'})',
      (tester) async {
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        addTearDown(() => debugDefaultTargetPlatformOverride = null);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        const keepAlive = MethodChannel('dev.aer.rdp/session_keepalive');
        final messenger = tester.binding.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(keepAlive, (call) async {
          return call.method == 'takeDisconnectRequest' ? false : null;
        });
        addTearDown(() => messenger.setMockMethodCallHandler(keepAlive, null));
        const profile = ConnectionProfile(
          id: 'retry',
          name: 'Retry host',
          host: '127.0.0.1',
          username: 'remote-user',
          domain: 'WORKGROUP',
          authMode: AuthMode.saved,
        );
        final client = _DelayedAudioSessionClient();
        final store = ProfileStore.inMemory([profile]);
        final vault = CredentialVault.inMemory();
        await vault.savePassword(profile.id, 'retry-password');
        await tester.pumpWidget(
          AerRdpApp(
            profileStore: store,
            credentialVault: vault,
            sessionClient: client,
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text(profile.name));
        await tester.pump();
        final original = client.controller;
        final originalCredentials = client.lastRequest?.initialCredentials;
        expect(originalCredentials?.password, 'retry-password');
        const active = SessionStateChangedEvent(
          SessionState.active(width: 1280, height: 720),
        );
        const lost = SessionStateChangedEvent(
          SessionState.disconnected(reason: 'Network lost', clean: false),
        );
        original.emit(active);
        await tester.pumpAndSettle();
        expect(find.byKey(AerKeys.sessionPage), findsOneWidget);
        client.resetController();

        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        await tester.pump();
        if (disconnectAfterResume) {
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
          await tester.pump();
          original.emit(lost);
        } else {
          original.emit(lost);
          await tester.pump();
          expect(client.connectCalls, 1);
          tester.binding.handleAppLifecycleStateChanged(
            AppLifecycleState.resumed,
          );
        }
        await tester.pumpAndSettle();
        expect(client.connectCalls, 2);
        expect(client.lastRequest?.profile.id, profile.id);
        expect(
          client.lastRequest?.initialCredentials,
          same(originalCredentials),
        );
        client.controller.emit(active);
        await tester.pumpAndSettle();
        expect(find.byKey(AerKeys.sessionPage), findsOneWidget);

        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        client.controller.emit(lost);
        await tester.pump();
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await tester.pumpAndSettle();
        expect(client.connectCalls, 2);
        expect(find.byKey(AerKeys.connectionCenterPage), findsOneWidget);
      },
    );
  }

  testWidgets(
    'Android notification Disconnect closes the session without retry',
    (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      const keepAlive = MethodChannel('dev.aer.rdp/session_keepalive');
      final messenger = tester.binding.defaultBinaryMessenger;
      final calls = <MethodCall>[];
      var notificationDisconnect = false;
      messenger.setMockMethodCallHandler(keepAlive, (call) async {
        calls.add(call);
        if (call.method == 'takeDisconnectRequest') {
          final requested = notificationDisconnect;
          notificationDisconnect = false;
          return requested;
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(keepAlive, null));
      const profile = ConnectionProfile(
        id: 'notify',
        name: 'Notification host',
        host: '127.0.0.1',
      );
      final client = _DelayedAudioSessionClient();
      await tester.pumpWidget(
        AerRdpApp(
          profileStore: ProfileStore.inMemory([profile]),
          sessionClient: client,
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text(profile.name));
      await tester.pump();
      client.controller.emit(
        const SessionStateChangedEvent(
          SessionState.active(width: 1280, height: 720),
        ),
      );
      await tester.pumpAndSettle();
      expect(calls.where((call) => call.method == 'start').single.arguments, {
        'title': profile.name,
        'subtitle': '${profile.host}:${profile.port}',
      });

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      notificationDisconnect = true;
      await messenger.handlePlatformMessage(
        keepAlive.name,
        const StandardMethodCodec().encodeMethodCall(
          const MethodCall('disconnectRequested'),
        ),
        (_) {},
      );
      await tester.pump();
      expect(client.controller.disconnectCalls, 1);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(client.connectCalls, 1);
      expect(calls.where((call) => call.method == 'stop'), hasLength(1));
      expect(find.byKey(AerKeys.connectionCenterPage), findsOneWidget);
    },
  );

  for (final mode in DisplayMode.values) {
    for (final stretchToFill in [true, false]) {
      testWidgets(
        'Session honors stretchToFill=$stretchToFill for ${mode.name}',
        (tester) async {
          final controller = _DelayedAudioSessionController();
          addTearDown(controller.dispose);
          final profile = ConnectionProfile(
            id: 'display-mode',
            name: 'Display host',
            host: '127.0.0.1',
            displayConfig: DisplayConfig(
              mode: mode,
              stretchToFill: stretchToFill,
            ),
          );
          await tester.pumpWidget(
            MaterialApp(
              home: SessionPage(
                profile: profile,
                controller: controller,
                certTrustStore: CertTrustStore.inMemory(),
                onEnded: () {},
              ),
            ),
          );
          await tester.pumpAndSettle();
          final canvas =
              tester.widget<SessionCanvas>(find.byType(SessionCanvas));
          final viewport = canvas.viewportController;
          expect(
            viewport.computeFittedBaseRect(const Size(800, 600)),
            stretchToFill
                ? const Rect.fromLTWH(0, 0, 800, 600)
                : const Rect.fromLTWH(0, 75, 800, 450),
          );
          expect(find.byType(CommandBarPill), findsNothing);
          expect(find.byKey(AerKeys.commandBarPill), findsNothing);
          expect(profile.displayConfig.stretchToFill, stretchToFill);
        },
        variant: const TargetPlatformVariant({
          TargetPlatform.android,
          TargetPlatform.iOS,
        }),
      );
    }
  }

  testWidgets('One frame pull paints all ten dirty regions together', (
    tester,
  ) async {
    const width = 520;
    const height = 32;
    const oldPixel = [0, 0, 255, 255];
    const newPixel = [255, 0, 0, 255];
    final regions = List.generate(
      10,
      (i) => (x: 238 + i * 31, y: 4 + (i % 2) * 8),
    );
    const patchX = 238;
    const patchY = 4;
    const patchW = 281;
    const patchH = 10;
    final patchBytes = Uint8List(patchW * patchH * 4);
    for (var offset = 0; offset < patchBytes.length; offset += 4) {
      patchBytes.setRange(offset, offset + 4, oldPixel);
    }
    for (final region in regions) {
      for (var row = 0; row < 2; row++) {
        final offset =
            ((region.y - patchY + row) * patchW + region.x - patchX) * 4;
        patchBytes.setRange(offset, offset + 8, [...newPixel, ...newPixel]);
      }
    }
    final fullBytes = Uint8List(width * height * 4);
    for (var offset = 0; offset < fullBytes.length; offset += 4) {
      fullBytes.setRange(offset, offset + 4, oldPixel);
    }

    final requests = <bool>[];
    FramePatch? pending = FramePatch(
      x: patchX,
      y: patchY,
      w: patchW,
      h: patchH,
      fbWidth: width,
      fbHeight: height,
      isFullFrame: false,
      rgbaBytes: patchBytes,
    );
    final controller = _DelayedAudioSessionController()
      ..onTakeFramePatch = (forceFull) {
        requests.add(forceFull);
        if (forceFull) {
          return FramePatch(
            x: 0,
            y: 0,
            w: width,
            h: height,
            fbWidth: width,
            fbHeight: height,
            isFullFrame: true,
            rgbaBytes: fullBytes,
          );
        }
        final patch = pending;
        pending = null;
        return patch;
      };
    final viewport = ViewportController(
      remoteWidth: width,
      remoteHeight: height,
    );
    final revision = ValueNotifier(0);
    addTearDown(controller.dispose);
    addTearDown(viewport.dispose);
    addTearDown(revision.dispose);
    final boundaryKey = GlobalKey();
    await tester.pumpWidget(
      MaterialApp(
        home: Center(
          child: SizedBox(
            width: width.toDouble(),
            height: height.toDouble(),
            child: RepaintBoundary(
              key: boundaryKey,
              child: SessionCanvas(
                controller: controller,
                viewportController: viewport,
                inputMode: InputMode.directTouch,
                swapButtons: false,
                frameRevisionListenable: revision,
              ),
            ),
          ),
        ),
      ),
    );
    final painter = tester
        .widget<CustomPaint>(
          find.descendant(
            of: find.byType(SessionCanvas),
            matching: find.byType(CustomPaint),
          ),
        )
        .painter!;

    Future<void> presentNextFrame() async {
      await tester.runAsync(() async {
        final published = Completer<void>();
        painter.addListener(published.complete);
        try {
          await tester.pump(const Duration(milliseconds: 17));
          await published.future.timeout(const Duration(seconds: 5));
        } finally {
          painter.removeListener(published.complete);
        }
      });
      await tester.pump();
    }

    await presentNextFrame();
    expect(requests, [true]);
    for (final _ in regions) {
      revision.value++;
    }
    await presentNextFrame();
    await tester.pump(const Duration(milliseconds: 17));
    expect(requests, [true, false]);
    expect(pending, isNull);
    await tester.runAsync(() async {
      final boundary = tester.renderObject<RenderRepaintBoundary>(
        find.byKey(boundaryKey),
      );
      final image = await boundary.toImage();
      try {
        final bytes = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
        final pixels = bytes!.buffer.asUint8List();
        List<int> pixelAt(int x, int y) {
          final offset = (y * width + x) * 4;
          return pixels.sublist(offset, offset + 4);
        }
        for (final region in regions) {
          expect(pixelAt(region.x, region.y), newPixel, reason: '$region');
        }
        expect(pixelAt(256, 4), oldPixel);
        expect(pixelAt(512, 12), oldPixel);
      } finally {
        image.dispose();
      }
    });
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'Session frame notifications refresh without rebuilding the page',
    (tester) async {
      const profile = ConnectionProfile(
        id: 'frames',
        name: 'Frame host',
        host: '127.0.0.1',
      );
      final client = _DelayedAudioSessionClient();
      await tester.pumpWidget(
        AerRdpApp(
          profileStore: ProfileStore.inMemory([profile]),
          sessionClient: client,
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text(profile.name));
      await tester.pump();
      client.controller.emit(
        const SessionStateChangedEvent(
          SessionState.active(width: 1280, height: 720),
        ),
      );
      await tester.pumpAndSettle();
      final canvas = find.byType(SessionCanvas);
      final original = tester.widget<SessionCanvas>(canvas);
      final revision = original.frameRevisionListenable!;
      final initialRevision = revision.value;

      FrameUpdatedEvent frame(int width, int height) => FrameUpdatedEvent(
        dirtyX: 0,
        dirtyY: 0,
        dirtyW: width,
        dirtyH: height,
        width: 1280,
        height: 720,
        frameSync: false,
        presentationMs: 0,
      );
      client.controller.emit(frame(0, 10));
      client.controller.emit(frame(10, 0));
      await tester.pump();
      expect(revision.value, initialRevision);
      client.controller.emit(frame(10, 10));
      await tester.pump();
      expect(revision.value, initialRevision + 1);
      expect(tester.widget<SessionCanvas>(canvas), same(original));

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(revision.value, initialRevision + 2);
    },
  );

  test('SessionEventBroadcaster replays events emitted during 0-listener handoff gap',
      () async {
    final broadcaster = SessionEventBroadcaster();
    final received1 = <RdpSessionEvent>[];
    final sub1 = broadcaster.stream.listen(received1.add);

    broadcaster.add(
      const SessionStateChangedEvent(
        SessionState.active(width: 1280, height: 720),
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(received1.length, 1);

    // Cancel listener 1 (0 listeners attached).
    await sub1.cancel();

    // Emit audio open + disconnected while 0 listeners are attached.
    broadcaster.add(
      const AudioStreamOpenedEvent(
        sampleRate: 48000,
        channels: 2,
        bitsPerSample: 16,
      ),
    );
    broadcaster.add(
      const SessionStateChangedEvent(
        SessionState.disconnected(reason: 'server reset', clean: false),
      ),
    );
    broadcaster.closeWhenDrained();

    // Simulate 1+ frame delay before SessionPage subscribes.
    await Future<void>.delayed(const Duration(milliseconds: 20));

    final received2 = <RdpSessionEvent>[];
    final done = Completer<void>();
    final sub2 = broadcaster.stream.listen(
      received2.add,
      onDone: done.complete,
    );
    await done.future;
    await sub2.cancel();
    broadcaster.dispose();

    expect(received2.length, 2);
    expect(received2[0], isA<AudioStreamOpenedEvent>());
    expect(received2[1], isA<SessionStateChangedEvent>());
    expect(
      (received2[1] as SessionStateChangedEvent).state.phase,
      SessionPhase.disconnected,
    );
  });

  testWidgets(
      'AerRdpApp delivers AudioStreamOpenedEvent and Disconnected emitted after SessionPhase.active without dropping',
      (WidgetTester tester) async {
    const audioChannel = MethodChannel('dev.aer.rdp/audio');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      audioChannel,
      (MethodCall call) async => throw MissingPluginException(),
    );
    addTearDown(() {
      tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(audioChannel, null);
    });

    final client = _DelayedAudioSessionClient();
    final store = ProfileStore.inMemory(<ConnectionProfile>[
      const ConnectionProfile(
        id: 'race-1',
        name: 'RaceHost',
        host: '127.0.0.1',
        authMode: AuthMode.saved,
      ),
    ]);
    final vault = CredentialVault.inMemory();
    await vault.savePassword('race-1', 'pw');
    final trust = CertTrustStore.inMemory(<String, String>{
      '127.0.0.1:3389': DemoRdpSessionClient.defaultDemoFingerprint,
    });

    await tester.pumpWidget(
      AerRdpApp(
        profileStore: store,
        credentialVault: vault,
        certTrustStore: trust,
        sessionClient: client,
      ),
    );
    await tester.pumpAndSettle();

    // Case A: AudioStreamOpenedEvent emitted in the 1-frame pre-mount handoff window right after Active.
    await tester.tap(find.text('RaceHost'));
    await tester.pump();
    client.controller.emit(
      const SessionStateChangedEvent(
        SessionState.active(width: 1280, height: 720),
      ),
    );
    client.controller.emit(
      const AudioStreamOpenedEvent(
        sampleRate: 48000,
        channels: 2,
        bitsPerSample: 16,
      ),
    );
    await tester.pump();
    expect(find.byKey(AerKeys.sessionPage), findsOneWidget);

    await tester.pump(const Duration(milliseconds: 25));
    expect(client.controller.readAudioCalls, greaterThan(0));

    client.controller.emit(
      const SessionStateChangedEvent(
        SessionState.disconnected(reason: 'remote closed', clean: true),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(AerKeys.connectionCenterPage), findsOneWidget);

    // Case B: AudioStreamOpenedEvent emitted 2 frames AFTER SessionPhase.active.
    client.resetController();
    await tester.tap(find.text('RaceHost'));
    await tester.pump();
    client.controller.emit(
      const SessionStateChangedEvent(
        SessionState.active(width: 1280, height: 720),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 16));
    expect(find.byKey(AerKeys.sessionPage), findsOneWidget);

    client.controller.emit(
      const AudioStreamOpenedEvent(
        sampleRate: 48000,
        channels: 2,
        bitsPerSample: 16,
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 25));
    expect(client.controller.readAudioCalls, greaterThan(0));

    client.controller.emit(
      const SessionStateChangedEvent(
        SessionState.disconnected(reason: 'remote closed 2', clean: true),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(AerKeys.connectionCenterPage), findsOneWidget);
  });

  testWidgets(
      'DisplayMode.matchDevice computes aligned dimensions and OrientationLock sets & restores preferred orientations',
      (WidgetTester tester) async {
    final List<List<String>> orientationCalls = <List<String>>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (MethodCall call) async {
        if (call.method == 'SystemChrome.setPreferredOrientations') {
          orientationCalls.add(
            (call.arguments as List<dynamic>).cast<String>(),
          );
        }
        return null;
      },
    );
    addTearDown(() {
      tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null);
    });

    await tester.binding.setSurfaceSize(const Size(411, 915));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    final client = _DelayedAudioSessionClient();
    final store = ProfileStore.inMemory(<ConnectionProfile>[
      const ConnectionProfile(
        id: 'orient-1',
        name: 'OrientHost',
        host: '127.0.0.1',
        authMode: AuthMode.saved,
        displayConfig: DisplayConfig(
          mode: DisplayMode.matchDevice,
          resolutionMultiplier: 2,
          orientationLock: OrientationLock.landscape,
        ),
      ),
    ]);
    final vault = CredentialVault.inMemory();
    await vault.savePassword('orient-1', 'pw');
    final trust = CertTrustStore.inMemory();

    await tester.pumpWidget(
      AerRdpApp(
        profileStore: store,
        credentialVault: vault,
        certTrustStore: trust,
        sessionClient: client,
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('OrientHost'));
    await tester.pump();
    expect(client.lastRequest, isNotNull);
    expect(client.lastRequest!.effectiveWidth % 4, 0);
    expect(client.lastRequest!.effectiveHeight % 4, 0);
    expect(client.lastRequest!.effectiveWidth, inInclusiveRange(200, 8192));
    expect(client.lastRequest!.effectiveHeight, inInclusiveRange(200, 8192));
    final screen = tester.view.physicalSize;
    final dock = SpecialKeyBar.dockHeightForRows(ShortcutLayout.defaults().dockRows);
    final usable = screen.shortestSide -
        dock * tester.view.devicePixelRatio - tester.view.viewPadding.bottom;
    expect(client.lastRequest!.effectiveWidth, (screen.longestSide * 2).round() & ~3);
    expect(client.lastRequest!.effectiveHeight, (usable * 2).round() & ~3);
    expect(client.lastRequest!.effectiveScaleFactor, 100);

    client.controller.emit(
      SessionStateChangedEvent(
        SessionState.active(
          width: client.lastRequest!.effectiveWidth,
          height: client.lastRequest!.effectiveHeight,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(
      orientationCalls.any(
        (list) =>
            list.contains('DeviceOrientation.landscapeLeft') &&
            list.contains('DeviceOrientation.landscapeRight'),
      ),
      isTrue,
    );

    client.controller.emit(
      const SessionStateChangedEvent(
        SessionState.disconnected(reason: 'done', clean: true),
      ),
    );
    await tester.pumpAndSettle();
    expect(orientationCalls.last, isEmpty);
  });

  testWidgets(
      'ProfileFormDialog preserves AuthMode.saved when saved before async password load completes',
      (WidgetTester tester) async {
    final vault = _SlowNullCredentialVault();
    const existing = ConnectionProfile(
      id: 'saved-1',
      name: 'OldName',
      host: '10.0.0.5',
      authMode: AuthMode.saved,
    );

    ProfileFormResult? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: FilledButton(
              onPressed: () async {
                result = await showDialog<ProfileFormResult>(
                  context: context,
                  builder: (_) => ProfileFormDialog(
                    existing: existing,
                    credentialVault: vault,
                  ),
                );
              },
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();

    await tester.enterText(find.byKey(AerKeys.profileFormName), 'NewName');
    await tester.tap(find.byKey(AerKeys.profileFormSave));
    await tester.pumpAndSettle();

    expect(result, isNotNull);
    expect(result!.profile.name, 'NewName');
    expect(result!.profile.authMode, AuthMode.saved);
    expect(result!.preserveSavedPassword, isTrue);
  });

  testWidgets('ProfileFormDialog saves and reloads the default Fill setting', (
    tester,
  ) async {
    ConnectionProfile? savedProfile;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: FilledButton(
              onPressed: () async {
                final result = await showDialog<ProfileFormResult>(
                  context: context,
                  builder: (_) => ProfileFormDialog(existing: savedProfile),
                );
                savedProfile = result?.profile;
              },
              child: const Text('Open profile'),
            ),
          ),
        ),
      ),
    );

    final open = find.text('Open profile');
    final fillToggle = find.byKey(AerKeys.profileFormStretchToFill);
    final save = find.byKey(AerKeys.profileFormSave);
    await tester.tap(open);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(fillToggle).value, isFalse);

    await tester.enterText(find.byKey(AerKeys.profileFormHost), '10.0.0.88');
    final multiplier = find.byKey(const ValueKey('resolution_multiplier'));
    expect(tester.widget<TextField>(multiplier).controller!.text, '1.0');
    await tester.ensureVisible(find.text('3×'));
    await tester.tap(find.text('3×'));
    await tester.pumpAndSettle();
    expect(tester.widget<TextField>(multiplier).controller!.text, '3.0');
    expect(find.textContaining('9.0 倍'), findsOneWidget);
    final smooth = find.textContaining('流畅 ');
    await tester.ensureVisible(smooth);
    await tester.pumpAndSettle();
    await tester.tap(smooth);
    await tester.pumpAndSettle();
    expect(double.parse(tester.widget<TextField>(multiplier).controller!.text),
        inInclusiveRange(0.5, 1));
    await tester.enterText(multiplier, '4');
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(savedProfile, isNull);
    await tester.enterText(multiplier, '1.75');
    await tester.pumpAndSettle();
    expect(find.textContaining('预计桌面'), findsOneWidget);
    await tester.ensureVisible(fillToggle);
    await tester.tap(fillToggle);
    await tester.pumpAndSettle();
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(savedProfile?.displayConfig.stretchToFill, isTrue);
    expect(savedProfile?.displayConfig.resolutionMultiplier, 1.75);
    expect(savedProfile?.inputConfig.textInputMode, TextInputMode.unicode);

    await tester.tap(open);
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(fillToggle).value, isTrue);
    expect(tester.widget<TextField>(multiplier).controller!.text, '1.75');
    await tester.ensureVisible(fillToggle);
    await tester.tap(fillToggle);
    await tester.pumpAndSettle();
    await tester.tap(save);
    await tester.pumpAndSettle();
    expect(savedProfile?.displayConfig.stretchToFill, isFalse);
  });

  testWidgets(
      'ProfileFormDialog supports custom FPS and custom bandwidth Mbps configuration',
      (WidgetTester tester) async {
    await tester.binding.setSurfaceSize(const Size(900, 1200));
    addTearDown(() => tester.binding.setSurfaceSize(null));

    ProfileFormResult? result;
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: FilledButton(
              onPressed: () async {
                result = await showDialog<ProfileFormResult>(
                  context: context,
                  builder: (_) => const ProfileFormDialog(),
                );
              },
              child: const Text('Add'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('Add'));
    await tester.pumpAndSettle();

    await tester.enterText(find.byKey(AerKeys.profileFormHost), '10.0.0.88');
    await tester.pumpAndSettle();
    await Scrollable.ensureVisible(
      tester.element(find.text('120 FPS')),
      alignment: 0.5,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('120 FPS'));
    await tester.pumpAndSettle();

    await tester.ensureVisible(find.text('自定义带宽'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('自定义带宽'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byKey(AerKeys.profileFormBandwidthMbps));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(AerKeys.profileFormBandwidthMbps),
      '4',
    );

    await tester.tap(find.byKey(AerKeys.profileFormSave));
    await tester.pumpAndSettle();

    expect(result, isNotNull);
    expect(result!.profile.displayConfig.targetFps, 120);
    expect(result!.profile.displayConfig.bandwidthMode, BandwidthMode.custom);
    expect(result!.profile.displayConfig.maxBandwidthMbps, 4);
    expect(
      result!.profile.displayConfig.effectiveProtocolBandwidth,
      BandwidthMode.lowBandwidth,
    );
  });

  testWidgets(
      'AerRdpApp surfaces SnackBar on post-mount unclean Disconnected without losing clean-disconnect behavior',
      (WidgetTester tester) async {
    final client = _DelayedAudioSessionClient();
    final store = ProfileStore.inMemory(<ConnectionProfile>[
      const ConnectionProfile(
        id: 'disc-1',
        name: 'DiscHost',
        host: '127.0.0.1',
        authMode: AuthMode.saved,
      ),
    ]);
    final vault = CredentialVault.inMemory();
    await vault.savePassword('disc-1', 'pw');
    final trust = CertTrustStore.inMemory(<String, String>{
      '127.0.0.1:3389': DemoRdpSessionClient.defaultDemoFingerprint,
    });

    await tester.pumpWidget(
      AerRdpApp(
        profileStore: store,
        credentialVault: vault,
        certTrustStore: trust,
        sessionClient: client,
      ),
    );
    await tester.pumpAndSettle();

    // Unclean post-mount disconnect surfaces SnackBar with disconnectReason.
    await tester.tap(find.text('DiscHost'));
    await tester.pump();
    client.controller.emit(
      const SessionStateChangedEvent(
        SessionState.active(width: 1280, height: 720),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(AerKeys.sessionPage), findsOneWidget);

    client.controller.emit(
      const SessionStateChangedEvent(
        SessionState.disconnected(
          reason: 'TCP connection reset by peer',
          clean: false,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(AerKeys.connectionCenterPage), findsOneWidget);
    expect(find.byType(SnackBar), findsOneWidget);
    expect(find.text('TCP connection reset by peer'), findsOneWidget);

    // Clear SnackBar before clean disconnect check.
    ScaffoldMessenger.of(
      tester.element(find.byKey(AerKeys.connectionCenterPage)),
    ).clearSnackBars();
    await tester.pumpAndSettle();

    // Clean post-mount disconnect returns without showing a SnackBar.
    client.resetController();
    await tester.tap(find.text('DiscHost'));
    await tester.pump();
    client.controller.emit(
      const SessionStateChangedEvent(
        SessionState.active(width: 1280, height: 720),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(AerKeys.sessionPage), findsOneWidget);

    client.controller.emit(
      const SessionStateChangedEvent(
        SessionState.disconnected(
          reason: 'user initiated disconnect',
          clean: true,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(AerKeys.connectionCenterPage), findsOneWidget);
    expect(find.text('user initiated disconnect'), findsNothing);
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets(
      'Small screen ProfileFormDialog stays compact (~70% height) with scrollable body, and Vault + Quick Connect history work end-to-end',
      (WidgetTester tester) async {
    tester.view.devicePixelRatio = 1.0;
    tester.view.physicalSize = const Size(360, 640);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    final client = _DelayedAudioSessionClient();
    final store = ProfileStore.inMemory();
    final vault = CredentialVault.inMemory();
    final trust = CertTrustStore.inMemory();
    final savedCreds = SavedCredentialStore.inMemory();
    final quickHistory = QuickConnectHistoryStore.inMemory();

    await tester.pumpWidget(
      AerRdpApp(
        profileStore: store,
        credentialVault: vault,
        certTrustStore: trust,
        savedCredentialStore: savedCreds,
        quickConnectHistoryStore: quickHistory,
        sessionClient: client,
      ),
    );
    await tester.pumpAndSettle();

    // 1. Open Credential Vault and save one account credential + one secret key.
    await tester.tap(find.byKey(AerKeys.credentialVaultButton));
    await tester.pumpAndSettle();
    expect(find.byKey(AerKeys.credentialVaultDialog), findsOneWidget);

    await tester.tap(find.byKey(AerKeys.credentialVaultAddButton));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(AerKeys.credentialFormName), '测试账号');
    await tester.enterText(find.byKey(AerKeys.credentialFormUser), 'demo_user');
    await tester.enterText(find.byKey(AerKeys.credentialFormDomain), 'TEST');
    await tester.enterText(
      find.byKey(AerKeys.credentialFormSecret),
      'test-vault-only',
    );
    await tester.tap(find.byKey(AerKeys.credentialFormSaveButton));
    await tester.pumpAndSettle();
    expect(find.text('测试账号'), findsOneWidget);

    await tester.tap(find.byKey(AerKeys.credentialVaultAddButton));
    await tester.pumpAndSettle();
    await tester.tap(find.text('密钥/口令').last);
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(AerKeys.credentialFormName), '恢复密钥');
    await tester.enterText(
      find.byKey(AerKeys.credentialFormSecret),
      'test-recovery-only',
    );
    await tester.tap(find.byKey(AerKeys.credentialFormSaveButton));
    await tester.pumpAndSettle();
    expect(find.text('恢复密钥'), findsOneWidget);

    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();

    // 2. Open Add Profile on 360x640 small screen: dialog height must NOT fill screen.
    await tester.tap(find.byKey(AerKeys.addProfileButton));
    await tester.pumpAndSettle();
    final dialogRect = tester.getRect(find.byKey(AerKeys.adaptiveDialogCard));
    expect(
      dialogRect.height,
      lessThanOrEqualTo(640 * 0.72),
      reason: 'Dialog must leave generous top/bottom margin on small screens',
    );

    // Select saved credential '测试账号' and save profile.
    await tester.enterText(find.byKey(AerKeys.profileFormHost), '192.0.2.10');
    await tester.tap(find.text('测试账号'));
    await tester.pumpAndSettle();
    // Save button stays pinned in footer without needing to scroll!
    await tester.tap(find.byKey(AerKeys.profileFormSave));
    await tester.pumpAndSettle();

    expect(store.profiles, hasLength(1));
    expect(store.profiles.single.credentialId, isNotNull);
    expect(store.profiles.single.username, 'demo_user');

    // Connecting with vault-bound profile automatically injects test-vault-only.
    await tester.tap(find.text('192.0.2.10'));
    await tester.pump();
    expect(client.lastRequest?.initialCredentials?.username, 'demo_user');
    expect(client.lastRequest?.initialCredentials?.domain, 'TEST');
    expect(client.lastRequest?.initialCredentials?.password, 'test-vault-only');
    client.controller.emit(
      const SessionStateChangedEvent(
        SessionState.disconnected(reason: 'done', clean: true),
      ),
    );
    await tester.pumpAndSettle();

    // 3. Quick Connect records history and allows 1-tap fill/reconnect next time.
    client.resetController();
    await tester.tap(find.byKey(AerKeys.quickConnectButton));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(AerKeys.profileFormHost), '192.0.2.20');
    await tester.enterText(find.byKey(AerKeys.profileFormUser), 'demo_quick');
    await tester.enterText(find.byKey(AerKeys.profileFormPassword), 'test-quick-only');
    await tester.tap(find.byKey(AerKeys.profileFormSave));
    await tester.pumpAndSettle();

    expect(quickHistory.entries, hasLength(1));
    expect(quickHistory.entries.single.host, '192.0.2.20');
    expect(client.lastRequest?.initialCredentials?.password, 'test-quick-only');
    client.controller.emit(
      const SessionStateChangedEvent(
        SessionState.disconnected(reason: 'done', clean: true),
      ),
    );
    await tester.pumpAndSettle();

    // Reopen Quick Connect -> history row is shown and play icon reconnects with remembered password.
    client.resetController();
    await tester.tap(find.byKey(AerKeys.quickConnectButton));
    await tester.pumpAndSettle();
    expect(find.byKey(AerKeys.quickConnectHistorySection), findsOneWidget);
    expect(find.text('192.0.2.20:3389'), findsOneWidget);
    await tester.tap(find.byTooltip('直接连接'));
    await tester.pumpAndSettle();
    expect(client.lastRequest?.profile.host, '192.0.2.20');
    expect(client.lastRequest?.initialCredentials?.username, 'demo_quick');
    expect(client.lastRequest?.initialCredentials?.password, 'test-quick-only');
  });

  testWidgets(
      'SessionPage removes CommandBarPill, disconnects via expanded tray, and supports double-back-to-exit',
      (WidgetTester tester) async {
    Future<(_DelayedAudioSessionController, ValueNotifier<bool>)>
        pumpSession() async {
      final controller = _DelayedAudioSessionController();
      addTearDown(controller.dispose);
      final ended = ValueNotifier<bool>(false);
      addTearDown(ended.dispose);
      const profile = ConnectionProfile(
        id: 'exit-test',
        name: 'ExitHost',
        host: '127.0.0.1',
        authMode: AuthMode.saved,
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () {
                  Navigator.of(context).push<void>(
                    MaterialPageRoute<void>(
                      builder: (_) => SessionPage(
                        profile: profile,
                        controller: controller,
                        certTrustStore: CertTrustStore.inMemory(),
                        onEnded: () {
                          ended.value = true;
                          Navigator.of(context).pop();
                        },
                      ),
                    ),
                  );
                },
                child: const Text('LaunchSession'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('LaunchSession'));
      await tester.pumpAndSettle();
      return (controller, ended);
    }

    // 1. Verify CommandBarPill is absent and disconnect works via expanded tray header.
    final (trayController, trayEnded) = await pumpSession();
    expect(find.byType(CommandBarPill), findsNothing);
    expect(find.byKey(AerKeys.commandBarPill), findsNothing);
    expect(find.byKey(AerKeys.commandBarDisconnect), findsNothing);

    await tester.tap(find.byKey(AerKeys.specialKeyBarExpandToggle));
    await tester.pumpAndSettle();
    expect(find.byKey(AerKeys.commandBarDisconnect), findsOneWidget);

    await tester.tap(find.byKey(AerKeys.commandBarDisconnect));
    await tester.pumpAndSettle();
    expect(trayController.disconnectCalls, 1);
    expect(trayEnded.value, isTrue);

    // 2. Double-back-to-exit: first back press shows HUD hint without disconnecting;
    //    second back press within 2s disconnects and exits.
    final (backController, backEnded) = await pumpSession();
    final NavigatorState nav = tester.state<NavigatorState>(find.byType(Navigator));
    await nav.maybePop();
    await tester.pump();
    expect(find.text('再按一次返回退出远程会话'), findsOneWidget);
    expect(backController.disconnectCalls, 0);
    expect(backEnded.value, isFalse);

    await nav.maybePop();
    await tester.pumpAndSettle();
    expect(backController.disconnectCalls, 1);
    expect(backEnded.value, isTrue);
  });

  testWidgets(
      'SessionPage debounces dynamic display resize on physical size changes and ignores IME insets or custom mode',
      (WidgetTester tester) async {
    tester.view.devicePixelRatio = 2.0;
    tester.view.physicalSize = const Size(1200, 2000);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetViewInsets);

    final int dockRows = ShortcutLayout.defaults().dockRows;
    const DisplayConfig matchConfig = DisplayConfig(
      mode: DisplayMode.matchDevice,
      scale: 1.25,
    );
    final SessionResolution initialRes = resolutionForView(
      tester.view,
      matchConfig,
      dockRows,
    );

    final controller = _DelayedAudioSessionController();
    addTearDown(controller.dispose);
    const profile = ConnectionProfile(
      id: 'dyn-resize',
      name: 'ResizeHost',
      host: '127.0.0.1',
      displayConfig: matchConfig,
    );

    await tester.pumpWidget(
      MaterialApp(
        home: SessionPage(
          key: ValueKey<RdpSessionController>(controller),
          profile: profile,
          controller: controller,
          certTrustStore: CertTrustStore.inMemory(),
          initialWidth: initialRes.width,
          initialHeight: initialRes.height,
          onEnded: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 400));
    expect(controller.resizeCalls, isEmpty);

    // Soft-keyboard inset changes must NEVER trigger a remote resize.
    tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    await tester.pump(const Duration(milliseconds: 400));
    tester.view.resetViewInsets();
    await tester.pump(const Duration(milliseconds: 400));
    expect(controller.resizeCalls, isEmpty);

    // Rotating/resizing the physical view debounces intermediate values into a single resizeDisplay call.
    tester.view.physicalSize = const Size(1800, 1100);
    await tester.pump(const Duration(milliseconds: 150));
    tester.view.physicalSize = const Size(2000, 1200);
    await tester.pump(const Duration(milliseconds: 200));
    expect(controller.resizeCalls, isEmpty);

    await tester.pump(const Duration(milliseconds: 200));
    final SessionResolution expectedLandscape = resolutionForView(
      tester.view,
      matchConfig,
      dockRows,
    );
    expect(controller.resizeCalls, hasLength(1));
    expect(controller.resizeCalls.single.width, expectedLandscape.width);
    expect(controller.resizeCalls.single.height, expectedLandscape.height);
    expect(controller.resizeCalls.single.scaleFactor, 125);

    // Once server confirms the new size, rotating back to portrait requests the original size again.
    controller.emit(
      SessionStateChangedEvent(
        SessionState.active(
          width: expectedLandscape.width,
          height: expectedLandscape.height,
        ),
      ),
    );
    await tester.pump();
    tester.view.physicalSize = const Size(1200, 2000);
    await tester.pump(const Duration(milliseconds: 400));
    expect(controller.resizeCalls, hasLength(2));
    expect(controller.resizeCalls.last.width, initialRes.width);
    expect(controller.resizeCalls.last.height, initialRes.height);

    // Custom display mode ignores physical view resizes.
    final customController = _DelayedAudioSessionController();
    addTearDown(customController.dispose);
    const customProfile = ConnectionProfile(
      id: 'custom-resize',
      name: 'CustomHost',
      host: '127.0.0.1',
      displayConfig: DisplayConfig(
        mode: DisplayMode.custom,
        width: 1280,
        height: 720,
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: SessionPage(
          key: ValueKey<RdpSessionController>(customController),
          profile: customProfile,
          controller: customController,
          certTrustStore: CertTrustStore.inMemory(),
          initialWidth: 1280,
          initialHeight: 720,
          onEnded: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    tester.view.physicalSize = const Size(2200, 1080);
    await tester.pump(const Duration(milliseconds: 400));
    expect(customController.resizeCalls, isEmpty);
  });
}

class _SlowNullCredentialVault extends CredentialVault {
  _SlowNullCredentialVault() : super(inMemoryOnly: true);

  @override
  Future<String?> loadPassword(String profileId) async => null;
}

class _DelayedAudioSessionClient implements RdpSessionClient {
  _DelayedAudioSessionController controller = _DelayedAudioSessionController();
  ConnectRequest? lastRequest;
  int connectCalls = 0;

  void resetController() {
    controller = _DelayedAudioSessionController();
  }

  @override
  Future<RdpSessionController> connect(ConnectRequest request) async {
    connectCalls++;
    lastRequest = request;
    return controller;
  }
}

class _DelayedAudioSessionController implements RdpSessionController {
  final SessionEventBroadcaster _broadcaster = SessionEventBroadcaster();
  int readAudioCalls = 0;
  int disconnectCalls = 0;
  final List<({int width, int height, int scaleFactor})> resizeCalls =
      <({int width, int height, int scaleFactor})>[];
  FramePatch? Function(bool forceFull)? onTakeFramePatch;

  @override
  Stream<RdpSessionEvent> get events => _broadcaster.stream;

  void emit(RdpSessionEvent event) => _broadcaster.add(event);

  @override
  AudioStats readAudioPcm({
    required int requestedFrames,
    required int framesPlayedSinceLastRead,
  }) {
    readAudioCalls++;
    return const AudioStats();
  }

  @override
  Future<void> disconnect() async {
    disconnectCalls++;
  }

  @override
  void dispose() => _broadcaster.dispose();

  @override
  Future<void> sendPointerEvent({
    required int x,
    required int y,
    required int buttonMask,
    required bool down,
    int wheelDeltaV = 0,
    int wheelDeltaH = 0,
  }) async {}

  @override
  Future<void> sendScancode({
    required int code,
    required bool extended,
    required bool down,
  }) async {}

  @override
  Future<void> sendUnicode({required int codeUnit, required bool down}) async {}

  @override
  Future<void> setAudioMute(bool muted) async {}

  @override
  Future<void> setAudioVolume(double volume) async {}

  @override
  Future<void> resizeDisplay({
    required int width,
    required int height,
    required int scaleFactor,
  }) async {
    resizeCalls.add((width: width, height: height, scaleFactor: scaleFactor));
  }

  @override
  Future<void> submitCertDecision(CertTrustDecision decision) async {}

  @override
  Future<void> submitCredentials(AuthCredentials creds) async {}

  @override
  Future<FramePatch?> takeFramePatch({bool forceFull = false}) async =>
      onTakeFramePatch?.call(forceFull);
}
