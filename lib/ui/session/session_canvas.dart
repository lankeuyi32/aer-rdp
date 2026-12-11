import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show ValueListenable, debugPrint;
import 'package:flutter/gestures.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../models/connection_profile.dart';
import '../../models/session_models.dart';
import '../../services/rdp_session_client.dart';
import '../aer_keys.dart';
import 'viewport_controller.dart';

enum _TwoFingerGestureKind {
  undecided,
  scroll,
  pinch,
}

enum _TouchPhase {
  singleTouch,
  twoFingerGesture,
  awaitingSecondaryTap,
  passiveSurvivor,
  retap,
  interrupted,
}

class _RetapCandidate {
  _RetapCandidate({
    required this.pointer,
    required this.downTime,
    required this.startPositions,
    required this.startZoom,
    required this.hasDesktopHit,
  });

  static const maxDuration = Duration(milliseconds: 280);
  static const candidateSlop = 8.0;
  static const survivorSlop = 10.0;

  final int pointer;
  final Duration downTime;
  final Map<int, Offset> startPositions;
  final double startZoom;
  final bool hasDesktopHit;
  bool withinSlop = true;

  void trackPosition(PointerEvent event) {
    final double slop = event.pointer == pointer ? candidateSlop : survivorSlop;
    final Offset excursion =
        event.localPosition - startPositions[event.pointer]!;
    withinSlop &= excursion.distanceSquared <= slop * slop;
  }
}

class SessionCanvas extends StatefulWidget {
  const SessionCanvas({
    super.key,
    required this.controller,
    required this.viewportController,
    required this.inputMode,
    required this.swapButtons,
    this.textureId,
    this.cursorState,
    this.frameRevision = 0,
    this.frameRevisionListenable,
    this.touchResetEpoch = 0,
    this.bottomObstruction = 0.0,
    this.autoLiftObstruction,
    this.targetFps = 60,
    this.customMaxBandwidthMbps,
    this.onPointerDownFocus,
  });

  final RdpSessionController controller;
  final ViewportController viewportController;
  final InputMode inputMode;
  final bool swapButtons;
  final int? textureId;
  final CursorState? cursorState;
  final int frameRevision;
  final ValueListenable<int>? frameRevisionListenable;
  final int touchResetEpoch;
  final double bottomObstruction;
  final double? autoLiftObstruction;
  final int targetFps;

  /// Retained for existing callers. Frame presentation is paced by [targetFps].
  final int? customMaxBandwidthMbps;
  final VoidCallback? onPointerDownFocus;

  @override
  State<SessionCanvas> createState() => _SessionCanvasState();
}

class _SessionCanvasState extends State<SessionCanvas> {
  final _FrameSurface _frameSurface = _FrameSurface();
  int _frameSourceGeneration = 0;
  bool _inFlightPull = false;
  bool _pendingPull = false;
  bool _pendingForceFull = false;
  int? _vsyncCallbackId;
  Duration? _lastPullVsyncTs;
  Timer? _frameRetryTimer;
  bool _loggedFrameError = false;

  final Map<int, Offset> _activeTouches = <int, Offset>{};
  final Map<int, Duration> _touchUpdatedAt = <int, Duration>{};
  int _pressedTouchButtonMask = 0;
  int _pressedMouseButtonMask = 0;
  double _virtualCursorX = 640;
  double _virtualCursorY = 360;
  bool _virtualCursorInitialized = false;
  late final ValueNotifier<int> _cursorPaintTick;
  bool _pointerModeMoved = false;
  Offset _pointerDownViewportPos = Offset.zero;
  Timer? _pointerLongPressTimer;
  DateTime? _lastPointerTapAt;
  Offset? _lastPointerTapPos;
  _TouchPhase _touchPhase = _TouchPhase.singleTouch;
  int? _survivingTouch;
  _RetapCandidate? _retapCandidate;
  bool _twoFingerCanTap = false;
  bool _twoFingerMoved = false;
  _TwoFingerGestureKind _twoFingerKind = _TwoFingerGestureKind.undecided;
  final Map<int, Offset> _twoFingerStartPositions = <int, Offset>{};
  Offset _twoFingerFocalDown = Offset.zero;
  Offset? _lastTwoFingerFocal;
  double _pinchBaseZoom = 1.0;
  double _pinchStartDistance = 0.0;
  double _twoFingerScrollRemainderV = 0.0;
  double _trackpadBaseZoom = 1.0;
  bool _trackpadPinching = false;
  double _trackpadScrollRemainderV = 0.0;
  double _trackpadScrollRemainderH = 0.0;

  @override
  void initState() {
    super.initState();
    _virtualCursorX = widget.viewportController.remoteWidth / 2.0;
    _virtualCursorY = widget.viewportController.remoteHeight / 2.0;
    _virtualCursorInitialized = true;
    _cursorPaintTick = ValueNotifier<int>(0);
    widget.viewportController.addListener(_onViewportChanged);
    widget.frameRevisionListenable?.addListener(_scheduleFramePull);
    _scheduleFramePull(forceFull: true);
  }

  @override
  void didUpdateWidget(covariant SessionCanvas oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.viewportController != widget.viewportController) {
      oldWidget.viewportController.removeListener(_onViewportChanged);
      widget.viewportController.addListener(_onViewportChanged);
    }
    if (oldWidget.touchResetEpoch != widget.touchResetEpoch) {
      _resetAllActiveTouches();
    }
    if (oldWidget.inputMode != widget.inputMode) {
      _ensureCursorCenteredIfNeeded();
      _bumpCursorPaint();
    }
    final bool revisionListenableChanged =
        oldWidget.frameRevisionListenable != widget.frameRevisionListenable;
    if (revisionListenableChanged) {
      oldWidget.frameRevisionListenable?.removeListener(_scheduleFramePull);
      widget.frameRevisionListenable?.addListener(_scheduleFramePull);
    }
    if (oldWidget.controller != widget.controller ||
        (oldWidget.textureId == null) != (widget.textureId == null)) {
      _frameSourceGeneration++;
      _frameRetryTimer?.cancel();
      _frameRetryTimer = null;
      _lastPullVsyncTs = null;
      _loggedFrameError = false;
      _frameSurface.clear();
      if (widget.textureId != null) {
        final callback = _vsyncCallbackId;
        if (callback != null) {
          SchedulerBinding.instance.cancelFrameCallbackWithId(callback);
          _vsyncCallbackId = null;
        }
        _pendingPull = false;
        _pendingForceFull = false;
      } else {
        _scheduleFramePull(forceFull: true);
      }
    } else if (revisionListenableChanged ||
        oldWidget.frameRevision != widget.frameRevision) {
      _scheduleFramePull();
    }
  }

  void _ensureCursorCenteredIfNeeded() {
    final int rw = widget.viewportController.remoteWidth;
    final int rh = widget.viewportController.remoteHeight;
    if (!_virtualCursorInitialized ||
        _virtualCursorX < 0 ||
        _virtualCursorY < 0 ||
        _virtualCursorX >= rw ||
        _virtualCursorY >= rh) {
      _virtualCursorX = (rw / 2.0).clamp(0.0, (rw - 1).clamp(0, 8191).toDouble());
      _virtualCursorY = (rh / 2.0).clamp(0.0, (rh - 1).clamp(0, 8191).toDouble());
      _virtualCursorInitialized = true;
    }
  }

  void _bumpCursorPaint() {
    _cursorPaintTick.value = (_cursorPaintTick.value + 1) & 0x3fffffff;
  }

  void _resetAllActiveTouches() {
    _activeTouches.clear();
    _touchUpdatedAt.clear();
    _interruptTouches();
    _bumpCursorPaint();
  }

  void _clearTwoFingerGesture() {
    _twoFingerCanTap = false;
    _twoFingerMoved = false;
    _twoFingerKind = _TwoFingerGestureKind.undecided;
    _twoFingerStartPositions.clear();
    _twoFingerFocalDown = Offset.zero;
    _pinchBaseZoom = 1.0;
    _pinchStartDistance = 0.0;
    _twoFingerScrollRemainderV = 0.0;
    _lastTwoFingerFocal = null;
  }

  void _interruptTouches() {
    _pointerLongPressTimer?.cancel();
    _pointerLongPressTimer = null;
    _lastPointerTapAt = null;
    _lastPointerTapPos = null;
    _clearTwoFingerGesture();
    _survivingTouch = null;
    _retapCandidate = null;
    _touchPhase = _activeTouches.isEmpty
        ? _TouchPhase.singleTouch
        : _TouchPhase.interrupted;
    _releaseTouchButton(Offset(_virtualCursorX, _virtualCursorY));
  }

  void _pruneStaleTouches(PointerDownEvent event) {
    if (_activeTouches.isEmpty) return;
    final List<int> staleIds = <int>[];
    _touchUpdatedAt.forEach((int ptr, Duration ts) {
      if (ptr != event.pointer &&
          event.timeStamp - ts > const Duration(milliseconds: 1500)) {
        staleIds.add(ptr);
      }
    });
    if (staleIds.isNotEmpty) {
      for (final int id in staleIds) {
        _activeTouches.remove(id);
        _touchUpdatedAt.remove(id);
      }
      _interruptTouches();
    }
  }

  @override
  void dispose() {
    _pointerLongPressTimer?.cancel();
    _pointerLongPressTimer = null;
    widget.viewportController.removeListener(_onViewportChanged);
    widget.frameRevisionListenable?.removeListener(_scheduleFramePull);
    _frameRetryTimer?.cancel();
    final int? callback = _vsyncCallbackId;
    if (callback != null) {
      SchedulerBinding.instance.cancelFrameCallbackWithId(callback);
    }
    _cursorPaintTick.dispose();
    _frameSurface.dispose();
    super.dispose();
  }

  void _onViewportChanged() {
    if (mounted) {
      if (widget.textureId != null) _ensureCursorCenteredIfNeeded();
      setState(() {});
    }
  }

  void _scheduleFramePull({bool forceFull = false}) {
    if (widget.textureId != null) return;
    _pendingPull = true;
    _pendingForceFull |= forceFull;
    _armVsync();
  }

  void _armVsync() {
    if (!mounted ||
        widget.textureId != null ||
        !_pendingPull ||
        _inFlightPull ||
        _vsyncCallbackId != null ||
        _frameRetryTimer != null) {
      return;
    }
    _vsyncCallbackId = SchedulerBinding.instance.scheduleFrameCallback(
      _onVsyncTick,
    );
  }

  void _onVsyncTick(Duration timeStamp) {
    _vsyncCallbackId = null;
    if (!mounted || widget.textureId != null) return;
    final Duration? prevTs = _lastPullVsyncTs;
    final int fps = widget.targetFps.clamp(15, 120);
    final int minIntervalUs = (1000000 / fps).round();
    if (!_pendingForceFull && prevTs != null) {
      final int elapsedUs = (timeStamp - prevTs).inMicroseconds;
      // Leave room for vsync jitter so a nominal 60 Hz tick can serve 60 FPS.
      if (elapsedUs >= 0 && elapsedUs < (minIntervalUs * 85) ~/ 100) {
        _armVsync();
        return;
      }
    }
    _lastPullVsyncTs = timeStamp;
    final bool forceFull = _pendingForceFull;
    _pendingForceFull = false;
    _pendingPull = false;
    unawaited(_pullFrame(forceFull: forceFull));
  }

  Future<void> _pullFrame({required bool forceFull}) async {
    _inFlightPull = true;
    final int generation = _frameSourceGeneration;
    final controller = widget.controller;
    bool isCurrent() =>
        mounted &&
        widget.textureId == null &&
        generation == _frameSourceGeneration;

    try {
      final previous = _frameSurface.frame;
      final bool requestFull = forceFull || previous == null;
      final patch = await controller.takeFramePatch(forceFull: requestFull);
      if (!isCurrent() || patch == null) return;
      final int byteLength = patch.w * patch.h * 4;
      if (patch.x < 0 ||
          patch.y < 0 ||
          patch.w <= 0 ||
          patch.h <= 0 ||
          patch.x + patch.w > patch.fbWidth ||
          patch.y + patch.h > patch.fbHeight ||
          patch.rgbaBytes.length < byteLength) {
        throw StateError('Invalid framebuffer patch bounds or pixel data');
      }

      final bool coversFrame =
          patch.x == 0 &&
          patch.y == 0 &&
          patch.w == patch.fbWidth &&
          patch.h == patch.fbHeight;
      final _FrameGrid frame;
      final changedTiles = <int>{};
      if (coversFrame) {
        frame = _FrameGrid(
          patch.fbWidth,
          patch.fbHeight,
          Uint8List.sublistView(patch.rgbaBytes, 0, byteLength),
        );
        changedTiles.addAll(Iterable<int>.generate(frame.tileCount));
      } else {
        if (requestFull ||
            patch.isFullFrame ||
            previous.width != patch.fbWidth ||
            previous.height != patch.fbHeight) {
          throw StateError('Framebuffer patch requires a full frame');
        }
        frame = previous;
        frame.applyPatch(patch, changedTiles);
      }

      final images = await Future.wait(
        changedTiles.map(frame.decodeTile),
        cleanUp: (image) => image.dispose(),
      );
      if (!isCurrent()) {
        for (final image in images) {
          image.dispose();
        }
        return;
      }

      _frameSurface.publish(frame, changedTiles, images);
      if (previous?.width != frame.width || previous?.height != frame.height) {
        widget.viewportController.setRemoteSize(frame.width, frame.height);
        if (previous == null ||
            !_virtualCursorInitialized ||
            _virtualCursorX >= frame.width ||
            _virtualCursorY >= frame.height) {
          _virtualCursorX = frame.width / 2.0;
          _virtualCursorY = frame.height / 2.0;
          _virtualCursorInitialized = true;
          _bumpCursorPaint();
        }
      }
      _loggedFrameError = false;
    } catch (error, stackTrace) {
      if (isCurrent()) {
        if (!_loggedFrameError) {
          debugPrint('RDP frame update failed: $error\n$stackTrace');
          _loggedFrameError = true;
        }
        _pendingPull = true;
        _pendingForceFull = true;
        _frameRetryTimer = Timer(const Duration(milliseconds: 250), () {
          _frameRetryTimer = null;
          _armVsync();
        });
      }
    } finally {
      _inFlightPull = false;
      _armVsync();
    }
  }

  int _primaryButtonMask() =>
      widget.swapButtons ? RdpPointerButtons.right : RdpPointerButtons.left;

  int _secondaryButtonMask() =>
      widget.swapButtons ? RdpPointerButtons.left : RdpPointerButtons.right;

  int _mapMouseButtons(int flutterButtons) {
    int mask = RdpPointerButtons.none;
    if ((flutterButtons & kPrimaryMouseButton) != 0) {
      mask |=
          widget.swapButtons ? RdpPointerButtons.right : RdpPointerButtons.left;
    }
    if ((flutterButtons & kSecondaryMouseButton) != 0) {
      mask |=
          widget.swapButtons ? RdpPointerButtons.left : RdpPointerButtons.right;
    }
    if ((flutterButtons & kMiddleMouseButton) != 0) {
      mask |= RdpPointerButtons.middle;
    }
    return mask;
  }

  void _releaseTouchButton(Offset lastRemote) {
    if (_pressedTouchButtonMask == 0) return;
    final mask = _pressedTouchButtonMask;
    _pressedTouchButtonMask = 0;
    _bumpCursorPaint();
    unawaited(
      widget.controller.sendPointerEvent(
        x: lastRemote.dx.round(),
        y: lastRemote.dy.round(),
        buttonMask: mask,
        down: false,
      ),
    );
  }

  void _clickTouchButton(Offset remote, int mask) {
    final int x = remote.dx.round();
    final int y = remote.dy.round();
    unawaited(
      widget.controller.sendPointerEvent(
        x: x,
        y: y,
        buttonMask: mask,
        down: true,
      ),
    );
    unawaited(
      widget.controller.sendPointerEvent(
        x: x,
        y: y,
        buttonMask: mask,
        down: false,
      ),
    );
  }

  void _startTwoFingerGesture(
    Map<int, Offset> startPositions,
    double zoom, {
    required bool canTap,
  }) {
    _clearTwoFingerGesture();
    _touchPhase = _TouchPhase.twoFingerGesture;
    _twoFingerCanTap = canTap;
    _twoFingerStartPositions.addAll(startPositions);
    final pts = startPositions.values.toList(growable: false);
    _pinchStartDistance = (pts[0] - pts[1]).distance.clamp(1.0, 10000.0);
    _pinchBaseZoom = zoom;
    _twoFingerFocalDown = (pts[0] + pts[1]) / 2.0;
    _lastTwoFingerFocal = _twoFingerFocalDown;
  }

  void _handlePointerDown(PointerDownEvent event) {
    widget.onPointerDownFocus?.call();
    if (event.kind == PointerDeviceKind.touch) {
      _pruneStaleTouches(event);
      _activeTouches[event.pointer] = event.localPosition;
      _touchUpdatedAt[event.pointer] = event.timeStamp;
      if (_touchPhase == _TouchPhase.passiveSurvivor &&
          event.pointer != _survivingTouch) {
        final downHit = widget.viewportController.viewportToRemote(
          event.localPosition,
        );
        _retapCandidate = _RetapCandidate(
          pointer: event.pointer,
          downTime: event.timeStamp,
          startPositions: Map<int, Offset>.of(_activeTouches),
          startZoom: widget.viewportController.zoom,
          hasDesktopHit: downHit != null,
        );
        _touchPhase = _TouchPhase.retap;
        return;
      }
      if (_touchPhase != _TouchPhase.singleTouch) {
        _interruptTouches();
        return;
      }
      if (_activeTouches.length == 1) {
        _pointerModeMoved = false;
        _pointerDownViewportPos = event.localPosition;
        if (widget.inputMode == InputMode.directTouch) {
          final remote =
              widget.viewportController.viewportToRemote(event.localPosition);
          if (remote != null) {
            _virtualCursorX = remote.dx;
            _virtualCursorY = remote.dy;
            _virtualCursorInitialized = true;
            widget.viewportController.setFocusRemoteY(remote.dy);
            _pressedTouchButtonMask = _primaryButtonMask();
            unawaited(
              widget.controller.sendPointerEvent(
                x: remote.dx.round(),
                y: remote.dy.round(),
                buttonMask: _pressedTouchButtonMask,
                down: true,
              ),
            );
          }
        } else {
          _ensureCursorCenteredIfNeeded();
          final DateTime now = DateTime.now();
          final bool isDoubleTapDrag = _lastPointerTapAt != null &&
              _lastPointerTapPos != null &&
              now.difference(_lastPointerTapAt!) <=
                  const Duration(milliseconds: 300) &&
              (event.localPosition - _lastPointerTapPos!).distance <= 42.0;
          if (isDoubleTapDrag) {
            _lastPointerTapAt = null;
            _lastPointerTapPos = null;
            _pressedTouchButtonMask = _primaryButtonMask();
            _bumpCursorPaint();
            unawaited(
              widget.controller.sendPointerEvent(
                x: _virtualCursorX.round(),
                y: _virtualCursorY.round(),
                buttonMask: _pressedTouchButtonMask,
                down: true,
              ),
            );
          } else {
            _pointerLongPressTimer?.cancel();
            _pointerLongPressTimer = Timer(
              const Duration(milliseconds: 350),
              () {
                if (!mounted ||
                    _activeTouches.length != 1 ||
                    _pointerModeMoved ||
                    _pressedTouchButtonMask != 0 ||
                    widget.inputMode != InputMode.pointer) {
                  return;
                }
                _pressedTouchButtonMask = _primaryButtonMask();
                _bumpCursorPaint();
                unawaited(HapticFeedback.selectionClick());
                unawaited(
                  widget.controller.sendPointerEvent(
                    x: _virtualCursorX.round(),
                    y: _virtualCursorY.round(),
                    buttonMask: _pressedTouchButtonMask,
                    down: true,
                  ),
                );
              },
            );
          }
        }
      } else if (_activeTouches.length == 2) {
        _pointerLongPressTimer?.cancel();
        _pointerLongPressTimer = null;
        _releaseTouchButton(Offset(_virtualCursorX, _virtualCursorY));
        _lastPointerTapAt = null;
        _lastPointerTapPos = null;
        _startTwoFingerGesture(
          _activeTouches,
          widget.viewportController.zoom,
          canTap: true,
        );
      }
      return;
    }

    final remote =
        widget.viewportController.viewportToRemote(event.localPosition);
    if (remote == null) return;
    _virtualCursorX = remote.dx;
    _virtualCursorY = remote.dy;
    _virtualCursorInitialized = true;
    _bumpCursorPaint();
    final int mapped = _mapMouseButtons(event.buttons);
    final int effectiveMask = mapped == 0 ? _primaryButtonMask() : mapped;
    final int newlyPressed = effectiveMask & ~_pressedMouseButtonMask;
    _pressedMouseButtonMask |= effectiveMask;
    unawaited(
      widget.controller.sendPointerEvent(
        x: remote.dx.round(),
        y: remote.dy.round(),
        buttonMask: newlyPressed != 0 ? newlyPressed : effectiveMask,
        down: true,
      ),
    );
  }

  void _handlePointerMove(PointerMoveEvent event) {
    if (event.kind == PointerDeviceKind.touch) {
      if (!_activeTouches.containsKey(event.pointer)) {
        return;
      }
      _activeTouches[event.pointer] = event.localPosition;
      _touchUpdatedAt[event.pointer] = event.timeStamp;
      if (_touchPhase == _TouchPhase.retap) {
        final candidate = _retapCandidate!;
        candidate.trackPosition(event);
        if (candidate.withinSlop || _activeTouches.length != 2) return;
        _retapCandidate = null;
        _survivingTouch = null;
        _startTwoFingerGesture(
          candidate.startPositions,
          candidate.startZoom,
          canTap: false,
        );
      }
      if (_touchPhase == _TouchPhase.twoFingerGesture) {
        final entries = _activeTouches.entries.toList(growable: false);
        final int id0 = entries[0].key;
        final int id1 = entries[1].key;
        final Offset p0 = entries[0].value;
        final Offset p1 = entries[1].value;
        final double dist = (p0 - p1).distance.clamp(1.0, 10000.0);
        final Offset focal = (p0 + p1) / 2.0;
        final double distDelta = (dist - _pinchStartDistance).abs();
        final double focalDelta = (focal - _twoFingerFocalDown).distance;
        if (distDelta > 10.0 || focalDelta > 10.0) {
          _twoFingerMoved = true;
        }
        if (_twoFingerKind == _TwoFingerGestureKind.undecided) {
          final Offset start0 = _twoFingerStartPositions[id0] ?? p0;
          final Offset start1 = _twoFingerStartPositions[id1] ?? p1;
          final Offset d0 = p0 - start0;
          final Offset d1 = p1 - start1;
          final double len0 = d0.distance;
          final double len1 = d1.distance;
          final double cosAngle = (len0 > 3.0 && len1 > 3.0)
              ? ((d0.dx * d1.dx + d0.dy * d1.dy) / (len0 * len1))
              : 0.0;

          if (len0 > 6.0 &&
              len1 > 6.0 &&
              cosAngle > 0.5 &&
              focalDelta >= 10.0 &&
              focalDelta >= distDelta * 1.1) {
            // Both fingers moving in the same general direction -> lock to scroll/pan!
            _twoFingerKind = _TwoFingerGestureKind.scroll;
          } else if (len0 > 4.0 &&
              len1 > 4.0 &&
              cosAngle <= 0.15 &&
              distDelta > 14.0) {
            // Two fingers spreading or pinching in opposing directions -> lock to pinch!
            _twoFingerKind = _TwoFingerGestureKind.pinch;
          } else if ((len0 < 6.0 || len1 < 6.0) &&
              distDelta > 18.0 &&
              distDelta > focalDelta * 1.6) {
            // One finger anchored while second finger spreads/pinches -> lock to pinch!
            _twoFingerKind = _TwoFingerGestureKind.pinch;
          } else if (focalDelta > 20.0 && focalDelta > distDelta * 1.35) {
            _twoFingerKind = _TwoFingerGestureKind.scroll;
          }
        }
        if (_twoFingerKind == _TwoFingerGestureKind.pinch) {
          widget.viewportController.setZoom(
            _pinchBaseZoom * (dist / _pinchStartDistance),
            focalPoint: focal,
          );
          if (_lastTwoFingerFocal != null) {
            widget.viewportController.panBy(focal - _lastTwoFingerFocal!);
          }
        } else if ((_twoFingerKind == _TwoFingerGestureKind.scroll ||
                _twoFingerMoved) &&
            _lastTwoFingerFocal != null) {
          final Offset step = focal - _lastTwoFingerFocal!;
          if (step.dy.abs() >= step.dx.abs() * 0.7) {
            _twoFingerScrollRemainderV += -step.dy * 2.2;
            final int wheelV =
                _twoFingerScrollRemainderV.truncate().clamp(-256, 255);
            if (wheelV != 0) {
              _twoFingerScrollRemainderV -= wheelV;
              final Offset targetCursor = widget.inputMode == InputMode.pointer
                  ? Offset(_virtualCursorX, _virtualCursorY)
                  : (widget.viewportController.viewportToRemote(focal) ??
                      Offset(_virtualCursorX, _virtualCursorY));
              unawaited(
                widget.controller.sendPointerEvent(
                  x: targetCursor.dx.round(),
                  y: targetCursor.dy.round(),
                  buttonMask: RdpPointerButtons.none,
                  down: false,
                  wheelDeltaV: wheelV,
                ),
              );
            }
          } else {
            widget.viewportController.panBy(step);
          }
        }
        _lastTwoFingerFocal = focal;
        return;
      }

      if (_touchPhase != _TouchPhase.singleTouch) {
        return;
      }

      if (widget.inputMode == InputMode.directTouch) {
        final remote =
            widget.viewportController.viewportToRemote(event.localPosition);
        if (remote != null) {
          _virtualCursorX = remote.dx;
          _virtualCursorY = remote.dy;
          _virtualCursorInitialized = true;
          widget.viewportController.setFocusRemoteY(remote.dy);
          unawaited(
            widget.controller.sendPointerEvent(
              x: remote.dx.round(),
              y: remote.dy.round(),
              buttonMask: _pressedTouchButtonMask,
              down: _pressedTouchButtonMask != 0,
            ),
          );
        }
      } else {
        if ((event.localPosition - _pointerDownViewportPos).distance > 4.0 ||
            event.localDelta.distance > 0.5) {
          _pointerModeMoved = true;
          if (_pressedTouchButtonMask == 0) {
            _pointerLongPressTimer?.cancel();
            _pointerLongPressTimer = null;
          }
        }
        final int rw = widget.viewportController.remoteWidth;
        final int rh = widget.viewportController.remoteHeight;
        final int maxW = (rw - 1).clamp(0, 8191);
        final int maxH = (rh - 1).clamp(0, 8191);

        // Convert logical touch delta into remote desktop pixel movement with smooth acceleration.
        final Rect rect = widget.viewportController.computeDisplayRect();
        final double baseScaleX =
            (rect.width > 1.0 && rw > 0) ? (rw / rect.width) : 1.0;
        final double baseScaleY =
            (rect.height > 1.0 && rh > 0) ? (rh / rect.height) : 1.0;
        final double speed = event.localDelta.distance;
        final double accel = (1.15 + speed * 0.05).clamp(1.15, 2.25);

        _virtualCursorX =
            (_virtualCursorX + event.localDelta.dx * baseScaleX * accel)
                .clamp(0.0, maxW.toDouble());
        _virtualCursorY =
            (_virtualCursorY + event.localDelta.dy * baseScaleY * accel)
                .clamp(0.0, maxH.toDouble());
        _virtualCursorInitialized = true;
        widget.viewportController.setFocusRemoteY(_virtualCursorY);

        // Auto-pan zoomed or keyboard-lifted viewport when virtual cursor nears visible edges.
        if ((widget.viewportController.zoom > 1.01 ||
                widget.viewportController.bottomObstruction > 0.0) &&
            !rect.isEmpty) {
          final Size vpSize = widget.viewportController.viewportSize;
          final double cx = rect.left + (_virtualCursorX / rw) * rect.width;
          final double cy = rect.top + (_virtualCursorY / rh) * rect.height;
          const double edgeMargin = 28.0;
          final double visibleBottom = (vpSize.height -
                  widget.viewportController.bottomObstruction)
              .clamp(edgeMargin * 2.0, vpSize.height);
          double panDx = 0.0;
          double panDy = 0.0;
          if (cx < edgeMargin) {
            panDx = edgeMargin - cx;
          } else if (cx > vpSize.width - edgeMargin) {
            panDx = (vpSize.width - edgeMargin) - cx;
          }
          if (cy < edgeMargin) {
            panDy = edgeMargin - cy;
          } else if (cy > visibleBottom - edgeMargin) {
            panDy = (visibleBottom - edgeMargin) - cy;
          }
          if (panDx != 0.0 || panDy != 0.0) {
            widget.viewportController.panBy(Offset(panDx, panDy));
          }
        }

        _bumpCursorPaint();
        unawaited(
          widget.controller.sendPointerEvent(
            x: _virtualCursorX.round(),
            y: _virtualCursorY.round(),
            buttonMask: _pressedTouchButtonMask,
            down: _pressedTouchButtonMask != 0,
          ),
        );
      }
      return;
    }

    final remote =
        widget.viewportController.viewportToRemote(event.localPosition);
    if (remote == null) return;
    _virtualCursorX = remote.dx;
    _virtualCursorY = remote.dy;
    _virtualCursorInitialized = true;
    _bumpCursorPaint();
    final int currentMask = _mapMouseButtons(event.buttons);
    final int released = _pressedMouseButtonMask & ~currentMask;
    final int pressed = currentMask & ~_pressedMouseButtonMask;
    _pressedMouseButtonMask = currentMask;
    if (released != 0) {
      unawaited(
        widget.controller.sendPointerEvent(
          x: remote.dx.round(),
          y: remote.dy.round(),
          buttonMask: released,
          down: false,
        ),
      );
    }
    if (pressed != 0) {
      unawaited(
        widget.controller.sendPointerEvent(
          x: remote.dx.round(),
          y: remote.dy.round(),
          buttonMask: pressed,
          down: true,
        ),
      );
    }
    if (released == 0 && pressed == 0) {
      unawaited(
        widget.controller.sendPointerEvent(
          x: remote.dx.round(),
          y: remote.dy.round(),
          buttonMask: currentMask,
          down: currentMask != 0,
        ),
      );
    }
  }

  void _handlePointerUp(PointerUpEvent event) {
    if (event.kind == PointerDeviceKind.touch) {
      if (_activeTouches.remove(event.pointer) == null) return;
      _touchUpdatedAt.remove(event.pointer);
      _pointerLongPressTimer?.cancel();
      _pointerLongPressTimer = null;
      switch (_touchPhase) {
        case _TouchPhase.twoFingerGesture:
          if (_twoFingerCanTap &&
              !_twoFingerMoved &&
              _twoFingerKind == _TwoFingerGestureKind.undecided) {
            _touchPhase = _TouchPhase.awaitingSecondaryTap;
          } else {
            _clearTwoFingerGesture();
            _enterPassiveSurvivor(event.timeStamp);
          }
          return;
        case _TouchPhase.awaitingSecondaryTap:
          final Offset cursor = Offset(_virtualCursorX, _virtualCursorY);
          final Offset remote = widget.inputMode == InputMode.pointer
              ? cursor
              : widget.viewportController
                      .viewportToRemote(_twoFingerFocalDown) ??
                  cursor;
          _clearTwoFingerGesture();
          _touchPhase = _TouchPhase.singleTouch;
          _clickTouchButton(remote, _secondaryButtonMask());
          return;
        case _TouchPhase.retap:
          _handleRetapUp(event);
          return;
        case _TouchPhase.passiveSurvivor:
          _survivingTouch = null;
          _touchPhase = _TouchPhase.singleTouch;
          return;
        case _TouchPhase.interrupted:
          if (_activeTouches.isEmpty) _touchPhase = _TouchPhase.singleTouch;
          return;
        case _TouchPhase.singleTouch:
          break;
      }
      if (widget.inputMode == InputMode.directTouch) {
        final remote =
            widget.viewportController.viewportToRemote(event.localPosition) ??
                Offset(_virtualCursorX, _virtualCursorY);
        _releaseTouchButton(remote);
      } else if (_pressedTouchButtonMask != 0) {
        _releaseTouchButton(Offset(_virtualCursorX, _virtualCursorY));
      } else if (!_pointerModeMoved && _activeTouches.isEmpty) {
        _lastPointerTapAt = DateTime.now();
        _lastPointerTapPos = event.localPosition;
        _clickTouchButton(
          Offset(_virtualCursorX, _virtualCursorY),
          _primaryButtonMask(),
        );
      }
      return;
    }

    final remote =
        widget.viewportController.viewportToRemote(event.localPosition) ??
            Offset(_virtualCursorX, _virtualCursorY);
    final int currentMask = _mapMouseButtons(event.buttons);
    final int released = _pressedMouseButtonMask & ~currentMask;
    _pressedMouseButtonMask = currentMask;
    final int releaseMask = released != 0 ? released : _primaryButtonMask();
    unawaited(
      widget.controller.sendPointerEvent(
        x: remote.dx.round(),
        y: remote.dy.round(),
        buttonMask: releaseMask,
        down: false,
      ),
    );
  }

  void _enterPassiveSurvivor(Duration timeStamp) {
    final int survivor = _activeTouches.keys.single;
    _survivingTouch = survivor;
    _touchUpdatedAt[survivor] = timeStamp;
    _touchPhase = _TouchPhase.passiveSurvivor;
  }

  void _handleRetapUp(PointerUpEvent event) {
    final candidate = _retapCandidate!;
    candidate.trackPosition(event);
    if (event.pointer != candidate.pointer) {
      _survivingTouch = null;
      return;
    }

    _retapCandidate = null;
    if (_survivingTouch == null) {
      _touchPhase = _TouchPhase.singleTouch;
    } else {
      _enterPassiveSurvivor(event.timeStamp);
    }
    if (!candidate.withinSlop ||
        event.timeStamp - candidate.downTime > _RetapCandidate.maxDuration) {
      return;
    }

    if (widget.inputMode == InputMode.pointer) {
      _clickTouchButton(
        Offset(_virtualCursorX, _virtualCursorY),
        _primaryButtonMask(),
      );
      return;
    }

    final Offset? remote =
        widget.viewportController.viewportToRemote(event.localPosition);
    if (!candidate.hasDesktopHit || remote == null) return;
    _virtualCursorX = remote.dx;
    _virtualCursorY = remote.dy;
    _virtualCursorInitialized = true;
    widget.viewportController.setFocusRemoteY(remote.dy);
    _bumpCursorPaint();
    _clickTouchButton(remote, _primaryButtonMask());
  }

  void _handlePointerCancel(PointerCancelEvent event) {
    if (event.kind == PointerDeviceKind.touch) {
      if (_activeTouches.remove(event.pointer) != null) {
        _touchUpdatedAt.remove(event.pointer);
        _interruptTouches();
      }
      return;
    }
    if (_pressedMouseButtonMask != 0) {
      final int mouseMask = _pressedMouseButtonMask;
      _pressedMouseButtonMask = 0;
      final remote =
          widget.viewportController.viewportToRemote(event.localPosition) ??
              Offset(_virtualCursorX, _virtualCursorY);
      unawaited(
        widget.controller.sendPointerEvent(
          x: remote.dx.round(),
          y: remote.dy.round(),
          buttonMask: mouseMask,
          down: false,
        ),
      );
    }
  }

  void _handlePointerHover(PointerHoverEvent event) {
    final remote =
        widget.viewportController.viewportToRemote(event.localPosition);
    if (remote == null) return;
    _virtualCursorX = remote.dx;
    _virtualCursorY = remote.dy;
    _virtualCursorInitialized = true;
    _bumpCursorPaint();
    unawaited(
      widget.controller.sendPointerEvent(
        x: remote.dx.round(),
        y: remote.dy.round(),
        buttonMask: RdpPointerButtons.none,
        down: false,
      ),
    );
  }

  void _handlePointerSignal(PointerSignalEvent event) {
    if (event is PointerScrollEvent) {
      final remote =
          widget.viewportController.viewportToRemote(event.localPosition) ??
              Offset(_virtualCursorX, _virtualCursorY);
      final int wheelV = (-event.scrollDelta.dy).round().clamp(-256, 255);
      final int wheelH = event.scrollDelta.dx.round().clamp(-256, 255);
      if (wheelV != 0 || wheelH != 0) {
        unawaited(
          widget.controller.sendPointerEvent(
            x: remote.dx.round(),
            y: remote.dy.round(),
            buttonMask: RdpPointerButtons.none,
            down: false,
            wheelDeltaV: wheelV,
            wheelDeltaH: wheelH,
          ),
        );
      }
    }
  }

  void _handlePanZoomStart(PointerPanZoomStartEvent event) {
    _trackpadBaseZoom = widget.viewportController.zoom;
    _trackpadPinching = false;
    _trackpadScrollRemainderV = 0.0;
    _trackpadScrollRemainderH = 0.0;
  }

  void _handlePanZoomUpdate(PointerPanZoomUpdateEvent event) {
    if ((event.scale - 1.0).abs() > 0.02) {
      _trackpadPinching = true;
    }
    if (_trackpadPinching) {
      widget.viewportController.setZoom(
        _trackpadBaseZoom * event.scale,
        focalPoint: event.localPosition,
      );
      return;
    }
    final remote =
        widget.viewportController.viewportToRemote(event.localPosition) ??
            Offset(_virtualCursorX, _virtualCursorY);
    _trackpadScrollRemainderV += -event.localPanDelta.dy;
    _trackpadScrollRemainderH += event.localPanDelta.dx;
    final int wheelV = _trackpadScrollRemainderV.truncate().clamp(-256, 255);
    final int wheelH = _trackpadScrollRemainderH.truncate().clamp(-256, 255);
    if (wheelV != 0 || wheelH != 0) {
      _trackpadScrollRemainderV -= wheelV;
      _trackpadScrollRemainderH -= wheelH;
      unawaited(
        widget.controller.sendPointerEvent(
          x: remote.dx.round(),
          y: remote.dy.round(),
          buttonMask: RdpPointerButtons.none,
          down: false,
          wheelDeltaV: wheelV,
          wheelDeltaH: wheelH,
        ),
      );
    }
  }

  void _handlePanZoomEnd(PointerPanZoomEndEvent event) {
    _trackpadPinching = false;
    _trackpadScrollRemainderV = 0.0;
    _trackpadScrollRemainderH = 0.0;
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final size = constraints.biggest;
        final double clampedBottom = ViewportController.clampObstruction(
          widget.bottomObstruction,
          size.height,
        );
        final double clampedAutoLift = ViewportController.clampObstruction(
          widget.autoLiftObstruction ?? widget.bottomObstruction,
          size.height,
        );
        if (widget.viewportController.viewportSize != size ||
            (widget.viewportController.bottomObstruction - clampedBottom)
                    .abs() >=
                0.25 ||
            (widget.viewportController.autoLiftObstruction - clampedAutoLift)
                    .abs() >=
                0.25) {
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted) return;
            widget.viewportController.updateLayoutMetrics(
              viewportSize: size,
              bottomObstruction: widget.bottomObstruction,
              autoLiftObstruction: widget.autoLiftObstruction,
            );
          });
        }

        final displayRect = widget.viewportController.computeDisplayRect(size);

        return MouseRegion(
          cursor: SystemMouseCursors.basic,
          child: Listener(
            key: AerKeys.sessionCanvas,
            behavior: HitTestBehavior.opaque,
            onPointerDown: _handlePointerDown,
            onPointerMove: _handlePointerMove,
            onPointerUp: _handlePointerUp,
            onPointerCancel: _handlePointerCancel,
            onPointerHover: _handlePointerHover,
            onPointerSignal: _handlePointerSignal,
            onPointerPanZoomStart: _handlePanZoomStart,
            onPointerPanZoomUpdate: _handlePanZoomUpdate,
            onPointerPanZoomEnd: _handlePanZoomEnd,
            child: SizedBox.expand(
              child: ValueListenableBuilder<int>(
                valueListenable: _cursorPaintTick,
                builder: (context, tick, _) {
                  final textureId = widget.textureId;
                  final painter = _SessionPainter(
                    frameSurface: textureId == null ? _frameSurface : null,
                    displayRect: displayRect,
                    showVirtualCursor: widget.inputMode == InputMode.pointer,
                    virtualCursorX: _virtualCursorX,
                    virtualCursorY: _virtualCursorY,
                    cursorDragging: _pressedTouchButtonMask != 0,
                    remoteWidth: widget.viewportController.remoteWidth,
                    remoteHeight: widget.viewportController.remoteHeight,
                    paintTick: tick,
                  );
                  if (textureId == null) return CustomPaint(painter: painter);

                  return CustomPaint(
                    foregroundPainter: painter,
                    child: ColoredBox(
                      color: const Color(0xFF000000),
                      child: Stack(
                        children: [
                          if (!displayRect.isEmpty)
                            Positioned.fromRect(
                              rect: displayRect,
                              child: Texture(
                                textureId: textureId,
                                filterQuality: ui.FilterQuality.low,
                              ),
                            ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
          ),
        );
      },
    );
  }
}

class _FrameGrid {
  _FrameGrid(this.width, this.height, this._rgba)
    : _columns = (width + _tileSide - 1) ~/ _tileSide {
    final int rows = (height + _tileSide - 1) ~/ _tileSide;
    _images = List<ui.Image?>.filled(_columns * rows, null);
  }

  static const int _tileSide = 256;
  static const int _gutter = 1;
  final int width;
  final int height;
  final Uint8List _rgba;
  final int _columns;
  late final List<ui.Image?> _images;

  int get tileCount => _images.length;

  Rect _tileBounds(int index) {
    final int x = (index % _columns) * _tileSide;
    final int y = (index ~/ _columns) * _tileSide;
    return Rect.fromLTRB(
      x.toDouble(),
      y.toDouble(),
      math.min(x + _tileSide, width).toDouble(),
      math.min(y + _tileSide, height).toDouble(),
    );
  }

  Rect _sampleBounds(Rect bounds) => bounds
      .inflate(_gutter.toDouble())
      .intersect(Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()));

  void applyPatch(FramePatch patch, Set<int> changedTiles) {
    final int rowBytes = patch.w * 4;
    for (int row = 0; row < patch.h; row++) {
      final int offset = ((patch.y + row) * width + patch.x) * 4;
      _rgba.setRange(
        offset,
        offset + rowBytes,
        patch.rgbaBytes,
        row * rowBytes,
      );
    }

    // Update tiles that sample the changed pixels through their gutters, too.
    final int left = math.max(0, patch.x - _gutter) ~/ _tileSide;
    final int top = math.max(0, patch.y - _gutter) ~/ _tileSide;
    final int right =
        math.min(width - 1, patch.x + patch.w - 1 + _gutter) ~/ _tileSide;
    final int bottom =
        math.min(height - 1, patch.y + patch.h - 1 + _gutter) ~/ _tileSide;
    for (int y = top; y <= bottom; y++) {
      for (int x = left; x <= right; x++) {
        changedTiles.add(y * _columns + x);
      }
    }
  }

  Future<ui.Image> decodeTile(int index) async {
    final Rect sample = _sampleBounds(_tileBounds(index));
    final int tileWidth = sample.width.toInt();
    final int tileHeight = sample.height.toInt();
    final int rowBytes = tileWidth * 4;
    final int start = (sample.top.toInt() * width + sample.left.toInt()) * 4;
    final pixels = Uint8List(rowBytes * tileHeight);
    for (int row = 0; row < tileHeight; row++) {
      final int dst = row * rowBytes;
      pixels.setRange(dst, dst + rowBytes, _rgba, start + row * width * 4);
    }
    final buffer = await ui.ImmutableBuffer.fromUint8List(pixels);
    try {
      final descriptor = ui.ImageDescriptor.raw(
        buffer,
        width: tileWidth,
        height: tileHeight,
        pixelFormat: ui.PixelFormat.rgba8888,
      );
      try {
        final codec = await descriptor.instantiateCodec();
        try {
          return (await codec.getNextFrame()).image;
        } finally {
          codec.dispose();
        }
      } finally {
        descriptor.dispose();
      }
    } finally {
      buffer.dispose();
    }
  }

  void paint(Canvas canvas, Rect displayRect) {
    final paint = Paint()
      ..filterQuality = FilterQuality.low
      ..isAntiAlias = false;
    canvas.save();
    canvas.translate(displayRect.left, displayRect.top);
    canvas.scale(displayRect.width / width, displayRect.height / height);
    for (int i = 0; i < tileCount; i++) {
      final image = _images[i];
      if (image == null) continue;
      final bounds = _tileBounds(i);
      canvas.save();
      // Use the same transform and hard clip for shared edges. The extra sample
      // pixels let bilinear filtering see the neighboring tile at those edges.
      canvas.clipRect(bounds, doAntiAlias: false);
      canvas.drawImage(image, _sampleBounds(bounds).topLeft, paint);
      canvas.restore();
    }
    canvas.restore();
  }

  void dispose() {
    for (final image in _images) {
      image?.dispose();
    }
  }
}

class _FrameSurface extends ChangeNotifier {
  _FrameGrid? frame;

  void publish(_FrameGrid next, Set<int> changedTiles, List<ui.Image> images) {
    int imageIndex = 0;
    for (final tileIndex in changedTiles) {
      next._images[tileIndex]?.dispose();
      next._images[tileIndex] = images[imageIndex++];
    }
    final previous = frame;
    frame = next;
    if (!identical(previous, next)) previous?.dispose();
    notifyListeners();
  }

  void clear() {
    frame?.dispose();
    frame = null;
    notifyListeners();
  }

  @override
  void dispose() {
    frame?.dispose();
    super.dispose();
  }
}

class _SessionPainter extends CustomPainter {
  _SessionPainter({
    required this.frameSurface,
    required this.displayRect,
    required this.showVirtualCursor,
    required this.virtualCursorX,
    required this.virtualCursorY,
    required this.cursorDragging,
    required this.remoteWidth,
    required this.remoteHeight,
    required this.paintTick,
  }) : super(repaint: frameSurface);

  final _FrameSurface? frameSurface;
  final Rect displayRect;
  final bool showVirtualCursor;
  final double virtualCursorX;
  final double virtualCursorY;
  final bool cursorDragging;
  final int remoteWidth;
  final int remoteHeight;
  final int paintTick;

  @override
  void paint(Canvas canvas, Size size) {
    final surface = frameSurface;
    if (surface != null) {
      canvas.drawRect(
        Offset.zero & size,
        Paint()..color = const Color(0xFF000000),
      );
      if (!displayRect.isEmpty) {
        surface.frame?.paint(canvas, displayRect);
      }
    }

    // Draw compact, crisp Windows-style mouse pointer arrow in Pointer/Trackpad mode.
    if (showVirtualCursor &&
        !displayRect.isEmpty &&
        remoteWidth > 0 &&
        remoteHeight > 0) {
      final double normX =
          (virtualCursorX / (remoteWidth <= 1 ? 1 : (remoteWidth - 1)))
              .clamp(0.0, 1.0);
      final double normY =
          (virtualCursorY / (remoteHeight <= 1 ? 1 : (remoteHeight - 1)))
              .clamp(0.0, 1.0);
      final double cx = displayRect.left + normX * displayRect.width;
      final double cy = displayRect.top + normY * displayRect.height;

      if (cursorDragging) {
        canvas.drawCircle(
          Offset(cx, cy),
          8.0,
          Paint()
            ..color = const Color(0x552196F3)
            ..style = PaintingStyle.fill,
        );
      }

      final Path arrow = Path()
        ..moveTo(cx, cy)
        ..lineTo(cx, cy + 10.8)
        ..lineTo(cx + 2.7, cy + 8.3)
        ..lineTo(cx + 4.5, cy + 12.2)
        ..lineTo(cx + 6.1, cy + 11.4)
        ..lineTo(cx + 4.3, cy + 7.5)
        ..lineTo(cx + 7.6, cy + 7.5)
        ..close();

      canvas.drawShadow(arrow, const Color(0x99000000), 2.0, false);
      canvas.drawPath(
        arrow,
        Paint()
          ..color = Colors.white
          ..style = PaintingStyle.fill,
      );
      canvas.drawPath(
        arrow,
        Paint()
          ..color = const Color(0xEE111111)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.0
          ..strokeJoin = StrokeJoin.round,
      );
    }
  }

  @override
  bool shouldRepaint(covariant _SessionPainter oldDelegate) {
    return oldDelegate.frameSurface != frameSurface ||
        oldDelegate.displayRect != displayRect ||
        oldDelegate.showVirtualCursor != showVirtualCursor ||
        oldDelegate.virtualCursorX != virtualCursorX ||
        oldDelegate.virtualCursorY != virtualCursorY ||
        oldDelegate.cursorDragging != cursorDragging ||
        oldDelegate.remoteWidth != remoteWidth ||
        oldDelegate.remoteHeight != remoteHeight ||
        oldDelegate.paintTick != paintTick;
  }
}
