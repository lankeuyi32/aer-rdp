import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

class AndroidSessionService {
  AndroidSessionService._();

  static const _displayChannel = OptionalMethodChannel('dev.aer.rdp/display');
  static const _keepAliveChannel = OptionalMethodChannel(
    'dev.aer.rdp/session_keepalive',
  );
  static Future<void> Function()? _disconnectHandler;

  static bool get isSupported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  static Future<void> setImmersiveMode(bool enabled) async {
    if (!isSupported) return;
    await _displayChannel.invokeMethod<void>('setImmersiveMode', {
      'enabled': enabled,
    });
  }

  static Future<void> startKeepAlive({
    required String title,
    String subtitle = '',
  }) async {
    if (!isSupported) return;
    await _keepAliveChannel.invokeMethod<void>('start', {
      'title': title,
      'subtitle': subtitle,
    });
  }

  static Future<void> stopKeepAlive() async {
    if (!isSupported) return;
    await _keepAliveChannel.invokeMethod<void>('stop');
  }

  /// Call after initializing the Flutter binding. Pass null to unregister.
  static Future<void> setDisconnectHandler(
    Future<void> Function()? handler,
  ) async {
    if (!isSupported) return;
    _disconnectHandler = handler;
    _keepAliveChannel.setMethodCallHandler(
      handler == null ? null : _handleKeepAliveCall,
    );
    if (handler != null) await _deliverDisconnectRequest();
  }

  static Future<void> _handleKeepAliveCall(MethodCall call) async {
    if (call.method != 'disconnectRequested') throw MissingPluginException();
    await _deliverDisconnectRequest();
  }

  static Future<void> _deliverDisconnectRequest() async {
    final requested = await _keepAliveChannel.invokeMethod<bool>(
      'takeDisconnectRequest',
    );
    if (requested == true) await _disconnectHandler?.call();
  }
}
