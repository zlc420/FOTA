import 'dart:async';

import '../../core/config/app_config.dart';
import '../../core/crypto/payload_cipher.dart';
import '../../core/models/models.dart';
import '../../core/storage/replay_store.dart';

enum InboundStatus { accepted, duplicate, rejected }

class InboundDecision {
  const InboundDecision._({
    required this.status,
    this.transferId,
    this.senderId,
    this.record,
    this.reason,
  });

  InboundDecision.accepted(TransferRecord record, {required String senderId})
      : this._(
          status: InboundStatus.accepted,
          transferId: record.id,
          senderId: senderId,
          record: record,
        );

  const InboundDecision.duplicate({
    required String transferId,
    required String senderId,
  }) : this._(
          status: InboundStatus.duplicate,
          transferId: transferId,
          senderId: senderId,
        );

  const InboundDecision.rejected(String reason)
      : this._(status: InboundStatus.rejected, reason: reason);

  final InboundStatus status;
  final String? transferId;
  final String? senderId;
  final TransferRecord? record;
  final String? reason;
}

/// Shared inbound security gate for both LAN and Cloud channels.
///
/// Enforces:
/// 1. Protocol v2 only, strict field bounds, no plaintext downgrade
/// 2. Cloud outer `fromDeviceId` == inner `senderId` binding
/// 3. Enrolled `TrustedPeer` lookup + Ed25519 signature verification
/// 4. Timestamp freshness window (`±5 min`)
/// 5. AES-256-GCM decryption with length-prefixed AAD
/// 6. Serialized, persistent, metadata-only anti-replay commit partitioned by
///    `(roomId, keyEpoch, senderId, transferId)` with generation re-check
/// 7. Trusted peer displayName (never unauthenticated wire display name)
class InboundTransferGuard {
  InboundTransferGuard({
    required this.cipher,
    required this.replayStore,
    DateTime Function()? clock,
    Duration freshnessWindow = ProtocolConstants.messageFreshnessWindow,
    Duration dedupRetention = ProtocolConstants.dedupRetentionWindow,
  })  : assert(dedupRetention > freshnessWindow),
        _clock = clock ?? DateTime.now,
        _freshnessWindow = freshnessWindow,
        _dedupRetention = dedupRetention;

  final PayloadCipher cipher;
  final ReplayStore replayStore;
  final DateTime Function() _clock;
  final Duration _freshnessWindow;
  final Duration _dedupRetention;

  Future<void> _serialLock = Future<void>.value();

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

  Future<InboundDecision> verifyAndAccept({
    required Map<String, dynamic> message,
    required AppSettings settings,
    required TransportChannel channel,
    String? authenticatedOuterSenderId,
    bool Function()? isGenerationCurrent,
  }) async {
    final version = message['protocolVersion'];
    if (version is! int || version != ProtocolConstants.protocolVersion) {
      return const InboundDecision.rejected('unsupported protocol version');
    }

    if (message['encrypted'] == false) {
      return const InboundDecision.rejected('plaintext payloads are forbidden');
    }

    final roomId = message['roomId'];
    final transferId = message['id'];
    final senderId = message['senderId'];
    final recipientId = (message['recipientId'] as String?) ?? '';
    final kind = message['kind'];
    final sentAtMs = message['sentAtMs'];
    final signature = message['senderSignature'];
    final envelopeRaw = message['envelope'];

    if (roomId is! String ||
        !AppSettings.isValidIdentifier(roomId) ||
        roomId != settings.roomId) {
      return const InboundDecision.rejected('room mismatch');
    }
    if (transferId is! String || !AppSettings.isValidIdentifier(transferId)) {
      return const InboundDecision.rejected('invalid transfer id');
    }
    if (senderId is! String ||
        !AppSettings.isValidIdentifier(senderId) ||
        senderId == settings.deviceId) {
      return const InboundDecision.rejected('invalid sender');
    }
    if (channel == TransportChannel.cloud) {
      if (authenticatedOuterSenderId == null ||
          authenticatedOuterSenderId != senderId) {
        return const InboundDecision.rejected(
          'cloud outer sender mismatch with inner sender',
        );
      }
    }
    if (recipientId.isNotEmpty &&
        (!AppSettings.isValidIdentifier(recipientId) ||
            recipientId != settings.deviceId)) {
      return const InboundDecision.rejected('recipient mismatch');
    }
    if (kind is! String || kind != 'text') {
      return const InboundDecision.rejected('unsupported transfer kind');
    }
    if (sentAtMs is! int || sentAtMs <= 0) {
      return const InboundDecision.rejected('invalid timestamp');
    }
    if (signature is! String || signature.isEmpty) {
      return const InboundDecision.rejected('missing sender signature');
    }
    if (envelopeRaw is! Map<String, dynamic>) {
      return const InboundDecision.rejected('missing encrypted envelope');
    }

    final trustedPeer = settings.trustedPeers[senderId];
    if (trustedPeer == null) {
      return const InboundDecision.rejected('sender device is not paired/trusted');
    }

    final now = _clock();
    final sentAt = DateTime.fromMillisecondsSinceEpoch(sentAtMs, isUtc: true);
    if (now.toUtc().difference(sentAt).abs() > _freshnessWindow) {
      return const InboundDecision.rejected('message expired or clock skew too large');
    }

    final metadata = TransferAuthMetadata(
      protocolVersion: version,
      roomId: roomId,
      senderId: senderId,
      recipientId: recipientId,
      transferId: transferId,
      kind: kind,
      sentAtMs: sentAtMs,
    );

    final String plaintext;
    final String keyEpoch;
    try {
      final envelope = EncryptedEnvelope.fromJson(envelopeRaw);
      await cipher.verifyTransferSignature(
        publicKey: trustedPeer.publicKey,
        signature: signature,
        metadata: metadata,
        envelope: envelope,
      );
      plaintext = await cipher.decryptText(
        envelope: envelope,
        pairKey: settings.pairKey,
        metadata: metadata,
      );
      keyEpoch = await cipher.computeKeyEpoch(settings.pairKey);
    } on CipherAuthenticationException {
      return const InboundDecision.rejected('authentication failed');
    }

    // Serialize check-and-commit across LAN & Cloud so concurrent arrivals of
    // the same transferId never double-accept, and re-verify generation right
    // before committing persistent replay state.
    return _runSerialized(() async {
      if (isGenerationCurrent != null && !isGenerationCurrent()) {
        return const InboundDecision.rejected('stale configuration or channel');
      }

      final partitionKey = '$roomId|$keyEpoch|$senderId|$transferId';
      final bool isFresh;
      try {
        isFresh = await replayStore.checkAndRecord(
          partitionKey: partitionKey,
          now: now,
          retention: _dedupRetention,
        );
      } on ReplayCapacityExceededException {
        return const InboundDecision.rejected('replay capacity exceeded');
      } catch (_) {
        return const InboundDecision.rejected('replay store unavailable');
      }

      // Recheck generation AFTER awaiting async replay persistence so mid-await
      // settings/channel switches never deliver a stale message to UI/clipboard.
      if (isGenerationCurrent != null && !isGenerationCurrent()) {
        return const InboundDecision.rejected(
          'stale configuration after replay persistence',
        );
      }

      if (!isFresh) {
        return InboundDecision.duplicate(
          transferId: transferId,
          senderId: senderId,
        );
      }

      final record = TransferRecord(
        id: transferId,
        direction: TransferDirection.received,
        kind: TransferKind.text,
        channel: channel,
        peerName: trustedPeer.displayName,
        peerDeviceId: senderId,
        content: plaintext,
        createdAt: now,
      );
      return InboundDecision.accepted(record, senderId: senderId);
    });
  }

  /// Verifies and accepts an Offline Inbox text message delivered over a
  /// server `inbox` frame. Requires inner `kind == "inbox_text"` (bound in
  /// AEAD AAD & Ed25519 signature), enforces a 72h+5m freshness window, and
  /// isolates replay keys under the `inbox|` prefix for 72h+10m.
  Future<InboundDecision> verifyAndAcceptInbox({
    required Map<String, dynamic> message,
    required AppSettings settings,
    required String? authenticatedOuterSenderId,
    bool Function()? isGenerationCurrent,
  }) async {
    final version = message['protocolVersion'];
    if (version is! int || version != ProtocolConstants.protocolVersion) {
      return const InboundDecision.rejected('unsupported protocol version');
    }

    if (message['encrypted'] == false) {
      return const InboundDecision.rejected('plaintext payloads are forbidden');
    }

    final roomId = message['roomId'];
    final transferId = message['id'];
    final senderId = message['senderId'];
    final recipientId = (message['recipientId'] as String?) ?? '';
    final kind = message['kind'];
    final sentAtMs = message['sentAtMs'];
    final signature = message['senderSignature'];
    final envelopeRaw = message['envelope'];

    if (roomId is! String ||
        !AppSettings.isValidIdentifier(roomId) ||
        roomId != settings.roomId) {
      return const InboundDecision.rejected('room mismatch');
    }
    if (transferId is! String || !AppSettings.isValidIdentifier(transferId)) {
      return const InboundDecision.rejected('invalid transfer id');
    }
    if (senderId is! String ||
        !AppSettings.isValidIdentifier(senderId) ||
        senderId == settings.deviceId) {
      return const InboundDecision.rejected('invalid sender');
    }
    if (authenticatedOuterSenderId == null ||
        authenticatedOuterSenderId != senderId) {
      return const InboundDecision.rejected(
        'inbox outer sender mismatch with inner sender',
      );
    }
    if (recipientId.isEmpty ||
        !AppSettings.isValidIdentifier(recipientId) ||
        recipientId != settings.deviceId) {
      return const InboundDecision.rejected('recipient mismatch');
    }
    if (kind is! String || kind != 'inbox_text') {
      return const InboundDecision.rejected('unsupported inbox transfer kind');
    }
    if (sentAtMs is! int || sentAtMs <= 0) {
      return const InboundDecision.rejected('invalid timestamp');
    }
    if (signature is! String || signature.isEmpty) {
      return const InboundDecision.rejected('missing sender signature');
    }
    if (envelopeRaw is! Map<String, dynamic>) {
      return const InboundDecision.rejected('missing encrypted envelope');
    }

    final trustedPeer = settings.trustedPeers[senderId];
    if (trustedPeer == null) {
      return const InboundDecision.rejected('sender device is not paired/trusted');
    }

    final now = _clock();
    final sentAt = DateTime.fromMillisecondsSinceEpoch(sentAtMs, isUtc: true);
    if (now.toUtc().difference(sentAt).abs() >
        ProtocolConstants.inboxFreshnessWindow) {
      return const InboundDecision.rejected('inbox message expired or clock skew');
    }

    final metadata = TransferAuthMetadata(
      protocolVersion: version,
      roomId: roomId,
      senderId: senderId,
      recipientId: recipientId,
      transferId: transferId,
      kind: kind,
      sentAtMs: sentAtMs,
    );

    final String plaintext;
    final String keyEpoch;
    try {
      final envelope = EncryptedEnvelope.fromJson(envelopeRaw);
      await cipher.verifyTransferSignature(
        publicKey: trustedPeer.publicKey,
        signature: signature,
        metadata: metadata,
        envelope: envelope,
      );
      plaintext = await cipher.decryptText(
        envelope: envelope,
        pairKey: settings.pairKey,
        metadata: metadata,
      );
      keyEpoch = await cipher.computeKeyEpoch(settings.pairKey);
    } on CipherAuthenticationException {
      return const InboundDecision.rejected('authentication failed');
    }

    return _runSerialized(() async {
      if (isGenerationCurrent != null && !isGenerationCurrent()) {
        return const InboundDecision.rejected('stale configuration or channel');
      }

      final partitionKey = 'inbox|$roomId|$keyEpoch|$senderId|$transferId';
      final bool isFresh;
      try {
        isFresh = await replayStore.checkAndRecord(
          partitionKey: partitionKey,
          now: now,
          retention: ProtocolConstants.inboxDedupRetentionWindow,
        );
      } on ReplayCapacityExceededException {
        return const InboundDecision.rejected('replay capacity exceeded');
      } catch (_) {
        return const InboundDecision.rejected('replay store unavailable');
      }

      if (isGenerationCurrent != null && !isGenerationCurrent()) {
        return const InboundDecision.rejected(
          'stale configuration after replay persistence',
        );
      }

      if (!isFresh) {
        return InboundDecision.duplicate(
          transferId: transferId,
          senderId: senderId,
        );
      }

      final record = TransferRecord(
        id: transferId,
        direction: TransferDirection.received,
        kind: TransferKind.text,
        channel: TransportChannel.cloud,
        peerName: trustedPeer.displayName,
        peerDeviceId: senderId,
        content: plaintext,
        createdAt: now,
      );
      return InboundDecision.accepted(record, senderId: senderId);
    });
  }
}
