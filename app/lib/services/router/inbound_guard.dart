import '../../core/config/app_config.dart';
import '../../core/crypto/payload_cipher.dart';
import '../../core/models/models.dart';

enum InboundStatus { accepted, duplicate, rejected }

class InboundDecision {
  const InboundDecision._({
    required this.status,
    this.record,
    this.reason,
  });

  const InboundDecision.accepted(TransferRecord record)
      : this._(status: InboundStatus.accepted, record: record);

  const InboundDecision.duplicate(TransferRecord record)
      : this._(status: InboundStatus.duplicate, record: record);

  const InboundDecision.rejected(String reason)
      : this._(status: InboundStatus.rejected, reason: reason);

  final InboundStatus status;
  final TransferRecord? record;
  final String? reason;
}

class _DedupEntry {
  const _DedupEntry({required this.record, required this.expiresAt});

  final TransferRecord record;
  final DateTime expiresAt;
}

/// Shared inbound security gate for both LAN and Cloud channels.
///
/// Enforces:
/// 1. Protocol v2 only (rejects legacy or plaintext payloads)
/// 2. Room, sender, and recipient checks
/// 3. Timestamp freshness window (anti-replay)
/// 4. AEAD decryption & AAD verification
/// 5. Atomic deduplication whose retention exceeds the freshness window
class InboundTransferGuard {
  InboundTransferGuard({
    required this.cipher,
    DateTime Function()? clock,
    Duration freshnessWindow = ProtocolConstants.messageFreshnessWindow,
    Duration dedupRetention = ProtocolConstants.dedupRetentionWindow,
  })  : assert(dedupRetention > freshnessWindow),
        _clock = clock ?? DateTime.now,
        _freshnessWindow = freshnessWindow,
        _dedupRetention = dedupRetention;

  final PayloadCipher cipher;
  final DateTime Function() _clock;
  final Duration _freshnessWindow;
  final Duration _dedupRetention;

  final Map<String, _DedupEntry> _seen = {};

  Future<InboundDecision> verifyAndAccept({
    required Map<String, dynamic> message,
    required AppSettings settings,
    required TransportChannel channel,
  }) async {
    final version = (message['protocolVersion'] as num?)?.toInt();
    if (version != ProtocolConstants.protocolVersion) {
      return const InboundDecision.rejected('unsupported protocol version');
    }

    // Plaintext downgrade is strictly forbidden.
    if (message['encrypted'] == false) {
      return const InboundDecision.rejected('plaintext payloads are forbidden');
    }

    final roomId = message['roomId'];
    final transferId = message['id'];
    final senderId = message['senderId'];
    final senderName = message['senderName'];
    final recipientId = (message['recipientId'] as String?) ?? '';
    final kind = message['kind'];
    final sentAtMs = (message['sentAtMs'] as num?)?.toInt();
    final envelopeRaw = message['envelope'];

    if (roomId is! String || roomId != settings.roomId) {
      return const InboundDecision.rejected('room mismatch');
    }
    if (transferId is! String || transferId.trim().isEmpty) {
      return const InboundDecision.rejected('missing transfer id');
    }
    if (senderId is! String ||
        senderId.trim().isEmpty ||
        senderId == settings.deviceId) {
      return const InboundDecision.rejected('invalid sender');
    }
    if (recipientId.isNotEmpty && recipientId != settings.deviceId) {
      return const InboundDecision.rejected('recipient mismatch');
    }
    if (kind != 'text') {
      return const InboundDecision.rejected('unsupported transfer kind');
    }
    if (sentAtMs == null) {
      return const InboundDecision.rejected('missing timestamp');
    }
    if (envelopeRaw is! Map<String, dynamic>) {
      return const InboundDecision.rejected('missing encrypted envelope');
    }

    final now = _clock();
    final sentAt = DateTime.fromMillisecondsSinceEpoch(sentAtMs, isUtc: true);
    final skew = now.toUtc().difference(sentAt).abs();
    if (skew > _freshnessWindow) {
      return const InboundDecision.rejected('message expired or clock skew too large');
    }

    final metadata = TransferAuthMetadata(
      protocolVersion: version!,
      roomId: roomId,
      senderId: senderId,
      recipientId: recipientId,
      transferId: transferId,
      kind: kind as String,
      sentAtMs: sentAtMs,
    );

    final String plaintext;
    try {
      final envelope = EncryptedEnvelope.fromJson(envelopeRaw);
      plaintext = await cipher.decryptText(
        envelope: envelope,
        pairKey: settings.pairKey,
        metadata: metadata,
      );
    } on CipherAuthenticationException {
      return const InboundDecision.rejected('authentication failed');
    }

    _evictExpired(now);

    final dedupKey = '$senderId:$transferId';
    final existing = _seen[dedupKey];
    if (existing != null) {
      return InboundDecision.duplicate(existing.record);
    }

    final record = TransferRecord(
      id: transferId,
      direction: TransferDirection.received,
      kind: TransferKind.text,
      channel: channel,
      peerName: (senderName is String && senderName.trim().isNotEmpty)
          ? senderName
          : senderId,
      content: plaintext,
      createdAt: now,
    );

    _seen[dedupKey] = _DedupEntry(
      record: record,
      expiresAt: now.add(_dedupRetention),
    );
    return InboundDecision.accepted(record);
  }

  void _evictExpired(DateTime now) {
    _seen.removeWhere((_, entry) => !entry.expiresAt.isAfter(now));
  }

  void clear() => _seen.clear();
}
