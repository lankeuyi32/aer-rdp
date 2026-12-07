import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

class AndroidVideoTextureService {
  AndroidVideoTextureService._();

  static const _channel = OptionalMethodChannel('dev.aer.rdp/video_texture');

  static bool get isSupported => !kIsWeb && Platform.isAndroid;

  static Future<int?> createTexture({
    required int width,
    required int height,
  }) =>
      _invoke<int>('createTexture', {'width': width, 'height': height});

  static Future<bool> resizeTexture({
    required int textureId,
    required int width,
    required int height,
  }) async {
    final resized = await _invoke<bool>('resizeTexture', {
      'textureId': textureId,
      'width': width,
      'height': height,
    });
    return resized ?? false;
  }

  static Future<void> disposeTexture(int textureId) async {
    await _invoke<void>('disposeTexture', {'textureId': textureId});
  }

  static Future<T?> _invoke<T>(String method, Map<String, int> arguments) async {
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
