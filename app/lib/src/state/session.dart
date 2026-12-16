import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';

import '../rust/api/client.dart';
import '../rust/api/types.dart';
import 'calls.dart';
import 'push.dart';
import 'sync_lifecycle.dart';

const _sessionKey = 'session';
const _passphraseKey = 'store_passphrase';

/// The signed-in core, or null when signed out.
final sessionProvider =
    AsyncNotifierProvider<SessionController, SwitchboardCore?>(SessionController.new);

/// The core, for widgets that only exist while signed in.
final coreProvider = Provider<SwitchboardCore>((ref) {
  final core = ref.watch(sessionProvider).value;
  if (core == null) throw StateError('not signed in');
  return core;
});

final syncStatusProvider = StreamProvider<SyncStatus>((ref) {
  return ref.watch(coreProvider).subscribeSyncStatus();
});

class SessionController extends AsyncNotifier<SwitchboardCore?> {
  final _storage = const FlutterSecureStorage(
    iOptions: IOSOptions(accessibility: KeychainAccessibility.first_unlock_this_device),
  );

  @override
  Future<SwitchboardCore?> build() async {
    final saved = await _storage.read(key: _sessionKey);
    if (saved == null) return null;
    try {
      final passphrase = await _passphrase();
      final core = await SwitchboardCore.restore(
        sessionJson: saved,
        dataDir: await _dataDir(),
        passphrase: passphrase,
      );
      await core.startSync();
      await shareSessionWithExtension(core);
      await shareStoreWithExtension(core, passphrase);
      _watchLifecycle(core);
      return core;
    } catch (_) {
      // A session that no longer restores (store wiped, token revoked)
      // sends the user back to sign-in rather than a dead app.
      await _storage.delete(key: _sessionKey);
      await shareStoreWithExtension(null, null);
      return null;
    }
  }

  /// On iOS, lets go of the store while the app is in the background, for
  /// the Share extension.
  void _watchLifecycle(SwitchboardCore core) {
    _lifecycle?.dispose();
    _lifecycle = null;
    if (!Platform.isIOS) return;
    final lifecycle = SyncLifecycle(
      stop: core.stopSync,
      start: core.startSync,
      inCall: () => ref.read(callProvider) != null,
    );
    final listener = _lifecycle = AppLifecycleListener(onPause: lifecycle.paused, onResume: lifecycle.resumed);
    ref.onDispose(listener.dispose);
  }

  AppLifecycleListener? _lifecycle;

  Future<void> login({
    required String server,
    required String username,
    required String password,
  }) async {
    final passphrase = await _passphrase();
    final core = await SwitchboardCore.login(
      server: server,
      username: username,
      password: password,
      deviceName: Platform.isLinux ? 'Switchboard Linux' : 'Switchboard iOS',
      dataDir: await _dataDir(),
      passphrase: passphrase,
    );
    await _storage.write(key: _sessionKey, value: core.sessionJson());
    await core.startSync();
    await shareSessionWithExtension(core);
    await shareStoreWithExtension(core, passphrase);
    _watchLifecycle(core);
    state = AsyncData(core);
  }

  Future<void> logout() async {
    final core = state.value;
    await _storage.delete(key: _sessionKey);
    _lifecycle?.dispose();
    _lifecycle = null;
    state = const AsyncData(null);
    await shareSessionWithExtension(null);
    await shareStoreWithExtension(null, null);
    try {
      await core?.logout();
    } catch (_) {
      // Signed out locally either way.
    }
  }

  Future<String> _dataDir() async => (await getApplicationSupportDirectory()).path;

  /// The local store's key: 32 random bytes kept in the Keychain on iOS and
  /// libsecret on Linux.
  Future<String> _passphrase() async {
    final existing = await _storage.read(key: _passphraseKey);
    if (existing != null) return existing;
    final rng = Random.secure();
    final key = base64Encode(List<int>.generate(32, (_) => rng.nextInt(256)));
    await _storage.write(key: _passphraseKey, value: key);
    return key;
  }
}
