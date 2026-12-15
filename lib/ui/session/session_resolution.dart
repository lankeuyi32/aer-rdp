import 'dart:math' as math;
import 'dart:ui' show FlutterView, Size;

import '../../models/connection_profile.dart';
import 'special_key_bar.dart';

typedef SessionResolution = ({int width, int height, bool limited});

double smoothMultiplier(SessionResolution native) {
  const pixelBudget = 1600 * 900;
  final ratio = math.sqrt(pixelBudget / (native.width * native.height));
  return (ratio * 100).floor().clamp(50, 100) / 100;
}

SessionResolution resolutionForView(
  FlutterView view,
  DisplayConfig display,
  int dockRows,
) =>
    sessionResolution(
      display: display,
      physicalSize: view.physicalSize,
      pixelRatio: view.devicePixelRatio,
      bottomInset: view.viewPadding.bottom,
      dockRows: dockRows,
    );

SessionResolution sessionResolution({
  required DisplayConfig display,
  required Size physicalSize,
  required double pixelRatio,
  required double bottomInset,
  required int dockRows,
}) {
  if (display.mode == DisplayMode.custom) {
    return (width: display.width, height: display.height, limited: false);
  }
  if (physicalSize.isEmpty) {
    return (width: 1280, height: 720, limited: false);
  }
  final rotate = switch (display.orientationLock) {
    OrientationLock.landscape => physicalSize.width < physicalSize.height,
    OrientationLock.portrait => physicalSize.width > physicalSize.height,
    OrientationLock.auto => false,
  };
  final size = rotate ? physicalSize.flipped : physicalSize;
  final dock = SpecialKeyBar.dockHeightForRows(dockRows) * pixelRatio;
  final height = math.max(1.0, size.height - dock - bottomInset);
  final maxFactor = 8192 / math.max(size.width, height);
  final factor = math.min(display.resolutionMultiplier, maxFactor);
  int aligned(double pixels) => (pixels * factor).round().clamp(200, 8192) & ~3;
  return (
    width: aligned(size.width),
    height: aligned(height),
    limited: factor < display.resolutionMultiplier,
  );
}
