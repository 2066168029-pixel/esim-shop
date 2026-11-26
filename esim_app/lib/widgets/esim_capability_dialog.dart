import 'dart:io' show Platform;

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../esim_installer.dart';
import '../i18n.dart';
import '../store.dart';
import '../theme.dart';

/// Shows the eSIM capability result as a dialog, **once per install**.
///
/// Why a dialog rather than the home banner: the banner is easy to scroll past,
/// and "can this phone install an eSIM at all?" is a hard blocker for the whole
/// purchase. But a dialog on every launch is hostile, so the answer is persisted
/// and only the first launch after the capability becomes *known* shows it.
///
/// Storage semantics
/// -----------------
/// The flag records the answer, not just "we showed something":
///   * If the probe never resolved (null), nothing is stored and nothing shown,
///     so a transient channel failure does not burn the one shot.
///   * If the answer changes later (e.g. the user enables eSIM, or installs on a
///     different phone), the stored value no longer matches and the dialog is
///     shown again for the new state. A phone swapped behind the same backup
///     therefore still gets told the truth.
class EsimCapabilityDialog {
  static const _prefKey = 'esim_cap_seen_v1';

  /// A stable token describing the capability, used to detect changes.
  static String _tokenOf(ESimCapability cap) {
    if (cap.supported) return cap.multiProfile ? 'supported+mep' : 'supported';
    if (cap.hasEuicc) return 'disabled';
    return 'unsupported:${cap.reason ?? 'unknown'}';
  }

  /// Call once after the startup probe finishes. Safe to call repeatedly.
  static Future<void> maybeShow(BuildContext context) async {
    final app = context.read<AppState>();
    if (app.esimCapabilityPending) return;

    final cap = app.esimCapability;
    // Unknown is not a result worth interrupting anyone for.
    if (cap == null) return;

    final token = _tokenOf(cap);
    final sp = await SharedPreferences.getInstance();
    if (sp.getString(_prefKey) == token) return;

    // Record before showing: if the dialog is dismissed by rotation, background
    // and return, or a crash, the user is not asked again on the next launch.
    await sp.setString(_prefKey, token);

    if (!context.mounted) return;
    await _show(context, cap, app.t);
  }

  static Future<void> _show(BuildContext context, ESimCapability cap, L t) {
    final zh = t.lang == AppLang.zh;

    // Icon, colour and copy per state. Supported is informational; the other two
    // need the customer to understand what to do next.
    final IconData icon;
    final Color tint;
    final String title;
    final String body;

    if (cap.supported) {
      icon = Icons.verified_rounded;
      tint = AppColors.primary;
      title = zh ? '本机支持 eSIM' : 'This phone supports eSIM';
      body = cap.multiProfile
          ? (zh
              ? '可以安装并直接在本机激活，支持两个 eSIM 同时在线。'
              : 'You can install and activate right on this phone. Two eSIMs can stay active at once.')
          : (zh
              ? '可以安装并直接在本机激活，无需换卡。'
              : 'You can install and activate right on this phone, no SIM swap needed.');
    } else if (cap.hasEuicc) {
      icon = Icons.toggle_off_rounded;
      tint = AppColors.warn;
      title = zh ? 'eSIM 未开启' : 'eSIM is turned off';
      body = zh
          ? '本机有 eSIM 硬件，但当前处于关闭状态。请在系统设置中打开后，回到本页继续安装。'
          : 'This phone has eSIM hardware, but it is currently disabled. Turn it on in system settings, then come back to install.';
    } else {
      icon = Icons.info_outline_rounded;
      tint = AppColors.textSub;
      title = zh ? '本机不支持 eSIM' : 'This phone does not support eSIM';
      body = zh
          ? '仍可正常购买套餐：用二维码或激活码，在另一台支持 eSIM 的设备上安装使用。'
          : 'You can still buy a plan: install it with the QR code or activation code on another eSIM-capable device.';
    }

    return showDialog<void>(
      context: context,
      barrierDismissible: true,
      builder: (ctx) => Dialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18)),
        insetPadding: const EdgeInsets.symmetric(horizontal: 28, vertical: 24),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(22, 24, 22, 18),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Container(
                    width: 42,
                    height: 42,
                    decoration: BoxDecoration(
                      color: tint.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: Icon(icon, size: 23, color: tint),
                  ),
                  const SizedBox(width: 13),
                  Expanded(
                    child: Text(
                      title,
                      style: const TextStyle(
                        fontSize: 16.5,
                        fontWeight: FontWeight.w700,
                        height: 1.25,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              Text(
                body,
                style: const TextStyle(
                  fontSize: 13.5,
                  color: AppColors.textSub,
                  height: 1.5,
                ),
              ),
              if (cap.hasEuicc && Platform.isAndroid) ...[
                const SizedBox(height: 16),
                SizedBox(
                  width: double.infinity,
                  child: OutlinedButton.icon(
                    onPressed: () async {
                      final ok = await ESimInstaller.openEsimSettings();
                      if (ctx.mounted) {
                        Navigator.of(ctx).pop();
                        if (!ok) {
                          ScaffoldMessenger.of(ctx).showSnackBar(
                            SnackBar(
                              content: Text(zh
                                  ? '请前往「设置 > 网络与互联网 > 移动网络」手动开启 eSIM'
                                  : 'Go to Settings > Network & internet > Mobile network to enable eSIM'),
                            ),
                          );
                        }
                      }
                    },
                    icon: const Icon(Icons.settings_outlined, size: 18),
                    label: Text(zh ? '去系统设置开启' : 'Open settings'),
                  ),
                ),
              ],
              const SizedBox(height: 8),
              SizedBox(
                width: double.infinity,
                child: SizedBox(
                  height: 44,
                  child: ElevatedButton(
                    onPressed: () => Navigator.of(ctx).pop(),
                    child: Text(
                      zh ? '我知道了' : 'Got it',
                      style: const TextStyle(fontWeight: FontWeight.w600),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
