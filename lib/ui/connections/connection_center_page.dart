import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../models/connection_profile.dart';
import '../../models/profile_validator.dart';
import '../../services/cert_trust_store.dart';
import '../../services/credential_vault.dart';
import '../../services/profile_store.dart';
import '../../services/quick_connect_history_store.dart';
import '../../services/saved_credential_store.dart';
import '../../services/shortcut_store.dart';
import '../aer_keys.dart';
import '../common/adaptive_dialog.dart';
import 'credential_vault_dialog.dart';
import 'profile_form_dialog.dart';
import 'quick_connect_dialog.dart';
import 'shortcut_editor_dialog.dart';

typedef ConnectProfileCallback = void Function(
  ConnectionProfile profile, {
  String? explicitPassword,
  required bool ephemeral,
});

class ConnectionCenterPage extends StatefulWidget {
  const ConnectionCenterPage({
    super.key,
    required this.profileStore,
    required this.credentialVault,
    required this.certTrustStore,
    this.savedCredentialStore,
    this.quickConnectHistoryStore,
    this.shortcutStore,
    required this.engineStatus,
    required this.onConnect,
  });

  final ProfileStore profileStore;
  final CredentialVault credentialVault;
  final CertTrustStore certTrustStore;
  final SavedCredentialStore? savedCredentialStore;
  final QuickConnectHistoryStore? quickConnectHistoryStore;
  final ShortcutStore? shortcutStore;
  final String engineStatus;
  final ConnectProfileCallback onConnect;

  @override
  State<ConnectionCenterPage> createState() => _ConnectionCenterPageState();
}

class _ConnectionCenterPageState extends State<ConnectionCenterPage> {
  final TextEditingController _searchCtrl = TextEditingController();
  late SavedCredentialStore _fallbackCredentialStore;
  late QuickConnectHistoryStore _fallbackHistoryStore;
  final ShortcutStore _fallbackShortcutStore = ShortcutStore.inMemory();
  String _searchQuery = '';
  String? _selectedProfileId;
  String? _expandedCardId;
  String? _exportedJsonPreview;

  SavedCredentialStore get _credStore =>
      widget.savedCredentialStore ?? _fallbackCredentialStore;
  QuickConnectHistoryStore get _historyStore =>
      widget.quickConnectHistoryStore ?? _fallbackHistoryStore;

  @override
  void initState() {
    super.initState();
    _fallbackCredentialStore = SavedCredentialStore.inMemory();
    _fallbackHistoryStore = QuickConnectHistoryStore.inMemory();
    widget.profileStore.addListener(_onStoreChanged);
    widget.certTrustStore.addListener(_onStoreChanged);
    _credStore.addListener(_onStoreChanged);
    _historyStore.addListener(_onStoreChanged);
  }

  @override
  void didUpdateWidget(covariant ConnectionCenterPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.profileStore != widget.profileStore) {
      oldWidget.profileStore.removeListener(_onStoreChanged);
      widget.profileStore.addListener(_onStoreChanged);
    }
    if (oldWidget.certTrustStore != widget.certTrustStore) {
      oldWidget.certTrustStore.removeListener(_onStoreChanged);
      widget.certTrustStore.addListener(_onStoreChanged);
    }
    final oldCred = oldWidget.savedCredentialStore ?? _fallbackCredentialStore;
    if (oldCred != _credStore) {
      oldCred.removeListener(_onStoreChanged);
      _credStore.addListener(_onStoreChanged);
    }
    final oldHist =
        oldWidget.quickConnectHistoryStore ?? _fallbackHistoryStore;
    if (oldHist != _historyStore) {
      oldHist.removeListener(_onStoreChanged);
      _historyStore.addListener(_onStoreChanged);
    }
  }

  @override
  void dispose() {
    widget.profileStore.removeListener(_onStoreChanged);
    widget.certTrustStore.removeListener(_onStoreChanged);
    _credStore.removeListener(_onStoreChanged);
    _historyStore.removeListener(_onStoreChanged);
    _fallbackCredentialStore.dispose();
    _fallbackHistoryStore.dispose();
    _fallbackShortcutStore.dispose();
    _searchCtrl.dispose();
    super.dispose();
  }

  void _onStoreChanged() {
    if (mounted) {
      setState(() {});
    }
  }

  void _detachCredential(String deletedId) {
    widget.profileStore.detachCredentialId(deletedId);
    _historyStore.detachCredentialId(deletedId);
  }

  Future<void> _openCredentialVault() async {
    await showDialog<void>(
      context: context,
      builder: (_) => CredentialVaultDialog(
        savedCredentialStore: _credStore,
        credentialVault: widget.credentialVault,
        certTrustStore: widget.certTrustStore,
        onCredentialDeleted: _detachCredential,
      ),
    );
  }

  Future<void> _openShortcutEditor() {
    final store = widget.shortcutStore ?? _fallbackShortcutStore;
    return showDialog<void>(
      context: context,
      builder: (_) => ShortcutEditorDialog(shortcutStore: store),
    );
  }

  Future<void> _openAddProfile() async {
    final res = await showDialog<ProfileFormResult>(
      context: context,
      builder: (_) => ProfileFormDialog(
        onCredentialDeleted: _detachCredential,
        dockRows: (widget.shortcutStore ?? _fallbackShortcutStore).layout.dockRows,
        credentialVault: widget.credentialVault,
        certTrustStore: widget.certTrustStore,
        savedCredentialStore: _credStore,
      ),
    );
    if (res == null || !mounted) return;
    if (!await _saveProfile(res)) return;
    if (mounted) {
      setState(() => _selectedProfileId = res.profile.id);
    }
  }

  Future<void> _openEditProfile(ConnectionProfile profile) async {
    final res = await showDialog<ProfileFormResult>(
      context: context,
      builder: (_) => ProfileFormDialog(
        onCredentialDeleted: _detachCredential,
        dockRows: (widget.shortcutStore ?? _fallbackShortcutStore).layout.dockRows,
        existing: profile,
        credentialVault: widget.credentialVault,
        certTrustStore: widget.certTrustStore,
        savedCredentialStore: _credStore,
      ),
    );
    if (res == null || !mounted) return;
    await _saveProfile(res, existing: profile);
  }

  void _showStorageError() {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('凭据更新失败，请检查系统安全存储后重试。')),
    );
  }

  Future<bool> _saveProfile(
    ProfileFormResult res, {
    ConnectionProfile? existing,
  }) async {
    final store = widget.profileStore;
    final vault = widget.credentialVault;
    try {
      if (res.profile.credentialId == null && res.password.isNotEmpty) {
        await vault.savePassword(res.profile.id, res.password);
      } else if (existing != null &&
          (res.profile.credentialId != null || !res.preserveSavedPassword)) {
        await vault.deletePassword(res.profile.id);
      }
    } on CredentialStorageException {
      _showStorageError();
      return false;
    }
    await store.upsert(res.profile);
    return true;
  }

  Future<void> _deleteProfile(ConnectionProfile profile) async {
    final store = widget.profileStore;
    try {
      await widget.credentialVault.deletePassword(profile.id);
    } on CredentialStorageException {
      _showStorageError();
      return;
    }
    await store.delete(profile.id);
    if (!mounted) return;
    setState(() {
      if (_selectedProfileId == profile.id) {
        _selectedProfileId = null;
      }
      if (_expandedCardId == profile.id) {
        _expandedCardId = null;
      }
    });
  }

  Future<void> _openQuickConnect() async {
    final res = await showDialog<QuickConnectResult>(
      context: context,
      builder: (_) => QuickConnectDialog(
        historyStore: _historyStore,
        savedCredentialStore: _credStore,
        credentialVault: widget.credentialVault,
      ),
    );
    if (res == null || !mounted) return;

    final bool shouldSaveInlinePw = res.profile.credentialId == null &&
        res.rememberPassword &&
        res.password.isNotEmpty;
    final vault = widget.credentialVault;
    final savedIds = _historyStore.entries
        .where((entry) => entry.hasSavedPassword)
        .map((entry) => entry.id)
        .toSet();
    try {
      await _historyStore.recordConnection(
        host: res.profile.host,
        port: res.profile.port,
        username: res.profile.username,
        domain: res.profile.domain,
        credentialId: res.profile.credentialId,
        hasSavedPassword: shouldSaveInlinePw,
        beforeSave: (entry, evictedIds) async {
          for (final id in evictedIds.where(savedIds.contains)) {
            await vault.deleteQuickConnectPassword(id);
          }
          if (shouldSaveInlinePw) {
            await vault.saveQuickConnectPassword(entry.id, res.password);
          } else if (savedIds.contains(entry.id)) {
            await vault.deleteQuickConnectPassword(entry.id);
          }
        },
      );
    } on CredentialStorageException {
      _showStorageError();
      return;
    }

    if (!mounted) return;
    widget.onConnect(
      res.profile,
      explicitPassword: res.password.isNotEmpty ? res.password : null,
      ephemeral: true,
    );
  }

  Future<void> _exportProfiles() async {
    final jsonText = widget.profileStore.exportBundleJson();
    setState(() {
      _exportedJsonPreview = jsonText;
    });
    try {
      await Clipboard.setData(ClipboardData(text: jsonText));
    } catch (_) {
      // Clipboard may be unavailable in headless tests.
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Exported profiles JSON (no secrets)')),
    );
  }

  Future<void> _openImportDialog() async {
    await showDialog<void>(
      context: context,
      builder: (_) => _ImportProfilesDialog(
        onImport: (raw) => widget.profileStore.importBundleJson(raw),
        onErrorSnackBar: (errMsg) {
          if (mounted) {
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(content: Text(errMsg)),
            );
          }
        },
      ),
    );
  }

  Widget _buildProfileTile(ConnectionProfile profile, bool selected) {
    final bool expanded = _expandedCardId == profile.id;
    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      elevation: selected ? 2 : 0.5,
      child: InkWell(
        onTap: () => widget.onConnect(profile, ephemeral: false),
        onLongPress: () {
          setState(() {
            _expandedCardId = expanded ? null : profile.id;
            _selectedProfileId = profile.id;
          });
        },
        borderRadius: BorderRadius.circular(12),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  const Icon(Icons.desktop_windows_outlined),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          profile.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                        Text(
                          '${profile.host}:${profile.port}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: Theme.of(context).textTheme.bodySmall,
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    icon: Icon(
                      profile.favorite ? Icons.star : Icons.star_border,
                    ),
                    tooltip: 'Favorite',
                    visualDensity: VisualDensity.compact,
                    onPressed: () =>
                        widget.profileStore.toggleFavorite(profile.id),
                  ),
                  IconButton(
                    icon: const Icon(Icons.edit_outlined),
                    tooltip: 'Edit',
                    visualDensity: VisualDensity.compact,
                    onPressed: () => _openEditProfile(profile),
                  ),
                  IconButton(
                    icon: const Icon(Icons.delete_outline),
                    tooltip: 'Delete',
                    visualDensity: VisualDensity.compact,
                    onPressed: () => _deleteProfile(profile),
                  ),
                ],
              ),
              if (expanded)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.end,
                    children: [
                      TextButton(
                        onPressed: () =>
                            widget.onConnect(profile, ephemeral: false),
                        child: const Text('Connect'),
                      ),
                      TextButton(
                        onPressed: () => _openEditProfile(profile),
                        child: const Text('Edit'),
                      ),
                      TextButton(
                        onPressed: () => _deleteProfile(profile),
                        child: const Text('Delete'),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildListPane(List<ConnectionProfile> filtered) {
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 12, 12, 6),
          child: TextField(
            key: AerKeys.profileSearchField,
            controller: _searchCtrl,
            decoration: const InputDecoration(
              prefixIcon: Icon(Icons.search),
              hintText: 'Search profiles',
              border: OutlineInputBorder(),
              isDense: true,
            ),
            onChanged: (v) => setState(() => _searchQuery = v),
          ),
        ),
        if (_exportedJsonPreview != null)
          Card(
            margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            child: Padding(
              padding: const EdgeInsets.all(10),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      const Expanded(
                        child: Text(
                          'Exported JSON (no secrets)',
                          style: TextStyle(fontWeight: FontWeight.w600),
                        ),
                      ),
                      IconButton(
                        icon: const Icon(Icons.close, size: 18),
                        onPressed: () =>
                            setState(() => _exportedJsonPreview = null),
                      ),
                    ],
                  ),
                  SelectableText(
                    _exportedJsonPreview!,
                    maxLines: 4,
                    style: const TextStyle(fontSize: 11),
                  ),
                ],
              ),
            ),
          ),
        Expanded(
          child: filtered.isEmpty
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(Icons.desktop_windows_outlined, size: 52),
                        const SizedBox(height: 12),
                        Text(
                          widget.engineStatus,
                          textAlign: TextAlign.center,
                          style: Theme.of(context).textTheme.bodyMedium,
                        ),
                      ],
                    ),
                  ),
                )
              : ListView.builder(
                  itemCount: filtered.length,
                  itemBuilder: (ctx, idx) {
                    final p = filtered[idx];
                    return _buildProfileTile(p, p.id == _selectedProfileId);
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildDetailPane(ConnectionProfile? selected) {
    if (selected == null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.tune, size: 48),
            const SizedBox(height: 12),
            Text(
              'Select or add a connection profile',
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodyMedium,
            ),
          ],
        ),
      );
    }
    final isPinned = widget.certTrustStore
            .getPinnedFingerprint(selected.host, selected.port) !=
        null;
    final linkedCred = _credStore.byId(selected.credentialId);
    final String userSummary = linkedCred != null
        ? '${linkedCred.name}${selected.username.isNotEmpty ? " (${selected.username})" : ""}'
        : selected.username.isEmpty
            ? '(prompt)'
            : selected.domain.isEmpty
                ? selected.username
                : '${selected.domain}\\${selected.username}';
    final String displaySummary =
        selected.displayConfig.mode == DisplayMode.custom
            ? '${selected.displayConfig.mode.label} (${selected.displayConfig.width}x${selected.displayConfig.height} @ ${selected.displayConfig.scale}x)'
            : '自动适配 (${selected.displayConfig.resolutionMultiplier}×)';
    return SingleChildScrollView(
      padding: const EdgeInsets.all(24),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Connection Details',
            style: Theme.of(context).textTheme.headlineSmall,
          ),
          const SizedBox(height: 8),
          Text('Profile: ${selected.name}'),
          Text('Endpoint: ${selected.host}:${selected.port}'),
          Text('User: $userSummary'),
          Text('Security: ${selected.securityMode.label}'),
          Text('Display: $displaySummary'),
          Text('Orientation: ${selected.displayConfig.orientationLock.label}'),
          Text('Audio: ${selected.audioConfig.mode.label}'),
          Text(
            'Input: ${selected.inputConfig.defaultMode.label}'
            '${selected.inputConfig.swapButtons ? " (swapped)" : ""}',
          ),
          const SizedBox(height: 16),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              FilledButton.icon(
                onPressed: () => widget.onConnect(selected, ephemeral: false),
                icon: const Icon(Icons.play_arrow),
                label: const Text('Connect'),
              ),
              if (isPinned)
                OutlinedButton(
                  onPressed: () => widget.certTrustStore
                      .clearFingerprint(selected.host, selected.port),
                  child: const Text('Clear Trust'),
                ),
            ],
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final filtered = widget.profileStore.search(_searchQuery);
    ConnectionProfile? selected;
    if (filtered.isNotEmpty) {
      selected = filtered.firstWhere(
        (p) => p.id == _selectedProfileId,
        orElse: () => filtered.first,
      );
    }

    return Scaffold(
      key: AerKeys.connectionCenterPage,
      appBar: AppBar(
        title: const Text('aer-rdp'),
        actions: [
          IconButton(
            key: AerKeys.quickConnectButton,
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.bolt),
            tooltip: 'Quick Connect',
            onPressed: _openQuickConnect,
          ),
          IconButton(
            key: AerKeys.credentialVaultButton,
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.key_outlined),
            tooltip: '凭据与密钥库',
            onPressed: _openCredentialVault,
          ),
          IconButton(
            key: AerKeys.shortcutEditorButton,
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.keyboard_outlined),
            tooltip: '快捷键编辑',
            onPressed: _openShortcutEditor,
          ),
          IconButton(
            key: AerKeys.importProfilesButton,
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.file_upload_outlined),
            tooltip: 'Import JSON',
            onPressed: _openImportDialog,
          ),
          IconButton(
            key: AerKeys.exportProfilesButton,
            visualDensity: VisualDensity.compact,
            icon: const Icon(Icons.file_download_outlined),
            tooltip: 'Export JSON',
            onPressed: _exportProfiles,
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton(
        key: AerKeys.addProfileButton,
        onPressed: _openAddProfile,
        tooltip: 'Add Profile',
        child: const Icon(Icons.add),
      ),
      body: SafeArea(
        top: false,
        child: LayoutBuilder(
          builder: (context, constraints) {
            if (constraints.maxWidth >= 600) {
              return Row(
                children: [
                  Expanded(flex: 5, child: _buildListPane(filtered)),
                  const VerticalDivider(width: 1),
                  Expanded(flex: 6, child: _buildDetailPane(selected)),
                ],
              );
            }
            return _buildListPane(filtered);
          },
        ),
      ),
    );
  }
}

class _ImportProfilesDialog extends StatefulWidget {
  const _ImportProfilesDialog({
    required this.onImport,
    required this.onErrorSnackBar,
  });

  final Future<ProfileBundleValidationResult> Function(String raw) onImport;
  final ValueChanged<String> onErrorSnackBar;

  @override
  State<_ImportProfilesDialog> createState() => _ImportProfilesDialogState();
}

class _ImportProfilesDialogState extends State<_ImportProfilesDialog> {
  final TextEditingController _controller = TextEditingController();
  String? _dialogError;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final res = await widget.onImport(_controller.text);
    if (!res.isValid) {
      final errMsg = 'Invalid JSON: ${res.errors.first}';
      if (mounted) {
        setState(() => _dialogError = errMsg);
      }
      widget.onErrorSnackBar(errMsg);
      return;
    }
    if (mounted) {
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    return AdaptiveDialogShell(
      maxWidth: 460,
      title: const Text('Import Profiles (JSON v1)'),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _submit,
          child: const Text('Import'),
        ),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_dialogError != null) ...[
            Text(
              _dialogError!,
              style: TextStyle(
                color: Theme.of(context).colorScheme.error,
                fontSize: 13,
              ),
            ),
            const SizedBox(height: 8),
          ],
          TextField(
            controller: _controller,
            minLines: 3,
            maxLines: 6,
            decoration: const InputDecoration(
              labelText: 'Profile Bundle JSON',
              border: OutlineInputBorder(),
            ),
          ),
        ],
      ),
    );
  }
}
