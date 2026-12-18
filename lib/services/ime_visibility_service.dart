import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// Reports Android IME visibility, including floating and split keyboards
/// that never change the bottom view inset.
class ImeVisibilityService {
  ImeVisibilityService._();

  static const _channel = OptionalMethodChannel('dev.aer.rdp/ime');

  static bool get isSupported => !kIsWeb && Platform.isAndroid;

  static Future<bool?> isImeVisible() async {
    if (!isSupported) return null;
    try {
      return await _channel.invokeMethod<bool>('isImeVisible');
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  static void setListener(ValueChanged<bool>? onChanged) {
    if (!isSupported) return;
    _channel.setMethodCallHandler(
      onChanged == null
          ? null
          : (call) async {
              if (call.method == 'imeVisibilityChanged' &&
                  call.arguments is bool) {
                onChanged(call.arguments as bool);
              }
              return null;
            },
    );
  }
}
