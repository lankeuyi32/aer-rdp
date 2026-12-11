import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';

class ViewportController extends ChangeNotifier {
  ViewportController({
    int remoteWidth = 1280,
    int remoteHeight = 720,
    bool initialStretch = false,
  })  : _remoteWidth = remoteWidth,
        _remoteHeight = remoteHeight,
        _stretchToFill = initialStretch;

  static const double minZoom = 1.0;
  static const double maxZoom = 4.0;
  static const double maxObstructionFraction = 0.78;
  static const double keyboardClearanceMargin = 48.0;
  static const double topKeepVisibleMargin = 72.0;

  static double clampObstruction(double pixels, double viewportHeight) {
    final double maxAllowable =
        viewportHeight > 0 ? viewportHeight * maxObstructionFraction : 10000.0;
    return pixels.clamp(0.0, maxAllowable).toDouble();
  }

  int _remoteWidth;
  int _remoteHeight;
  Size _viewportSize = Size.zero;
  double _bottomObstruction = 0.0;
  double _autoLiftObstruction = 0.0;
  double _zoom = 1.0;
  Offset _panOffset = Offset.zero;
  bool _stretchToFill;
  double _focusNormY = 1.0;
  bool _hasUserFocusTarget = false;

  int get remoteWidth => _remoteWidth;
  int get remoteHeight => _remoteHeight;
  Size get viewportSize => _viewportSize;
  double get bottomObstruction => _bottomObstruction;
  double get autoLiftObstruction => _autoLiftObstruction;
  double get zoom => _zoom;
  Offset get panOffset => _panOffset;
  bool get stretchToFill => _stretchToFill;

  void setFocusRemoteY(double remoteY, {bool userInitiated = true}) {
    final double denom = _remoteHeight <= 1 ? 1.0 : (_remoteHeight - 1).toDouble();
    _focusNormY = (remoteY / denom).clamp(0.0, 1.0);
    if (userInitiated) {
      _hasUserFocusTarget = true;
    }
  }

  void toggleStretchToFill() {
    _stretchToFill = !_stretchToFill;
    _clampPan();
    notifyListeners();
  }

  void setRemoteSize(int width, int height) {
    final w = math.max(1, width);
    final h = math.max(1, height);
    if (_remoteWidth == w && _remoteHeight == h) return;
    _remoteWidth = w;
    _remoteHeight = h;
    _clampPan();
    notifyListeners();
  }

  void setViewportSize(Size size) {
    if (_viewportSize == size) return;
    _viewportSize = size;
    _clampPan();
    notifyListeners();
  }

  void setBottomObstruction(double pixels, {double? autoLiftObstruction}) {
    updateLayoutMetrics(
      viewportSize: _viewportSize,
      bottomObstruction: pixels,
      autoLiftObstruction: autoLiftObstruction,
    );
  }

  void updateLayoutMetrics({
    required Size viewportSize,
    required double bottomObstruction,
    double? autoLiftObstruction,
  }) {
    final double clampedObs =
        clampObstruction(bottomObstruction, viewportSize.height);
    final double clampedAutoLift = clampObstruction(
      autoLiftObstruction ?? bottomObstruction,
      viewportSize.height,
    );
    final bool sizeChanged = _viewportSize != viewportSize;
    final double obsDelta = clampedObs - _bottomObstruction;
    final double autoLiftDelta = clampedAutoLift - _autoLiftObstruction;
    if (!sizeChanged && obsDelta.abs() < 0.25 && autoLiftDelta.abs() < 0.25) {
      return;
    }

    final double prevAutoLift = _autoLiftObstruction;
    _viewportSize = viewportSize;
    _bottomObstruction = clampedObs;
    _autoLiftObstruction = clampedAutoLift;

    if (!_viewportSize.isEmpty &&
        clampedAutoLift > prevAutoLift &&
        _hasUserFocusTarget) {
      // Soft keyboard is opening/growing: apply on-demand local avoidance only
      // when the known focus/cursor target is covered by (or within
      // keyboardClearanceMargin of) the keyboard, never pushing the cursor
      // above topKeepVisibleMargin.
      final Rect base = computeFittedBaseRect();
      final double scaledH = base.height * _zoom;
      final double currentTop = base.center.dy - scaledH / 2.0 + _panOffset.dy;
      final double cursorScreenY = currentTop + _focusNormY * scaledH;
      final double safeBottom =
          _viewportSize.height - clampedAutoLift - keyboardClearanceMargin;
      if (cursorScreenY > safeBottom) {
        final double neededShift = cursorScreenY - safeBottom;
        final double maxShift =
            math.max(0.0, cursorScreenY - topKeepVisibleMargin);
        final double shift = math.min(neededShift, maxShift);
        if (shift > 0.0) {
          _panOffset = Offset(_panOffset.dx, _panOffset.dy - shift);
        }
      }
    }

    _clampPan();
    notifyListeners();
  }

  Rect computeFittedBaseRect([Size? explicitViewportSize]) {
    final vp = explicitViewportSize ?? _viewportSize;
    if (vp.width <= 0 || vp.height <= 0) {
      return Rect.zero;
    }
    if (_stretchToFill) {
      return Offset.zero & vp;
    }
    final double remoteAspect = _remoteWidth / _remoteHeight;
    final double vpAspect = vp.width / vp.height;

    // Eliminate sub-pixel/alignment black slivers when aspect ratios match closely (e.g. 4px RDP alignment).
    final double relDiff = (vpAspect - remoteAspect).abs() / remoteAspect;
    if (relDiff <= 0.025) {
      return Offset.zero & vp;
    }

    final double fitW;
    final double fitH;
    if (vpAspect > remoteAspect) {
      fitH = vp.height;
      fitW = fitH * remoteAspect;
    } else {
      fitW = vp.width;
      fitH = fitW / remoteAspect;
    }
    final double left = (vp.width - fitW) / 2.0;
    final double top = (vp.height - fitH) / 2.0;
    return Rect.fromLTWH(left, top, fitW, fitH);
  }

  Rect computeDisplayRect([Size? explicitViewportSize]) {
    final vp = explicitViewportSize ?? _viewportSize;
    final base = computeFittedBaseRect(vp);
    if (base.isEmpty) return Rect.zero;
    final double scaledW = base.width * _zoom;
    final double scaledH = base.height * _zoom;
    final Offset center = base.center + _panOffset;
    return Rect.fromCenter(
      center: center,
      width: scaledW,
      height: scaledH,
    );
  }

  void setZoom(double nextZoom, {Offset? focalPoint}) {
    final double clampedZoom = nextZoom.clamp(minZoom, maxZoom).toDouble();
    if ((clampedZoom - _zoom).abs() < 1e-4) return;
    if (focalPoint != null && !_viewportSize.isEmpty) {
      final Rect before = computeDisplayRect();
      if (!before.isEmpty) {
        final double relX = (focalPoint.dx - before.center.dx) / _zoom;
        final double relY = (focalPoint.dy - before.center.dy) / _zoom;
        final double newCenterX = focalPoint.dx - relX * clampedZoom;
        final double newCenterY = focalPoint.dy - relY * clampedZoom;
        final Rect base = computeFittedBaseRect();
        _panOffset = Offset(
          newCenterX - base.center.dx,
          newCenterY - base.center.dy,
        );
      }
    }
    _zoom = clampedZoom;
    _clampPan();
    notifyListeners();
  }

  void panBy(Offset delta) {
    if (delta == Offset.zero) return;
    _panOffset += delta;
    _clampPan();
    notifyListeners();
  }

  void reset() {
    if (_zoom == minZoom && _panOffset == Offset.zero) return;
    _zoom = minZoom;
    _panOffset = Offset.zero;
    notifyListeners();
  }

  void _clampPan() {
    if (_viewportSize.isEmpty) {
      _panOffset = Offset.zero;
      return;
    }
    final base = computeFittedBaseRect();
    final double scaledW = base.width * _zoom;
    final double scaledH = base.height * _zoom;
    final double maxDx = math.max(0.0, (scaledW - _viewportSize.width) / 2.0);
    final double maxDy = math.max(0.0, (scaledH - _viewportSize.height) / 2.0);
    final double unshiftedBottom = base.center.dy + scaledH / 2.0;
    final double visibleBottom = _viewportSize.height - _bottomObstruction;
    final double minDy = math.min(-maxDy, visibleBottom - unshiftedBottom);
    _panOffset = Offset(
      _panOffset.dx.clamp(-maxDx, maxDx),
      _panOffset.dy.clamp(minDy, maxDy),
    );
  }

  /// Maps a viewport local position to remote framebuffer coordinates `[0, w-1] x [0, h-1]`.
  /// Returns `null` if [localPos] falls in the letterbox margin outside the desktop image.
  Offset? viewportToRemote(Offset localPos, {Size? explicitViewportSize}) {
    final rect = computeDisplayRect(explicitViewportSize);
    if (rect.isEmpty || !rect.contains(localPos)) {
      return null;
    }
    final double normX = ((localPos.dx - rect.left) / rect.width).clamp(0.0, 1.0);
    final double normY = ((localPos.dy - rect.top) / rect.height).clamp(0.0, 1.0);
    final int rx = (normX * (_remoteWidth - 1)).round().clamp(0, _remoteWidth - 1);
    final int ry = (normY * (_remoteHeight - 1)).round().clamp(0, _remoteHeight - 1);
    return Offset(rx.toDouble(), ry.toDouble());
  }
}
