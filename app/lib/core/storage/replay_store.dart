import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../config/app_config.dart';

/// Persistent metadata-only anti-replay store partitioned by
/// `(roomId, keyEpoch, senderId, transferId)`.
///
/// Stores ONLY expiration timestamps (`expiresAtMs`) — never plaintext message
/// content — and enforces bounded capacity + expiry cleanup.
abstract class ReplayStore {
  Future<bool> checkAndRecord({
    required String partitionKey,
    required DateTime now,
    required Duration retention,
  });
}

class PrefsReplayStore implements ReplayStore {
  PrefsReplayStore({
    Future<SharedPreferences> Function()? prefsProvider,
    this.maxEntries = ProtocolConstants.maxReplayEntries,
  }) : _prefsProvider = prefsProvider ?? SharedPreferences.getInstance;

  final Future<SharedPreferences> Function() _prefsProvider;
  final int maxEntries;

  static const _kReplayKey = 'fota.v2.replayMetadata';

  Map<String, int>? _cache;
  Future<void>? _loadFuture;

  Future<Map<String, int>> _ensureLoaded() async {
    if (_cache != null) return _cache!;
    _loadFuture ??= _loadFromPrefs();
    await _loadFuture;
    return _cache!;
  }

  Future<void> _loadFromPrefs() async {
    final prefs = await _prefsProvider();
    final raw = prefs.getString(_kReplayKey);
    final loaded = <String, int>{};
    if (raw != null && raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map<String, dynamic>) {
          decoded.forEach((k, v) {
            if (v is int) {
              loaded[k] = v;
            } else if (v is num) {
              loaded[k] = v.toInt();
            }
          });
        }
      } catch (_) {
        // Ignore corrupt replay cache and rebuild cleanly.
      }
    }
    _cache = loaded;
  }

  @override
  Future<bool> checkAndRecord({
    required String partitionKey,
    required DateTime now,
    required Duration retention,
  }) async {
    final map = await _ensureLoaded();
    final nowMs = now.toUtc().millisecondsSinceEpoch;

    // Evict expired entries first.
    map.removeWhere((_, expMs) => expMs <= nowMs);

    final existingExp = map[partitionKey];
    if (existingExp != null && existingExp > nowMs) {
      return false; // Duplicate within retention window
    }

    // Enforce bounded capacity by evicting earliest-expiring entries.
    if (map.length >= maxEntries) {
      final sorted = map.entries.toList()
        ..sort((a, b) => a.value.compareTo(b.value));
      final removeCount = (map.length - maxEntries) + 1;
      for (var i = 0; i < removeCount && i < sorted.length; i++) {
        map.remove(sorted[i].key);
      }
    }

    map[partitionKey] = now.toUtc().add(retention).millisecondsSinceEpoch;

    final prefs = await _prefsProvider();
    final ok = await prefs.setString(_kReplayKey, jsonEncode(map));
    if (!ok) {
      map.remove(partitionKey);
      throw StateError('Failed to persist anti-replay state');
    }
    return true;
  }
}

class InMemoryReplayStore implements ReplayStore {
  InMemoryReplayStore({this.maxEntries = ProtocolConstants.maxReplayEntries});

  final int maxEntries;
  final Map<String, int> _entries = {};

  Map<String, int> get debugEntries => Map.unmodifiable(_entries);

  @override
  Future<bool> checkAndRecord({
    required String partitionKey,
    required DateTime now,
    required Duration retention,
  }) async {
    final nowMs = now.toUtc().millisecondsSinceEpoch;
    _entries.removeWhere((_, expMs) => expMs <= nowMs);

    final existing = _entries[partitionKey];
    if (existing != null && existing > nowMs) {
      return false;
    }

    if (_entries.length >= maxEntries) {
      final sorted = _entries.entries.toList()
        ..sort((a, b) => a.value.compareTo(b.value));
      final removeCount = (_entries.length - maxEntries) + 1;
      for (var i = 0; i < removeCount && i < sorted.length; i++) {
        _entries.remove(sorted[i].key);
      }
    }

    _entries[partitionKey] = now.toUtc().add(retention).millisecondsSinceEpoch;
    return true;
  }
}
