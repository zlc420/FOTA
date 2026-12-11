import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/config/app_config.dart';
import '../../core/models/models.dart';
import '../../services/router/transfer_router.dart';
import '../pages/settings_page.dart';
import '../theme/fota_theme.dart';

/// Email-account pairing tab inside [showPairingBottomSheet].
///
/// Allows logging in with a 6-digit email verification code against the
/// configured NAS / Cloud relay server, viewing devices registered under the
/// same account with 20-digit (4x5) visual safety codes, one-tap pairing, and logout.
class AccountLoginTab extends StatefulWidget {
  const AccountLoginTab({
    super.key,
    required this.router,
    this.onPairedSuccess,
  });

  final TransferRouter router;
  final VoidCallback? onPairedSuccess;

  @override
  State<AccountLoginTab> createState() => _AccountLoginTabState();
}

class _AccountLoginTabState extends State<AccountLoginTab> {
  final TextEditingController _emailController = TextEditingController();
  final TextEditingController _codeController = TextEditingController();

  bool _requestingCode = false;
  bool _verifying = false;
  bool _codeSent = false;
  bool _loadingDevices = false;
  bool _loggingOut = false;
  String? _pairingDeviceId;
  String? _handlingInviteDeviceId;
  String? _errorMessage;
  List<AccountDevice> _devices = const <AccountDevice>[];

  @override
  void initState() {
    super.initState();
    if (widget.router.isAccountLoggedIn) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) {
          unawaited(_loadDevices());
        }
      });
    }
  }

  @override
  void dispose() {
    _emailController.dispose();
    _codeController.dispose();
    super.dispose();
  }

  bool get _hasRelayUrl {
    final configured = widget.router.settings.relayUrl.trim();
    return configured.isNotEmpty ||
        ProtocolConstants.officialRelayUrl.trim().isNotEmpty;
  }

  void _showSnack(String msg) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _requestCode() async {
    final email = _emailController.text.trim();
    if (email.isEmpty || !email.contains('@')) {
      setState(() => _errorMessage = '请输入有效的邮箱地址');
      return;
    }
    setState(() {
      _requestingCode = true;
      _errorMessage = null;
    });
    try {
      await widget.router.requestAccountCode(email);
      if (!mounted) return;
      setState(() => _codeSent = true);
      _showSnack('验证码已发送，请查收邮箱');
    } catch (e) {
      if (!mounted) return;
      setState(() => _errorMessage = e.toString());
    } finally {
      if (mounted) {
        setState(() => _requestingCode = false);
      }
    }
  }

  Future<void> _verifyAndLogin() async {
    final email = _emailController.text.trim();
    final code = _codeController.text.trim();
    if (email.isEmpty || !email.contains('@')) {
      setState(() => _errorMessage = '请输入有效的邮箱地址');
      return;
    }
    if (code.length < 4) {
      setState(() => _errorMessage = '请输入邮箱收到的 6 位验证码');
      return;
    }
    setState(() {
      _verifying = true;
      _errorMessage = null;
    });
    try {
      await widget.router.verifyAccountCode(email, code);
      if (!mounted) return;
      _codeController.clear();
      _showSnack('邮箱账号登录成功');
      await _loadDevices();
    } catch (e) {
      if (!mounted) return;
      setState(() => _errorMessage = e.toString());
    } finally {
      if (mounted) {
        setState(() => _verifying = false);
      }
    }
  }

  Future<void> _loadDevices() async {
    if (_loadingDevices || !widget.router.isAccountLoggedIn) return;
    setState(() {
      _loadingDevices = true;
      _errorMessage = null;
    });
    try {
      final list = await widget.router.listAccountDevices();
      try {
        await widget.router.syncAccountInvites();
      } catch (_) {
        // Best-effort invite sync; do not block rendering the device list.
      }
      if (!mounted) return;
      setState(() => _devices = list);
    } catch (e) {
      if (!mounted) return;
      setState(() => _errorMessage = e.toString());
    } finally {
      if (mounted) {
        setState(() => _loadingDevices = false);
      }
    }
  }

  Future<void> _pairDevice(AccountDevice device) async {
    if (_pairingDeviceId != null) return;
    setState(() {
      _pairingDeviceId = device.deviceId;
      _errorMessage = null;
    });
    try {
      final trusted = await widget.router.pairWithAccountDevice(device.deviceId);
      if (!mounted) return;
      _showSnack('已与「${trusted.displayName}」建立端到端配对');
      widget.onPairedSuccess?.call();
    } catch (e) {
      if (!mounted) return;
      setState(() => _errorMessage = e.toString());
    } finally {
      if (mounted) {
        setState(() => _pairingDeviceId = null);
      }
    }
  }

  Future<void> _acceptInvite(PendingAccountInvite invite) async {
    if (_handlingInviteDeviceId != null) return;
    final willReplace = invite.willReplaceCurrentGroup;
    if (willReplace) {
      final confirmed = await showDialog<bool>(
        context: context,
        builder: (dialogCtx) => AlertDialog(
          key: const ValueKey('account_replace_group_dialog'),
          title: const Text(
            '确认替换当前配对组',
            style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
          ),
          content: Text(
            '接受来自「${invite.fromDeviceName}」（安全码 ${invite.safetyCode}）的邀请后将替换当前配对组，本机现有其他已配对设备将被解除。确定继续吗？',
            style: const TextStyle(
              fontSize: 13.5,
              color: FotaPalette.textSecondary,
              height: 1.45,
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(dialogCtx).pop(false),
              child: const Text('取消'),
            ),
            FilledButton(
              key: const ValueKey('account_confirm_replace_btn'),
              onPressed: () => Navigator.of(dialogCtx).pop(true),
              child: const Text('确认接受'),
            ),
          ],
        ),
      );
      if (confirmed != true || !mounted) return;
    }

    setState(() {
      _handlingInviteDeviceId = invite.fromDeviceId;
      _errorMessage = null;
    });
    try {
      final peer = await widget.router.acceptAccountInvite(invite.fromDeviceId);
      if (!mounted) return;
      _showSnack('已接受来自「${peer.displayName}」的配对邀请');
      widget.onPairedSuccess?.call();
    } catch (e) {
      if (!mounted) return;
      setState(() => _errorMessage = e.toString());
    } finally {
      if (mounted) {
        setState(() => _handlingInviteDeviceId = null);
      }
    }
  }

  void _rejectInvite(PendingAccountInvite invite) {
    if (_handlingInviteDeviceId != null) return;
    widget.router.rejectAccountInvite(invite.fromDeviceId);
    _showSnack('已拒绝来自「${invite.fromDeviceName}」的配对邀请');
  }

  Future<void> _logout() async {
    if (_loggingOut) return;
    setState(() {
      _loggingOut = true;
      _errorMessage = null;
    });
    try {
      await widget.router.logoutAccount();
      if (!mounted) return;
      setState(() {
        _devices = const <AccountDevice>[];
        _codeSent = false;
      });
      _showSnack('已退出邮箱账号');
    } catch (e) {
      if (!mounted) return;
      setState(() => _errorMessage = e.toString());
    } finally {
      if (mounted) {
        setState(() => _loggingOut = false);
      }
    }
  }

  IconData _platformIcon(DevicePlatform platform) {
    switch (platform) {
      case DevicePlatform.android:
        return Icons.phone_android_rounded;
      case DevicePlatform.windows:
        return Icons.desktop_windows_rounded;
      case DevicePlatform.ios:
        return Icons.phone_iphone_rounded;
      case DevicePlatform.macos:
        return Icons.laptop_mac_rounded;
      case DevicePlatform.other:
        return Icons.devices_rounded;
    }
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.router,
      builder: (context, _) {
        if (!_hasRelayUrl) {
          return Container(
            key: const ValueKey('account_no_relay_guide'),
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: FotaPalette.surfaceMuted,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: FotaPalette.borderSubtle),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Row(
                  children: [
                    Icon(
                      Icons.cloud_off_rounded,
                      size: 19,
                      color: FotaPalette.warning,
                    ),
                    SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '尚未配置 NAS / 云端中转地址',
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w700,
                          color: FotaPalette.textPrimary,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                const Text(
                  '邮箱账号配对与离线消息暂存需要连接你的 NAS 或云端中转服务。请先前往设置填写「NAS / 云端中转地址」。',
                  style: TextStyle(
                    fontSize: 12.5,
                    color: FotaPalette.textSecondary,
                    height: 1.4,
                  ),
                ),
                const SizedBox(height: 12),
                FilledButton.tonalIcon(
                  key: const ValueKey('account_goto_settings_btn'),
                  onPressed: () {
                    final nav = Navigator.of(context);
                    if (nav.canPop()) {
                      nav.pop();
                    }
                    showSettingsBottomSheet(nav.context, widget.router);
                  },
                  icon: const Icon(Icons.settings_outlined, size: 17),
                  label: const Text('前往设置填写中转地址'),
                ),
              ],
            ),
          );
        }

        if (widget.router.isAccountLoggedIn) {
          return _buildLoggedInView(context);
        }
        return _buildLoginForm();
      },
    );
  }

  Widget _buildLoginForm() {
    return Column(
      key: const ValueKey('account_login_form'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TextField(
          key: const ValueKey('account_email_input'),
          controller: _emailController,
          enabled: !_requestingCode && !_verifying,
          keyboardType: TextInputType.emailAddress,
          decoration: InputDecoration(
            hintText: '输入邮箱地址',
            hintStyle: const TextStyle(
              fontSize: 13,
              color: FotaPalette.textMuted,
            ),
            filled: true,
            fillColor: FotaPalette.surfaceMuted,
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 14,
              vertical: 12,
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(14),
              borderSide: const BorderSide(color: FotaPalette.borderSubtle),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(14),
              borderSide: const BorderSide(
                color: FotaPalette.primary,
                width: 1.5,
              ),
            ),
          ),
        ),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: TextField(
                key: const ValueKey('account_code_input'),
                controller: _codeController,
                enabled: !_verifying,
                keyboardType: TextInputType.number,
                onSubmitted: (_) => _verifyAndLogin(),
                decoration: InputDecoration(
                  hintText: _codeSent ? '输入 6 位邮箱验证码' : '6 位验证码',
                  hintStyle: const TextStyle(
                    fontSize: 13,
                    color: FotaPalette.textMuted,
                  ),
                  filled: true,
                  fillColor: FotaPalette.surfaceMuted,
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 12,
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(14),
                    borderSide:
                        const BorderSide(color: FotaPalette.borderSubtle),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(14),
                    borderSide: const BorderSide(
                      color: FotaPalette.primary,
                      width: 1.5,
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            SizedBox(
              height: 46,
              child: OutlinedButton(
                key: const ValueKey('account_request_code_btn'),
                onPressed: _requestingCode || _verifying ? null : _requestCode,
                child: _requestingCode
                    ? const SizedBox(
                        width: 15,
                        height: 15,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Text('获取验证码'),
              ),
            ),
          ],
        ),
        if (_errorMessage != null) ...[
          const SizedBox(height: 8),
          Text(
            _errorMessage!,
            style: const TextStyle(fontSize: 12, color: Color(0xFFB91C1C)),
          ),
        ],
        const SizedBox(height: 12),
        SizedBox(
          height: 44,
          child: FilledButton(
            key: const ValueKey('account_verify_btn'),
            onPressed: _verifying ? null : _verifyAndLogin,
            child: _verifying
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Colors.white,
                    ),
                  )
                : const Text('登录'),
          ),
        ),
      ],
    );
  }

  Widget _buildLoggedInView(BuildContext context) {
    final router = widget.router;
    final selfId = router.settings.deviceId;
    final trustedIds = router.settings.trustedPeers.keys.toSet();
    final pendingInvites = router.pendingAccountInvites;
    final otherDevices = _devices
        .where((d) => d.deviceId != selfId)
        .toList(growable: false);

    return Column(
      key: const ValueKey('account_logged_in_view'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          decoration: BoxDecoration(
            color: FotaPalette.primarySoft,
            borderRadius: BorderRadius.circular(14),
          ),
          child: Row(
            children: [
              const Icon(
                Icons.alternate_email_rounded,
                size: 18,
                color: FotaPalette.primary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  router.accountEmail,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    color: FotaPalette.textPrimary,
                  ),
                ),
              ),
              IconButton(
                key: const ValueKey('account_refresh_devices_btn'),
                tooltip: '刷新设备列表',
                visualDensity: VisualDensity.compact,
                onPressed: _loadingDevices ? null : _loadDevices,
                icon: const Icon(Icons.refresh_rounded, size: 18),
              ),
              TextButton(
                key: const ValueKey('account_logout_btn'),
                style: TextButton.styleFrom(
                  visualDensity: VisualDensity.compact,
                  foregroundColor: const Color(0xFFB91C1C),
                ),
                onPressed: _loggingOut ? null : _logout,
                child: const Text('退出登录'),
              ),
            ],
          ),
        ),
        if (_errorMessage != null) ...[
          const SizedBox(height: 8),
          Text(
            _errorMessage!,
            style: const TextStyle(fontSize: 12, color: Color(0xFFB91C1C)),
          ),
        ],
        if (pendingInvites.isNotEmpty) ...[
          const SizedBox(height: 12),
          Container(
            key: const ValueKey('account_pending_invites_section'),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: FotaPalette.warningSoft.withValues(alpha: 0.45),
              borderRadius: BorderRadius.circular(14),
              border: Border.all(
                color: FotaPalette.warning.withValues(alpha: 0.35),
              ),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text(
                  '待确认的配对邀请',
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: FotaPalette.textPrimary,
                  ),
                ),
                const SizedBox(height: 4),
                const Text(
                  '请核对发送方设备上的安全码后再接受。',
                  style: TextStyle(
                    fontSize: 11.5,
                    color: FotaPalette.textSecondary,
                  ),
                ),
                const SizedBox(height: 8),
                for (var i = 0; i < pendingInvites.length; i++) ...[
                  if (i > 0) const SizedBox(height: 8),
                  _buildPendingInviteTile(pendingInvites[i]),
                ],
              ],
            ),
          ),
        ],
        const SizedBox(height: 10),
        if (_loadingDevices)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 16),
            child: Center(child: CircularProgressIndicator(strokeWidth: 2)),
          )
        else if (otherDevices.isEmpty)
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: FotaPalette.surfaceMuted,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: FotaPalette.borderSubtle),
            ),
            child: const Text(
              '当前账号下暂无其他设备。请在另一台设备上登录同一邮箱，再点右上角刷新即可一键配对。',
              style: TextStyle(
                fontSize: 12.5,
                color: FotaPalette.textSecondary,
                height: 1.4,
              ),
            ),
          )
        else
          for (var i = 0; i < otherDevices.length; i++) ...[
            if (i > 0) const SizedBox(height: 8),
            _buildDeviceTile(
              otherDevices[i],
              isPaired: trustedIds.contains(otherDevices[i].deviceId),
              safetyCode: router.accountSafetyCode(otherDevices[i]),
            ),
          ],
      ],
    );
  }

  Widget _buildPendingInviteTile(PendingAccountInvite invite) {
    final busy = _handlingInviteDeviceId == invite.fromDeviceId;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: FotaPalette.surfaceCard,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: FotaPalette.borderSubtle),
      ),
      child: Row(
        children: [
          Icon(
            _platformIcon(invite.platform),
            size: 19,
            color: FotaPalette.primary,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  invite.fromDeviceName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    color: FotaPalette.textPrimary,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '安全码 ${invite.safetyCode}',
                  style: const TextStyle(
                    fontSize: 12,
                    color: FotaPalette.textSecondary,
                    fontFeatures: [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
          ),
          TextButton(
            key: ValueKey('account_reject_invite_${invite.fromDeviceId}'),
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              foregroundColor: FotaPalette.textSecondary,
            ),
            onPressed: _handlingInviteDeviceId != null
                ? null
                : () => _rejectInvite(invite),
            child: const Text('拒绝'),
          ),
          const SizedBox(width: 4),
          FilledButton(
            key: ValueKey('account_accept_invite_${invite.fromDeviceId}'),
            style: FilledButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 12),
            ),
            onPressed: _handlingInviteDeviceId != null
                ? null
                : () => _acceptInvite(invite),
            child: busy
                ? const SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(
                      strokeWidth: 2,
                      color: Colors.white,
                    ),
                  )
                : const Text('接受'),
          ),
        ],
      ),
    );
  }

  Widget _buildDeviceTile(
    AccountDevice device, {
    required bool isPaired,
    required String safetyCode,
  }) {
    final pairing = _pairingDeviceId == device.deviceId;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: FotaPalette.surfaceMuted,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: FotaPalette.borderSubtle),
      ),
      child: Row(
        children: [
          Container(
            width: 36,
            height: 36,
            decoration: BoxDecoration(
              color: FotaPalette.surfaceCard,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Icon(
              _platformIcon(device.platform),
              size: 19,
              color: FotaPalette.primary,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  device.deviceName,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontSize: 13.5,
                    fontWeight: FontWeight.w600,
                    color: FotaPalette.textPrimary,
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  '安全码 $safetyCode',
                  style: const TextStyle(
                    fontSize: 12,
                    color: FotaPalette.textSecondary,
                    fontFeatures: [FontFeature.tabularFigures()],
                  ),
                ),
              ],
            ),
          ),
          if (isPaired)
            const FotaBadge(
              label: '已配对',
              foreground: FotaPalette.success,
              background: FotaPalette.successSoft,
            )
          else
            FilledButton.tonal(
              key: ValueKey('account_pair_${device.deviceId}'),
              style: FilledButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 12),
              ),
              onPressed: _pairingDeviceId != null
                  ? null
                  : () => _pairDevice(device),
              child: pairing
                  ? const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Text('一键配对'),
            ),
        ],
      ),
    );
  }
}
