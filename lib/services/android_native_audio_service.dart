import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

class AndroidNativeAudioService {
  AndroidNativeAudioService._();

  static const _channel = OptionalMethodChannel('dev.aer.rdp/native_audio');

  static bool get isSupported => !kIsWeb && Platform.isAndroid;

  static Future<bool> start({
    required int sampleRate,
    required int channels,
    required int bitsPerSample,
  }) async {
    final started = await _invoke<bool>('start', {
      'sampleRate': sampleRate,
      'channels': channels,
      'bitsPerSample': bitsPerSample,
    });
    return started ?? false;
  }

  static Future<void> pause() async {
    await _invoke<void>('pause');
  }

  static Future<void> resume() async {
    await _invoke<void>('resume');
  }

  static Future<void> stop() async {
    await _invoke<void>('stop');
  }

  static Future<T?> _invoke<T>(
    String method, [
    Map<String, int>? arguments,
  ]) async {
    if (!isSupported) return null;
    try {
      return await _channel.invokeMethod<T>(method, arguments);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }
}
