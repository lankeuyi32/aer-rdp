import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' show FlutterView;

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../models/connection_profile.dart';
import '../../models/session_models.dart';
import '../../models/shortcut_config.dart';
import '../../services/android_native_audio_service.dart';
import '../../services/android_session_service.dart';
import '../../services/android_video_texture_service.dart';
import '../../services/audio_sink_controller.dart';
import '../../services/cert_trust_store.dart';
import '../../services/ime_visibility_service.dart';
import '../../services/rdp_session_client.dart';
import '../../services/rust_rdp_session_client.dart';
import '../../services/scancode_mapper.dart';
import '../../services/session_stats_service.dart';
import '../aer_keys.dart';
import 'auth_prompt_dialog.dart';
import 'cert_trust_dialog.dart';
import 'perf_hud.dart';
import 'session_canvas.dart';
import 'session_resolution.dart';
import 'special_key_bar.dart';
import 'viewport_controller.dart';

class SessionPage extends StatefulWidget {
  const SessionPage({
    super.key,
    required this.profile,
    required this.controller,
    required this.certTrustStore,
    required this.onEnded,
    this.onDisconnected,
    this.initialAudioFormat,
    this.initialWidth,
    this.initialHeight,
    this.onAttached,
    this.audioSinkController,
    this.shortcutLayout,
    this.onDisconnectRequested,
    this.onCredentialsSubmitted,
  });

  final ConnectionProfile profile;
  final RdpSessionController controller;
  final CertTrustStore certTrustStore;
  final VoidCallback onEnded;
  final void Function(String reason, bool clean)? onDisconnected;
  final AudioStreamOpenedEvent? initialAudioFormat;
  final int? initialWidth;
  final int? initialHeight;
  final VoidCallback? onAttached;
  final AudioSinkController? audioSinkController;
  final ShortcutLayout? shortcutLayout;
  final VoidCallback? onDisconnectRequested;
  final ValueChanged<AuthCredentials>? onCredentialsSubmitted;

  @override
  State<SessionPage> createState() => _SessionPageState();
}

class _SessionPageState extends State<SessionPage>
    with WidgetsBindingObserver
    implements TextInputClient {
  static const MethodChannel _displayChannel =
      MethodChannel('dev.aer.rdp/display');

  late final ViewportController _viewportController;
  late final AudioSinkController _audioSink;
  final FocusNode _focusNode = FocusNode(debugLabel: 'session_keyboard_focus');

  StreamSubscription<RdpSessionEvent>? _eventSub;
  late SessionState _sessionState;
  CursorState? _cursorState;
  final ValueNotifier<int> _frameRevision = ValueNotifier<int>(0);
  int? _videoTextureId;
  int _videoTextureWidth = 0;
  int _videoTextureHeight = 0;
  (int, int)? _requestedVideoTextureSize;
  bool _creatingVideoTexture = false;
  bool _videoTextureFailed = false;
  int _videoTextureGeneration = 0;
  int _touchResetEpoch = 0;

  static const Duration _imeOpenGracePeriod = Duration(milliseconds: 250);

  late InputMode _inputMode;
  bool _keyboardVisible = false;
  bool _imeActuallyOpened = false;
  double _imeBaselineBottomDp = 0.0;
  double _imePeakBottomDp = 0.0;
  double _lastBottomInsetDp = 0.0;
  bool _imeWasCollapsedOnOpen = true;
  DateTime? _imeOpenRequestedAt;
  bool _nativeImeSeenSinceOpen = false;
  FlutterView? _flutterView;
  bool _shortcutTrayExpanded = false;
  bool _perfHudVisible = false;
  DateTime? _lastBackPressAt;

  String? _hudBannerText;
  Timer? _hudBannerTimer;

  final Set<StickyModifier> _stickyModifiers = <StickyModifier>{};
  final Set<ScancodeSpec> _heldPhysicalKeys = <ScancodeSpec>{};
  TextInputConnection? _textInputConnection;
  TextEditingValue _currentEditingValue = TextEditingValue.empty;
  String _lastCommittedText = '';

  bool _certDialogOpen = false;
  bool _authDialogOpen = false;
  bool _endedCalled = false;
  bool _disconnecting = false;
  bool _keepAliveStarted = false;

  bool _usingNativeAudio = false;
  int _audioStartGeneration = 0;
  bool _appPaused = false;

  Timer? _resizeDebounceTimer;
  Size? _lastViewPhysicalSize;
  double? _lastViewDevicePixelRatio;
  int? _lastRequestedRemoteWidth;
  int? _lastRequestedRemoteHeight;

  bool get _closing => _endedCalled || _disconnecting;

  bool get _canUseNativeAudio =>
      widget.controller is RustRdpSessionController &&
      AndroidNativeAudioService.isSupported;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final AppLifecycleState? initialLifecycle =
        WidgetsBinding.instance.lifecycleState;
    _appPaused = initialLifecycle == AppLifecycleState.paused ||
        initialLifecycle == AppLifecycleState.hidden ||
        initialLifecycle == AppLifecycleState.detached;
    ImeVisibilityService.setListener(_onNativeImeVisibilityChanged);
    unawaited(_setImmersiveMode(true));
    unawaited(_applyOrientationLock());
    unawaited(_applyPreferredFrameRate(widget.profile.displayConfig.targetFps));
    final int initW =
        widget.initialWidth ?? widget.profile.displayConfig.width;
    final int initH =
        widget.initialHeight ?? widget.profile.displayConfig.height;
    _sessionState = SessionState.active(
      width: initW,
      height: initH,
    );
    _viewportController = ViewportController(
      remoteWidth: initW,
      remoteHeight: initH,
      initialStretch: widget.profile.displayConfig.stretchToFill,
    );
    _audioSink = widget.audioSinkController ?? AudioSinkController();
    if (_appPaused) {
      unawaited(_audioSink.onAppPaused());
    }
    _inputMode = widget.profile.inputConfig.defaultMode;
    _eventSub = widget.controller.events.listen(_onSessionEvent);
    widget.onAttached?.call();
    final initialWidth = widget.initialWidth;
    final initialHeight = widget.initialHeight;
    if (initialWidth != null && initialHeight != null) {
      _requestVideoTexture(initialWidth, initialHeight);
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _captureInitialViewMetricsAndCheckResize();
    });
    unawaited(_startKeepAliveIfVisible());
    if (widget.profile.audioConfig.mode != AudioMode.local) {
      unawaited(
        _logDisplay(
          'Session audio disabled on client: profile audioMode=${widget.profile.audioConfig.mode.jsonValue}',
        ),
      );
    }
    final initAudio = widget.initialAudioFormat;
    if (initAudio != null &&
        widget.profile.audioConfig.mode == AudioMode.local) {
      unawaited(
        _logDisplay(
          'AudioStreamOpened(initial) rate=${initAudio.sampleRate} ch=${initAudio.channels} bits=${initAudio.bitsPerSample}',
        ),
      );
      unawaited(
        _startAudioStream(
          sampleRate: initAudio.sampleRate,
          channels: initAudio.channels,
          bitsPerSample: initAudio.bitsPerSample,
        ),
      );
    }
  }

  Future<void> _startAudioStream({
    required int sampleRate,
    required int channels,
    required int bitsPerSample,
  }) async {
    final int gen = ++_audioStartGeneration;
    if (_canUseNativeAudio) {
      bool started = false;
      try {
        started = await AndroidNativeAudioService.start(
          sampleRate: sampleRate,
          channels: channels,
          bitsPerSample: bitsPerSample,
        );
      } catch (_) {
        started = false;
      }
      if (!mounted || _closing || gen != _audioStartGeneration) {
        if (started) {
          unawaited(AndroidNativeAudioService.stop());
        }
        return;
      }
      if (started) {
        _usingNativeAudio = true;
        if (_audioSink.isRunning) {
          unawaited(_audioSink.stop());
        }
        if (_appPaused) {
          unawaited(AndroidNativeAudioService.pause());
        }
        return;
      }
      _usingNativeAudio = false;
    }
    if (!mounted || _closing || gen != _audioStartGeneration) {
      return;
    }
    await _audioSink.start(
      session: widget.controller,
      sampleRate: sampleRate,
      channels: channels,
      bitsPerSample: bitsPerSample,
    );
  }

  Future<void> _stopAudioStream() async {
    _audioStartGeneration++;
    if (_usingNativeAudio) {
      _usingNativeAudio = false;
      await AndroidNativeAudioService.stop();
    }
    await _audioSink.stop();
  }

  void _clearMatchedRequestedSize(int width, int height) {
    if (_lastRequestedRemoteWidth == width &&
        _lastRequestedRemoteHeight == height) {
      _lastRequestedRemoteWidth = null;
      _lastRequestedRemoteHeight = null;
    }
  }

  void _captureInitialViewMetricsAndCheckResize() {
    if (!mounted || _closing) return;
    final FlutterView? view = View.maybeOf(context) ?? _flutterView;
    if (view == null) return;
    _flutterView = view;
    _lastViewPhysicalSize = view.physicalSize;
    _lastViewDevicePixelRatio = view.devicePixelRatio;
    if (_sessionState.phase == SessionPhase.active &&
        widget.profile.displayConfig.mode == DisplayMode.matchDevice) {
      final int dockRows =
          (widget.shortcutLayout ?? ShortcutLayout.defaults()).dockRows;
      final SessionResolution resolution = resolutionForView(
        view,
        widget.profile.displayConfig,
        dockRows,
      );
      if ((resolution.width != _viewportController.remoteWidth ||
              resolution.height != _viewportController.remoteHeight) &&
          (resolution.width != _lastRequestedRemoteWidth ||
              resolution.height != _lastRequestedRemoteHeight)) {
        _scheduleDisplayResizeCheck();
      }
    }
  }

  void _scheduleDisplayResizeCheck() {
    if (!mounted ||
        _closing ||
        _sessionState.phase != SessionPhase.active ||
        widget.profile.displayConfig.mode != DisplayMode.matchDevice) {
      return;
    }
    _resizeDebounceTimer?.cancel();
    _resizeDebounceTimer = Timer(const Duration(milliseconds: 350), () {
      _resizeDebounceTimer = null;
      if (!mounted || _closing || _sessionState.phase != SessionPhase.active) {
        return;
      }
      if (widget.profile.displayConfig.mode != DisplayMode.matchDevice) {
        return;
      }
      final FlutterView? view = View.maybeOf(context) ?? _flutterView;
      if (view == null) return;
      final int dockRows =
          (widget.shortcutLayout ?? ShortcutLayout.defaults()).dockRows;
      final SessionResolution resolution = resolutionForView(
        view,
        widget.profile.displayConfig,
        dockRows,
      );
      if (resolution.width == _viewportController.remoteWidth &&
          resolution.height == _viewportController.remoteHeight) {
        _lastRequestedRemoteWidth = null;
        _lastRequestedRemoteHeight = null;
        return;
      }
      if (resolution.width == _lastRequestedRemoteWidth &&
          resolution.height == _lastRequestedRemoteHeight) {
        return;
      }
      _lastRequestedRemoteWidth = resolution.width;
      _lastRequestedRemoteHeight = resolution.height;
      final int scaleFactor =
          (widget.profile.displayConfig.scale * 100).round();
      unawaited(
        widget.controller.resizeDisplay(
          width: resolution.width,
          height: resolution.height,
          scaleFactor: scaleFactor,
        ),
      );
    });
  }

  Future<void> _setImmersiveMode(bool enabled) async {
    if (enabled && _endedCalled) return;
    await Future.wait([
      SystemChrome.setEnabledSystemUIMode(
        enabled ? SystemUiMode.immersiveSticky : SystemUiMode.edgeToEdge,
      ),
      AndroidSessionService.setImmersiveMode(enabled),
    ]);
  }

  Future<void> _startKeepAliveIfVisible() async {
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (!AndroidSessionService.isSupported ||
        _endedCalled ||
        _disconnecting ||
        _keepAliveStarted ||
        _sessionState.phase != SessionPhase.active ||
        (lifecycle != AppLifecycleState.resumed &&
            lifecycle != AppLifecycleState.inactive)) {
      return;
    }
    _keepAliveStarted = true;
    try {
      await AndroidSessionService.startKeepAlive(
        title: widget.profile.name,
        subtitle: '${widget.profile.host}:${widget.profile.port}',
      );
    } on PlatformException catch (error) {
      _keepAliveStarted = false;
      debugPrint('Could not start Android session keep-alive: $error');
    }
  }

  Future<void> _stopKeepAlive() async {
    if (!_keepAliveStarted) return;
    _keepAliveStarted = false;
    await AndroidSessionService.stopKeepAlive();
  }

  void _leaveSessionPresentation() {
    unawaited(_applyPreferredFrameRate(0));
    unawaited(_setImmersiveMode(false));
    unawaited(
      SystemChrome.setPreferredOrientations(const <DeviceOrientation>[]),
    );
  }

  Future<void> _applyPreferredFrameRate(int fps) async {
    try {
      await _displayChannel.invokeMethod<void>(
        'setPreferredFrameRate',
        <String, Object?>{'fps': fps},
      );
    } on MissingPluginException {
      // Non-Android / widget tests.
    } catch (_) {}
  }

  Future<void> _logDisplay(String message) async {
    try {
      await _displayChannel.invokeMethod<void>(
        'log',
        <String, Object?>{'message': message},
      );
    } on MissingPluginException {
      // Non-Android / widget tests.
    } catch (_) {}
  }

  void _showHudBanner(String message) {
    _hudBannerTimer?.cancel();
    setState(() {
      _hudBannerText = message;
    });
    _hudBannerTimer = Timer(const Duration(milliseconds: 1600), () {
      if (mounted) {
        setState(() {
          _hudBannerText = null;
        });
      }
    });
  }

  @override
  void didUpdateWidget(covariant SessionPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.profile.displayConfig.orientationLock !=
        oldWidget.profile.displayConfig.orientationLock) {
      unawaited(_applyOrientationLock());
    }
    if (widget.profile.displayConfig.targetFps !=
        oldWidget.profile.displayConfig.targetFps) {
      unawaited(
        _applyPreferredFrameRate(widget.profile.displayConfig.targetFps),
      );
    }
    final initAudio = widget.initialAudioFormat;
    if (initAudio != null &&
        initAudio != oldWidget.initialAudioFormat &&
        widget.profile.audioConfig.mode == AudioMode.local &&
        !_audioSink.isRunning &&
        !_usingNativeAudio) {
      unawaited(
        _startAudioStream(
          sampleRate: initAudio.sampleRate,
          channels: initAudio.channels,
          bitsPerSample: initAudio.bitsPerSample,
        ),
      );
    }
  }

  Future<void> _applyOrientationLock() {
    final List<DeviceOrientation> orientations =
        switch (widget.profile.displayConfig.orientationLock) {
      OrientationLock.landscape => const <DeviceOrientation>[
          DeviceOrientation.landscapeLeft,
          DeviceOrientation.landscapeRight,
        ],
      OrientationLock.portrait => const <DeviceOrientation>[
          DeviceOrientation.portraitUp,
          DeviceOrientation.portraitDown,
        ],
      OrientationLock.auto => const <DeviceOrientation>[],
    };
    return SystemChrome.setPreferredOrientations(orientations);
  }

  @override
  void dispose() {
    _hudBannerTimer?.cancel();
    _resizeDebounceTimer?.cancel();
    _resizeDebounceTimer = null;
    ImeVisibilityService.setListener(null);
    WidgetsBinding.instance.removeObserver(this);
    if (!_endedCalled) _leaveSessionPresentation();
    unawaited(_stopKeepAlive());
    _eventSub?.cancel();
    _disposeVideoTexture();
    _frameRevision.dispose();
    _closeTextInput();
    unawaited(_releaseAllKeysAndModifiers());
    unawaited(_stopAudioStream());
    _focusNode.dispose();
    _viewportController.dispose();
    super.dispose();
  }

  double _currentBottomInsetDp() {
    final FlutterView? view =
        _flutterView ??
        (WidgetsBinding.instance.platformDispatcher.views.isNotEmpty
            ? WidgetsBinding.instance.platformDispatcher.views.first
            : null);
    if (view == null) return 0.0;
    final double dpr = view.devicePixelRatio > 0 ? view.devicePixelRatio : 1.0;
    return view.viewInsets.bottom / dpr;
  }

  bool _isInImeOpenGracePeriod() {
    final DateTime? openedAt = _imeOpenRequestedAt;
    if (openedAt == null) return false;
    return DateTime.now().difference(openedAt) < _imeOpenGracePeriod;
  }

  bool _isImeCollapsed(double bottomInsetDp) =>
      _imeActuallyOpened &&
      !_isInImeOpenGracePeriod() &&
      bottomInsetDp <= _imeBaselineBottomDp + 64.0 &&
      bottomInsetDp < _imePeakBottomDp * 0.5;

  void _syncKeyboardDismissed({bool restoreFocusAndImmersive = true}) {
    _imeActuallyOpened = false;
    _imePeakBottomDp = 0.0;
    _imeOpenRequestedAt = null;
    _closeTextInput();
    if (_keyboardVisible && mounted) {
      setState(() {
        _keyboardVisible = false;
        _touchResetEpoch++;
      });
    } else {
      _keyboardVisible = false;
    }
    if (restoreFocusAndImmersive && mounted) {
      if (!_focusNode.hasFocus) {
        _focusNode.requestFocus();
      }
      unawaited(_setImmersiveMode(true));
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final FlutterView? view = View.maybeOf(context);
    _flutterView = view;
    if (view != null &&
        (_lastViewPhysicalSize == null || _lastViewDevicePixelRatio == null)) {
      _lastViewPhysicalSize = view.physicalSize;
      _lastViewDevicePixelRatio = view.devicePixelRatio;
    }
  }

  @override
  void didChangeMetrics() {
    super.didChangeMetrics();
    if (!mounted) return;
    final FlutterView? view = View.maybeOf(context);
    if (view != null) {
      _flutterView = view;
      final Size physicalSize = view.physicalSize;
      final double dpr = view.devicePixelRatio;
      if (_lastViewPhysicalSize == null || _lastViewDevicePixelRatio == null) {
        _lastViewPhysicalSize = physicalSize;
        _lastViewDevicePixelRatio = dpr;
      } else if (physicalSize != _lastViewPhysicalSize ||
          dpr != _lastViewDevicePixelRatio) {
        _lastViewPhysicalSize = physicalSize;
        _lastViewDevicePixelRatio = dpr;
        _scheduleDisplayResizeCheck();
      }
    }
    final double bottomInsetDp = _currentBottomInsetDp();
    final double prevInsetDp = _lastBottomInsetDp;
    _lastBottomInsetDp = bottomInsetDp;
    if (!_keyboardVisible) {
      if (bottomInsetDp <= 80.0) {
        _imeBaselineBottomDp = bottomInsetDp;
      }
      return;
    }
    if (!_imeActuallyOpened &&
        bottomInsetDp <= 80.0 &&
        bottomInsetDp < _imeBaselineBottomDp) {
      // Track shrinking transient navigation bars (e.g. 48dp -> 0dp) so compact
      // landscape IMEs still cross the open threshold.
      _imeBaselineBottomDp = bottomInsetDp;
    }
    final bool inGrace = _isInImeOpenGracePeriod();
    if (bottomInsetDp >= _imeBaselineBottomDp + 100.0 &&
        (_imeWasCollapsedOnOpen || !inGrace || bottomInsetDp > prevInsetDp)) {
      _imeActuallyOpened = true;
    }
    if (_imeActuallyOpened && bottomInsetDp > _imePeakBottomDp) {
      _imePeakBottomDp = bottomInsetDp;
    }
    if (_isImeCollapsed(bottomInsetDp)) {
      // Soft keyboard was dismissed via Android Back gesture or IME hide button,
      // even if a transient navigation bar inset (~48dp) remains briefly.
      _syncKeyboardDismissed();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.inactive) {
      if (mounted) {
        setState(() => _touchResetEpoch++);
      }
      unawaited(_releaseAllKeysAndModifiers());
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.hidden ||
        state == AppLifecycleState.detached) {
      _appPaused = true;
      if (_keyboardVisible) {
        _syncKeyboardDismissed(restoreFocusAndImmersive: false);
      } else if (mounted) {
        setState(() => _touchResetEpoch++);
      }
      unawaited(_releaseAllKeysAndModifiers());
      unawaited(_audioSink.onAppPaused());
      if (_usingNativeAudio) {
        unawaited(AndroidNativeAudioService.pause());
      }
    } else if (state == AppLifecycleState.resumed) {
      _appPaused = false;
      unawaited(_setImmersiveMode(true));
      unawaited(
        _applyPreferredFrameRate(widget.profile.displayConfig.targetFps),
      );
      unawaited(_audioSink.onAppResumed());
      if (_usingNativeAudio) {
        unawaited(AndroidNativeAudioService.resume());
      }
      if (_sessionState.phase == SessionPhase.active && !_endedCalled) {
        _frameRevision.value++;
        unawaited(_startKeepAliveIfVisible());
      }
    }
  }

  void _finishSession({String reason = '', bool clean = true}) {
    if (_endedCalled) return;
    _endedCalled = true;
    _resizeDebounceTimer?.cancel();
    _resizeDebounceTimer = null;
    if (mounted && _videoTextureId != null) setState(_disposeVideoTexture);
    _leaveSessionPresentation();
    _closeTextInput();
    unawaited(_releaseAllKeysAndModifiers());
    unawaited(_stopAudioStream());
    if (mounted) {
      if (widget.onDisconnected != null) {
        widget.onDisconnected!(reason, clean);
      } else {
        widget.onEnded();
      }
    }
    unawaited(_stopKeepAlive());
  }

  void _onSessionEvent(RdpSessionEvent event) {
    if (!mounted || _closing) return;
    switch (event) {
      case SessionStateChangedEvent(:final state):
        setState(() {
          _sessionState = state;
        });
        switch (state.phase) {
          case SessionPhase.certPrompt:
            final cert = state.certInfo;
            if (cert != null && !_certDialogOpen) {
              _showCertPrompt(cert);
            }
          case SessionPhase.authPrompt:
            if (!_authDialogOpen) {
              _showAuthPrompt(state.authReason);
            }
          case SessionPhase.active:
            _viewportController.setRemoteSize(state.width, state.height);
            _clearMatchedRequestedSize(state.width, state.height);
            _requestVideoTexture(state.width, state.height);
            _frameRevision.value++;
            unawaited(_startKeepAliveIfVisible());
            _captureInitialViewMetricsAndCheckResize();
          case SessionPhase.disconnected:
            _finishSession(
              reason: state.disconnectReason,
              clean: state.cleanDisconnect,
            );
          case SessionPhase.connecting:
          case SessionPhase.reactivating:
            _disposeVideoTexture();
        }
      case FrameUpdatedEvent(
          :final dirtyW,
          :final dirtyH,
          :final width,
          :final height,
        ):
        if (width > 0 &&
            height > 0 &&
            (width != _viewportController.remoteWidth ||
                height != _viewportController.remoteHeight)) {
          _viewportController.setRemoteSize(width, height);
          _clearMatchedRequestedSize(width, height);
        }
        _requestVideoTexture(width, height);
        if (dirtyW > 0 && dirtyH > 0) _frameRevision.value++;
      case CursorUpdatedEvent(:final cursor):
        setState(() {
          _cursorState = cursor;
        });
      case AudioStreamOpenedEvent(
          :final sampleRate,
          :final channels,
          :final bitsPerSample
        ):
        unawaited(
          _logDisplay(
            'AudioStreamOpened(event) rate=$sampleRate ch=$channels bits=$bitsPerSample mode=${widget.profile.audioConfig.mode.jsonValue}',
          ),
        );
        if (widget.profile.audioConfig.mode == AudioMode.local) {
          unawaited(
            _startAudioStream(
              sampleRate: sampleRate,
              channels: channels,
              bitsPerSample: bitsPerSample,
            ),
          );
        }
      case AudioVolumeChangedEvent():
        break;
    }
  }

  bool get _canUseVideoTexture =>
      mounted &&
      !_endedCalled &&
      !_disconnecting &&
      !_videoTextureFailed &&
      _sessionState.phase == SessionPhase.active &&
      widget.controller is RustRdpSessionController &&
      AndroidVideoTextureService.isSupported;

  void _requestVideoTexture(int width, int height) {
    if (!_canUseVideoTexture || width <= 0 || height <= 0) return;
    _requestedVideoTextureSize = (width, height);
    if (!_creatingVideoTexture &&
        (width != _videoTextureWidth || height != _videoTextureHeight)) {
      unawaited(_updateVideoTexture());
    }
  }

  Future<void> _updateVideoTexture() async {
    _creatingVideoTexture = true;
    try {
      while (_canUseVideoTexture) {
        final size = _requestedVideoTextureSize;
        if (size == null ||
            size == (_videoTextureWidth, _videoTextureHeight)) {
          break;
        }
        final (width, height) = size;
        final generation = _videoTextureGeneration;
        final textureId = _videoTextureId;
        if (textureId == null) {
          final created = await AndroidVideoTextureService.createTexture(
            width: width,
            height: height,
          );
          if (generation != _videoTextureGeneration || !_canUseVideoTexture) {
            if (created != null) {
              await AndroidVideoTextureService.disposeTexture(created);
            }
            continue;
          }
          if (created == null) {
            _videoTextureFailed = true;
            break;
          }
          setState(() => _videoTextureId = created);
        } else {
          final resized = await AndroidVideoTextureService.resizeTexture(
            textureId: textureId,
            width: width,
            height: height,
          );
          if (generation != _videoTextureGeneration || !_canUseVideoTexture) {
            continue;
          }
          if (!resized) {
            setState(() {
              _disposeVideoTexture();
              _videoTextureFailed = true;
            });
            break;
          }
        }
        _videoTextureWidth = width;
        _videoTextureHeight = height;
        _viewportController.setRemoteSize(width, height);
      }
    } finally {
      _creatingVideoTexture = false;
    }
  }

  void _disposeVideoTexture() {
    _videoTextureGeneration++;
    final textureId = _videoTextureId;
    _videoTextureId = null;
    _videoTextureWidth = 0;
    _videoTextureHeight = 0;
    _videoTextureFailed = false;
    _requestedVideoTextureSize = null;
    if (textureId != null) {
      unawaited(AndroidVideoTextureService.disposeTexture(textureId));
    }
  }

  Future<void> _showCertPrompt(CertInfo cert) async {
    _certDialogOpen = true;
    final decision = await showDialog<CertTrustDecision>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => CertTrustDialog(
        host: widget.profile.host,
        port: widget.profile.port,
        cert: cert,
        onDecision: (d) => Navigator.of(ctx).pop(d),
      ),
    );
    _certDialogOpen = false;
    final effective = decision ?? CertTrustDecision.reject;
    if (effective == CertTrustDecision.trustAlways) {
      await widget.certTrustStore.trustFingerprint(
        widget.profile.host,
        widget.profile.port,
        cert.sha256Hex,
      );
    }
    await widget.controller.submitCertDecision(effective);
  }

  Future<void> _showAuthPrompt(String? reason) async {
    _authDialogOpen = true;
    final creds = await showDialog<AuthCredentials>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => AuthPromptDialog(
        initialUsername: widget.profile.username,
        initialDomain: widget.profile.domain,
        reason: reason,
        onSubmit: (c) => Navigator.of(ctx).pop(c),
        onCancel: () => Navigator.of(ctx).pop(null),
      ),
    );
    _authDialogOpen = false;
    if (!mounted || _endedCalled) return;
    if (creds == null) {
      await _disconnect();
      return;
    }
    widget.onCredentialsSubmitted?.call(creds);
    await widget.controller.submitCredentials(creds);
  }

  Future<void> _disconnect() async {
    if (_endedCalled || _disconnecting) return;
    _lastBackPressAt = null;
    _disconnecting = true;
    _resizeDebounceTimer?.cancel();
    _resizeDebounceTimer = null;
    if (_videoTextureId != null) setState(_disposeVideoTexture);
    widget.onDisconnectRequested?.call();
    unawaited(_stopKeepAlive());
    _closeTextInput();
    await _releaseAllKeysAndModifiers();
    await _stopAudioStream();
    await widget.controller.disconnect();
    _finishSession();
  }

  Future<void> _releaseAllKeysAndModifiers() async {
    final held = _heldPhysicalKeys.toList(growable: false);
    _heldPhysicalKeys.clear();
    for (final spec in held) {
      await widget.controller.sendScancode(
        code: spec.code,
        extended: spec.extended,
        down: false,
      );
    }
    await _releaseStickyModifiers();
  }

  Future<void> _releaseStickyModifiers() async {
    if (_stickyModifiers.isEmpty) return;
    final mods = _stickyModifiers.toList(growable: false);
    if (mounted) {
      setState(() => _stickyModifiers.clear());
    } else {
      _stickyModifiers.clear();
    }
    for (final mod in mods) {
      await widget.controller.sendScancode(
        code: mod.scancode.code,
        extended: mod.scancode.extended,
        down: false,
      );
    }
  }

  Future<void> _toggleStickyModifier(StickyModifier mod) async {
    final bool nowSelected = !_stickyModifiers.contains(mod);
    setState(() {
      if (nowSelected) {
        _stickyModifiers.add(mod);
      } else {
        _stickyModifiers.remove(mod);
      }
    });
    await widget.controller.sendScancode(
      code: mod.scancode.code,
      extended: mod.scancode.extended,
      down: nowSelected,
    );
  }

  Future<void> _sendSpecialKey(ScancodeSpec spec) async {
    await widget.controller.sendScancode(
      code: spec.code,
      extended: spec.extended,
      down: true,
    );
    await widget.controller.sendScancode(
      code: spec.code,
      extended: spec.extended,
      down: false,
    );
    await _releaseStickyModifiers();
  }

  Future<void> _sendKeyCombo(List<ScancodeSpec> keys) async {
    for (final k in keys) {
      await widget.controller.sendScancode(
        code: k.code,
        extended: k.extended,
        down: true,
      );
    }
    for (final k in keys.reversed) {
      await widget.controller.sendScancode(
        code: k.code,
        extended: k.extended,
        down: false,
      );
    }
    await _releaseStickyModifiers();
  }

  Future<void> _sendCtrlAltDel() => _sendKeyCombo(const <ScancodeSpec>[
        ScancodeSpec(0x1D),
        ScancodeSpec(0x38),
        ScancodeSpec(0x53, extended: true),
      ]);

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    final spec = ScancodeMapper.mapKeyEvent(event);
    if (spec == null) {
      return KeyEventResult.ignored;
    }
    final isDown = event is KeyDownEvent || event is KeyRepeatEvent;
    final isUp = event is KeyUpEvent;
    if (!isDown && !isUp) {
      return KeyEventResult.ignored;
    }

    if (isDown) {
      _heldPhysicalKeys.add(spec);
    } else {
      _heldPhysicalKeys.remove(spec);
    }

    unawaited(
      widget.controller.sendScancode(
        code: spec.code,
        extended: spec.extended,
        down: isDown,
      ),
    );

    if (isUp && !ScancodeMapper.isModifierKey(event.logicalKey)) {
      unawaited(_releaseStickyModifiers());
    }
    return KeyEventResult.handled;
  }

  void _onNativeImeVisibilityChanged(bool visible) {
    if (!mounted || !_keyboardVisible) return;
    if (visible) {
      _nativeImeSeenSinceOpen = true;
      _imeActuallyOpened = true;
    } else if (_nativeImeSeenSinceOpen || !_isInImeOpenGracePeriod()) {
      // Floating/split IMEs hide without changing the bottom inset.
      _syncKeyboardDismissed();
    }
  }

  Future<void> _toggleKeyboard() async {
    bool nativeHidden = false;
    if (_keyboardVisible && ImeVisibilityService.isSupported) {
      final bool? nativeVisible = await ImeVisibilityService.isImeVisible();
      if (!mounted) return;
      nativeHidden = nativeVisible == false && !_isInImeOpenGracePeriod();
    }
    final double bottomInsetDp = _currentBottomInsetDp();
    final bool imeDisconnected =
        _textInputConnection == null || !_textInputConnection!.attached;
    final bool shouldReopen =
        _keyboardVisible &&
        (nativeHidden || imeDisconnected || _isImeCollapsed(bottomInsetDp));
    if (!_keyboardVisible || shouldReopen) {
      if (shouldReopen) {
        // Recreate the connection when the system dismissed the IME silently.
        _closeTextInput();
      }
      _imeBaselineBottomDp = bottomInsetDp <= 80.0 ? bottomInsetDp : 0.0;
      _imePeakBottomDp = 0.0;
      _lastBottomInsetDp = bottomInsetDp;
      _imeWasCollapsedOnOpen = bottomInsetDp <= 80.0;
      _imeActuallyOpened = false;
      _nativeImeSeenSinceOpen = false;
      _imeOpenRequestedAt = DateTime.now();
      setState(() {
        _keyboardVisible = true;
        _touchResetEpoch++;
      });
      _openTextInput();
    } else {
      _syncKeyboardDismissed();
    }
  }

  void _openTextInput() {
    if (_textInputConnection != null && _textInputConnection!.attached) {
      _textInputConnection!.show();
      return;
    }
    _lastCommittedText = '';
    _currentEditingValue = TextEditingValue.empty;
    final conn = TextInput.attach(
      this,
      const TextInputConfiguration(
        inputType: TextInputType.text,
        inputAction: TextInputAction.newline,
        autocorrect: false,
        enableSuggestions: true,
      ),
    );
    _textInputConnection = conn;
    conn.show();
    conn.setEditingState(_currentEditingValue);
  }

  void _closeTextInput() {
    _textInputConnection?.close();
    _textInputConnection = null;
    _lastCommittedText = '';
    _currentEditingValue = TextEditingValue.empty;
  }

  @override
  TextEditingValue? get currentTextEditingValue => _currentEditingValue;

  @override
  AutofillScope? get currentAutofillScope => null;

  @override
  void updateEditingValue(TextEditingValue value) {
    _currentEditingValue = value;
    final List<int> oldRunes = _lastCommittedText.runes.toList(growable: false);
    final List<int> newRunes = value.text.runes.toList(growable: false);
    final int minLen =
        oldRunes.length < newRunes.length ? oldRunes.length : newRunes.length;
    int prefixLen = 0;
    while (prefixLen < minLen && oldRunes[prefixLen] == newRunes[prefixLen]) {
      prefixLen++;
    }
    final int deletedCount = oldRunes.length - prefixLen;
    final List<int> addedRunes = newRunes.sublist(prefixLen);
    _lastCommittedText = value.text;

    for (int i = 0; i < deletedCount; i++) {
      unawaited(
        widget.controller.sendScancode(code: 0x0E, extended: false, down: true),
      );
      unawaited(
        widget.controller
            .sendScancode(code: 0x0E, extended: false, down: false),
      );
    }

    if (addedRunes.isNotEmpty) {
      final bool useScancode =
          widget.profile.inputConfig.textInputMode == TextInputMode.scancode ||
          _stickyModifiers.isNotEmpty;
      if (useScancode) {
        final bool shiftSticky =
            _stickyModifiers.contains(StickyModifier.shift);
        for (final int rune in addedRunes) {
          final mapped = ScancodeMapper.mapAsciiChar(rune);
          if (mapped != null) {
            if (mapped.shift && !shiftSticky) {
              unawaited(
                widget.controller
                    .sendScancode(code: 0x2A, extended: false, down: true),
              );
            }
            unawaited(
              widget.controller.sendScancode(
                code: mapped.spec.code,
                extended: mapped.spec.extended,
                down: true,
              ),
            );
            unawaited(
              widget.controller.sendScancode(
                code: mapped.spec.code,
                extended: mapped.spec.extended,
                down: false,
              ),
            );
            if (mapped.shift && !shiftSticky) {
              unawaited(
                widget.controller
                    .sendScancode(code: 0x2A, extended: false, down: false),
              );
            }
          } else {
            final String ch = String.fromCharCode(rune);
            for (final int unit in ScancodeMapper.encodeTextToUtf16Units(ch)) {
              unawaited(
                  widget.controller.sendUnicode(codeUnit: unit, down: true));
              unawaited(
                  widget.controller.sendUnicode(codeUnit: unit, down: false));
            }
          }
        }
      } else {
        final String addedText = String.fromCharCodes(addedRunes);
        for (final int unit
            in ScancodeMapper.encodeTextToUtf16Units(addedText)) {
          unawaited(widget.controller.sendUnicode(codeUnit: unit, down: true));
          unawaited(widget.controller.sendUnicode(codeUnit: unit, down: false));
        }
      }
    }

    if (deletedCount > 0 || addedRunes.isNotEmpty) {
      unawaited(_releaseStickyModifiers());
    }
  }

  @override
  void performAction(TextInputAction action) {
    if (action == TextInputAction.newline ||
        action == TextInputAction.done ||
        action == TextInputAction.send) {
      unawaited(_sendSpecialKey(const ScancodeSpec(0x1C)));
    }
  }

  @override
  void updateFloatingCursor(RawFloatingCursorPoint point) {}

  @override
  void showAutocorrectionPromptRect(int start, int end) {}

  @override
  void connectionClosed() {
    _textInputConnection = null;
    if (_keyboardVisible) {
      _syncKeyboardDismissed();
    } else {
      _imeActuallyOpened = false;
      _imePeakBottomDp = 0.0;
    }
  }

  @override
  void insertTextPlaceholder(Size size) {}

  @override
  void removeTextPlaceholder() {}

  @override
  void performPrivateCommand(String action, Map<String, dynamic> data) {}

  @override
  void didChangeInputControl(
      TextInputControl? oldControl, TextInputControl? newControl) {}

  @override
  void showToolbar() {}

  @override
  void performSelector(String selectorName) {}

  @override
  void insertContent(KeyboardInsertedContent content) {}

  @override
  bool onFocusReceived() => false;

  @override
  Widget build(BuildContext context) {
    final EdgeInsets safePadding = MediaQuery.viewPaddingOf(context);
    final double imeBottom = MediaQuery.viewInsetsOf(context).bottom;

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) return;
        if (_shortcutTrayExpanded) {
          _lastBackPressAt = null;
          setState(() {
            _shortcutTrayExpanded = false;
            _touchResetEpoch++;
          });
        } else if (_keyboardVisible) {
          _lastBackPressAt = null;
          _syncKeyboardDismissed();
        } else {
          final now = DateTime.now();
          if (_lastBackPressAt != null &&
              now.difference(_lastBackPressAt!) <= const Duration(seconds: 2)) {
            _lastBackPressAt = null;
            unawaited(_disconnect());
          } else {
            _lastBackPressAt = now;
            _showHudBanner('再按一次返回退出远程会话');
          }
        }
      },
      child: Scaffold(
        key: AerKeys.sessionPage,
        resizeToAvoidBottomInset: false,
        backgroundColor: Colors.black,
        body: Focus(
          focusNode: _focusNode,
          autofocus: true,
          onFocusChange: (hasFocus) {
            if (!hasFocus) {
              unawaited(_releaseAllKeysAndModifiers());
            }
          },
          onKeyEvent: _handleKeyEvent,
          child: LayoutBuilder(
            builder: (context, constraints) {
              final int dockRows =
                  (widget.shortcutLayout ?? ShortcutLayout.defaults()).dockRows;
              final double dockHeight =
                  SpecialKeyBar.dockHeightForRows(dockRows);
              final double restingBarHeight = dockHeight + safePadding.bottom;
              final double trayExtraHeight = _shortcutTrayExpanded
                  ? SpecialKeyBar.computeTrayHeight(
                      context,
                      bottomSafeInset:
                          imeBottom > 0 ? 0.0 : safePadding.bottom,
                      dockRows: dockRows,
                    )
                  : 0.0;
              final double activeBottomOverlay = dockHeight +
                  trayExtraHeight +
                  (imeBottom > 0 ? imeBottom : safePadding.bottom);
              final double imeObstruction = imeBottom > 0
                  ? math.max(0.0, imeBottom - safePadding.bottom)
                  : 0.0;
              final double canvasTotalObstruction =
                  imeObstruction + trayExtraHeight;

              return Stack(
                children: [
                  Positioned(
                    left: 0,
                    right: 0,
                    top: 0,
                    bottom: restingBarHeight,
                    child: SessionCanvas(
                      controller: widget.controller,
                      viewportController: _viewportController,
                      inputMode: _inputMode,
                      swapButtons: widget.profile.inputConfig.swapButtons,
                      cursorState: _cursorState,
                      textureId: _videoTextureId,
                      frameRevisionListenable: _frameRevision,
                      touchResetEpoch: _touchResetEpoch,
                      bottomObstruction: canvasTotalObstruction,
                      autoLiftObstruction: imeObstruction,
                      targetFps: widget.profile.displayConfig.targetFps,
                      customMaxBandwidthMbps:
                          widget.profile.displayConfig.bandwidthMode ==
                                  BandwidthMode.custom
                              ? widget.profile.displayConfig.maxBandwidthMbps
                              : null,
                      onPointerDownFocus: () {
                        if (_shortcutTrayExpanded) {
                          setState(() {
                            _shortcutTrayExpanded = false;
                            _touchResetEpoch++;
                          });
                        }
                        if (!_keyboardVisible && !_focusNode.hasFocus) {
                          _focusNode.requestFocus();
                        }
                      },
                    ),
                  ),
                  if (_sessionState.phase == SessionPhase.connecting ||
                      _sessionState.phase == SessionPhase.reactivating)
                    Positioned(
                      bottom: activeBottomOverlay + 12,
                      left: 16,
                      child: Chip(
                        avatar: const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        ),
                        label: Text(
                          _sessionState.phase == SessionPhase.reactivating
                              ? 'Reconnecting display...'
                              : 'Connecting...',
                        ),
                      ),
                    ),
                  if (_hudBannerText != null)
                    Positioned(
                      bottom: activeBottomOverlay + 14,
                      left: 24,
                      right: 24,
                      child: IgnorePointer(
                        child: Center(
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 14,
                              vertical: 8,
                            ),
                            decoration: BoxDecoration(
                              color: const Color(0xCC1E1F24),
                              borderRadius: BorderRadius.circular(20),
                            ),
                            child: Text(
                              _hudBannerText!,
                              textAlign: TextAlign.center,
                              style: const TextStyle(
                                color: Colors.white,
                                fontSize: 12.5,
                                fontWeight: FontWeight.w500,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  Positioned(
                    left: 0,
                    right: 0,
                    bottom: imeBottom > 0 ? imeBottom : 0.0,
                    child: SpecialKeyBar(
                      layout: widget.shortcutLayout,
                      activeModifiers: _stickyModifiers,
                      keyboardVisible: _keyboardVisible,
                      expanded: _shortcutTrayExpanded,
                      bottomSafeInset:
                          imeBottom > 0 ? 0.0 : safePadding.bottom,
                      onToggleModifier: (m) =>
                          unawaited(_toggleStickyModifier(m)),
                      onPressSpecialKey: (s) =>
                          unawaited(_sendSpecialKey(s)),
                      onCtrlAltDel: () => unawaited(_sendCtrlAltDel()),
                      onSendCombo: (combo) => unawaited(_sendKeyCombo(combo)),
                      onToggleKeyboard: () => unawaited(_toggleKeyboard()),
                      onToggleExpanded: () {
                        setState(() {
                          _shortcutTrayExpanded = !_shortcutTrayExpanded;
                          _touchResetEpoch++;
                        });
                      },
                      onDisconnect: () => unawaited(_disconnect()),
                      statsVisible: _perfHudVisible,
                      onToggleStats: SessionStatsService.isSupported
                          ? () => setState(
                              () => _perfHudVisible = !_perfHudVisible,
                            )
                          : null,
                    ),
                  ),
                  if (_perfHudVisible)
                    Positioned(
                      top: safePadding.top + 8,
                      left: safePadding.left + 8,
                      child: PerfHud(
                        remoteWidth: _viewportController.remoteWidth,
                        remoteHeight: _viewportController.remoteHeight,
                      ),
                    ),
                ],
              );
            },
          ),
        ),
      ),
    );
  }
}
