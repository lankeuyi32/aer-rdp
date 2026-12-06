import 'dart:async';

import 'package:aer_rdp/src/rust/api.dart';
import 'package:aer_rdp/src/rust/frb_generated.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:material_ui/material_ui.dart';

import 'models/connection_profile.dart';
import 'models/saved_credential.dart';
import 'models/session_models.dart';
import 'services/android_session_service.dart';
import 'services/cert_trust_store.dart';
import 'services/credential_vault.dart';
import 'services/demo_rdp_session_client.dart';
import 'services/profile_store.dart';
import 'services/quick_connect_history_store.dart';
import 'services/rdp_session_client.dart';
import 'services/rust_rdp_session_client.dart';
import 'services/saved_credential_store.dart';
import 'services/shortcut_store.dart';
import 'ui/connections/connection_center_page.dart';
import 'ui/session/auth_prompt_dialog.dart';
import 'ui/session/cert_trust_dialog.dart';
import 'ui/session/session_page.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await RustLib.init(
    externalLibrary: (!kIsWeb && defaultTargetPlatform == TargetPlatform.iOS)
        ? ExternalLibrary.process(iKnowHowToUseIt: true)
        : null,
  );
  final summary = getEngineSummary();
  final status =
      '${summary.name} v${summary.version} • ${summary.tlsProvider} • rdpsnd=${summary.supportsRdpsnd}';
  runApp(AerRdpApp(engineStatus: status));
}

class AerRdpApp extends StatefulWidget {
  const AerRdpApp({
    super.key,
    this.engineStatus = 'aer-rdp-core ready',
    this.sessionClient,
    this.profileStore,
    this.credentialVault,
    this.certTrustStore,
    this.savedCredentialStore,
    this.quickConnectHistoryStore,
  });

  final String engineStatus;
  final RdpSessionClient? sessionClient;
  final ProfileStore? profileStore;
  final CredentialVault? credentialVault;
  final CertTrustStore? certTrustStore;
  final SavedCredentialStore? savedCredentialStore;
  final QuickConnectHistoryStore? quickConnectHistoryStore;

  @override
  State<AerRdpApp> createState() => _AerRdpAppState();
}

class _AerRdpAppState extends State<AerRdpApp> with WidgetsBindingObserver {
  static const _androidResumeGrace = Duration(seconds: 3);

  final GlobalKey<NavigatorState> _navigatorKey = GlobalKey<NavigatorState>();
  final GlobalKey<ScaffoldMessengerState> _messengerKey =
      GlobalKey<ScaffoldMessengerState>();

  late final ProfileStore _profileStore;
  late final CredentialVault _credentialVault;
  late final CertTrustStore _certTrustStore;
  late final SavedCredentialStore _savedCredentialStore;
  late final QuickConnectHistoryStore _quickConnectHistoryStore;
  late final ShortcutStore _shortcutStore;
  late final RdpSessionClient _sessionClient;

  ConnectionProfile? _activeProfile;
  RdpSessionController? _activeController;
  AudioStreamOpenedEvent? _initialAudioFormat;
  int? _activeWidth;
  int? _activeHeight;

  RdpSessionController? _pendingController;
  StreamSubscription<RdpSessionEvent>? _handshakeSub;
  bool _handshakeDialogOpen = false;
  int _connectionGeneration = 0;

  bool _androidInBackground = false;
  DateTime? _androidResumedAt;
  bool _reconnecting = false;
  ({ConnectionProfile profile, AuthCredentials? credentials, bool ephemeral})?
  _androidReconnect;

  @override
  void initState() {
    super.initState();
    final bool rustReady = RustLib.instance.initialized;
    _sessionClient = widget.sessionClient ??
        (rustReady
            ? const RustRdpSessionClient()
            : const DemoRdpSessionClient());
    _profileStore =
        widget.profileStore ?? ProfileStore(inMemoryOnly: !rustReady);
    _credentialVault =
        widget.credentialVault ?? CredentialVault(inMemoryOnly: !rustReady);
    _certTrustStore =
        widget.certTrustStore ?? CertTrustStore(inMemoryOnly: !rustReady);
    _savedCredentialStore = widget.savedCredentialStore ??
        SavedCredentialStore(inMemoryOnly: !rustReady);
    _quickConnectHistoryStore = widget.quickConnectHistoryStore ??
        QuickConnectHistoryStore(inMemoryOnly: !rustReady);

    _shortcutStore = rustReady ? ShortcutStore() : ShortcutStore.inMemory();
    unawaited(_loadStores());
    if (AndroidSessionService.isSupported) {
      final binding = WidgetsBinding.instance;
      binding.addObserver(this);
      if (binding.lifecycleState case final state?
          when state != AppLifecycleState.resumed) {
        didChangeAppLifecycleState(state);
      }
      unawaited(_registerAndroidDisconnectHandler());
    }
  }

  Future<void> _loadStores() async {
    await Future.wait([
      _profileStore.load(),
      _certTrustStore.load(),
      _savedCredentialStore.load(),
      _quickConnectHistoryStore.load(),
      _shortcutStore.load(),
    ]);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(AndroidSessionService.setDisconnectHandler(null));
    _androidReconnect = null;
    _shortcutStore.dispose();
    _handshakeSub?.cancel();
    _pendingController?.dispose();
    _activeController?.dispose();
    if (widget.profileStore == null) {
      _profileStore.dispose();
    }
    if (widget.certTrustStore == null) {
      _certTrustStore.dispose();
    }
    if (widget.savedCredentialStore == null) {
      _savedCredentialStore.dispose();
    }
    if (widget.quickConnectHistoryStore == null) {
      _quickConnectHistoryStore.dispose();
    }
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    switch (state) {
      case AppLifecycleState.hidden:
      case AppLifecycleState.paused:
      case AppLifecycleState.detached:
        _androidInBackground = true;
        _androidResumedAt = null;
      case AppLifecycleState.resumed:
        if (_androidInBackground) {
          _androidInBackground = false;
          _androidResumedAt = DateTime.now();
        }
        unawaited(_checkForAndroidReconnect());
      case AppLifecycleState.inactive:
        break;
    }
  }

  Future<void> _registerAndroidDisconnectHandler() async {
    try {
      await AndroidSessionService.setDisconnectHandler(
        _disconnectFromNotification,
      );
    } on PlatformException catch (error) {
      debugPrint('Could not check Android session notification: $error');
    }
  }

  Future<void> _disconnectFromNotification() async {
    if (!mounted) return;
    _androidReconnect = null;
    if (_reconnecting) {
      _connectionGeneration++;
      _reconnecting = false;
      await _cancelPendingHandshake();
      return;
    }
    final controller = _activeController;
    if (controller == null) return;
    try {
      await controller.disconnect();
    } finally {
      if (mounted && _activeController == controller) _endSession();
    }
  }

  Future<void> _checkForAndroidReconnect() async {
    // Consume a queued notification action before starting a replacement session.
    await _registerAndroidDisconnectHandler();
    final reconnect = _androidReconnect;
    if (!mounted ||
        reconnect == null ||
        _activeController != null ||
        WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      return;
    }
    await _startConnection(
      reconnect.profile,
      ephemeral: reconnect.ephemeral,
      isReconnect: true,
      reconnectCredentials: reconnect.credentials,
    );
  }

  Future<AuthCredentials?> _loadInitialCredentials(
    ConnectionProfile profile, {
    String? explicitPassword,
    required bool ephemeral,
  }) async {
    String? password = explicitPassword;
    String effectiveUsername = profile.username;
    String effectiveDomain = profile.domain;

    if ((password == null || password.isEmpty) &&
        profile.credentialId != null) {
      final linked = _savedCredentialStore.byId(profile.credentialId);
      if (linked != null) {
        password = await _credentialVault.loadVaultSecret(linked.id);
        if (linked.kind == CredentialKind.account) {
          if (effectiveUsername.isEmpty && linked.username.isNotEmpty) {
            effectiveUsername = linked.username;
          }
          if (effectiveDomain.isEmpty && linked.domain.isNotEmpty) {
            effectiveDomain = linked.domain;
          }
        }
      }
    }
    if ((password == null || password.isEmpty) &&
        profile.authMode == AuthMode.saved &&
        !ephemeral) {
      password = await _credentialVault.loadPassword(profile.id);
    }

    return (password != null && password.isNotEmpty)
        ? AuthCredentials(
            username: effectiveUsername,
            domain: effectiveDomain.isEmpty ? null : effectiveDomain,
            password: password,
          )
        : null;
  }

  Future<void> _startConnection(
    ConnectionProfile profile, {
    String? explicitPassword,
    required bool ephemeral,
    bool isReconnect = false,
    AuthCredentials? reconnectCredentials,
  }) async {
    final generation = ++_connectionGeneration;
    _androidReconnect = null;
    _reconnecting = isReconnect;
    final Size? viewPhysical = View.maybeOf(context)?.physicalSize;
    final Size mediaSize = MediaQuery.maybeSizeOf(context) ?? Size.zero;
    final double dpr = MediaQuery.maybeDevicePixelRatioOf(context) ?? 1.0;

    await _cancelPendingHandshake();
    // A retry uses the credentials that were accepted by the original session.
    var credentials = isReconnect
        ? reconnectCredentials
        : await _loadInitialCredentials(
            profile,
            explicitPassword: explicitPassword,
            ephemeral: ephemeral,
          );
    if (!mounted || generation != _connectionGeneration) return;

    final String? pinnedSha256 = _certTrustStore.getPinnedFingerprint(
      profile.host,
      profile.port,
    );

    final int effW;
    final int effH;
    if (profile.displayConfig.mode == DisplayMode.custom) {
      effW = profile.displayConfig.width;
      effH = profile.displayConfig.height;
    } else {
      int rawW = (viewPhysical != null && viewPhysical.width > 0)
          ? viewPhysical.width.round()
          : (mediaSize.width * dpr).round();
      int rawH = (viewPhysical != null && viewPhysical.height > 0)
          ? viewPhysical.height.round()
          : (mediaSize.height * dpr).round();
      if (rawW <= 0 || rawH <= 0) {
        effW = 1280;
        effH = 720;
      } else {
        if (profile.displayConfig.orientationLock == OrientationLock.landscape &&
            rawW < rawH) {
          final int tmp = rawW;
          rawW = rawH;
          rawH = tmp;
        } else if (profile.displayConfig.orientationLock ==
                OrientationLock.portrait &&
            rawW > rawH) {
          final int tmp = rawW;
          rawW = rawH;
          rawH = tmp;
        }
        final int maxShortEdge =
            switch (profile.displayConfig.effectiveProtocolBandwidth) {
          BandwidthMode.highQuality => 1080,
          BandwidthMode.balanced => 900,
          BandwidthMode.lowBandwidth => 720,
          BandwidthMode.custom => 900,
        };
        final int shortEdge = rawW < rawH ? rawW : rawH;
        if (shortEdge > maxShortEdge) {
          final double scaleDown = maxShortEdge / shortEdge;
          rawW = (rawW * scaleDown).round();
          rawH = (rawH * scaleDown).round();
        }
        effW = rawW.clamp(200, 8192) & ~3;
        effH = rawH.clamp(200, 8192) & ~3;
      }
    }
    final int effScale = (profile.displayConfig.scale * 100).round();
    final BandwidthMode effBw =
        profile.displayConfig.effectiveProtocolBandwidth;

    unawaited(
      const MethodChannel('dev.aer.rdp/display')
          .invokeMethod<void>('log', <String, Object?>{
        'message':
            'connect host=${profile.host}:${profile.port} size=${effW}x$effH audio=${profile.audioConfig.mode.jsonValue} fps=${profile.displayConfig.targetFps} bw=${profile.displayConfig.bandwidthMode.jsonValue}->${effBw.jsonValue}',
      }).catchError((_) {}),
    );

    final RdpSessionController controller;
    try {
      controller = await _sessionClient.connect(
        ConnectRequest(
          profile: profile,
          initialCredentials: credentials,
          pinnedCertSha256: pinnedSha256,
          effectiveWidth: effW,
          effectiveHeight: effH,
          effectiveScaleFactor: effScale,
          effectiveBandwidthMode: effBw,
        ),
      );
    } catch (error) {
      if (!isReconnect) rethrow;
      if (mounted && generation == _connectionGeneration) {
        _reconnecting = false;
        _showDisconnectReason('Could not reconnect: $error');
      }
      return;
    }

    if (!mounted || generation != _connectionGeneration) {
      controller.dispose();
      return;
    }

    _pendingController = controller;
    AudioStreamOpenedEvent? pendingAudio;
    bool handedOffToSession = false;

    _handshakeSub = controller.events.listen((event) {
      if (!mounted) return;
      if (!handedOffToSession && _pendingController != controller) return;
      if (handedOffToSession && _activeController != controller) return;
      switch (event) {
        case AudioStreamOpenedEvent():
          if (!handedOffToSession) {
            pendingAudio = event;
          } else {
            setState(() {
              _initialAudioFormat = event;
            });
          }
        case SessionStateChangedEvent(:final state):
          switch (state.phase) {
            case SessionPhase.certPrompt:
              if (handedOffToSession) break;
              final cert = state.certInfo;
              if (cert != null && !_handshakeDialogOpen) {
                unawaited(_promptCert(profile, controller, cert));
              }
            case SessionPhase.authPrompt:
              if (handedOffToSession) break;
              if (!_handshakeDialogOpen) {
                unawaited(
                  _promptAuth(profile, controller, state.authReason, (creds) {
                    credentials = creds;
                  }),
                );
              }
            case SessionPhase.active:
              if (handedOffToSession) break;
              handedOffToSession = true;
              _pendingController = null;
              _reconnecting = false;
              if (AndroidSessionService.isSupported && !isReconnect) {
                _androidResumedAt = null;
                _androidReconnect = (
                  profile: profile,
                  credentials: credentials,
                  ephemeral: ephemeral,
                );
              }
              if (!ephemeral) {
                unawaited(
                  _profileStore.markConnected(profile.id, DateTime.now().toUtc()),
                );
              }
              setState(() {
                _activeProfile = profile;
                _activeController = controller;
                _activeWidth = state.width > 0 ? state.width : effW;
                _activeHeight = state.height > 0 ? state.height : effH;
                _initialAudioFormat = pendingAudio;
              });
            case SessionPhase.disconnected:
              _handshakeSub?.cancel();
              _handshakeSub = null;
              if (handedOffToSession) {
                _onActiveSessionDisconnected(
                  controller,
                  state.disconnectReason,
                  state.cleanDisconnect,
                );
              } else {
                _pendingController = null;
                _reconnecting = false;
                controller.dispose();
                if (!state.cleanDisconnect) {
                  _showDisconnectReason(state.disconnectReason);
                }
              }
            case SessionPhase.connecting:
            case SessionPhase.reactivating:
              break;
          }
        case FrameUpdatedEvent():
        case CursorUpdatedEvent():
        case AudioVolumeChangedEvent():
          break;
      }
    });
  }

  Future<void> _cancelPendingHandshake() async {
    final sub = _handshakeSub;
    _handshakeSub = null;
    final pending = _pendingController;
    _pendingController = null;
    await sub?.cancel();
    if (pending != null) {
      await pending.disconnect();
      pending.dispose();
    }
  }

  Future<void> _promptCert(
    ConnectionProfile profile,
    RdpSessionController controller,
    CertInfo cert,
  ) async {
    final ctx = _navigatorKey.currentContext;
    if (ctx == null) return;
    _handshakeDialogOpen = true;
    final decision = await showDialog<CertTrustDecision>(
      context: ctx,
      barrierDismissible: false,
      builder: (dialogCtx) => CertTrustDialog(
        host: profile.host,
        port: profile.port,
        cert: cert,
        onDecision: (d) => Navigator.of(dialogCtx).pop(d),
      ),
    );
    _handshakeDialogOpen = false;
    if (!mounted || _pendingController != controller) return;
    final effective = decision ?? CertTrustDecision.reject;
    if (effective == CertTrustDecision.trustAlways) {
      await _certTrustStore.trustFingerprint(
        profile.host,
        profile.port,
        cert.sha256Hex,
      );
    }
    await controller.submitCertDecision(effective);
  }

  Future<void> _promptAuth(
    ConnectionProfile profile,
    RdpSessionController controller,
    String? reason,
    ValueChanged<AuthCredentials> onCredentialsSubmitted,
  ) async {
    final ctx = _navigatorKey.currentContext;
    if (ctx == null) return;
    _handshakeDialogOpen = true;
    final creds = await showDialog<AuthCredentials>(
      context: ctx,
      barrierDismissible: false,
      builder: (dialogCtx) => AuthPromptDialog(
        initialUsername: profile.username,
        initialDomain: profile.domain,
        reason: reason,
        savedCredentialStore: _savedCredentialStore,
        credentialVault: _credentialVault,
        onSubmit: (c) => Navigator.of(dialogCtx).pop(c),
        onCancel: () => Navigator.of(dialogCtx).pop(null),
      ),
    );
    _handshakeDialogOpen = false;
    if (!mounted || _pendingController != controller) return;
    if (creds == null) {
      _reconnecting = false;
      await _cancelPendingHandshake();
      return;
    }
    onCredentialsSubmitted(creds);
    await controller.submitCredentials(creds);
  }

  void _onSessionPageAttached() {
    _handshakeSub?.cancel();
    _handshakeSub = null;
  }

  void _onActiveSessionDisconnected(
    RdpSessionController controller,
    String reason,
    bool clean,
  ) {
    if (_activeController != controller) return;
    final resumedAt = _androidResumedAt;
    final canReconnect =
        !clean &&
        _androidReconnect != null &&
        (_androidInBackground ||
            (resumedAt != null &&
                DateTime.now().difference(resumedAt) <= _androidResumeGrace));
    if (!canReconnect) _androidReconnect = null;
    _endSession();
    if (canReconnect) {
      unawaited(_checkForAndroidReconnect());
    } else if (!clean) {
      _showDisconnectReason(reason);
    }
  }

  void _showDisconnectReason(String reason) {
    if (reason.isEmpty) return;
    _messengerKey.currentState?.showSnackBar(SnackBar(content: Text(reason)));
  }

  void _endSession() {
    _handshakeSub?.cancel();
    _handshakeSub = null;
    final old = _activeController;
    setState(() {
      _activeController = null;
      _activeProfile = null;
      _initialAudioFormat = null;
      _activeWidth = null;
      _activeHeight = null;
    });
    old?.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'aer-rdp',
      navigatorKey: _navigatorKey,
      scaffoldMessengerKey: _messengerKey,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF0B57D0)),
        useMaterial3: true,
      ),
      home: ListenableBuilder(listenable: _shortcutStore, builder: _buildHome),
    );
  }

  Widget _buildHome(BuildContext context, Widget? child) {
    final controller = _activeController;
    final profile = _activeProfile;
    if (controller != null && profile != null) {
      return SessionPage(
        key: ValueKey(controller),
        profile: profile,
        controller: controller,
        certTrustStore: _certTrustStore,
        initialAudioFormat: _initialAudioFormat,
        initialWidth: _activeWidth,
        initialHeight: _activeHeight,
        shortcutLayout: _shortcutStore.layout,
        onAttached: _onSessionPageAttached,
        onEnded: _endSession,
        onDisconnectRequested: () => _androidReconnect = null,
        onCredentialsSubmitted: (credentials) {
          final reconnect = _androidReconnect;
          if (_activeController == controller && reconnect != null) {
            _androidReconnect = (
              profile: profile,
              credentials: credentials,
              ephemeral: reconnect.ephemeral,
            );
          }
        },
        onDisconnected: (reason, clean) =>
            _onActiveSessionDisconnected(controller, reason, clean),
      );
    }
    if (!_shortcutStore.isLoaded) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    return ConnectionCenterPage(
      profileStore: _profileStore,
      credentialVault: _credentialVault,
      certTrustStore: _certTrustStore,
      savedCredentialStore: _savedCredentialStore,
      quickConnectHistoryStore: _quickConnectHistoryStore,
      shortcutStore: _shortcutStore,
      engineStatus: widget.engineStatus,
      onConnect:
          (profile, {String? explicitPassword, required bool ephemeral}) {
            _startConnection(
              profile,
              explicitPassword: explicitPassword,
              ephemeral: ephemeral,
            );
          },
    );
  }
}
