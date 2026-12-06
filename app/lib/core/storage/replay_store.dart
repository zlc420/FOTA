import 'dart:async';
import 'dart:convert';

import 'package:shared_preferences/shared_preferences.dart';

import '../config/app_config.dart';

class ReplayCapacityExceededException implements Exception {
  const ReplayCapacityExceededException();

  @override
  String toString() =>
      'ReplayCapacityExceededException: active anti-replay window is full';
}

/// Persistent metadata-only anti-replay store partitioned by
/// `(roomId, keyEpoch, senderId, transferId)`.
///
/// Stores ONLY expiration timestamps (`expiresAtMs`) — never plaintext message
/// content — and NEVER evicts unexpired entries (rejecting new arrivals with
/// [ReplayCapacityExceededException] if all [maxEntries] slots hold active,
/// unexpired transfers).
abstract class ReplayStore {
  Future<bool> contains({
    required String partitionKey,
    required DateTime now,
  });

  Future<bool> checkAndRecord({
    required String partitionKey,
    required DateTime now,
    required Duration retention,
  });

  Future<void> remove({required String partitionKey});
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
  Future<void> _opLock = Future<void>.value();

  Future<T> _runExclusive<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _opLock = _opLock.then((_) async {
      try {
        completer.complete(await action());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  Future<Map<String, int>> _ensureLoaded(SharedPreferences prefs) async {
    if (_cache != null) return _cache!;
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
        // Rebuild cleanly if corrupt.
      }
    }
    _cache = loaded;
    return _cache!;
  }

  @override
  Future<bool> contains({
    required String partitionKey,
    required DateTime now,
  }) =>
      _runExclusive(() async {
        final prefs = await _prefsProvider();
        final current = await _ensureLoaded(prefs);
        final nowMs = now.toUtc().millisecondsSinceEpoch;
        final expMs = current[partitionKey];
        return expMs != null && expMs > nowMs;
      });

  @override
  Future<bool> checkAndRecord({
    required String partitionKey,
    required DateTime now,
    required Duration retention,
  }) =>
      _runExclusive(() async {
        final prefs = await _prefsProvider();
        final current = await _ensureLoaded(prefs);
        final nowMs = now.toUtc().millisecondsSinceEpoch;

        // Build candidate map on a copy so exceptions/failures never leave tentative entries in `_cache`.
        final nextMap = <String, int>{};
        current.forEach((key, expMs) {
          if (expMs > nowMs) {
            nextMap[key] = expMs;
          }
        });

        final existingExp = nextMap[partitionKey];
        if (existingExp != null && existingExp > nowMs) {
          _cache = nextMap;
          return false; // Duplicate within retention window
        }

        if (nextMap.length >= maxEntries) {
          throw const ReplayCapacityExceededException();
        }

        nextMap[partitionKey] =
            now.toUtc().add(retention).millisecondsSinceEpoch;

        final ok = await prefs.setString(_kReplayKey, jsonEncode(nextMap));
        if (!ok) {
          throw StateError('Failed to persist anti-replay state');
        }

        // Publish in-memory cache update ONLY after persistence succeeds.
        _cache = nextMap;
        return true;
      });

  @override
  Future<void> remove({required String partitionKey}) =>
      _runExclusive(() async {
        final prefs = await _prefsProvider();
        final current = await _ensureLoaded(prefs);
        if (!current.containsKey(partitionKey)) return;
        final nextMap = Map<String, int>.from(current)..remove(partitionKey);
        final ok = await prefs.setString(_kReplayKey, jsonEncode(nextMap));
        if (ok) {
          _cache = nextMap;
        }
      });
}

class InMemoryReplayStore implements ReplayStore {
  InMemoryReplayStore({this.maxEntries = ProtocolConstants.maxReplayEntries});

  final int maxEntries;
  final Map<String, int> _entries = {};

  Map<String, int> get debugEntries => Map.unmodifiable(_entries);

  @override
  Future<bool> contains({
    required String partitionKey,
    required DateTime now,
  }) async {
    final nowMs = now.toUtc().millisecondsSinceEpoch;
    final expMs = _entries[partitionKey];
    return expMs != null && expMs > nowMs;
  }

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
      throw const ReplayCapacityExceededException();
    }

    _entries[partitionKey] = now.toUtc().add(retention).millisecondsSinceEpoch;
    return true;
  }

  @override
  Future<void> remove({required String partitionKey}) async {
    _entries.remove(partitionKey);
  }
}
