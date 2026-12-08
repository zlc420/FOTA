import 'package:shared_preferences/shared_preferences.dart';

/// Remembers a digest of the most recently synchronized clipboard text so the
/// same clipboard content is never re-sent (e.g. on every app launch) and text
/// received from a peer is never echoed back to it.
abstract class ClipboardSyncStore {
  Future<String?> readDigest();
  Future<void> writeDigest(String digest);
}

class PrefsClipboardSyncStore implements ClipboardSyncStore {
  PrefsClipboardSyncStore({
    Future<SharedPreferences> Function()? prefsProvider,
  }) : _prefsProvider = prefsProvider ?? SharedPreferences.getInstance;

  static const _kDigest = 'fota.v2.clipboardSyncDigest';

  final Future<SharedPreferences> Function() _prefsProvider;

  @override
  Future<String?> readDigest() async {
    try {
      final prefs = await _prefsProvider();
      return prefs.getString(_kDigest);
    } catch (_) {
      return null;
    }
  }

  @override
  Future<void> writeDigest(String digest) async {
    try {
      final prefs = await _prefsProvider();
      await prefs.setString(_kDigest, digest);
    } catch (_) {
      // Best effort: the in-memory digest still prevents immediate echoes.
    }
  }
}

class InMemoryClipboardSyncStore implements ClipboardSyncStore {
  String? digest;

  @override
  Future<String?> readDigest() async => digest;

  @override
  Future<void> writeDigest(String value) async {
    digest = value;
  }
}
