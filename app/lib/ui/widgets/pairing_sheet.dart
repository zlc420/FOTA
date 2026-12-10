import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/storage/settings_store.dart';
import '../../services/router/transfer_router.dart';
import '../theme/fota_theme.dart';
import 'account_login_tab.dart';

Future<void> showPairingBottomSheet(
  BuildContext context,
  TransferRouter router,
) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    builder: (sheetCtx) => _PairingBottomSheetBody(
      router: router,
      onClose: () {
        if (Navigator.of(sheetCtx).canPop()) {
          Navigator.of(sheetCtx).pop();
        }
      },
    ),
  );
}

class _PairingBottomSheetBody extends StatefulWidget {
  const _PairingBottomSheetBody({
    required this.router,
    required this.onClose,
  });

  final TransferRouter router;
  final VoidCallback onClose;

  @override
  State<_PairingBottomSheetBody> createState() =>
      _PairingBottomSheetBodyState();
}

class _PairingBottomSheetBodyState extends State<_PairingBottomSheetBody> {
  int _tabIndex = 0;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: EdgeInsets.only(
        left: 20,
        right: 20,
        top: 12,
        bottom: MediaQuery.of(context).viewInsets.bottom + 24,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Center(
              child: Container(
                width: 36,
                height: 4,
                decoration: BoxDecoration(
                  color: FotaPalette.borderSubtle,
                  borderRadius: BorderRadius.circular(999),
                ),
              ),
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                const Expanded(
                  child: Text(
                    '连接新设备',
                    style: TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w700,
                      color: FotaPalette.textPrimary,
                    ),
                  ),
                ),
                IconButton(
                  tooltip: '关闭',
                  visualDensity: VisualDensity.compact,
                  onPressed: widget.onClose,
                  icon: const Icon(Icons.close_rounded, size: 20),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Container(
              padding: const EdgeInsets.all(4),
              decoration: BoxDecoration(
                color: FotaPalette.surfaceMuted,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: FotaPalette.borderSubtle),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: _PairingTabButton(
                      key: const ValueKey('pairing_tab_code'),
                      label: '8 位配对码',
                      selected: _tabIndex == 0,
                      onTap: () => setState(() => _tabIndex = 0),
                    ),
                  ),
                  const SizedBox(width: 4),
                  Expanded(
                    child: _PairingTabButton(
                      key: const ValueKey('pairing_tab_account'),
                      label: '邮箱账号',
                      selected: _tabIndex == 1,
                      onTap: () => setState(() => _tabIndex = 1),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 14),
            if (_tabIndex == 0)
              QuickPairingBox(
                router: widget.router,
                onPairedSuccess: widget.onClose,
              )
            else
              AccountLoginTab(
                router: widget.router,
                onPairedSuccess: widget.onClose,
              ),
          ],
        ),
      ),
    );
  }
}

class _PairingTabButton extends StatelessWidget {
  const _PairingTabButton({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(10),
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 8),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: selected ? FotaPalette.surfaceCard : Colors.transparent,
          borderRadius: BorderRadius.circular(10),
          boxShadow: selected
              ? const [
                  BoxShadow(
                    color: Color(0x120F172A),
                    blurRadius: 6,
                    offset: Offset(0, 2),
                  ),
                ]
              : null,
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 13.5,
            fontWeight: selected ? FontWeight.w700 : FontWeight.w500,
            color: selected ? FotaPalette.primary : FotaPalette.textSecondary,
          ),
        ),
      ),
    );
  }
}

/// Minimal WeChat / Doubao-style 8-digit pairing widget:
/// displays this device's 8-digit code and an 8-digit input box to pair in one step.
class QuickPairingBox extends StatefulWidget {
  const QuickPairingBox({
    super.key,
    required this.router,
    this.onPairedSuccess,
    this.keyPrefix = 'pair',
  });

  final TransferRouter router;
  final VoidCallback? onPairedSuccess;
  final String keyPrefix;

  @override
  State<QuickPairingBox> createState() => _QuickPairingBoxState();
}

class _QuickPairingBoxState extends State<QuickPairingBox> {
  final TextEditingController _codeController = TextEditingController();
  bool _connecting = false;
  bool _hadCodeOnce = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        unawaited(_ensureCodeReady());
      }
    });
  }

  Future<void> _ensureCodeReady() async {
    try {
      await widget.router.ensurePairingCode();
      if (mounted) {
        setState(() {
          _hadCodeOnce = widget.router.activePairingCode != null;
        });
      }
    } catch (_) {}
  }

  Future<void> _refreshCode() async {
    try {
      await widget.router.refreshPairingCode();
      if (mounted) {
        setState(() {
          _hadCodeOnce = widget.router.activePairingCode != null;
        });
      }
    } catch (_) {}
  }

  @override
  void dispose() {
    _codeController.dispose();
    super.dispose();
  }

  Future<void> _submitCode() async {
    final input = _codeController.text.trim();
    if (input.replaceAll(' ', '').length != 8) {
      _showSnack('请输入对方设备上的 8 位数字配对码');
      return;
    }

    setState(() => _connecting = true);
    try {
      final peer = await widget.router.pairWithCode(input);
      if (!mounted) return;
      _codeController.clear();
      _showSnack('已配对连接「${peer.displayName}」');
      widget.onPairedSuccess?.call();
    } on FormatException catch (e) {
      if (!mounted) return;
      _showSnack(e.message);
    } on SettingsStorageException catch (e) {
      if (!mounted) return;
      _showSnack(e.message);
    } catch (e) {
      if (!mounted) return;
      _showSnack('配对失败：$e');
    } finally {
      if (mounted) {
        setState(() => _connecting = false);
      }
    }
  }

  void _showSnack(String msg) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: widget.router,
      builder: (context, _) {
        final active = widget.router.activePairingCode;
        if (active != null) {
          _hadCodeOnce = true;
        }
        final isExpired = active == null && _hadCodeOnce;
        final displayCode =
            active?.formattedCode ?? (isExpired ? '已过期 · 点刷新' : '生成中...');

        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              decoration: BoxDecoration(
                color: FotaPalette.surfaceMuted,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: FotaPalette.borderSubtle),
              ),
              child: Row(
                children: [
                  const Text(
                    '本机配对码',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w500,
                      color: FotaPalette.textSecondary,
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerRight,
                      child: SelectableText(
                        displayCode,
                        style: TextStyle(
                          fontSize: isExpired ? 15 : 22,
                          fontWeight:
                              isExpired ? FontWeight.w600 : FontWeight.w800,
                          letterSpacing: isExpired ? 0.5 : 2.0,
                          color: isExpired
                              ? FotaPalette.warning
                              : FotaPalette.primary,
                          fontFeatures: const [FontFeature.tabularFigures()],
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 4),
                  IconButton(
                    tooltip: '换一个配对码',
                    visualDensity: VisualDensity.compact,
                    onPressed: _connecting ? null : _refreshCode,
                    icon: const Icon(
                      Icons.refresh_rounded,
                      size: 18,
                      color: FotaPalette.textSecondary,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: SizedBox(
                    height: 46,
                    child: TextField(
                      key: ValueKey('${widget.keyPrefix}_code_input'),
                      controller: _codeController,
                      enabled: !_connecting,
                      keyboardType: TextInputType.number,
                      textInputAction: TextInputAction.done,
                      onSubmitted: (_) => _submitCode(),
                      inputFormatters: [
                        FilteringTextInputFormatter.digitsOnly,
                        LengthLimitingTextInputFormatter(8),
                      ],
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 2.0,
                        fontFeatures: [FontFeature.tabularFigures()],
                      ),
                      decoration: InputDecoration(
                        hintText: '输入对方 8 位配对码',
                        hintStyle: const TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w400,
                          letterSpacing: 0,
                          color: FotaPalette.textMuted,
                        ),
                        filled: true,
                        fillColor: FotaPalette.surfaceMuted,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 11,
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(14),
                          borderSide: const BorderSide(
                            color: FotaPalette.borderSubtle,
                          ),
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
                ),
                const SizedBox(width: 8),
                SizedBox(
                  height: 46,
                  child: FilledButton(
                    key: ValueKey('${widget.keyPrefix}_connect_btn'),
                    onPressed: _connecting ? null : _submitCode,
                    child: _connecting
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: Colors.white,
                            ),
                          )
                        : const Text('连接'),
                  ),
                ),
              ],
            ),
          ],
        );
      },
    );
  }
}
