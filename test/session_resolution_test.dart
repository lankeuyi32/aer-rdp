import 'dart:convert';
import 'dart:ui';

import 'package:aer_rdp/models/connection_profile.dart';
import 'package:aer_rdp/models/profile_validator.dart';
import 'package:aer_rdp/ui/session/session_resolution.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  SessionResolution resolve(
    DisplayConfig display, {
    Size size = const Size(1920, 1080),
    int rows = 1,
  }) =>
      sessionResolution(
        display: display,
        physicalSize: size,
        pixelRatio: 2,
        bottomInset: 24,
        dockRows: rows,
      );

  test('auto uses physical pixels minus the resting dock and safe area', () {
    expect(resolve(const DisplayConfig()),
        (width: 1920, height: 972, limited: false));
    expect(resolve(const DisplayConfig(resolutionMultiplier: 2), rows: 2),
        (width: 3840, height: 1860, limited: false));
    expect(
      resolve(
        const DisplayConfig(
          resolutionMultiplier: 3,
          orientationLock: OrientationLock.landscape,
          bandwidthMode: BandwidthMode.lowBandwidth,
        ),
        size: const Size(1080, 1920),
      ),
      (width: 5760, height: 2916, limited: false),
    );
  });

  test('smooth preset targets the previous balanced pixel count', () {
    final factor = smoothMultiplier(resolve(const DisplayConfig()));
    expect(factor, 0.87);
    final result = resolve(DisplayConfig(resolutionMultiplier: factor));
    expect(result.width * result.height, lessThanOrEqualTo(1600 * 900));
    expect(smoothMultiplier((width: 800, height: 600, limited: false)), 1);
    expect(smoothMultiplier((width: 3840, height: 2160, limited: false)), 0.5);
  });

  test('limits preserve aspect ratio and custom mode ignores multiplier', () {
    const display = DisplayConfig(resolutionMultiplier: 3);
    expect(resolve(display, size: const Size(4096, 2156)),
        (width: 8192, height: 4096, limited: true));
    expect(resolve(display.copyWith(mode: DisplayMode.custom)),
        (width: 1280, height: 720, limited: false));
    expect(resolve(display, size: Size.zero),
        (width: 1280, height: 720, limited: false));
    expect(resolve(display, size: const Size(20, 20)),
        (width: 200, height: 200, limited: false));
  });

  test('profile import validates and round-trips resolution multipliers', () {
    const profile = ConnectionProfile(id: 'demo', name: 'Demo', host: 'pc');
    for (final factor in [0.5, 1.75, 3.0]) {
      final config = profile.displayConfig.copyWith(resolutionMultiplier: factor);
      final bundle = ProfileBundleV1(profiles: [profile.copyWith(displayConfig: config)]);
      final result = ProfileValidator.validateBundleJson(bundle.toPrettyJson());
      expect(result.profiles.single.displayConfig, config);
    }
    for (final invalid in [null, '2', 0, 3.1, true]) {
      final payload = jsonEncode({
        'version': 1,
        'profiles': [
          {
            ...profile.toJson(),
            'displayConfig': {
              ...profile.displayConfig.toJson(),
              'resolutionMultiplier': invalid,
            },
          },
        ],
      });
      final result = ProfileValidator.validateBundleJson(payload);
      expect(result.errors.single, contains('resolutionMultiplier'));
    }
  });
}
