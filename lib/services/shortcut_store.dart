import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import '../models/shortcut_config.dart';

typedef ShortcutDirectoryProvider = Future<Directory> Function();

class ShortcutStore extends ChangeNotifier {
  ShortcutStore({ShortcutDirectoryProvider? directoryProvider})
    : _directoryProvider = directoryProvider ?? getApplicationSupportDirectory,
      _layout = ShortcutLayout.defaults();

  ShortcutStore.inMemory([ShortcutLayout? initial])
    : _directoryProvider = null,
      _layout = initial ?? ShortcutLayout.defaults(),
      _loaded = true;

  static const _version = 1;

  final ShortcutDirectoryProvider? _directoryProvider;
  ShortcutLayout _layout;
  bool _loaded = false;
  bool _disposed = false;
  Future<void> _pending = Future<void>.value();

  ShortcutLayout get layout => _layout;
  bool get isLoaded => _loaded;

  Future<File?> _resolveStorageFile() async {
    final provider = _directoryProvider;
    if (provider == null) return null;
    try {
      final dir = await provider();
      return File(
        '${dir.path}${Platform.pathSeparator}shortcuts_v$_version.json',
      );
    } on MissingPluginException {
      return null;
    } on UnimplementedError {
      return null;
    } on UnsupportedError {
      return null;
    }
  }

  Future<void> _enqueue(Future<void> Function() action) {
    final result = _pending.then((_) => action());
    _pending = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  Future<void> load() => _enqueue(() async {
    final file = await _resolveStorageFile();
    var layout = _layout;
    if (file != null) {
      layout = ShortcutLayout.defaults();
      try {
        if (await file.exists()) {
          final decoded = jsonDecode(await file.readAsString());
          if (decoded is Map<String, Object?> &&
              decoded['version'] == _version) {
            layout = ShortcutLayout.fromJson(decoded);
          }
        }
      } on FormatException {
        // Fall back to the built-in shortcuts when the saved layout is invalid.
      } on FileSystemException {
        // The built-in shortcuts remain available if the file cannot be read.
      }
    }
    _setLayout(layout);
  });

  Future<void> saveLayout(ShortcutLayout layout) => _enqueue(() async {
    final file = await _resolveStorageFile();
    if (file != null) {
      await file.parent.create(recursive: true);
      final tempDirectory = await file.parent.createTemp('.shortcuts-');
      final tempFile = File(
        '${tempDirectory.path}${Platform.pathSeparator}layout.tmp',
      );
      try {
        final json = const JsonEncoder.withIndent(
          '  ',
        ).convert({'version': _version, ...layout.toJson()});
        await tempFile.writeAsString(json, flush: true);
        await tempFile.rename(file.path);
      } finally {
        try {
          await tempDirectory.delete(recursive: true);
        } on FileSystemException {
          // A cleanup failure does not change the result of the atomic write.
        }
      }
    }
    _setLayout(layout);
  });

  Future<void> resetToDefaults() => saveLayout(ShortcutLayout.defaults());

  void _setLayout(ShortcutLayout layout) {
    _layout = layout;
    _loaded = true;
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}
