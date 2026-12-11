import 'package:aer_rdp/models/connection_profile.dart';
import 'package:aer_rdp/models/session_models.dart';
import 'package:aer_rdp/services/demo_rdp_session_client.dart';
import 'package:aer_rdp/ui/aer_keys.dart';
import 'package:aer_rdp/ui/session/session_canvas.dart';
import 'package:aer_rdp/ui/session/viewport_controller.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  group('ViewportController', () {
    test('computes aspect-preserving rect and ignores letterbox margins', () {
      final vp = ViewportController(remoteWidth: 1280, remoteHeight: 720);
      vp.setViewportSize(const Size(400, 800));

      final rect = vp.computeDisplayRect();
      expect(rect.width, closeTo(400.0, 0.01));
      expect(rect.height, closeTo(225.0, 0.01));
      expect(rect.top, closeTo(287.5, 0.01));

      expect(vp.viewportToRemote(const Offset(200, 10)), isNull);
      expect(vp.viewportToRemote(const Offset(200, 790)), isNull);

      final center = vp.viewportToRemote(const Offset(200, 400));
      expect(center, isNotNull);
      expect(center!.dx, closeTo(640, 2));
      expect(center.dy, closeTo(360, 2));
    });

    test('clamps zoom to [1.0, 4.0] and clamps pan bounds', () {
      final vp = ViewportController(remoteWidth: 1280, remoteHeight: 720);
      vp.setViewportSize(const Size(1280, 720));

      vp.setZoom(10.0);
      expect(vp.zoom, 4.0);
      vp.panBy(const Offset(99999, 99999));
      expect(vp.panOffset.dx, closeTo((1280 * 4 - 1280) / 2, 0.1));
      expect(vp.panOffset.dy, closeTo((720 * 4 - 720) / 2, 0.1));

      vp.setZoom(0.2);
      expect(vp.zoom, 1.0);
      expect(vp.panOffset, Offset.zero);
    });

    test(
        'auto-lifts desktop above soft keyboard obstruction while preserving upper focus targets and 1:1 coordinate mapping',
        () {
      // Portrait 1080x2400 remote desktop on 360x800 phone screen.
      final vp = ViewportController(remoteWidth: 1080, remoteHeight: 2400);
      vp.setViewportSize(const Size(360, 800));
      expect(vp.computeDisplayRect(), const Rect.fromLTWH(0, 0, 360, 800));

      // 1. Without a user focus target, opening keyboard does NOT auto-lift,
      //    but manual pan still works within obstruction bounds and resets on 0.0.
      vp.setBottomObstruction(380.0);
      expect(vp.panOffset, Offset.zero);
      expect(vp.computeDisplayRect(), const Rect.fromLTWH(0, 0, 360, 800));

      vp.panBy(const Offset(0, -380.0));
      final manualRect = vp.computeDisplayRect();
      expect(manualRect.bottom, closeTo(420.0, 0.5));
      final bottomHit = vp.viewportToRemote(const Offset(180, 419));
      expect(bottomHit, isNotNull);
      expect(bottomHit!.dy, greaterThan(2385));

      vp.setBottomObstruction(0.0);
      expect(vp.panOffset, Offset.zero);
      expect(vp.computeDisplayRect(), const Rect.fromLTWH(0, 0, 360, 800));

      // 2. Pure overlay when shortcut tray opens (autoLiftObstruction: 0.0):
      //    even with a lower-screen focus target, panOffset stays Offset.zero.
      vp.setFocusRemoteY(2400 * 0.90);
      vp.setBottomObstruction(204.0, autoLiftObstruction: 0.0);
      expect(vp.panOffset, Offset.zero);
      vp.setBottomObstruction(0.0, autoLiftObstruction: 0.0);

      // 3. Upper-screen focus target (cursorScreenY <= safeBottom) does NOT lift.
      //    safeBottom = 800 - 380 - 48 = 372; 30% -> 240 <= 372.
      vp.setFocusRemoteY(2400 * 0.30);
      vp.setBottomObstruction(380.0, autoLiftObstruction: 380.0);
      expect(vp.panOffset, Offset.zero);
      vp.setBottomObstruction(0.0, autoLiftObstruction: 0.0);

      // 4. Lower-screen focus target (cursorScreenY > safeBottom) lifts locally
      //    just enough to clear keyboard + 48px clearance margin.
      //    60% -> 480 > 372 => neededShift = 480 - 372 = 108 (< maxShift 408).
      vp.setFocusRemoteY(2400 * 0.60);
      vp.setBottomObstruction(380.0, autoLiftObstruction: 380.0);
      final localRect = vp.computeDisplayRect();
      final double localCursorY = localRect.top + 0.60 * localRect.height;
      expect(localCursorY, closeTo(372.0, 0.5));
      expect(vp.panOffset.dy, closeTo(-108.0, 0.5));
      vp.setBottomObstruction(0.0, autoLiftObstruction: 0.0);
      expect(vp.panOffset, Offset.zero);

      // 5. Extreme keyboard obstruction clamps lift by topKeepVisibleMargin (72px).
      //    obstruction = 600 -> safeBottom = 800 - 600 - 48 = 152;
      //    focus 30% -> 240 > 152 => neededShift = 88, maxShift = 240 - 72 = 168 -> shifts 88 to 152.
      //    obstruction = 620 -> safeBottom = 800 - 620 - 48 = 132;
      //    if we focus near top (20% -> 160 > 132), neededShift = 28;
      //    if obstruction = 620 & focus 20% -> 160, what if safeBottom < 72?
      //    maxObstructionFraction = 0.78 => maxObs = 624 => safeBottom = 800 - 624 - 48 = 128;
      //    Use a smaller viewport height (200) where maxObs = 156 => safeBottom = 200 - 156 - 48 = -4 < 72.
      final smallVp = ViewportController(remoteWidth: 360, remoteHeight: 200);
      smallVp.setViewportSize(const Size(360, 200));
      smallVp.setFocusRemoteY(199 * 0.80); // focusNormY = 0.80 -> cursorScreenY = 160
      smallVp.setBottomObstruction(156.0, autoLiftObstruction: 156.0);
      // safeBottom = 200 - 156 - 48 = -4; neededShift = 164; maxShift = 160 - 72 = 88.
      final clampedRect = smallVp.computeDisplayRect();
      final double clampedCursorY = clampedRect.top + 0.80 * clampedRect.height;
      expect(clampedCursorY, closeTo(ViewportController.topKeepVisibleMargin, 0.5));
      expect(smallVp.panOffset.dy, closeTo(-88.0, 0.5));
      smallVp.dispose();
    });
  });

  group('SessionCanvas gestures', () {
    testWidgets('Texture keeps touch input active and bypasses frame pulls',
        (WidgetTester tester) async {
      final controller = _FramePullRecordingController();
      final viewport = ViewportController();
      final revision = ValueNotifier<int>(0);
      addTearDown(controller.dispose);
      addTearDown(viewport.dispose);
      addTearDown(revision.dispose);

      Widget canvas(int? textureId) => MaterialApp(
            home: Scaffold(
              body: SessionCanvas(
                controller: controller,
                viewportController: viewport,
                inputMode: InputMode.pointer,
                swapButtons: false,
                textureId: textureId,
                frameRevisionListenable: revision,
              ),
            ),
          );

      await tester.pumpWidget(canvas(42));
      await tester.pumpAndSettle();
      final textureFinder = find.byType(Texture);
      expect(tester.widget<Texture>(textureFinder).textureId, 42);
      final canvasFinder = find.byKey(AerKeys.sessionCanvas);
      viewport.setZoom(1.5);
      await tester.pump();
      expect(
        tester.getRect(textureFinder),
        viewport.computeDisplayRect().shift(tester.getTopLeft(canvasFinder)),
      );

      revision.value++;
      await tester.tapAt(tester.getCenter(textureFinder));
      await tester.pumpAndSettle();
      expect(controller.framePulls, isEmpty);
      final clicks = controller.recordedInputs.where(
        (event) =>
            event.kind == 'pointer' &&
            event.buttonMask == RdpPointerButtons.left,
      );
      expect(clicks.map((event) => event.down), [true, false]);

      await tester.pumpWidget(canvas(null));
      await tester.pumpAndSettle();
      expect(textureFinder, findsNothing);
      expect(controller.framePulls, [true]);
      await tester.pumpWidget(const SizedBox.shrink());
    });

    testWidgets('PointerCancelEvent mid-drag releases held pointer button',
        (WidgetTester tester) async {
      const profile = ConnectionProfile(
        id: 'p1',
        name: 'Test',
        host: '127.0.0.1',
        authMode: AuthMode.saved,
      );
      final controller = DemoRdpSessionController(
        request: const ConnectRequest(
          profile: profile,
          initialCredentials: AuthCredentials(username: 'u', password: 'pw'),
          pinnedCertSha256: DemoRdpSessionClient.defaultDemoFingerprint,
        ),
        serverFingerprint: DemoRdpSessionClient.defaultDemoFingerprint,
      );
      controller.start();
      addTearDown(controller.dispose);

      final vp = ViewportController();
      addTearDown(vp.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SessionCanvas(
              controller: controller,
              viewportController: vp,
              inputMode: InputMode.directTouch,
              swapButtons: false,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final center = tester.getCenter(find.byKey(AerKeys.sessionCanvas));
      final g = await tester.startGesture(center, kind: PointerDeviceKind.touch);
      await g.moveBy(const Offset(30, 20));
      await g.cancel();
      await tester.pump();

      final pointerEvents =
          controller.recordedInputs.where((e) => e.kind == 'pointer').toList();
      expect(pointerEvents, isNotEmpty);
      expect(pointerEvents.last.down, isFalse);
    });

    testWidgets('swapButtons maps primary touch to right mouse button',
        (WidgetTester tester) async {
      const profile = ConnectionProfile(
        id: 'p2',
        name: 'Swap',
        host: '127.0.0.1',
        authMode: AuthMode.saved,
      );
      final controller = DemoRdpSessionController(
        request: const ConnectRequest(
          profile: profile,
          initialCredentials: AuthCredentials(username: 'u', password: 'pw'),
          pinnedCertSha256: DemoRdpSessionClient.defaultDemoFingerprint,
        ),
        serverFingerprint: DemoRdpSessionClient.defaultDemoFingerprint,
      );
      controller.start();
      addTearDown(controller.dispose);

      final vp = ViewportController();
      addTearDown(vp.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SessionCanvas(
              controller: controller,
              viewportController: vp,
              inputMode: InputMode.directTouch,
              swapButtons: true,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(AerKeys.sessionCanvas));
      await tester.pump();

      final downs = controller.recordedInputs
          .where((e) => e.kind == 'pointer' && e.down)
          .toList();
      expect(downs, isNotEmpty);
      expect(downs.first.buttonMask, RdpPointerButtons.right);
    });

    Future<(DemoRdpSessionController, ViewportController)> pumpCanvas(
      WidgetTester tester, {
      InputMode inputMode = InputMode.directTouch,
      bool swapButtons = false,
      ValueNotifier<int>? touchResetEpoch,
    }) async {
      const profile = ConnectionProfile(
        id: 'p-canvas',
        name: 'Canvas',
        host: '127.0.0.1',
        authMode: AuthMode.saved,
      );
      final controller = DemoRdpSessionController(
        request: const ConnectRequest(
          profile: profile,
          initialCredentials: AuthCredentials(username: 'u', password: 'pw'),
          pinnedCertSha256: DemoRdpSessionClient.defaultDemoFingerprint,
        ),
        serverFingerprint: DemoRdpSessionClient.defaultDemoFingerprint,
      );
      controller.start();
      addTearDown(controller.dispose);

      final vp = ViewportController();
      addTearDown(vp.dispose);

      Widget canvas(int epoch) => SessionCanvas(
            controller: controller,
            viewportController: vp,
            inputMode: inputMode,
            swapButtons: swapButtons,
            touchResetEpoch: epoch,
          );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: touchResetEpoch == null
                ? canvas(0)
                : ValueListenableBuilder<int>(
                    valueListenable: touchResetEpoch,
                    builder: (context, epoch, child) => canvas(epoch),
                  ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      return (controller, vp);
    }

    testWidgets(
        'mouse right-click and middle-click release exact pressed button mask (including swapButtons)',
        (WidgetTester tester) async {
      final (controller, _) = await pumpCanvas(tester, swapButtons: false);
      final center = tester.getCenter(find.byKey(AerKeys.sessionCanvas));

      // Right click -> mask 2 down, mask 2 up.
      final rightMouse = await tester.createGesture(
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await rightMouse.down(center);
      await tester.pump();
      await rightMouse.up();
      await tester.pump();
      await rightMouse.removePointer();

      var ptrs =
          controller.recordedInputs.where((e) => e.kind == 'pointer').toList();
      expect(ptrs.length, 2);
      expect(ptrs[0].down, isTrue);
      expect(ptrs[0].buttonMask, RdpPointerButtons.right);
      expect(ptrs[1].down, isFalse);
      expect(ptrs[1].buttonMask, RdpPointerButtons.right);

      // Middle click -> mask 4 down, mask 4 up.
      controller.recordedInputs.clear();
      final midMouse = await tester.createGesture(
        kind: PointerDeviceKind.mouse,
        buttons: kMiddleMouseButton,
      );
      await midMouse.down(center);
      await tester.pump();
      await midMouse.up();
      await tester.pump();
      await midMouse.removePointer();

      ptrs =
          controller.recordedInputs.where((e) => e.kind == 'pointer').toList();
      expect(ptrs.length, 2);
      expect(ptrs[0].down, isTrue);
      expect(ptrs[0].buttonMask, RdpPointerButtons.middle);
      expect(ptrs[1].down, isFalse);
      expect(ptrs[1].buttonMask, RdpPointerButtons.middle);

      // PointerCancelEvent on mouse releases held right button (mask 2).
      controller.recordedInputs.clear();
      final cancelMouse = await tester.createGesture(
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await cancelMouse.down(center);
      await tester.pump();
      await cancelMouse.cancel();
      await tester.pump();
      await cancelMouse.removePointer();

      ptrs =
          controller.recordedInputs.where((e) => e.kind == 'pointer').toList();
      expect(ptrs.last.down, isFalse);
      expect(ptrs.last.buttonMask, RdpPointerButtons.right);

      // With swapButtons: true, primary mouse button sends right(2) down+up, secondary sends left(1) down+up.
      final (swappedCtrl, _) = await pumpCanvas(tester, swapButtons: true);
      final swappedPrimary = await tester.createGesture(
        kind: PointerDeviceKind.mouse,
        buttons: kPrimaryMouseButton,
      );
      await swappedPrimary.down(center);
      await tester.pump();
      await swappedPrimary.up();
      await tester.pump();
      await swappedPrimary.removePointer();

      ptrs =
          swappedCtrl.recordedInputs.where((e) => e.kind == 'pointer').toList();
      expect(ptrs[0].down, isTrue);
      expect(ptrs[0].buttonMask, RdpPointerButtons.right);
      expect(ptrs[1].down, isFalse);
      expect(ptrs[1].buttonMask, RdpPointerButtons.right);

      swappedCtrl.recordedInputs.clear();
      final swappedSecondary = await tester.createGesture(
        kind: PointerDeviceKind.mouse,
        buttons: kSecondaryMouseButton,
      );
      await swappedSecondary.down(center);
      await tester.pump();
      await swappedSecondary.up();
      await tester.pump();
      await swappedSecondary.removePointer();

      ptrs =
          swappedCtrl.recordedInputs.where((e) => e.kind == 'pointer').toList();
      expect(ptrs[0].down, isTrue);
      expect(ptrs[0].buttonMask, RdpPointerButtons.left);
      expect(ptrs[1].down, isFalse);
      expect(ptrs[1].buttonMask, RdpPointerButtons.left);
    });

    testWidgets(
        '2-finger tap sends right-click, 2-finger vertical drag scrolls, and pinch still zooms',
        (WidgetTester tester) async {
      final (controller, vp) = await pumpCanvas(tester);
      final center = tester.getCenter(find.byKey(AerKeys.sessionCanvas));

      // 2-finger tap -> right click (mask=2 down & up).
      final g1 = await tester.startGesture(
        center - const Offset(20, 0),
        kind: PointerDeviceKind.touch,
      );
      final g2 = await tester.startGesture(
        center + const Offset(20, 0),
        kind: PointerDeviceKind.touch,
      );
      await tester.pump();
      await g1.up();
      await g2.up();
      await tester.pump();

      final rightEvents = controller.recordedInputs
          .where((e) => e.kind == 'pointer' && e.buttonMask == RdpPointerButtons.right)
          .toList();
      expect(rightEvents.length, 2);
      expect(rightEvents[0].down, isTrue);
      expect(rightEvents[1].down, isFalse);

      // 2-finger vertical drag -> wheelDeltaV scroll without zooming.
      controller.recordedInputs.clear();
      final s1 = await tester.startGesture(
        center - const Offset(20, 0),
        kind: PointerDeviceKind.touch,
      );
      final s2 = await tester.startGesture(
        center + const Offset(20, 0),
        kind: PointerDeviceKind.touch,
      );
      await s1.moveBy(const Offset(0, -30));
      await s2.moveBy(const Offset(0, -30));
      await tester.pump();
      await s1.up();
      await s2.up();
      await tester.pump();

      expect(vp.zoom, closeTo(1.0, 0.01));
      final scrollEvents = controller.recordedInputs
          .where((e) => e.kind == 'pointer' && e.wheelDeltaV != 0)
          .toList();
      expect(scrollEvents, isNotEmpty);

      // Horizontal pinch spread -> zooms > 1.0 cleanly.
      final p1 = await tester.startGesture(
        center - const Offset(30, 0),
        kind: PointerDeviceKind.touch,
      );
      final p2 = await tester.startGesture(
        center + const Offset(30, 0),
        kind: PointerDeviceKind.touch,
      );
      await p1.moveBy(const Offset(-40, 0));
      await p2.moveBy(const Offset(40, 0));
      await tester.pump();
      await p1.up();
      await p2.up();
      await tester.pump();
      expect(vp.zoom, greaterThan(1.5));

      // Reset zoom back to 1.0, then perform a realistic human 2-finger vertical scroll
      // where the two fingers naturally drift 24px farther apart (> 14px!) while moving up.
      // It MUST lock to scroll and NEVER trigger pinch zoom!
      vp.reset();
      controller.recordedInputs.clear();
      final d1 = await tester.startGesture(
        center - const Offset(25, 0),
        kind: PointerDeviceKind.touch,
      );
      final d2 = await tester.startGesture(
        center + const Offset(25, 0),
        kind: PointerDeviceKind.touch,
      );
      for (int step = 0; step < 4; step++) {
        await d1.moveBy(const Offset(-3, -28));
        await d2.moveBy(const Offset(3, -30));
        await tester.pump();
      }
      await d1.up();
      await d2.up();
      await tester.pump();

      expect(vp.zoom, closeTo(1.0, 0.001));
      final driftScrolls = controller.recordedInputs
          .where((e) => e.kind == 'pointer' && e.wheelDeltaV != 0)
          .toList();
      expect(driftScrolls, isNotEmpty);
    });

    Future<TestGesture> leaveTwoFingerSurvivor(
      WidgetTester tester, {
      required bool pinch,
    }) async {
      final center = tester.getCenter(find.byKey(AerKeys.sessionCanvas));
      final survivor = await tester.startGesture(center - const Offset(30, 0));
      final lifted = await tester.startGesture(center + const Offset(30, 0));
      await survivor.moveBy(pinch ? const Offset(-35, 0) : const Offset(0, -30));
      await lifted.moveBy(pinch ? const Offset(35, 0) : const Offset(0, -30));
      await lifted.up();
      await tester.pump();
      return survivor;
    }

    void expectClicks(
      DemoRdpSessionController controller, {
      int mask = RdpPointerButtons.left,
      List<Offset>? positions,
      int count = 1,
    }) {
      final inputs = controller.recordedInputs;
      expect(inputs, hasLength(count * 2));
      for (var i = 0; i < inputs.length; i++) {
        final input = inputs[i];
        expect(input.kind, 'pointer');
        expect(input.buttonMask, mask);
        expect(input.down, i.isEven);
        expect(input.wheelDeltaV, 0);
        expect(input.wheelDeltaH, 0);
        if (positions != null) {
          final position = positions[i ~/ 2];
          expect((input.x, input.y), (position.dx.round(), position.dy.round()));
        }
      }
    }

    group('retaps after a two-finger gesture', () {
      for (final (mode, pinch, swapButtons) in [
        (InputMode.directTouch, true, false),
        (InputMode.pointer, true, false),
        (InputMode.directTouch, true, true),
        (InputMode.pointer, true, true),
        (InputMode.directTouch, false, false),
        (InputMode.pointer, false, false),
      ]) {
        final gesture = pinch ? 'pinch' : 'scroll';
        testWidgets(
            '$gesture followed by a retap in ${mode.name} (swapButtons=$swapButtons)',
            (WidgetTester tester) async {
          final (controller, vp) = await pumpCanvas(
            tester,
            inputMode: mode,
            swapButtons: swapButtons,
          );
          final survivor = await leaveTwoFingerSurvivor(tester, pinch: pinch);
          final zoom = vp.zoom;
          final pan = vp.panOffset;
          if (pinch) {
            expect(zoom, greaterThan(1.5));
          } else {
            expect(zoom, 1);
            expect(controller.recordedInputs.any((e) => e.wheelDeltaV != 0),
                isTrue);
          }
          controller.recordedInputs.clear();

          final canvas = find.byKey(AerKeys.sessionCanvas);
          final down = tester.getCenter(canvas) + const Offset(52, 20);
          const drift = Offset(4, 2);
          final tap = await tester.startGesture(down);
          await survivor.moveBy(const Offset(9, 0));
          await tap.moveBy(drift);
          expect(controller.recordedInputs, isEmpty);
          expect(vp.zoom, zoom);
          expect(vp.panOffset, pan);

          await tap.up();
          await survivor.up();
          await tester.pump();

          final target = mode == InputMode.pointer
              ? Offset(vp.remoteWidth / 2, vp.remoteHeight / 2)
              : vp.viewportToRemote(down + drift - tester.getTopLeft(canvas))!;
          expectClicks(
            controller,
            mask: swapButtons ? RdpPointerButtons.right : RdpPointerButtons.left,
            positions: [target],
          );
          expect(vp.zoom, zoom);
          expect(vp.panOffset, pan);
        });
      }

      testWidgets('consecutive retaps use the same passive survivor',
          (WidgetTester tester) async {
        final (controller, vp) = await pumpCanvas(tester);
        final survivor = await leaveTwoFingerSurvivor(tester, pinch: true);
        final canvas = find.byKey(AerKeys.sessionCanvas);
        final center = tester.getCenter(canvas);
        controller.recordedInputs.clear();

        const offsets = [Offset(45, 12), Offset(70, -20), Offset(20, 24)];
        for (final offset in offsets) {
          final tap = await tester.startGesture(center + offset);
          await tap.up();
        }
        await survivor.up();
        await tester.pump();
        expectClicks(
          controller,
          count: offsets.length,
          positions: [
            for (final offset in offsets)
              vp.viewportToRemote(center + offset - tester.getTopLeft(canvas))!,
          ],
        );
      });

      testWidgets('survivor can lift before the candidate',
          (WidgetTester tester) async {
        final (controller, _) =
            await pumpCanvas(tester, inputMode: InputMode.pointer);
        final survivor = await leaveTwoFingerSurvivor(tester, pinch: true);
        controller.recordedInputs.clear();
        final center = tester.getCenter(find.byKey(AerKeys.sessionCanvas));
        final tap = await tester.startGesture(center);
        await survivor.up();
        expect(controller.recordedInputs, isEmpty);
        await tap.up();
        expectClicks(controller);

        controller.recordedInputs.clear();
        await tester.tapAt(center);
        expectClicks(controller);
      });

      for (final pinch in [true, false]) {
        final gesture = pinch ? 'pinch' : 'scroll';
        testWidgets('movement resumes $gesture from the retap baseline',
            (WidgetTester tester) async {
          final (controller, vp) = await pumpCanvas(tester);
          final survivor = await leaveTwoFingerSurvivor(tester, pinch: pinch);
          final center = tester.getCenter(find.byKey(AerKeys.sessionCanvas));
          final zoom = vp.zoom;
          controller.recordedInputs.clear();
          final retap = await tester.startGesture(
            center + (pinch ? const Offset(35, 0) : const Offset(30, -30)),
          );
          expect(controller.recordedInputs, isEmpty);
          expect(vp.zoom, zoom);

          if (pinch) {
            // The two fingers start 100 px apart and this move adds 25 px.
            await retap.moveBy(const Offset(25, 0));
            expect(vp.zoom, closeTo(zoom * 1.25, 0.001));
            expect(controller.recordedInputs, isEmpty);
          } else {
            await survivor.moveBy(const Offset(0, -30));
            await retap.moveBy(const Offset(0, -30));
            expect(vp.zoom, zoom);
            expect(
              controller.recordedInputs.map((e) => e.wheelDeltaV),
              [33, 33],
            );
          }

          await retap.up();
          await survivor.up();
          expect(controller.recordedInputs.every((e) => e.buttonMask == 0),
              isTrue);
        });
      }

      testWidgets('expired replacement has no click and can resume scrolling',
          (WidgetTester tester) async {
        final (controller, vp) = await pumpCanvas(tester);
        final survivor = await leaveTwoFingerSurvivor(tester, pinch: false);
        controller.recordedInputs.clear();
        final center = tester.getCenter(find.byKey(AerKeys.sessionCanvas));
        final point = center + const Offset(30, -30);

        final held = await tester.createGesture();
        await held.down(point, timeStamp: const Duration(milliseconds: 100));
        await tester.pump(const Duration(milliseconds: 400));
        await held.up(timeStamp: const Duration(milliseconds: 381));
        expect(controller.recordedInputs, isEmpty);

        final moved = await tester.createGesture();
        await moved.down(point, timeStamp: const Duration(milliseconds: 400));
        await moved.moveBy(const Offset(0, -2),
            timeStamp: const Duration(milliseconds: 700));
        expect(controller.recordedInputs, isEmpty);
        await survivor.moveBy(const Offset(0, -30),
            timeStamp: const Duration(milliseconds: 710));
        await moved.moveBy(const Offset(0, -28),
            timeStamp: const Duration(milliseconds: 720));
        await moved.up(timeStamp: const Duration(milliseconds: 730));
        await survivor.up(timeStamp: const Duration(milliseconds: 740));
        expect(vp.zoom, 1);
        expect(controller.recordedInputs, isNotEmpty);
        expect(controller.recordedInputs.every((e) => e.wheelDeltaV != 0),
            isTrue);
      });

      testWidgets('candidate excursion counts movement back and the up event',
          (WidgetTester tester) async {
        final (controller, _) =
            await pumpCanvas(tester, inputMode: InputMode.pointer);
        final survivor = await leaveTwoFingerSurvivor(tester, pinch: false);
        controller.recordedInputs.clear();
        final center = tester.getCenter(find.byKey(AerKeys.sessionCanvas));
        final moved = await tester.startGesture(center);
        await moved.moveBy(const Offset(0, 9));
        await moved.moveBy(const Offset(0, -9));
        await moved.up();
        expect(controller.recordedInputs, isEmpty);

        const pointer = 101;
        await tester.startGesture(center, pointer: pointer);
        await tester.sendEventToBinding(
          PointerUpEvent(
            pointer: pointer,
            kind: PointerDeviceKind.touch,
            position: center + const Offset(9, 0),
          ),
        );
        await survivor.up();
        expect(controller.recordedInputs, isEmpty);
      });

      testWidgets('a moved pair without zoom or wheel also leaves a survivor',
          (WidgetTester tester) async {
        final (controller, vp) = await pumpCanvas(tester);
        final center = tester.getCenter(find.byKey(AerKeys.sessionCanvas));
        final survivor = await tester.startGesture(center - const Offset(30, 0));
        final second = await tester.startGesture(center + const Offset(30, 0));
        controller.recordedInputs.clear();

        await second.moveBy(const Offset(15, 0));
        await second.up();
        expect(vp.zoom, 1);
        expect(controller.recordedInputs, isEmpty);

        final tap = await tester.startGesture(center);
        await tap.up();
        await survivor.up();
        expectClicks(controller);
      });

      testWidgets('direct touch requires desktop hits at down and up',
          (WidgetTester tester) async {
        final (controller, vp) = await pumpCanvas(tester);
        final survivor = await leaveTwoFingerSurvivor(tester, pinch: false);
        controller.recordedInputs.clear();
        final canvas = find.byKey(AerKeys.sessionCanvas);
        final edge = tester.getTopLeft(canvas) + vp.computeDisplayRect().topCenter;
        const inset = Offset(0, 3);

        final fromMargin = await tester.startGesture(edge - inset);
        await fromMargin.moveTo(edge + inset);
        await fromMargin.up();
        final intoMargin = await tester.startGesture(edge + inset);
        await intoMargin.moveTo(edge - inset);
        await intoMargin.up();
        await survivor.up();
        expect(controller.recordedInputs, isEmpty);
      });

      for (final interruption in ['cancel', 'reset', 'third finger']) {
        testWidgets('$interruption clears a pending retap without a click',
            (WidgetTester tester) async {
          final epoch = ValueNotifier<int>(0);
          addTearDown(epoch.dispose);
          final (controller, vp) = await pumpCanvas(
            tester,
            inputMode: InputMode.pointer,
            touchResetEpoch: epoch,
          );
          final survivor = await leaveTwoFingerSurvivor(tester, pinch: true);
          final zoom = vp.zoom;
          controller.recordedInputs.clear();
          final center = tester.getCenter(find.byKey(AerKeys.sessionCanvas));
          final retap = await tester.startGesture(center);

          switch (interruption) {
            case 'cancel':
              await survivor.cancel();
            case 'reset':
              epoch.value++;
              await tester.pump();
              await survivor.up();
            case 'third finger':
              final third =
                  await tester.startGesture(center + const Offset(20, 20));
              await third.up();
              await survivor.up();
          }
          await retap.up();
          expect(controller.recordedInputs, isEmpty);
          expect(vp.zoom, zoom);

          await tester.tapAt(center);
          expectClicks(controller);
        });
      }

      testWidgets('pruning a stale retap leaves the remaining touches passive',
          (WidgetTester tester) async {
        final (controller, vp) =
            await pumpCanvas(tester, inputMode: InputMode.pointer);
        final survivor = await leaveTwoFingerSurvivor(tester, pinch: true);
        final center = tester.getCenter(find.byKey(AerKeys.sessionCanvas));
        final zoom = vp.zoom;
        controller.recordedInputs.clear();

        final stale = await tester.createGesture();
        await stale.down(center, timeStamp: const Duration(milliseconds: 100));
        await survivor.moveBy(
          const Offset(0, 1),
          timeStamp: const Duration(milliseconds: 1400),
        );
        final fresh = await tester.createGesture();
        await fresh.down(
          center + const Offset(20, 20),
          timeStamp: const Duration(milliseconds: 1650),
        );
        await stale.up(timeStamp: const Duration(milliseconds: 1660));
        await fresh.up(timeStamp: const Duration(milliseconds: 1670));
        await survivor.up(timeStamp: const Duration(milliseconds: 1680));
        expect(controller.recordedInputs, isEmpty);
        expect(vp.zoom, zoom);

        await tester.tapAt(center);
        expectClicks(controller);
      });
    });

    testWidgets('Pointer-mode long-press touch-drag sends button-down move and release',
        (WidgetTester tester) async {
      final (controller, _) = await pumpCanvas(
        tester,
        inputMode: InputMode.pointer,
      );
      final center = tester.getCenter(find.byKey(AerKeys.sessionCanvas));

      final g = await tester.startGesture(center, kind: PointerDeviceKind.touch);
      await tester.pump(const Duration(milliseconds: 400));
      await g.moveBy(const Offset(35, 25));
      await tester.pump();
      await g.up();
      await tester.pump();

      final ptrs =
          controller.recordedInputs.where((e) => e.kind == 'pointer').toList();
      expect(ptrs.any((e) => e.down && e.buttonMask == RdpPointerButtons.left), isTrue);
      expect(ptrs.last.down, isFalse);
      expect(ptrs.last.buttonMask, RdpPointerButtons.left);
    });

    testWidgets(
        'fast narrow staggered 2-finger vertical drag scrolls without latching pinch, and anchored 1-finger pinch still zooms',
        (WidgetTester tester) async {
      final (controller, vp) = await pumpCanvas(tester);
      final center = tester.getCenter(find.byKey(AerKeys.sessionCanvas));

      // Fast staggered 2-finger vertical scroll (40px apart, 60px then 40px vertical step).
      final g1 = await tester.startGesture(
        center - const Offset(20, 0),
        kind: PointerDeviceKind.touch,
      );
      final g2 = await tester.startGesture(
        center + const Offset(20, 0),
        kind: PointerDeviceKind.touch,
      );
      await g1.moveBy(const Offset(0, -60));
      await g2.moveBy(const Offset(0, -60));
      await tester.pump();
      await g1.moveBy(const Offset(0, -40));
      await g2.moveBy(const Offset(0, -40));
      await tester.pump();
      await g1.up();
      await g2.up();
      await tester.pump();

      expect(vp.zoom, closeTo(1.0, 0.01));
      final scrollEvents = controller.recordedInputs
          .where((e) => e.kind == 'pointer' && e.wheelDeltaV != 0)
          .toList();
      expect(scrollEvents, isNotEmpty);

      // Anchored 1-finger pinch (1 finger stationary, 1 finger spreads twice) still zooms > 1.5.
      final a1 = await tester.startGesture(
        center - const Offset(20, 0),
        kind: PointerDeviceKind.touch,
      );
      final a2 = await tester.startGesture(
        center + const Offset(20, 0),
        kind: PointerDeviceKind.touch,
      );
      await a2.moveBy(const Offset(25, 0));
      await tester.pump();
      await a2.moveBy(const Offset(25, 0));
      await tester.pump();
      await a1.up();
      await a2.up();
      await tester.pump();

      expect(vp.zoom, greaterThan(1.5));

      // Reset zoom back to 1.0, then perform a realistic human 2-finger vertical scroll
      // where the two fingers naturally drift 24px farther apart (> 14px!) while moving up.
      // It MUST lock to scroll and NEVER trigger pinch zoom!
      vp.reset();
      controller.recordedInputs.clear();
      final d1 = await tester.startGesture(
        center - const Offset(25, 0),
        kind: PointerDeviceKind.touch,
      );
      final d2 = await tester.startGesture(
        center + const Offset(25, 0),
        kind: PointerDeviceKind.touch,
      );
      for (int step = 0; step < 4; step++) {
        await d1.moveBy(const Offset(-3, -28));
        await d2.moveBy(const Offset(3, -30));
        await tester.pump();
      }
      await d1.up();
      await d2.up();
      await tester.pump();

      expect(vp.zoom, closeTo(1.0, 0.001));
      final driftScrolls = controller.recordedInputs
          .where((e) => e.kind == 'pointer' && e.wheelDeltaV != 0)
          .toList();
      expect(driftScrolls, isNotEmpty);
    });

    testWidgets(
        'touchResetEpoch clears stuck touch state so single-finger input never freezes after IME dismiss',
        (WidgetTester tester) async {
      const profile = ConnectionProfile(
        id: 'p-reset',
        name: 'ResetCanvas',
        host: '127.0.0.1',
        authMode: AuthMode.saved,
      );
      final controller = DemoRdpSessionController(
        request: const ConnectRequest(
          profile: profile,
          initialCredentials: AuthCredentials(username: 'u', password: 'pw'),
          pinnedCertSha256: DemoRdpSessionClient.defaultDemoFingerprint,
        ),
        serverFingerprint: DemoRdpSessionClient.defaultDemoFingerprint,
      );
      controller.start();
      addTearDown(controller.dispose);

      final vp = ViewportController();
      addTearDown(vp.dispose);

      int epoch = 0;
      late StateSetter outerSetState;
      await tester.pumpWidget(
        MaterialApp(
          home: StatefulBuilder(
            builder: (ctx, setState) {
              outerSetState = setState;
              return Scaffold(
                body: SessionCanvas(
                  controller: controller,
                  viewportController: vp,
                  inputMode: InputMode.pointer,
                  swapButtons: false,
                  touchResetEpoch: epoch,
                ),
              );
            },
          ),
        ),
      );
      await tester.pumpAndSettle();

      final center = tester.getCenter(find.byKey(AerKeys.sessionCanvas));
      // Simulate an orphaned touch pointer (e.g. swallowed by Android system IME back gesture).
      final orphan = await tester.startGesture(
        center - const Offset(50, 0),
        kind: PointerDeviceKind.touch,
      );
      await tester.pump();

      // Trigger touchResetEpoch (as SessionPage does when IME closes externally).
      outerSetState(() => epoch++);
      await tester.pump();

      controller.recordedInputs.clear();
      // Subsequent single-finger tap in Pointer mode must still click normally instead of freezing in 2-finger mode.
      await tester.tapAt(center);
      await tester.pump();

      final clicks = controller.recordedInputs
          .where((e) =>
              e.kind == 'pointer' && e.buttonMask == RdpPointerButtons.left)
          .toList();
      expect(clicks.length, 2);
      expect(clicks[0].down, isTrue);
      expect(clicks[1].down, isFalse);

      await orphan.removePointer();
    });
  });
}

class _FramePullRecordingController extends DemoRdpSessionController {
  _FramePullRecordingController()
      : super(
          request: const ConnectRequest(
            profile: ConnectionProfile(
              id: 'texture',
              name: 'Texture test',
              host: '127.0.0.1',
              authMode: AuthMode.saved,
            ),
          ),
          serverFingerprint: DemoRdpSessionClient.defaultDemoFingerprint,
        );

  final List<bool> framePulls = [];

  @override
  Future<FramePatch?> takeFramePatch({bool forceFull = false}) async {
    framePulls.add(forceFull);
    return null;
  }
}
