import 'dart:io';

import 'package:aer_rdp/models/connection_profile.dart';
import 'package:aer_rdp/models/saved_credential.dart';
import 'package:aer_rdp/models/shortcut_config.dart';
import 'package:aer_rdp/services/cert_trust_store.dart';
import 'package:aer_rdp/services/credential_vault.dart';
import 'package:aer_rdp/services/profile_store.dart';
import 'package:aer_rdp/services/quick_connect_history_store.dart';
import 'package:aer_rdp/services/saved_credential_store.dart';
import 'package:aer_rdp/services/scancode_mapper.dart';
import 'package:aer_rdp/services/shortcut_store.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('ProfileStore', () {
    test('persists atomically, sorts favorites & recents, and searches safely',
        () async {
      final tmp = await Directory.systemTemp.createTemp('aer_rdp_profile_test_');
      addTearDown(() => tmp.delete(recursive: true));

      final store = ProfileStore(directoryProvider: () async => tmp);
      await store.load();
      expect(store.profiles, isEmpty);

      await store.upsert(
        const ConnectionProfile(id: '1', name: 'Zebra', host: '10.0.0.1'),
      );
      await store.upsert(
        ConnectionProfile(
          id: '2',
          name: 'Alpha Recent',
          host: '10.0.0.2',
          lastConnectedAt: DateTime.utc(2026, 11, 26, 10, 0),
        ),
      );
      await store.upsert(
        const ConnectionProfile(
          id: '3',
          name: 'Beta Fav',
          host: '10.0.0.3',
          favorite: true,
        ),
      );

      expect(
        store.profiles.map((p) => p.id).toList(),
        <String>['3', '2', '1'],
      );
      expect(store.search('.*+?[]()'), isEmpty);
      expect(store.search('alpha').map((p) => p.id), <String>['2']);

      final reloaded = ProfileStore(directoryProvider: () async => tmp);
      await reloaded.load();
      expect(reloaded.profiles, hasLength(3));
      expect(reloaded.byId('3')?.favorite, isTrue);

      await reloaded.delete('1');
      expect(reloaded.byId('1'), isNull);
    });

    test('backs up corrupted JSON file and initializes cleanly', () async {
      final tmp = await Directory.systemTemp.createTemp('aer_rdp_corrupt_test_');
      addTearDown(() => tmp.delete(recursive: true));

      final jsonFile = File('${tmp.path}${Platform.pathSeparator}profiles_v1.json');
      await jsonFile.writeAsString('{corrupt json');

      final store = ProfileStore(directoryProvider: () async => tmp);
      await store.load();
      expect(store.profiles, isEmpty);
      final files = await tmp.list().toList();
      expect(files.any((f) => f.path.contains('.corrupt.')), isTrue);
    });
  });

  test(
    'ShortcutStore serializes saves and restores defaults for corrupt JSON',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'aer_rdp_shortcuts_test_',
      );
      addTearDown(() => directory.delete(recursive: true));
      final store = ShortcutStore(directoryProvider: () async => directory);
      final reloaded = ShortcutStore(directoryProvider: () async => directory);
      addTearDown(store.dispose);
      addTearDown(reloaded.dispose);
      final defaults = ShortcutLayout.defaults();
      await store.load();
      expect(store.layout.toJson(), defaults.toJson());

      final custom = ShortcutLayout(
        items: [
          ShortcutItem(
            id: 'win-del',
            label: 'Win+Del',
            placement: ShortcutPlacement.tray,
            keys: [
              StickyModifier.win.scancode,
              const ScancodeSpec(0x53, extended: true),
            ],
          ),
          defaults.dockItems.first,
        ],
      );
      await Future.wait([store.resetToDefaults(), store.saveLayout(custom)]);
      await reloaded.load();
      expect(reloaded.layout.toJson(), custom.toJson());
      expect(reloaded.layout.dockItems.single.label, 'Esc');
      expect(reloaded.layout.trayItems.single.keys, custom.items.first.keys);

      final file = await directory.list().single;
      await File(file.path).writeAsString('{incomplete');
      await reloaded.load();
      expect(reloaded.layout.toJson(), defaults.toJson());
    },
  );

  group('CredentialVault & CertTrustStore', () {
    test('CredentialVault saves, loads, and deletes secrets in memory',
        () async {
      final vault = CredentialVault.inMemory();
      expect(await vault.loadPassword('p1'), isNull);
      await vault.savePassword('p1', 's3cr3t');
      expect(await vault.loadPassword('p1'), 's3cr3t');
      await vault.deletePassword('p1');
      expect(await vault.loadPassword('p1'), isNull);
    });

    test('CertTrustStore normalizes pins, persists, and clears', () async {
      final tmp = await Directory.systemTemp.createTemp('aer_rdp_cert_test_');
      addTearDown(() => tmp.delete(recursive: true));

      const fp =
          'A1:B2:C3:D4:E5:F6:07:18:29:3A:4B:5C:6D:7E:8F:90:11:22:33:44:55:66:77:88:99:AA:BB:CC:DD:EE:FF:00';
      final store = CertTrustStore(directoryProvider: () async => tmp);
      await store.load();
      await store.trustFingerprint('Example.COM', 3389, 'sha256:$fp');

      final reloaded = CertTrustStore(directoryProvider: () async => tmp);
      await reloaded.load();
      expect(
        reloaded.getPinnedFingerprint('example.com', 3389),
        'a1b2c3d4e5f60718293a4b5c6d7e8f90112233445566778899aabbccddeeff00',
      );
      await reloaded.clearFingerprint('example.com', 3389);
      expect(reloaded.getPinnedFingerprint('example.com', 3389), isNull);
    });

    test(
        'SavedCredentialStore & QuickConnectHistoryStore persist metadata without plaintext secrets',
        () async {
      final tmp = await Directory.systemTemp.createTemp('aer_rdp_vault_hist_');
      addTearDown(() => tmp.delete(recursive: true));

      final vault = CredentialVault.inMemory();
      final credStore =
          SavedCredentialStore(directoryProvider: () async => tmp);
      await credStore.load();
      await credStore.upsert(
        SavedCredential(
          id: 'c-acc',
          name: '主力账号',
          kind: CredentialKind.account,
          username: 'aer',
          domain: 'WORKGROUP',
          note: 'Win11',
          updatedAt: DateTime.utc(2026, 11, 27, 6, 0),
        ),
      );
      await vault.saveVaultSecret('c-acc', 'SuperSecret#1');
      await credStore.upsert(
        SavedCredential(
          id: 'c-key',
          name: 'SSH 恢复密钥',
          kind: CredentialKind.secretKey,
          note: 'ed25519',
          updatedAt: DateTime.utc(2026, 11, 27, 6, 5),
        ),
      );
      await vault.saveVaultSecret('c-key', 'ssh-ed25519 AAAAC3Nza...');

      final credJson = await File(
        '${tmp.path}${Platform.pathSeparator}saved_credentials_v1.json',
      ).readAsString();
      expect(credJson.contains('SuperSecret#1'), isFalse);
      expect(credJson.contains('AAAAC3Nza'), isFalse);

      final reloadedCreds =
          SavedCredentialStore(directoryProvider: () async => tmp);
      await reloadedCreds.load();
      expect(reloadedCreds.items, hasLength(2));
      expect(reloadedCreds.items.first.id, 'c-key');
      expect(await vault.loadVaultSecret('c-acc'), 'SuperSecret#1');

      final histStore =
          QuickConnectHistoryStore(directoryProvider: () async => tmp);
      await histStore.load();
      final (e1, _) = await histStore.recordConnection(
        host: '192.168.1.50',
        port: 3389,
        username: 'admin',
        hasSavedPassword: true,
        connectedAt: DateTime.utc(2026, 11, 27, 6, 10),
      );
      await vault.saveQuickConnectPassword(e1.id, 'QuickPass!');
      // Reconnecting to same host:port deduplicates and updates username.
      final (e1Updated, _) = await histStore.recordConnection(
        host: '192.168.1.50',
        port: 3389,
        username: 'aer',
        hasSavedPassword: true,
        connectedAt: DateTime.utc(2026, 11, 27, 6, 20),
      );
      expect(e1Updated.id, e1.id);
      expect(histStore.entries, hasLength(1));
      expect(histStore.entries.single.username, 'aer');

      final histJson = await File(
        '${tmp.path}${Platform.pathSeparator}quick_connect_history_v1.json',
      ).readAsString();
      expect(histJson.contains('QuickPass!'), isFalse);

      final reloadedHist =
          QuickConnectHistoryStore(directoryProvider: () async => tmp);
      await reloadedHist.load();
      expect(reloadedHist.entries, hasLength(1));
      expect(reloadedHist.entries.single.host, '192.168.1.50');
    });
  });
}
