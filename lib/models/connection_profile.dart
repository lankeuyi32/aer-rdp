import 'dart:convert';

enum AuthMode {
  saved('saved', 'Saved'),
  prompt('prompt', 'Prompt');

  const AuthMode(this.jsonValue, this.label);
  final String jsonValue;
  final String label;

  static AuthMode? fromJson(Object? raw) {
    for (final mode in values) {
      if (mode.jsonValue == raw) return mode;
    }
    return null;
  }
}

enum SecurityMode {
  auto('auto', 'Auto'),
  nla('nla', 'NLA'),
  tls('tls', 'TLS');

  const SecurityMode(this.jsonValue, this.label);
  final String jsonValue;
  final String label;

  static SecurityMode? fromJson(Object? raw) {
    for (final mode in values) {
      if (mode.jsonValue == raw) return mode;
    }
    return null;
  }
}

enum DisplayMode {
  matchDevice('matchDevice', 'Match Device'),
  custom('custom', 'Custom');

  const DisplayMode(this.jsonValue, this.label);
  final String jsonValue;
  final String label;

  static DisplayMode? fromJson(Object? raw) {
    for (final mode in values) {
      if (mode.jsonValue == raw) return mode;
    }
    return null;
  }
}

enum OrientationLock {
  auto('auto', 'Auto'),
  landscape('landscape', 'Landscape'),
  portrait('portrait', 'Portrait');

  const OrientationLock(this.jsonValue, this.label);
  final String jsonValue;
  final String label;

  static OrientationLock? fromJson(Object? raw) {
    for (final lock in values) {
      if (lock.jsonValue == raw) return lock;
    }
    return null;
  }
}

enum BandwidthMode {
  balanced('balanced', 'Balanced'),
  highQuality('highQuality', 'High'),
  lowBandwidth('lowBandwidth', 'Saver'),
  custom('custom', 'Custom');

  const BandwidthMode(this.jsonValue, this.label);
  final String jsonValue;
  final String label;

  static BandwidthMode? fromJson(Object? raw) {
    for (final mode in values) {
      if (mode.jsonValue == raw) return mode;
    }
    return null;
  }
}

enum AudioMode {
  local('local', 'Local'),
  remote('remote', 'Remote'),
  off('off', 'Off');

  const AudioMode(this.jsonValue, this.label);
  final String jsonValue;
  final String label;

  static AudioMode? fromJson(Object? raw) {
    for (final mode in values) {
      if (mode.jsonValue == raw) return mode;
    }
    return null;
  }
}

enum InputMode {
  directTouch('directTouch', 'Direct Touch'),
  pointer('pointer', 'Pointer');

  const InputMode(this.jsonValue, this.label);
  final String jsonValue;
  final String label;

  static InputMode? fromJson(Object? raw) {
    for (final mode in values) {
      if (mode.jsonValue == raw) return mode;
    }
    return null;
  }
}

enum TextInputMode {
  scancode('scancode', 'Scancode'),
  unicode('unicode', 'Unicode');

  const TextInputMode(this.jsonValue, this.label);
  final String jsonValue;
  final String label;

  static TextInputMode? fromJson(Object? raw) {
    for (final mode in values) {
      if (mode.jsonValue == raw) return mode;
    }
    return null;
  }
}

class DisplayConfig {
  const DisplayConfig({
    this.mode = DisplayMode.matchDevice,
    this.width = 1280,
    this.height = 720,
    this.scale = 1.0,
    this.resolutionMultiplier = 1.0,
    this.orientationLock = OrientationLock.auto,
    this.targetFps = 60,
    this.bandwidthMode = BandwidthMode.balanced,
    this.maxBandwidthMbps = 15,
    this.stretchToFill = false,
    this.networkAutoDetect = false,
    this.hardwareDecode = true,
  });

  factory DisplayConfig.fromJson(Map<String, Object?> json) {
    return DisplayConfig(
      mode: DisplayMode.fromJson(json['mode'])!,
      width: json['width'] as int,
      height: json['height'] as int,
      scale: (json['scale'] as num).toDouble(),
      resolutionMultiplier: (json['resolutionMultiplier'] as num?)?.toDouble() ?? 1.0,
      orientationLock: OrientationLock.fromJson(json['orientationLock'])!,
      targetFps: (json['targetFps'] as int?) ?? 60,
      bandwidthMode:
          BandwidthMode.fromJson(json['bandwidthMode']) ?? BandwidthMode.balanced,
      maxBandwidthMbps: (json['maxBandwidthMbps'] as int?) ?? 15,
      stretchToFill:
          json.containsKey('stretchToFill') ? json['stretchToFill'] as bool : true,
      networkAutoDetect: json['networkAutoDetect'] as bool? ?? false,
      hardwareDecode: json['hardwareDecode'] as bool? ?? true,
    );
  }

  final DisplayMode mode;
  final int width;
  final int height;
  final double scale;
  final double resolutionMultiplier;
  static bool validMultiplier(Object? value) =>
      value is num && value.isFinite && value >= 0.5 && value <= 3;
  final OrientationLock orientationLock;
  final int targetFps;
  final BandwidthMode bandwidthMode;
  final int maxBandwidthMbps;
  final bool stretchToFill;
  final bool networkAutoDetect;
  final bool hardwareDecode;

  BandwidthMode get effectiveProtocolBandwidth {
    if (bandwidthMode != BandwidthMode.custom) {
      return bandwidthMode;
    }
    if (maxBandwidthMbps >= 20) {
      return BandwidthMode.highQuality;
    }
    if (maxBandwidthMbps <= 5) {
      return BandwidthMode.lowBandwidth;
    }
    return BandwidthMode.balanced;
  }

  DisplayConfig copyWith({
    DisplayMode? mode,
    int? width,
    int? height,
    double? scale,
    double? resolutionMultiplier,
    OrientationLock? orientationLock,
    int? targetFps,
    BandwidthMode? bandwidthMode,
    int? maxBandwidthMbps,
    bool? stretchToFill,
    bool? networkAutoDetect,
    bool? hardwareDecode,
  }) {
    return DisplayConfig(
      mode: mode ?? this.mode,
      width: width ?? this.width,
      height: height ?? this.height,
      scale: scale ?? this.scale,
      resolutionMultiplier: resolutionMultiplier ?? this.resolutionMultiplier,
      orientationLock: orientationLock ?? this.orientationLock,
      targetFps: targetFps ?? this.targetFps,
      bandwidthMode: bandwidthMode ?? this.bandwidthMode,
      maxBandwidthMbps: maxBandwidthMbps ?? this.maxBandwidthMbps,
      stretchToFill: stretchToFill ?? this.stretchToFill,
      networkAutoDetect: networkAutoDetect ?? this.networkAutoDetect,
      hardwareDecode: hardwareDecode ?? this.hardwareDecode,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'mode': mode.jsonValue,
        'width': width,
        'height': height,
        'scale': scale,
        'resolutionMultiplier': resolutionMultiplier,
        'orientationLock': orientationLock.jsonValue,
        'targetFps': targetFps,
        'bandwidthMode': bandwidthMode.jsonValue,
        'maxBandwidthMbps': maxBandwidthMbps,
        'stretchToFill': stretchToFill,
        'networkAutoDetect': networkAutoDetect,
        'hardwareDecode': hardwareDecode,
      };

  @override
  bool operator ==(Object other) =>
      other is DisplayConfig &&
      other.mode == mode &&
      other.width == width &&
      other.height == height &&
      other.scale == scale &&
      other.resolutionMultiplier == resolutionMultiplier &&
      other.orientationLock == orientationLock &&
      other.targetFps == targetFps &&
      other.bandwidthMode == bandwidthMode &&
      other.maxBandwidthMbps == maxBandwidthMbps &&
      other.stretchToFill == stretchToFill &&
      other.networkAutoDetect == networkAutoDetect &&
      other.hardwareDecode == hardwareDecode;

  @override
  int get hashCode => Object.hash(
        mode,
        width,
        height,
        scale,
        resolutionMultiplier,
        orientationLock,
        targetFps,
        bandwidthMode,
        maxBandwidthMbps,
        stretchToFill,
        networkAutoDetect,
        hardwareDecode,
      );
}

class AudioConfig {
  const AudioConfig({this.mode = AudioMode.local});

  final AudioMode mode;

  AudioConfig copyWith({AudioMode? mode}) {
    return AudioConfig(mode: mode ?? this.mode);
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'mode': mode.jsonValue,
      };
}

class InputConfig {
  const InputConfig({
    this.defaultMode = InputMode.directTouch,
    this.swapButtons = false,
    this.textInputMode = TextInputMode.unicode,
  });

  final InputMode defaultMode;
  final bool swapButtons;
  final TextInputMode textInputMode;

  InputConfig copyWith({
    InputMode? defaultMode,
    bool? swapButtons,
    TextInputMode? textInputMode,
  }) {
    return InputConfig(
      defaultMode: defaultMode ?? this.defaultMode,
      swapButtons: swapButtons ?? this.swapButtons,
      textInputMode: textInputMode ?? this.textInputMode,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'defaultMode': defaultMode.jsonValue,
        'swapButtons': swapButtons,
        'textInputMode': textInputMode.jsonValue,
      };
}

class ConnectionProfile {
  const ConnectionProfile({
    required this.id,
    required this.name,
    required this.host,
    this.port = 3389,
    this.username = '',
    this.domain = '',
    this.credentialId,
    this.authMode = AuthMode.prompt,
    this.securityMode = SecurityMode.auto,
    this.displayConfig = const DisplayConfig(),
    this.audioConfig = const AudioConfig(),
    this.inputConfig = const InputConfig(),
    this.favorite = false,
    this.lastConnectedAt,
  });

  final String id;
  final String name;
  final String host;
  final int port;
  final String username;
  final String domain;
  final String? credentialId;
  final AuthMode authMode;
  final SecurityMode securityMode;
  final DisplayConfig displayConfig;
  final AudioConfig audioConfig;
  final InputConfig inputConfig;
  final bool favorite;
  final DateTime? lastConnectedAt;

  ConnectionProfile copyWith({
    String? id,
    String? name,
    String? host,
    int? port,
    String? username,
    String? domain,
    String? credentialId,
    bool clearCredentialId = false,
    AuthMode? authMode,
    SecurityMode? securityMode,
    DisplayConfig? displayConfig,
    AudioConfig? audioConfig,
    InputConfig? inputConfig,
    bool? favorite,
    DateTime? lastConnectedAt,
    bool clearLastConnectedAt = false,
  }) {
    return ConnectionProfile(
      id: id ?? this.id,
      name: name ?? this.name,
      host: host ?? this.host,
      port: port ?? this.port,
      username: username ?? this.username,
      domain: domain ?? this.domain,
      credentialId:
          clearCredentialId ? null : (credentialId ?? this.credentialId),
      authMode: authMode ?? this.authMode,
      securityMode: securityMode ?? this.securityMode,
      displayConfig: displayConfig ?? this.displayConfig,
      audioConfig: audioConfig ?? this.audioConfig,
      inputConfig: inputConfig ?? this.inputConfig,
      favorite: favorite ?? this.favorite,
      lastConnectedAt: clearLastConnectedAt
          ? null
          : (lastConnectedAt ?? this.lastConnectedAt),
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'id': id,
        'name': name,
        'host': host,
        'port': port,
        'username': username,
        'domain': domain,
        if (credentialId != null) 'credentialId': credentialId,
        'authMode': authMode.jsonValue,
        'securityMode': securityMode.jsonValue,
        'displayConfig': displayConfig.toJson(),
        'audioConfig': audioConfig.toJson(),
        'inputConfig': inputConfig.toJson(),
        'favorite': favorite,
        'lastConnectedAt': lastConnectedAt?.toUtc().toIso8601String(),
      };
}

class ProfileBundleV1 {
  const ProfileBundleV1({
    this.version = currentVersion,
    required this.profiles,
  });

  static const int currentVersion = 1;

  final int version;
  final List<ConnectionProfile> profiles;

  Map<String, Object?> toJson() => <String, Object?>{
        'version': version,
        'profiles': profiles.map((p) => p.toJson()).toList(growable: false),
      };

  String toPrettyJson() => const JsonEncoder.withIndent('  ').convert(toJson());
}
