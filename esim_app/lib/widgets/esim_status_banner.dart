import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../esim_installer.dart';
import '../i18n.dart';
import '../store.dart';
import '../theme.dart';

/// A one-line banner that tells the customer, up front, whether *this phone*
/// can install an eSIM.
///
/// Why a banner and not a spinner or a dialog: the capability answer is a
/// property of the handset, not of the action the user just took. Surfacing it
/// on the home screen answers "can I use this app on my phone?" before the
/// customer buys anything, which is the question that actually loses orders.
///
/// Three visible states, matching [ESimCapability]:
///   supported            -> blue/green "this phone supports eSIM"
///   hasEuicc && disabled -> amber "supported but switched off" + a button
///   unsupported          -> grey "use the QR code on another device"
///
/// A null capability (probe still running, or it failed) renders nothing --
/// we never guess "unsupported" from a transient error.
class EsimStatusBanner extends StatelessWidget {
  /// Hide the banner entirely when supported. Most customers are on a phone
  /// that works; telling them so on every launch is noise. Unsupported and
  /// needs-enabling are the cases worth interrupting for.
  final bool hideWhenSupported;

  const EsimStatusBanner({super.key, this.hideWhenSupported = true});

  @override
  Widget build(BuildContext context) {
    final app = context.watch<AppState>();
    final cap = app.esimCapability;

    // Unknown: say nothing. A channel failure is not evidence of missing
    // hardware, and a wrong "your phone can't do this" costs real orders.
    if (cap == null) return const SizedBox.shrink();

    final t = app.t;

    if (cap.supported) {
      if (hideWhenSupported) return const SizedBox.shrink();
      return _Banner(
        icon: Icons.verified_rounded,
        fg: AppColors.primaryDark,
        bg: AppColors.primaryWash,
        border: AppColors.primaryLight,
        title: _supportedTitle(t),
        subtitle: cap.multiProfile ? _dualTitle(t) : null,
      );
    }

    // Hardware present, eSIM off: the only case the user can fix themselves,
    // so it gets the strongest call to action.
    if (cap.hasEuicc) {
      return _Banner(
        icon: Icons.toggle_off_rounded,
        fg: AppColors.warn,
        bg: AppColors.warnWash,
        border: AppColors.gold,
        title: _disabledTitle(t),
        subtitle: _disabledHint(t),
        action: Platform.isAndroid
            ? _ActionButton(
                label: _openSettingsLabel(t),
                onTap: () async {
                  final ok = await ESimInstaller.openEsimSettings();
                  if (!ok && context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(content: Text(_manualSettingsHint(t))),
                    );
                  }
                },
              )
            : null,
      );
    }

    // Genuinely unsupported.
    return _Banner(
      icon: Icons.info_outline_rounded,
      fg: AppColors.textSub,
      bg: AppColors.surface2,
      border: AppColors.border,
      title: _unsupportedTitle(t),
      subtitle: _unsupportedHint(t),
    );
  }

  // ---- copy -------------------------------------------------------------
  //
  // Kept in this file rather than i18n.dart on purpose: these strings are new
  // and shipping them through the remote lang pack would mean an app update
  // just to change them. Written in both languages inline so no locale shows
  // English fallback.

  String _supportedTitle(L t) =>
      t.lang == AppLang.zh ? '本机支持 eSIM，可直接安装' : 'This phone supports eSIM';

  String _dualTitle(L t) => t.lang == AppLang.zh
      ? '支持双 eSIM 同时在线'
      : 'Two eSIMs can stay active at once';

  String _disabledTitle(L t) => t.lang == AppLang.zh
      ? '本机支持 eSIM，但当前未开启'
      : 'This phone supports eSIM but it is turned off';

  String _disabledHint(L t) => t.lang == AppLang.zh
      ? '请先在系统设置中启用 eSIM，然后回到这里安装'
      : 'Enable eSIM in system settings, then come back to install';

  String _unsupportedTitle(L t) => t.lang == AppLang.zh
      ? '本机不支持 eSIM'
      : 'This phone does not support eSIM';

  String _unsupportedHint(L t) => t.lang == AppLang.zh
      ? '可扫码或输入激活码，在另一台支持 eSIM 的设备上安装'
      : 'Scan the QR code or enter the code on another eSIM-capable device';

  String _openSettingsLabel(L t) =>
      t.lang == AppLang.zh ? '去系统设置' : 'Open settings';

  String _manualSettingsHint(L t) => t.lang == AppLang.zh
      ? '请前往「设置 > 网络与互联网 > 移动网络」开启 eSIM'
      : 'Go to Settings > Network & internet > Mobile network to enable eSIM';
}

class _ActionButton extends StatelessWidget {
  final String label;
  final VoidCallback onTap;
  const _ActionButton({required this.label, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 30,
      child: TextButton(
        onPressed: onTap,
        style: TextButton.styleFrom(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          foregroundColor: AppColors.warn,
          backgroundColor: Colors.white.withValues(alpha: 0.75),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(8),
            side: BorderSide(color: AppColors.gold.withValues(alpha: 0.5)),
          ),
        ),
        child: Text(label, style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600)),
      ),
    );
  }
}

class _Banner extends StatelessWidget {
  final IconData icon;
  final Color fg;
  final Color bg;
  final Color border;
  final String title;
  final String? subtitle;
  final Widget? action;

  const _Banner({
    required this.icon,
    required this.fg,
    required this.bg,
    required this.border,
    required this.title,
    this.subtitle,
    this.action,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 12),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: border.withValues(alpha: 0.45)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 18, color: fg),
          const SizedBox(width: 9),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: fg,
                    height: 1.3,
                  ),
                ),
                if (subtitle != null) ...[
                  const SizedBox(height: 2),
                  Text(
                    subtitle!,
                    style: TextStyle(
                      fontSize: 11.5,
                      color: fg.withValues(alpha: 0.78),
                      height: 1.35,
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (action != null) ...[
            const SizedBox(width: 8),
            action!,
          ],
        ],
      ),
    );
  }
}
