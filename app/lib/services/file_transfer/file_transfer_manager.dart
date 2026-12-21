import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:typed_data';

import 'package:cryptography/cryptography.dart';

import '../../core/config/app_config.dart';
import '../../core/crypto/payload_cipher.dart';
import '../../core/models/models.dart';
import '../../core/storage/replay_store.dart';

enum InboundFileChunkStatus {
  chunkAccepted,
  completed,
  duplicate,
  rejected,
}

class InboundFileChunkDecision {
  const InboundFileChunkDecision._({
    required this.status,
    this.transferId,
    this.senderId,
    this.chunkIndex,
    this.totalChunks,
    this.fileSha256,
    this.record,
    this.reason,
  });

  const InboundFileChunkDecision.chunkAccepted({
    required String transferId,
    required String senderId,
    required int chunkIndex,
    required int totalChunks,
    required String fileSha256,
  }) : this._(
          status: InboundFileChunkStatus.chunkAccepted,
          transferId: transferId,
          senderId: senderId,
          chunkIndex: chunkIndex,
          totalChunks: totalChunks,
          fileSha256: fileSha256,
        );

  InboundFileChunkDecision.completed({
    required TransferRecord record,
    required String senderId,
    required int chunkIndex,
    required int totalChunks,
    required String fileSha256,
  }) : this._(
          status: InboundFileChunkStatus.completed,
          transferId: record.id,
          senderId: senderId,
          chunkIndex: chunkIndex,
          totalChunks: totalChunks,
          fileSha256: fileSha256,
          record: record,
        );

  const InboundFileChunkDecision.duplicate({
    required String transferId,
    required String senderId,
    required int chunkIndex,
    required int totalChunks,
    required String fileSha256,
  }) : this._(
          status: InboundFileChunkStatus.duplicate,
          transferId: transferId,
          senderId: senderId,
          chunkIndex: chunkIndex,
          totalChunks: totalChunks,
          fileSha256: fileSha256,
        );

  const InboundFileChunkDecision.rejected(String reason)
      : this._(status: InboundFileChunkStatus.rejected, reason: reason);

  final InboundFileChunkStatus status;
  final String? transferId;
  final String? senderId;
  final int? chunkIndex;
  final int? totalChunks;
  final String? fileSha256;
  final TransferRecord? record;
  final String? reason;
}

/// Cross-platform filename & MIME sanitizer blocking path traversal, control characters,
/// trailing dots/spaces, and Windows reserved device names (`CON`, `NUL`, `COM1`, etc.).
class FilePathSafety {
  static final RegExp _forbiddenChars = RegExp(r'[<>:"/\\|?*\x00-\x1F\x7F]');
  static final RegExp _windowsReservedNames = RegExp(
    r'^(CON|PRN|AUX|NUL|COM[0-9]|LPT[0-9])$',
    caseSensitive: false,
  );
  static final RegExp _safeMimePattern =
      RegExp(r'^[a-zA-Z0-9][a-zA-Z0-9!#$&^_.+-]{0,62}/[a-zA-Z0-9][a-zA-Z0-9!#$&^_.+-]{0,62}$');

  static String sanitizeFileName(String raw) {
    final normalized = raw.replaceAll('\\', '/').trim();
    final segments =
        normalized.split('/').where((s) => s.trim().isNotEmpty).toList();
    var candidate = segments.isEmpty ? '' : segments.last.trim();

    candidate = candidate.replaceAll(_forbiddenChars, '_');
    // Remove leading dots to prevent hidden dotfiles or '..' traversal:
    while (candidate.startsWith('.')) {
      candidate = 'file_${candidate.substring(1)}';
    }
    // Strip trailing dots and spaces (illegal on Win32 filesystems):
    candidate = candidate.replaceAll(RegExp(r'[. ]+$'), '');

    if (candidate.isEmpty) {
      return 'transfer.bin';
    }

    // Check stem before the FIRST dot because Win32 treats `CON.txt.bak` as reserved `CON`.
    final firstDot = candidate.indexOf('.');
    final firstStem =
        firstDot >= 0 ? candidate.substring(0, firstDot) : candidate;
    if (_windowsReservedNames.hasMatch(firstStem)) {
      candidate = '_$candidate';
    }

    // Enforce rune & UTF-8 byte bounds while preserving extension.
    final lastDot = candidate.lastIndexOf('.');
    String ext = '';
    String stem = candidate;
    if (lastDot > 0 && lastDot < candidate.length - 1) {
      final rawExt = candidate.substring(lastDot);
      if (rawExt.runes.length <= 20 && utf8.encode(rawExt).length <= 40) {
        ext = rawExt;
        stem = candidate.substring(0, lastDot);
      }
    }

    final maxStemRunes =
        (ProtocolConstants.maxFileNameRunes - ext.runes.length).clamp(1, 120);
    if (stem.runes.length > maxStemRunes) {
      stem = String.fromCharCodes(stem.runes.take(maxStemRunes));
    }

    while (stem.isNotEmpty &&
        utf8.encode('$stem$ext').length >
            ProtocolConstants.maxFileNameUtf8Bytes) {
      final runes = stem.runes.toList(growable: false);
      stem = String.fromCharCodes(runes.sublist(0, runes.length - 1));
    }
    stem = stem.replaceAll(RegExp(r'[. ]+$'), '');
    if (stem.isEmpty) {
      stem = 'transfer';
    }
    return '$stem$ext';
  }

  static String normalizeMimeType(String fileName, {String? hint}) {
    if (hint != null) {
      final trimmed = hint.split(';').first.trim().toLowerCase();
      if (trimmed != '*/*' &&
          trimmed.length <= ProtocolConstants.maxMimeTypeLength &&
          _safeMimePattern.hasMatch(trimmed)) {
        return trimmed;
      }
    }
    final lower = fileName.toLowerCase();
    if (lower.endsWith('.png')) return 'image/png';
    if (lower.endsWith('.jpg') || lower.endsWith('.jpeg')) return 'image/jpeg';
    if (lower.endsWith('.webp')) return 'image/webp';
    if (lower.endsWith('.gif')) return 'image/gif';
    if (lower.endsWith('.bmp')) return 'image/bmp';
    if (lower.endsWith('.heic')) return 'image/heic';
    if (lower.endsWith('.heif')) return 'image/heif';
    if (lower.endsWith('.mp4')) return 'video/mp4';
    if (lower.endsWith('.mov')) return 'video/quicktime';
    if (lower.endsWith('.mkv')) return 'video/x-matroska';
    if (lower.endsWith('.webm')) return 'video/webm';
    if (lower.endsWith('.pdf')) return 'application/pdf';
    if (lower.endsWith('.zip')) return 'application/zip';
    if (lower.endsWith('.json')) return 'application/json';
    if (lower.endsWith('.txt') ||
        lower.endsWith('.md') ||
        lower.endsWith('.csv') ||
        lower.endsWith('.log')) {
      return 'text/plain';
    }
    return 'application/octet-stream';
  }
}

/// Immutable manifest computed once before transmitting a local file, with
/// verified random-access chunk reading so mid-transfer file mutation is caught.
class PreparedOutboundFile {
  const PreparedOutboundFile._({
    required this.file,
    required this.sanitizedFileName,
    required this.mimeType,
    required this.totalBytes,
    required this.totalChunks,
    required this.fileSha256,
  });

  final File file;
  final String sanitizedFileName;
  final String mimeType;
  final int totalBytes;
  final int totalChunks;
  final String fileSha256;

  static Future<PreparedOutboundFile> prepare({
    required File file,
    required PayloadCipher cipher,
    String? preferredFileName,
    String? mimeHint,
  }) async {
    if (!await file.exists()) {
      throw const FileSystemException('待发送文件不存在或已被移除');
    }
    final stat = await file.stat();
    if (stat.type != FileSystemEntityType.file) {
      throw const FileSystemException('仅支持发送普通文件');
    }
    final expectedSize = stat.size;
    if (expectedSize < 0 || expectedSize > ProtocolConstants.maxFileBytes) {
      throw FileSystemException(
        '文件大小超过单次上限（最大 ${SharedFileAttachment.formatBytes(ProtocolConstants.maxFileBytes)}）',
      );
    }

    final shaSink = Sha256().newHashSink();
    var countedBytes = 0;
    await for (final chunk in file.openRead()) {
      countedBytes += chunk.length;
      if (countedBytes > ProtocolConstants.maxFileBytes) {
        throw const FileSystemException('读取过程中文件大小超出协议上限');
      }
      shaSink.add(chunk);
    }
    if (countedBytes != expectedSize) {
      throw const FileSystemException('文件在准备发送期间发生变化，请重试');
    }
    shaSink.close();
    final hash = await shaSink.hash();
    final fileSha256 = base64UrlEncode(hash.bytes).replaceAll('=', '');

    final rawName = (preferredFileName != null && preferredFileName.trim().isNotEmpty)
        ? preferredFileName
        : file.uri.pathSegments.isNotEmpty
            ? file.uri.pathSegments.last
            : 'transfer.bin';
    final safeName = FilePathSafety.sanitizeFileName(rawName);
    final safeMime = FilePathSafety.normalizeMimeType(safeName, hint: mimeHint);

    return PreparedOutboundFile._(
      file: file,
      sanitizedFileName: safeName,
      mimeType: safeMime,
      totalBytes: countedBytes,
      totalChunks: FileChunkAuthMetadata.expectedTotalChunksForSize(countedBytes),
      fileSha256: fileSha256,
    );
  }

  /// Opens a verified sequential reader over all chunks (`0 .. totalChunks - 1`),
  /// validating on the final chunk that the source file did not mutate mid-send.
  Stream<(int, Uint8List)> openVerifiedChunks() async* {
    final raf = await file.open(mode: FileMode.read);
    final runningSha = Sha256().newHashSink();
    try {
      final currentLen = await raf.length();
      if (currentLen != totalBytes) {
        throw const FileSystemException('发送过程中源文件大小发生变化');
      }

      if (totalBytes == 0) {
        runningSha.close();
        final h = await runningSha.hash();
        final digest = base64UrlEncode(h.bytes).replaceAll('=', '');
        if (digest != fileSha256) {
          throw const FileSystemException('源文件摘要校验不一致');
        }
        yield (0, Uint8List(0));
        return;
      }

      for (var index = 0; index < totalChunks; index++) {
        final expectedLen = FileChunkAuthMetadata.expectedChunkSize(
          totalBytes: totalBytes,
          totalChunks: totalChunks,
          chunkIndex: index,
        );
        final bytes = await raf.read(expectedLen);
        if (bytes.length != expectedLen) {
          throw const FileSystemException('源文件在分片读取过程中被截断');
        }
        runningSha.add(bytes);

        if (index == totalChunks - 1) {
          final endLen = await raf.length();
          if (endLen != totalBytes) {
            throw const FileSystemException('源文件在末片发送前发生变动');
          }
          runningSha.close();
          final h = await runningSha.hash();
          final digest = base64UrlEncode(h.bytes).replaceAll('=', '');
          if (digest != fileSha256) {
            throw const FileSystemException('源文件在发送过程中内容被修改，已中止发送');
          }
        }
        yield (index, bytes);
      }
    } finally {
      await raf.close();
    }
  }
}

class _InboundFileSession {
  _InboundFileSession({
    required this.partitionKey,
    required this.senderId,
    required this.transferId,
    required this.receiveRoot,
    required this.sanitizedFileName,
    required this.wireFileName,
    required this.mimeType,
    required this.totalBytes,
    required this.totalChunks,
    required this.fileSha256,
    required this.partFile,
    required this.updatedAt,
  });

  final String partitionKey;
  final String senderId;
  final String transferId;
  final String receiveRoot;
  final String sanitizedFileName;
  final String wireFileName;
  final String mimeType;
  final int totalBytes;
  final int totalChunks;
  final String fileSha256;
  final File partFile;
  int nextChunkIndex = 0;
  DateTime updatedAt;

  /// Set when every chunk is staged but publishing the final file failed with
  /// a transient filesystem error (e.g. antivirus/indexer lock on Windows), so
  /// a retried final chunk re-attempts publication instead of being rejected.
  bool awaitingPublish = false;
}

/// Retries a filesystem operation a few times with short backoff so transient
/// sharing violations (antivirus scanners, Windows Search indexer, cloud-sync
/// clients) do not abort an otherwise healthy inbound transfer.
Future<T> _retryTransientFs<T>(
  Future<T> Function() action, {
  int attempts = 5,
  Duration baseDelay = const Duration(milliseconds: 120),
}) async {
  for (var attempt = 1;; attempt++) {
    try {
      return await action();
    } on FileSystemException {
      if (attempt >= attempts) rethrow;
      await Future<void>.delayed(baseDelay * attempt);
    }
  }
}

/// Builds a short, case-insensitive-safe staging file stem (32 hex chars) so
/// staging paths stay far below Windows `MAX_PATH` even inside deep or
/// non-ASCII Downloads folders.
Future<String> _stagingStemFor(PayloadCipher cipher, String partitionKey) async {
  final digest = await cipher.computeStreamSha256(
    Stream<List<int>>.value(utf8.encode('fota-staging:$partitionKey')),
  );
  final bytes = AppSettings.decodeBase64UrlUnpadded(digest);
  final buf = StringBuffer();
  for (final b in bytes.take(16)) {
    buf.write(b.toRadixString(16).padLeft(2, '0'));
  }
  return buf.toString();
}

/// Shared inbound security & staging coordinator for chunked file transfers across
/// LAN and Cloud channels.
///
/// Guarantees:
/// - Per-chunk Ed25519 signature + AES-256-GCM AAD verification before disk I/O
/// - Bounded concurrent `.part` staging sessions (`maxConcurrentInboundFiles = 4`) + TTL cleanup
/// - Whole-file SHA-256 verification before atomic exclusive publish (`O_EXCL` / `CREATE_NEW`)
/// - Transactional ordering: disk publish succeeds BEFORE committing `ReplayStore`,
///   and rolls back `destFile` if `ReplayStore` commit or generation check fails
/// - Idempotent resume & duplicate ACKs across LAN -> Cloud fallback and chunk retries
class InboundFileCoordinator {
  InboundFileCoordinator({
    required this.cipher,
    required this.replayStore,
    required this.receiveDirectoryProvider,
    DateTime Function()? clock,
    Duration freshnessWindow = ProtocolConstants.messageFreshnessWindow,
    Duration dedupRetention = ProtocolConstants.dedupRetentionWindow,
    this.sessionTtl = ProtocolConstants.inboundFileSessionTtl,
    this.maxConcurrentSessions = ProtocolConstants.maxConcurrentInboundFiles,
    this.onActiveSessionsChanged,
  })  : assert(dedupRetention > freshnessWindow),
        _clock = clock ?? DateTime.now,
        _freshnessWindow = freshnessWindow,
        _dedupRetention = dedupRetention;

  final PayloadCipher cipher;
  final ReplayStore replayStore;
  final Future<String> Function() receiveDirectoryProvider;
  final DateTime Function() _clock;
  final Duration _freshnessWindow;
  final Duration _dedupRetention;
  final Duration sessionTtl;
  final int maxConcurrentSessions;
  final void Function(int activeCount)? onActiveSessionsChanged;

  final Map<String, _InboundFileSession> _sessions = {};
  final Set<String> _sweptDirs = <String>{};
  Future<void> _serialLock = Future<void>.value();

  int get activeSessionCount => _sessions.length;

  void _notifySessionCount() {
    onActiveSessionsChanged?.call(_sessions.length);
  }

  Future<T> _runSerialized<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    _serialLock = _serialLock.then((_) async {
      try {
        completer.complete(await action());
      } catch (e, st) {
        completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  Set<String> _protectedStagingPaths() {
    final protected = <String>{};
    for (final s in _sessions.values) {
      final p = s.partFile.path;
      protected.add(p);
      if (p.endsWith('.part')) {
        final stem = p.substring(0, p.length - 5);
        protected.add('$stem.commit.json');
        protected.add('$stem.commit.json.tmp');
      }
    }
    return protected;
  }

  static bool _isStagingArtifactName(String path) {
    return path.endsWith('.part') ||
        path.endsWith('.commit.json') ||
        path.endsWith('.tmp');
  }

  Future<int> stagingBytes() => _runSerialized(() async {
        var total = 0;
        try {
          final receiveRootPath = await receiveDirectoryProvider();
          final stagingDir = Directory(
            '$receiveRootPath${Platform.pathSeparator}.staging',
          );
          if (!await stagingDir.exists()) return 0;
          final protected = _protectedStagingPaths();
          await for (final entity in stagingDir.list(followLinks: false)) {
            if (entity is! File) continue;
            if (!_isStagingArtifactName(entity.path)) continue;
            if (protected.contains(entity.path)) continue;
            try {
              total += await entity.length();
            } catch (_) {}
          }
        } catch (_) {}
        return total;
      });

  Future<int> purgeIdleStaging() => _runSerialized(() async {
        var freed = 0;
        try {
          final receiveRootPath = await receiveDirectoryProvider();
          final receiveDir = Directory(receiveRootPath);
          final stagingDir = Directory(
            '$receiveRootPath${Platform.pathSeparator}.staging',
          );
          if (!await stagingDir.exists()) return 0;
          final protected = _protectedStagingPaths();
          if (_sweptDirs.add(receiveRootPath)) {
            freed += await _reconcileAndSweepStaging(
              stagingDir,
              receiveDir,
              _clock(),
              protectedPaths: protected,
            );
          }
          await for (final entity in stagingDir.list(followLinks: false)) {
            if (entity is! File) continue;
            if (!_isStagingArtifactName(entity.path)) continue;
            if (protected.contains(entity.path)) continue;
            try {
              final len = await entity.length();
              await entity.delete();
              freed += len;
            } catch (_) {}
          }
        } catch (_) {}
        return freed;
      });

  /// Evicts expired inbound file sessions under the serialized lock and
  /// returns the remaining active session count.
  Future<int> evictExpiredSessionsAndCount() => _runSerialized(() async {
        await _evictExpiredSessions(_clock());
        return _sessions.length;
      });

  /// Returns the earliest expiry timestamp (`updatedAt + sessionTtl`) across
  /// active sessions, or `null` if no sessions are active.
  DateTime? get earliestSessionExpiry {
    if (_sessions.isEmpty) return null;
    DateTime? earliest;
    for (final s in _sessions.values) {
      final exp = s.updatedAt.add(sessionTtl);
      if (earliest == null || exp.isBefore(earliest)) {
        earliest = exp;
      }
    }
    return earliest;
  }

  Future<void> abortAllSessions() => _runSerialized(() async {
        final entries = _sessions.values.toList(growable: false);
        _sessions.clear();
        for (final s in entries) {
          await _safeDelete(s.partFile);
        }
        _notifySessionCount();
      });

  Future<InboundFileChunkDecision> verifyAndAcceptChunk({
    required Map<String, dynamic> message,
    required AppSettings settings,
    required TransportChannel channel,
    String? authenticatedOuterSenderId,
    bool Function()? isGenerationCurrent,
  }) async {
    final version = message['protocolVersion'];
    if (version is! int || version != ProtocolConstants.protocolVersion) {
      return const InboundFileChunkDecision.rejected('unsupported protocol version');
    }
    if (message['encrypted'] == false) {
      return const InboundFileChunkDecision.rejected('plaintext chunks forbidden');
    }

    final roomId = message['roomId'];
    final transferId = message['id'];
    final senderId = message['senderId'];
    final recipientId = message['recipientId'];
    final kind = message['kind'];
    final fileName = message['fileName'];
    final mimeType = message['mimeType'];
    final totalBytes = message['totalBytes'];
    final totalChunks = message['totalChunks'];
    final fileSha256 = message['fileSha256'];
    final chunkIndex = message['chunkIndex'];
    final chunkPlainBytes = message['chunkPlainBytes'];
    final sentAtMs = message['sentAtMs'];
    final signature = message['senderSignature'];
    final envelopeRaw = message['envelope'];

    if (roomId is! String ||
        !AppSettings.isValidIdentifier(roomId) ||
        roomId != settings.roomId) {
      return const InboundFileChunkDecision.rejected('room mismatch');
    }
    if (transferId is! String || !AppSettings.isValidIdentifier(transferId)) {
      return const InboundFileChunkDecision.rejected('invalid transferId');
    }
    if (senderId is! String ||
        !AppSettings.isValidIdentifier(senderId) ||
        senderId == settings.deviceId) {
      return const InboundFileChunkDecision.rejected('invalid senderId');
    }
    if (channel == TransportChannel.cloud) {
      if (authenticatedOuterSenderId == null ||
          authenticatedOuterSenderId != senderId) {
        return const InboundFileChunkDecision.rejected(
          'cloud outer sender mismatch with inner sender',
        );
      }
    }
    if (recipientId is! String ||
        !AppSettings.isValidIdentifier(recipientId) ||
        recipientId != settings.deviceId) {
      return const InboundFileChunkDecision.rejected('recipient mismatch');
    }
    if (kind != 'file') {
      return const InboundFileChunkDecision.rejected('invalid file kind');
    }
    if (fileName is! String ||
        mimeType is! String ||
        totalBytes is! int ||
        totalChunks is! int ||
        fileSha256 is! String ||
        chunkIndex is! int ||
        chunkPlainBytes is! int ||
        sentAtMs is! int ||
        signature is! String ||
        signature.isEmpty ||
        envelopeRaw is! Map<String, dynamic>) {
      return const InboundFileChunkDecision.rejected('malformed file chunk fields');
    }

    final trustedPeer = settings.trustedPeers[senderId];
    if (trustedPeer == null) {
      return const InboundFileChunkDecision.rejected('sender device is not paired');
    }

    final now = _clock();
    final sentAt = DateTime.fromMillisecondsSinceEpoch(sentAtMs, isUtc: true);
    if (now.toUtc().difference(sentAt).abs() > _freshnessWindow) {
      return const InboundFileChunkDecision.rejected('chunk expired or clock skew');
    }

    final metadata = FileChunkAuthMetadata(
      protocolVersion: version,
      roomId: roomId,
      senderId: senderId,
      recipientId: recipientId,
      transferId: transferId,
      fileName: fileName,
      mimeType: mimeType,
      totalBytes: totalBytes,
      totalChunks: totalChunks,
      fileSha256: fileSha256,
      chunkIndex: chunkIndex,
      chunkPlainBytes: chunkPlainBytes,
      sentAtMs: sentAtMs,
    );

    final Uint8List clearBytes;
    final String keyEpoch;
    try {
      metadata.validateStrict();
      final envelope = EncryptedEnvelope.fromJson(envelopeRaw);
      await cipher.verifyFileChunkSignature(
        publicKey: trustedPeer.publicKey,
        signature: signature,
        metadata: metadata,
        envelope: envelope,
      );
      clearBytes = await cipher.decryptFileChunk(
        envelope: envelope,
        pairKey: settings.pairKey,
        metadata: metadata,
      );
      keyEpoch = await cipher.computeKeyEpoch(settings.pairKey);
    } on CipherAuthenticationException {
      return const InboundFileChunkDecision.rejected('chunk authentication failed');
    }

    return _runSerialized(() async {
      try {
        return await _acceptVerifiedChunkLocked(
          now: now,
          roomId: roomId,
          keyEpoch: keyEpoch,
          senderId: senderId,
          transferId: transferId,
          fileName: fileName,
          mimeType: mimeType,
          totalBytes: totalBytes,
          totalChunks: totalChunks,
          fileSha256: fileSha256,
          chunkIndex: chunkIndex,
          clearBytes: clearBytes,
          channel: channel,
          trustedPeer: trustedPeer,
          isGenerationCurrent: isGenerationCurrent,
        );
      } on FileSystemException catch (e) {
        final code = e.osError?.errorCode;
        return InboundFileChunkDecision.rejected(
          'receiver storage error${code != null ? ' (os error $code)' : ''}',
        );
      }
    });
  }

  /// Stages / publishes an already authenticated + decrypted chunk. Must only
  /// run inside [_runSerialized].
  Future<InboundFileChunkDecision> _acceptVerifiedChunkLocked({
    required DateTime now,
    required String roomId,
    required String keyEpoch,
    required String senderId,
    required String transferId,
    required String fileName,
    required String mimeType,
    required int totalBytes,
    required int totalChunks,
    required String fileSha256,
    required int chunkIndex,
    required Uint8List clearBytes,
    required TransportChannel channel,
    required TrustedPeer trustedPeer,
    bool Function()? isGenerationCurrent,
  }) async {
      if (isGenerationCurrent != null && !isGenerationCurrent()) {
        return const InboundFileChunkDecision.rejected('stale pairing generation');
      }

      await _evictExpiredSessions(now);

      final partitionKey = '$roomId|$keyEpoch|$senderId|$transferId';
      var session = _sessions[partitionKey];
      String? currentReceiveRootPath;
      Directory? currentReceiveDir;
      Directory? currentStagingDir;
      if (session == null) {
        currentReceiveRootPath = await receiveDirectoryProvider();
        currentReceiveDir = Directory(currentReceiveRootPath);
        currentStagingDir = Directory(
          '${currentReceiveDir.path}${Platform.pathSeparator}.staging',
        );
        if (_sweptDirs.add(currentReceiveRootPath)) {
          if (await currentStagingDir.exists()) {
            await _reconcileAndSweepStaging(
              currentStagingDir,
              currentReceiveDir,
              now,
              protectedPaths: _protectedStagingPaths(),
            );
          }
        }
      }

      final alreadyCompleted = await replayStore.contains(
        partitionKey: partitionKey,
        now: now,
      );
      if (alreadyCompleted) {
        final leftover = _sessions.remove(partitionKey);
        if (leftover != null) {
          await _safeDelete(leftover.partFile);
          _notifySessionCount();
        }
        return InboundFileChunkDecision.duplicate(
          transferId: transferId,
          senderId: senderId,
          chunkIndex: chunkIndex,
          totalChunks: totalChunks,
          fileSha256: fileSha256,
        );
      }

      final String receiveRootPath;
      final Directory receiveDir;
      final Directory stagingDir;
      if (session == null) {
        if (chunkIndex != 0) {
          return const InboundFileChunkDecision.rejected(
            'missing initial chunk 0 for file session',
          );
        }
        if (_sessions.length >= maxConcurrentSessions) {
          return const InboundFileChunkDecision.rejected(
            'too many concurrent inbound file transfers',
          );
        }

        receiveRootPath = currentReceiveRootPath!;
        receiveDir = currentReceiveDir!;
        stagingDir = currentStagingDir!;
        await stagingDir.create(recursive: true);

        final safePartName = await _stagingStemFor(cipher, partitionKey);
        final partFile =
            File('${stagingDir.path}${Platform.pathSeparator}$safePartName.part');
        await _safeDelete(partFile);
        await _retryTransientFs(
          () => partFile.writeAsBytes(clearBytes, flush: true),
        );

        final sanitizedName = FilePathSafety.sanitizeFileName(fileName);
        final safeMime =
            FilePathSafety.normalizeMimeType(sanitizedName, hint: mimeType);
        session = _InboundFileSession(
          partitionKey: partitionKey,
          senderId: senderId,
          transferId: transferId,
          receiveRoot: receiveRootPath,
          sanitizedFileName: sanitizedName,
          wireFileName: fileName,
          mimeType: safeMime,
          totalBytes: totalBytes,
          totalChunks: totalChunks,
          fileSha256: fileSha256,
          partFile: partFile,
          updatedAt: now,
        )..nextChunkIndex = 1;
        _sessions[partitionKey] = session;
        _notifySessionCount();
      } else {
        receiveRootPath = session.receiveRoot;
        receiveDir = Directory(receiveRootPath);
        stagingDir =
            Directory('${receiveDir.path}${Platform.pathSeparator}.staging');

        // Verify immutable manifest consistency across chunks:
        if (session.wireFileName != fileName ||
            session.totalBytes != totalBytes ||
            session.totalChunks != totalChunks ||
            session.fileSha256 != fileSha256) {
          _sessions.remove(partitionKey);
          await _safeDelete(session.partFile);
          _notifySessionCount();
          return const InboundFileChunkDecision.rejected(
            'inconsistent file manifest across chunks',
          );
        }

        final retryingPublish = session.awaitingPublish &&
            chunkIndex == session.totalChunks - 1 &&
            session.nextChunkIndex == session.totalChunks;
        if (chunkIndex < session.nextChunkIndex && !retryingPublish) {
          // Idempotent retry of an already-staged chunk (e.g. ACK timeout or LAN->Cloud resume):
          session.updatedAt = now;
          return InboundFileChunkDecision.chunkAccepted(
            transferId: transferId,
            senderId: senderId,
            chunkIndex: chunkIndex,
            totalChunks: totalChunks,
            fileSha256: fileSha256,
          );
        }
        if (chunkIndex > session.nextChunkIndex) {
          return const InboundFileChunkDecision.rejected('out-of-order chunk');
        }

        if (!retryingPublish) {
          final expectedOffset =
              chunkIndex * ProtocolConstants.fileChunkSizeBytes;
          final currentLen = await session.partFile.exists()
              ? await session.partFile.length()
              : -1;
          if (currentLen != expectedOffset) {
            _sessions.remove(partitionKey);
            await _safeDelete(session.partFile);
            _notifySessionCount();
            return const InboundFileChunkDecision.rejected(
              'staging file corrupted',
            );
          }

          final stagedPart = session.partFile;
          await _retryTransientFs(() async {
            final raf = await stagedPart.open(mode: FileMode.append);
            try {
              // Discard any bytes left behind by a failed earlier attempt so a
              // retried append can never duplicate data.
              if (await raf.length() != expectedOffset) {
                await raf.truncate(expectedOffset);
              }
              await raf.setPosition(expectedOffset);
              await raf.writeFrom(clearBytes);
              await raf.flush();
            } finally {
              await raf.close();
            }
          });
          session.nextChunkIndex++;
        }
        session.updatedAt = now;
      }

      if (session.nextChunkIndex < session.totalChunks) {
        return InboundFileChunkDecision.chunkAccepted(
          transferId: transferId,
          senderId: senderId,
          chunkIndex: chunkIndex,
          totalChunks: totalChunks,
          fileSha256: fileSha256,
        );
      }

      // Final chunk arrived: verify whole-file length & SHA-256 before publishing!
      // Keep the session active in `_sessions` until publication finishes so
      // background low-power transitions cannot trigger mid-publish.
      final partFile = session.partFile;
      final commitJournalFile = File(
        '${partFile.path.substring(0, partFile.path.length - 5)}.commit.json',
      );
      var keepSession = false;

      try {
        final assembledLen = await partFile.length();
        if (assembledLen != session.totalBytes) {
          await _safeDelete(partFile);
          return const InboundFileChunkDecision.rejected('assembled size mismatch');
        }

        final actualSha256 = await cipher.computeStreamSha256(partFile.openRead());
        if (actualSha256 != session.fileSha256) {
          await _safeDelete(partFile);
          return const InboundFileChunkDecision.rejected(
            'whole-file SHA-256 integrity check failed',
          );
        }

        if (isGenerationCurrent != null && !isGenerationCurrent()) {
          await _safeDelete(partFile);
          return const InboundFileChunkDecision.rejected('stale generation pre-publish');
        }

        await receiveDir.create(recursive: true);
        final File destFile;
        try {
          destFile = await _publishStagedFileAtomically(
            partFile: partFile,
            commitJournalFile: commitJournalFile,
            partitionKey: partitionKey,
            totalBytes: session.totalBytes,
            fileSha256: session.fileSha256,
            now: now,
            dir: receiveDir,
            sanitizedName: session.sanitizedFileName,
          );
        } on FileSystemException catch (e) {
          // Transient lock (antivirus / indexer / sync client): keep the fully
          // staged session so the sender's retried final chunk re-publishes.
          await _safeDelete(commitJournalFile);
          await _safeDelete(File('${commitJournalFile.path}.tmp'));
          if (await partFile.exists()) {
            session.awaitingPublish = true;
            session.updatedAt = now;
            _sessions[partitionKey] = session;
            keepSession = true;
          }
          final code = e.osError?.errorCode;
          return InboundFileChunkDecision.rejected(
            'failed to publish file atomically'
            '${code != null ? ' (os error $code)' : ''}',
          );
        } catch (_) {
          await _safeDelete(partFile);
          await _safeDelete(commitJournalFile);
          return const InboundFileChunkDecision.rejected(
            'failed to publish file atomically',
          );
        }

        try {
          if (isGenerationCurrent != null && !isGenerationCurrent()) {
            await _safeDelete(destFile);
            await _safeDelete(partFile);
            await _safeDelete(commitJournalFile);
            return const InboundFileChunkDecision.rejected(
              'stale generation pre-commit',
            );
          }

          final isFresh = await replayStore.checkAndRecord(
            partitionKey: partitionKey,
            now: now,
            retention: _dedupRetention,
          );
          if (!isFresh) {
            await _safeDelete(destFile);
            await _safeDelete(partFile);
            await _safeDelete(commitJournalFile);
            return InboundFileChunkDecision.duplicate(
              transferId: transferId,
              senderId: senderId,
              chunkIndex: chunkIndex,
              totalChunks: totalChunks,
              fileSha256: fileSha256,
            );
          }

          if (isGenerationCurrent != null && !isGenerationCurrent()) {
            await _safeDelete(destFile);
            await _safeDelete(partFile);
            await replayStore.remove(partitionKey: partitionKey);
            await _safeDelete(commitJournalFile);
            return const InboundFileChunkDecision.rejected(
              'stale generation post-commit',
            );
          }
        } catch (_) {
          await _safeDelete(destFile);
          await _safeDelete(partFile);
          await _safeDelete(commitJournalFile);
          return const InboundFileChunkDecision.rejected(
            'failed to commit anti-replay state',
          );
        }

        await _safeDelete(commitJournalFile);

        final savedFileName =
            destFile.uri.pathSegments.isNotEmpty
                ? destFile.uri.pathSegments.last
                : session.sanitizedFileName;
        final record = TransferRecord(
          id: transferId,
          direction: TransferDirection.received,
          kind: TransferKind.file,
          channel: channel,
          peerName: trustedPeer.displayName,
          peerDeviceId: senderId,
          content:
              '$savedFileName (${SharedFileAttachment.formatBytes(session.totalBytes)})',
          createdAt: now,
          fileName: savedFileName,
          fileSize: session.totalBytes,
          mimeType: session.mimeType,
          savedPath: destFile.path,
          completedChunks: session.totalChunks,
          totalChunks: session.totalChunks,
        );
        return InboundFileChunkDecision.completed(
          record: record,
          senderId: senderId,
          chunkIndex: chunkIndex,
          totalChunks: totalChunks,
          fileSha256: fileSha256,
        );
      } catch (_) {
        await _safeDelete(partFile);
        await _safeDelete(commitJournalFile);
        return const InboundFileChunkDecision.rejected('file finalization error');
      } finally {
        if (!keepSession) {
          _sessions.remove(partitionKey);
        }
        _notifySessionCount();
      }
  }

  String _buildBoundedCandidateName({
    required String stem,
    required String suffix,
    required String ext,
  }) {
    final maxStemRunes =
        (ProtocolConstants.maxFileNameRunes - suffix.runes.length - ext.runes.length)
            .clamp(1, ProtocolConstants.maxFileNameRunes);
    var boundedStem = stem.runes.length > maxStemRunes
        ? String.fromCharCodes(stem.runes.take(maxStemRunes))
        : stem;

    while (boundedStem.isNotEmpty &&
        utf8.encode('$boundedStem$suffix$ext').length >
            ProtocolConstants.maxFileNameUtf8Bytes) {
      final runes = boundedStem.runes.toList(growable: false);
      boundedStem = String.fromCharCodes(runes.sublist(0, runes.length - 1));
    }
    boundedStem = boundedStem.replaceAll(RegExp(r'[. ]+$'), '');
    if (boundedStem.isEmpty) {
      boundedStem = 'file';
    }
    return '$boundedStem$suffix$ext';
  }

  Future<File> _publishStagedFileAtomically({
    required File partFile,
    required File commitJournalFile,
    required String partitionKey,
    required int totalBytes,
    required String fileSha256,
    required DateTime now,
    required Directory dir,
    required String sanitizedName,
  }) async {
    final lastDot = sanitizedName.lastIndexOf('.');
    final hasExt = lastDot > 0 && lastDot < sanitizedName.length - 1;
    final stem = hasExt ? sanitizedName.substring(0, lastDot) : sanitizedName;
    final ext = hasExt ? sanitizedName.substring(lastDot) : '';
    final expiresAtMs = now.add(_dedupRetention).millisecondsSinceEpoch;

    Future<bool> attemptPublishTo(String candidatePath) async {
      if (await FileSystemEntity.type(candidatePath, followLinks: false) !=
          FileSystemEntityType.notFound) {
        return false;
      }
      final tmpJournal = File('${commitJournalFile.path}.tmp');
      await tmpJournal.writeAsString(
        jsonEncode(<String, Object>{
          'partitionKey': partitionKey,
          'targetPath': candidatePath,
          'totalBytes': totalBytes,
          'fileSha256': fileSha256,
          'expiresAtMs': expiresAtMs,
        }),
        flush: true,
      );
      await tmpJournal.rename(commitJournalFile.path);
      return _AtomicFilePublisher.tryPublishNoOverwrite(
        stagedFile: partFile,
        targetPath: candidatePath,
      );
    }

    for (var attempt = 0; attempt < 1000; attempt++) {
      final suffix = attempt == 0 ? '' : ' ($attempt)';
      final candidateName = _buildBoundedCandidateName(
        stem: stem,
        suffix: suffix,
        ext: ext,
      );
      final candidatePath = '${dir.path}${Platform.pathSeparator}$candidateName';
      if (await attemptPublishTo(candidatePath)) {
        return File(candidatePath);
      }
    }

    for (var fallbackAttempt = 0; fallbackAttempt < 8; fallbackAttempt++) {
      final fallbackName = _buildBoundedCandidateName(
        stem: stem,
        suffix: '_${AppSettings.generateTransferId().substring(0, 8)}',
        ext: ext,
      );
      final fallbackPath = '${dir.path}${Platform.pathSeparator}$fallbackName';
      if (await attemptPublishTo(fallbackPath)) {
        return File(fallbackPath);
      }
    }
    throw FileSystemException(
      'Unable to allocate non-colliding destination path',
      dir.path,
    );
  }

  Future<void> _evictExpiredSessions(DateTime now) async {
    final expiredKeys = <String>[];
    _sessions.forEach((key, session) {
      if (now.difference(session.updatedAt) >= sessionTtl) {
        expiredKeys.add(key);
      }
    });
    for (final key in expiredKeys) {
      final removed = _sessions.remove(key);
      if (removed != null) {
        await _safeDelete(removed.partFile);
      }
    }
    if (expiredKeys.isNotEmpty) {
      _notifySessionCount();
    }
  }

  /// Reconciles any crash-interrupted `.commit.json` journals before sweeping
  /// orphan `.staging` files:
  /// - If the destination file was already atomically published (matching length
  ///   and SHA-256) before the process crashed prior to `replayStore.checkAndRecord`,
  ///   records the replay entry so retries receive a `duplicate` ACK instead of
  ///   saving a duplicate file.
  /// - If the crash occurred before atomic publication completed, removes the
  ///   journal and staged `.part` file without recording replay state so sender
  ///   retries deliver the file cleanly.
  Future<int> _reconcileAndSweepStaging(
    Directory stagingDir,
    Directory receiveDir,
    DateTime now, {
    Set<String> protectedPaths = const <String>{},
  }) async {
    var freed = 0;
    try {
      final canonicalReceiveDir =
          await receiveDir.exists() ? await receiveDir.resolveSymbolicLinks() : null;
      final entities = await stagingDir.list(followLinks: false).toList();

      for (final entity in entities) {
        if (entity is! File || !entity.path.endsWith('.commit.json')) {
          continue;
        }
        if (protectedPaths.contains(entity.path)) {
          continue;
        }
        final basePrefix = entity.path.substring(0, entity.path.length - 12);
        final companionPart = File('$basePrefix.part');
        try {
          final raw = jsonDecode(await entity.readAsString());
          if (raw is Map<String, dynamic> && canonicalReceiveDir != null) {
            final partitionKey = raw['partitionKey'];
            final targetPath = raw['targetPath'];
            final totalBytes = raw['totalBytes'];
            final fileSha256 = raw['fileSha256'];
            final expiresAtMs = raw['expiresAtMs'];

            if (partitionKey is String &&
                partitionKey.isNotEmpty &&
                targetPath is String &&
                targetPath.isNotEmpty &&
                totalBytes is int &&
                fileSha256 is String &&
                expiresAtMs is int) {
              final targetType =
                  await FileSystemEntity.type(targetPath, followLinks: false);
              // On Windows, MoveFileExW moves `companionPart` away atomically on success.
              final windowsPartStillPresent =
                  Platform.isWindows && await companionPart.exists();
              if (targetType == FileSystemEntityType.file &&
                  !windowsPartStillPresent) {
                final targetFile = File(targetPath);
                final canonicalTarget = await targetFile.resolveSymbolicLinks();
                if (File(canonicalTarget).parent.path == canonicalReceiveDir &&
                    await targetFile.length() == totalBytes) {
                  final actualSha =
                      await cipher.computeStreamSha256(targetFile.openRead());
                  if (actualSha == fileSha256 &&
                      expiresAtMs > now.millisecondsSinceEpoch) {
                    await replayStore.checkAndRecord(
                      partitionKey: partitionKey,
                      now: now,
                      retention: Duration(
                        milliseconds: expiresAtMs - now.millisecondsSinceEpoch,
                      ),
                    );
                  }
                }
              }
            }
          }
        } catch (_) {
          // Ignore malformed journal and fall through to cleanup.
        } finally {
          if (!protectedPaths.contains(companionPart.path)) {
            freed += await _safeDeleteWithSize(companionPart);
          }
          freed += await _safeDeleteWithSize(entity);
        }
      }

      await for (final leftover in stagingDir.list(followLinks: false)) {
        if (leftover is File && !protectedPaths.contains(leftover.path)) {
          freed += await _safeDeleteWithSize(leftover);
        }
      }
    } catch (_) {}
    return freed;
  }

  Future<int> _safeDeleteWithSize(File file) async {
    try {
      if (await file.exists()) {
        final len = await file.length();
        await file.delete();
        return len;
      }
    } catch (_) {}
    return 0;
  }

  Future<void> _safeDelete(File file) async {
    try {
      if (await file.exists()) {
        await file.delete();
      }
    } catch (_) {}
  }
}

typedef _PosixMallocNative = ffi.Pointer<ffi.Uint8> Function(ffi.IntPtr);
typedef _PosixMallocDart = ffi.Pointer<ffi.Uint8> Function(int);
typedef _PosixFreeNative = ffi.Void Function(ffi.Pointer<ffi.Uint8>);
typedef _PosixFreeDart = void Function(ffi.Pointer<ffi.Uint8>);
typedef _PosixLinkNative = ffi.Int32 Function(
  ffi.Pointer<ffi.Uint8>,
  ffi.Pointer<ffi.Uint8>,
);
typedef _PosixLinkDart = int Function(
  ffi.Pointer<ffi.Uint8>,
  ffi.Pointer<ffi.Uint8>,
);

typedef _WinLocalAllocNative = ffi.Pointer<ffi.Uint16> Function(
  ffi.Uint32,
  ffi.IntPtr,
);
typedef _WinLocalAllocDart = ffi.Pointer<ffi.Uint16> Function(int, int);
typedef _WinLocalFreeNative = ffi.Pointer<ffi.Void> Function(
  ffi.Pointer<ffi.Uint16>,
);
typedef _WinLocalFreeDart = ffi.Pointer<ffi.Void> Function(
  ffi.Pointer<ffi.Uint16>,
);
typedef _WinMoveFileExWNative = ffi.Int32 Function(
  ffi.Pointer<ffi.Uint16>,
  ffi.Pointer<ffi.Uint16>,
  ffi.Uint32,
);
typedef _WinMoveFileExWDart = int Function(
  ffi.Pointer<ffi.Uint16>,
  ffi.Pointer<ffi.Uint16>,
  int,
);

/// Publishes a completed `.staging` file into the destination directory
/// atomically without ever creating an empty/partial visible file or
/// overwriting an existing file (`link()` -> `EEXIST` on POSIX,
/// `MoveFileExW(..., 0)` -> `ERROR_ALREADY_EXISTS` on Windows).
class _AtomicFilePublisher {
  _AtomicFilePublisher._();

  static bool _posixInitialized = false;
  static _PosixMallocDart? _posixMalloc;
  static _PosixFreeDart? _posixFree;
  static _PosixLinkDart? _posixLink;

  static bool _winInitialized = false;
  static _WinLocalAllocDart? _winLocalAlloc;
  static _WinLocalFreeDart? _winLocalFree;
  static _WinMoveFileExWDart? _winMoveFileExW;

  static void _ensurePosixLoaded() {
    if (_posixInitialized) return;
    _posixInitialized = true;
    try {
      final lib = Platform.isAndroid
          ? ffi.DynamicLibrary.open('libc.so')
          : ffi.DynamicLibrary.process();
      _posixMalloc = lib.lookupFunction<_PosixMallocNative, _PosixMallocDart>(
        'malloc',
      );
      _posixFree = lib.lookupFunction<_PosixFreeNative, _PosixFreeDart>('free');
      _posixLink = lib.lookupFunction<_PosixLinkNative, _PosixLinkDart>('link');
    } catch (_) {
      _posixMalloc = null;
      _posixFree = null;
      _posixLink = null;
    }
  }

  static void _ensureWindowsLoaded() {
    if (_winInitialized) return;
    _winInitialized = true;
    try {
      final k32 = ffi.DynamicLibrary.open('kernel32.dll');
      _winLocalAlloc =
          k32.lookupFunction<_WinLocalAllocNative, _WinLocalAllocDart>(
        'LocalAlloc',
      );
      _winLocalFree =
          k32.lookupFunction<_WinLocalFreeNative, _WinLocalFreeDart>(
        'LocalFree',
      );
      _winMoveFileExW =
          k32.lookupFunction<_WinMoveFileExWNative, _WinMoveFileExWDart>(
        'MoveFileExW',
      );
    } catch (_) {
      _winLocalAlloc = null;
      _winLocalFree = null;
      _winMoveFileExW = null;
    }
  }

  /// Returns `true` when [stagedFile] was atomically published to [targetPath]
  /// (and [stagedFile] removed), or `false` if [targetPath] already exists.
  static Future<bool> tryPublishNoOverwrite({
    required File stagedFile,
    required String targetPath,
  }) async {
    if (Platform.isWindows) {
      _ensureWindowsLoaded();
      final alloc = _winLocalAlloc;
      final free = _winLocalFree;
      final moveEx = _winMoveFileExW;
      if (alloc != null && free != null && moveEx != null) {
        final pSrc = _allocUtf16(stagedFile.path, alloc);
        ffi.Pointer<ffi.Uint16> pDst = ffi.nullptr;
        try {
          pDst = _allocUtf16(targetPath, alloc);
          // dwFlags = 0 (no MOVEFILE_REPLACE_EXISTING): atomic NTFS rename that
          // fails without overwriting when targetPath already exists.
          if (moveEx(pSrc, pDst, 0) != 0) {
            return true;
          }
          if (await FileSystemEntity.type(targetPath, followLinks: false) !=
              FileSystemEntityType.notFound) {
            return false;
          }
          // Retry with backoff: antivirus scanners, the Windows Search indexer
          // or cloud-sync clients commonly hold the freshly written staging
          // file open for a moment, which makes MoveFileExW fail transiently.
          for (var attempt = 1; attempt <= 8; attempt++) {
            await Future<void>.delayed(Duration(milliseconds: 100 * attempt));
            if (moveEx(pSrc, pDst, 0) != 0) {
              return true;
            }
            if (await FileSystemEntity.type(targetPath, followLinks: false) !=
                FileSystemEntityType.notFound) {
              return false;
            }
          }
          throw FileSystemException('MoveFileExW failed', targetPath);
        } finally {
          if (pDst != ffi.nullptr) free(pDst);
          free(pSrc);
        }
      }
    } else if (Platform.isLinux || Platform.isAndroid || Platform.isMacOS) {
      _ensurePosixLoaded();
      final mallocFn = _posixMalloc;
      final freeFn = _posixFree;
      final linkFn = _posixLink;
      if (mallocFn != null && freeFn != null && linkFn != null) {
        final pSrc = _allocUtf8(stagedFile.path, mallocFn);
        ffi.Pointer<ffi.Uint8> pDst = ffi.nullptr;
        var linked = false;
        try {
          pDst = _allocUtf8(targetPath, mallocFn);
          linked = linkFn(pSrc, pDst) == 0;
        } finally {
          if (pDst != ffi.nullptr) freeFn(pDst);
          freeFn(pSrc);
        }
        if (linked) {
          try {
            if (await stagedFile.exists()) {
              await stagedFile.delete();
            }
          } catch (_) {}
          return true;
        }
        if (await FileSystemEntity.type(targetPath, followLinks: false) !=
            FileSystemEntityType.notFound) {
          return false;
        }
      }
    }

    // Fallback for filesystems that do not support hardlinks (e.g. FAT/exFAT):
    if (await FileSystemEntity.type(targetPath, followLinks: false) !=
        FileSystemEntityType.notFound) {
      return false;
    }
    await stagedFile.rename(targetPath);
    return true;
  }

  static ffi.Pointer<ffi.Uint8> _allocUtf8(
    String s,
    _PosixMallocDart mallocFn,
  ) {
    final bytes = utf8.encode(s);
    final ptr = mallocFn(bytes.length + 1);
    if (ptr == ffi.nullptr) {
      throw const FileSystemException('Native malloc failed');
    }
    final buf = ptr.asTypedList(bytes.length + 1);
    buf.setRange(0, bytes.length, bytes);
    buf[bytes.length] = 0;
    return ptr;
  }

  static ffi.Pointer<ffi.Uint16> _allocUtf16(
    String s,
    _WinLocalAllocDart allocFn,
  ) {
    final units = s.codeUnits;
    final ptr = allocFn(0, (units.length + 1) * 2);
    if (ptr == ffi.nullptr) {
      throw const FileSystemException('Native LocalAlloc failed');
    }
    final buf = ptr.asTypedList(units.length + 1);
    buf.setRange(0, units.length, units);
    buf[units.length] = 0;
    return ptr;
  }
}
