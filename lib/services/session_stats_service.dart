import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Cumulative native session counters; indices match `rdp_core::stats::stat`.
@immutable
class SessionStatsSample {
  const SessionStatsSample(this.values, this.at);

  static const int bytesReceived = 0;
  static const int pdus = 1;
  static const int pduProcessUsTotal = 2;
  static const int pduProcessUsMax = 3;
  static const int framesPublished = 4;
  static const int framesPresented = 5;
  static const int presentUsTotal = 6;
  static const int presentUsMax = 7;
  static const int framesDropped = 8;
  static const int h264Decodes = 9;
  static const int h264UsTotal = 10;
  static const int h264UsMax = 11;
  static const int egfxVersion = 12;
  static const int egfxFrames = 13;
  static const int updatesAvc420 = 14;
  static const int updatesAvc444 = 15;
  static const int updatesClearCodec = 16;
  static const int updatesPlanar = 17;
  static const int updatesRemoteFx = 18;
  static const int updatesProgressive = 19;
  static const int fastPathBytes = 20;
  static const int egfxDroppedUpdates = 21;
  static const int connectRttUs = 22;
  static const int count = 23;

  final List<int> values;
  final Duration at;

  int operator [](int index) => index < values.length ? values[index] : 0;
}

class SessionStatsService {
  SessionStatsService._();

  static const _channel = OptionalMethodChannel('dev.aer.rdp/stats');

  static bool get isSupported => !kIsWeb && Platform.isAndroid;

  static Future<List<int>?> read() async {
    if (!isSupported) return null;
    try {
      final raw = await _channel.invokeListMethod<Object?>('read');
      if (raw == null || raw.length < SessionStatsSample.count) return null;
      return [for (final value in raw) value is int ? value : 0];
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }
}
