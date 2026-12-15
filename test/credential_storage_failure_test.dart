import 'package:aer_rdp/models/saved_credential.dart';
import 'package:aer_rdp/services/credential_vault.dart';
import 'package:aer_rdp/services/quick_connect_history_store.dart';
import 'package:aer_rdp/services/saved_credential_store.dart';
import 'package:aer_rdp/ui/connections/credential_vault_dialog.dart';
import 'package:aer_rdp/ui/connections/quick_connect_dialog.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _TestBackend implements SecretStorageBackend {
  final values = <String, String>{};
  bool unavailable = false;

  @override
  Future<void> write({required String key, required String value}) async {
    if (unavailable) throw PlatformException(code: 'locked');
    values[key] = value;
  }

  @override
  Future<String?> read({required String key}) async {
    if (unavailable) throw MissingPluginException();
    return values[key];
  }

  @override
  Future<void> delete({required String key}) async {
    if (unavailable) throw PlatformException(code: 'locked');
    values.remove(key);
  }
}

void main() {
  late _TestBackend backend;
  late CredentialVault vault;

  setUp(() {
    backend = _TestBackend();
    vault = CredentialVault(backend: backend);
  });

  test('a failed read does not switch future changes to memory only', () async {
    await vault.savePassword('profile', 'test-original');
    expect(await vault.loadPassword('missing'), isNull);
    backend.unavailable = true;
    await expectLater(
      vault.loadPassword('profile'),
      throwsA(isA<CredentialStorageException>()),
    );
    await expectLater(
      vault.savePassword('profile', 'test-replacement'),
      throwsA(isA<CredentialStorageException>()),
    );
    await expectLater(
      vault.deletePassword('profile'),
      throwsA(isA<CredentialStorageException>()),
    );
    backend.unavailable = false;
    expect(await vault.loadPassword('profile'), 'test-original');
    await vault.deletePassword('profile');
    expect(backend.values, isEmpty);
  });

  testWidgets('failed history read never submits an empty password', (tester) async {
    final history = QuickConnectHistoryStore.inMemory();
    addTearDown(history.dispose);
    final (entry, _) = await history.recordConnection(
      host: '192.0.2.1',
      port: 3389,
      hasSavedPassword: true,
    );
    await vault.saveQuickConnectPassword(entry.id, 'test-quick');
    await tester.pumpWidget(
      MaterialApp(
        home: QuickConnectDialog(historyStore: history, credentialVault: vault),
      ),
    );
    backend.unavailable = true;
    await tester.tap(find.byTooltip('直接连接'));
    await tester.pumpAndSettle();
    expect(find.textContaining('密码读取失败'), findsOneWidget);
    expect(find.byType(QuickConnectDialog), findsOneWidget);
    expect(history.entries.single.hasSavedPassword, isTrue);
    backend.unavailable = false;
    expect(await vault.loadQuickConnectPassword(entry.id), 'test-quick');
  });

  testWidgets('failed vault reads block reveal, copy and editing', (tester) async {
    final store = SavedCredentialStore.inMemory([
      SavedCredential(id: 'account', name: 'Demo', updatedAt: DateTime.utc(2026)),
    ]);
    addTearDown(store.dispose);
    await vault.saveVaultSecret('account', 'test-vault');
    await tester.pumpWidget(
      MaterialApp(
        home: CredentialVaultDialog(
          credentialVault: vault,
          savedCredentialStore: store,
        ),
      ),
    );
    backend.unavailable = true;
    for (final action in ['查看内容', '复制密码/密钥', '编辑']) {
      await tester.tap(find.byTooltip(action));
      await tester.pumpAndSettle();
      expect(find.textContaining('凭据读取失败'), findsOneWidget);
      expect(find.byTooltip('隐藏内容'), findsNothing);
      expect(find.byType(TextField), findsNothing);
    }
    backend.unavailable = false;
    await tester.tap(find.byTooltip('查看内容'));
    await tester.pumpAndSettle();
    expect(find.textContaining('凭据读取失败'), findsNothing);
    expect(find.byTooltip('隐藏内容'), findsOneWidget);
  });

  testWidgets('failed deletion keeps the vault entry and its bindings',
      (tester) async {
    final store = SavedCredentialStore.inMemory([
      SavedCredential(id: 'account', name: 'Demo', updatedAt: DateTime.utc(2026)),
    ]);
    addTearDown(store.dispose);
    await vault.saveVaultSecret('account', 'test-vault');
    final deleted = <String>[];
    await tester.pumpWidget(
      MaterialApp(
        home: CredentialVaultDialog(
          credentialVault: vault,
          savedCredentialStore: store,
          onCredentialDeleted: deleted.add,
        ),
      ),
    );
    backend.unavailable = true;
    await tester.tap(find.byTooltip('删除'));
    await tester.pumpAndSettle();
    expect(find.textContaining('凭据删除失败'), findsOneWidget);
    expect(store.byId('account'), isNotNull);
    expect(deleted, isEmpty);
    backend.unavailable = false;
    await tester.tap(find.byTooltip('删除'));
    await tester.pumpAndSettle();
    expect(find.textContaining('凭据删除失败'), findsNothing);
    expect(store.items, isEmpty);
    expect(backend.values, isEmpty);
    expect(deleted, ['account']);
  });

  testWidgets('clearing history keeps records whose passwords cannot be removed',
      (tester) async {
    final history = QuickConnectHistoryStore.inMemory();
    addTearDown(history.dispose);
    final (entry, _) = await history.recordConnection(
      host: '192.0.2.1',
      port: 3389,
      hasSavedPassword: true,
    );
    await vault.saveQuickConnectPassword(entry.id, 'test-quick');
    await tester.pumpWidget(
      MaterialApp(
        home: QuickConnectDialog(historyStore: history, credentialVault: vault),
      ),
    );
    backend.unavailable = true;
    await tester.tap(find.text('清空'));
    await tester.pumpAndSettle();
    expect(find.textContaining('密码删除失败'), findsOneWidget);
    expect(history.entries.single.id, entry.id);
    backend.unavailable = false;
    await tester.tap(find.text('清空'));
    await tester.pumpAndSettle();
    expect(history.entries, isEmpty);
    expect(backend.values, isEmpty);
  });

  test('a failed eviction leaves the previous endpoint available', () async {
    final history = QuickConnectHistoryStore(inMemoryOnly: true, maxEntries: 1);
    addTearDown(history.dispose);
    final (entry, _) = await history.recordConnection(
      host: '192.0.2.1',
      port: 3389,
      hasSavedPassword: true,
    );
    await vault.saveQuickConnectPassword(entry.id, 'test-quick');
    backend.unavailable = true;
    await expectLater(
      history.recordConnection(
        host: '192.0.2.2',
        port: 3389,
        beforeSave: (_, ids) => vault.deleteQuickConnectPassword(ids.single),
      ),
      throwsA(isA<CredentialStorageException>()),
    );
    expect(history.entries.single.id, entry.id);
    expect(backend.values, isNotEmpty);
  });
}
