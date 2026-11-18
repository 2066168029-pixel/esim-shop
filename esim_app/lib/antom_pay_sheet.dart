/// International Alipay (Antom) — in-app cashier sheet.
///
/// ## Why two tabs
///
/// Antom never returns one single "pay" URL for every situation. What comes
/// back depends on the wallet + currency pair:
///
///  * `normal_url`  — H5 cashier page (works in a WebView, always present)
///  * `applink_url` — deep link into the Alipay app (HK wallet)
///  * `scheme_url`  — deep link for the CN wallet
///  * `order_code_form.codes` — the QR payload itself
///
/// The QR is the fastest path when the buyer is paying from a *different*
/// phone (very common: buy on the phone, scan with the wallet on the same or
/// another device), and it costs us nothing — the payload is already in the
/// create response. So we render it locally with qr_flutter instead of
/// hot-linking Alipay+'s rendered PNG (that would break the moment their CDN
/// is slow or blocked inside our WebView).
///
/// Settlement is ONLY ever decided by polling our own `/antom/status`, never by
/// the UI: closing the sheet, pressing "paid", or the cashier page redirecting
/// all leave the order untouched until Antom's async notify lands.
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:provider/provider.dart';

import 'currency.dart';
import 'i18n.dart';
import 'store.dart';
import 'theme.dart';

/// What the caller should do once the sheet closes.
enum AntomPayOutcome {
  /// Order reached a paid state while the sheet was open.
  paid,

  /// Buyer backed out. Order is still pending and payable later.
  cancelled,
}

/// Result of one create call, already flattened.
class AntomSession {
  /// QR payload, or empty when Antom did not hand one back.
  final String qrText;

  /// H5 cashier.
  final String normalUrl;

  /// Deep links, best-effort.
  final String applinkUrl;
  final String schemeUrl;

  /// Amount actually charged (may differ from the order: the backend
  /// converts to the merchant's settlement currency).
  final double amount;
  final String currency;

  /// When the QR stops being scannable. Null when Antom did not say.
  final DateTime? expireAt;

  const AntomSession({
    required this.qrText,
    required this.normalUrl,
    required this.applinkUrl,
    required this.schemeUrl,
    required this.amount,
    required this.currency,
    required this.expireAt,
  });

  static DateTime? _parseTime(Object? raw) {
    final s = (raw ?? '').toString().trim();
    if (s.isEmpty) return null;
    // Antom sends ISO-8601 with an offset, e.g. 2026-11-16T18:27:24-08:00.
    final parsed = DateTime.tryParse(s);
    return parsed?.toLocal();
  }

  /// Reads a `/api/payments/antom/create` body.
  ///
  /// Tolerant on purpose: the QR block is optional (some wallet/currency pairs
  /// do not return one) and older backends omit fields entirely.
  factory AntomSession.fromCreate(Map<String, dynamic> body) {
    final codes = <String, String>{};
    final form = body['order_code_form'];
    if (form is Map) {
      final list = form['codes'];
      if (list is List) {
        for (final c in list) {
          if (c is Map) {
            final type = (c['type'] ?? '').toString().toUpperCase();
            final code = (c['code'] ?? '').toString();
            if (type.isNotEmpty && code.isNotEmpty) codes[type] = code;
          }
        }
      }
    }

    double amount = 0;
    final rawAmount = body['amount'];
    if (rawAmount is num) {
      amount = rawAmount.toDouble();
    } else {
      amount = double.tryParse(rawAmount?.toString() ?? '') ?? 0;
    }

    final expireRaw = form is Map ? form['expire_time'] : null;

    return AntomSession(
      qrText: codes['TEXT'] ?? '',
      normalUrl: (body['normal_url'] ?? '').toString(),
      applinkUrl: (body['applink_url'] ?? '').toString(),
      schemeUrl: (body['scheme_url'] ?? '').toString(),
      amount: amount,
      currency: (body['currency'] ?? '').toString().toUpperCase(),
      expireAt: _parseTime(expireRaw),
    );
  }

  /// Best deep link into a wallet app, empty when there is none.
  String get deepLink => applinkUrl.isNotEmpty ? applinkUrl : schemeUrl;

  bool get hasQr => qrText.isNotEmpty;
}

/// Bottom sheet with a scannable QR and a WebView fallback.
///
/// [create] is re-called when the buyer asks for a fresh QR, so the caller owns
/// the network call and this widget stays dumb. [checkStatus] must return the
/// *order* status (pending / paid / fulfilled / cancelled) — anything other
/// than pending is treated as settled and closes the sheet.
Future<AntomPayOutcome> showAntomPaySheet(
  BuildContext context, {
  required Future<AntomSession> Function() create,
  required Future<String> Function() checkStatus,
  String? title,
}) async {
  final outcome = await showModalBottomSheet<AntomPayOutcome>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (_) => _AntomPaySheet(
      create: create,
      checkStatus: checkStatus,
      title: title,
    ),
  );
  return outcome ?? AntomPayOutcome.cancelled;
}

class _AntomPaySheet extends StatefulWidget {
  final Future<AntomSession> Function() create;
  final Future<String> Function() checkStatus;
  /// Explicit title override; falls back to the localized default when null.
  final String? title;

  const _AntomPaySheet({
    required this.create,
    required this.checkStatus,
    required this.title,
  });

  @override
  State<_AntomPaySheet> createState() => _AntomPaySheetState();
}

class _AntomPaySheetState extends State<_AntomPaySheet>
    with SingleTickerProviderStateMixin {
  late final TabController _tabs = TabController(length: 2, vsync: this);

  AntomSession? _session;
  String? _error;
  bool _loading = true;
  bool _settled = false;

  Timer? _poll;
  Timer? _ticker;

  /// Remaining seconds on the QR, refreshed once a second for the countdown.
  int _remain = -1;

  /// Language pack, resolved once from the widget tree.
  late L _t = context.read<AppState>().t;

  @override
  void initState() {
    super.initState();
    _t = context.read<AppState>().t;
    _create();
  }

  @override
  void dispose() {
    _poll?.cancel();
    _ticker?.cancel();
    _tabs.dispose();
    super.dispose();
  }

  Future<void> _create() async {
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final s = await widget.create();
      if (!mounted) return;
      if (!s.hasQr && s.normalUrl.isEmpty && s.deepLink.isEmpty) {
        setState(() {
          _loading = false;
          _error = _t.apNoLink;
        });
        return;
      }
      setState(() {
        _session = s;
        _loading = false;
      });
      _startCountdown(s);
      // Paying from this same phone (WebView/app link) settles without the QR,
      // so poll regardless of which tab is showing.
      _startPolling();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = '$e';
      });
    }
  }

  void _startCountdown(AntomSession s) {
    _ticker?.cancel();
    final exp = s.expireAt;
    if (exp == null) {
      setState(() => _remain = -1);
      return;
    }
    void tick() {
      final left = exp.difference(DateTime.now()).inSeconds;
      if (!mounted) return;
      setState(() => _remain = left);
      if (left <= 0) _ticker?.cancel();
    }

    tick();
    _ticker = Timer.periodic(const Duration(seconds: 1), (_) => tick());
  }

  void _startPolling() {
    _poll?.cancel();
    _poll = Timer.periodic(const Duration(seconds: 3), (_) async {
      if (_settled) return;
      try {
        final st = await widget.checkStatus();
        if (!mounted) return;
        // Anything but pending means the order moved on — paid, fulfilled by a
        // webhook, or cancelled elsewhere. All of them close the sheet.
        if (st.isNotEmpty && st != 'pending') {
          _settled = true;
          _poll?.cancel();
          Navigator.of(context).pop(
            st == 'cancelled' ? AntomPayOutcome.cancelled : AntomPayOutcome.paid,
          );
        }
      } catch (_) {
        // Transient network failure: keep the sheet, try again next tick.
      }
    });
  }

  Future<void> _copy(String text) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: Text(_t.apLinkCopied),
        behavior: SnackBarBehavior.floating,
      ));
  }

  String get _countdown {
    if (_remain < 0) return '';
    if (_remain <= 0) return _t.apExpired;
    final m = (_remain ~/ 60).toString().padLeft(2, '0');
    final s = (_remain % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    final bottom = MediaQuery.of(context).padding.bottom;
    final s = _session;
    final expired = _remain == 0;

    return Container(
      padding: EdgeInsets.only(bottom: bottom),
      decoration: const BoxDecoration(
        color: AppColors.surface,
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
      child: SafeArea(
        top: false,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(height: 10),
            Container(
              width: 40,
              height: 4,
              decoration: BoxDecoration(
                color: AppColors.border,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            const SizedBox(height: 16),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: Row(
                children: [
                  Text(widget.title ?? _t.apTitle,
                      style: const TextStyle(
                          fontSize: 17, fontWeight: FontWeight.w800)),
                  const Spacer(),
                  if (s != null && s.amount > 0)
                    Text(
                      formatInCurrency(s.amount, s.currency),
                      style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w800,
                        color: AppColors.primary,
                      ),
                    ),
                ],
              ),
            ),
            const SizedBox(height: 8),
            if (_loading)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 56),
                child: SizedBox(
                  width: 30,
                  height: 30,
                  child: CircularProgressIndicator(strokeWidth: 3),
                ),
              )
            else if (_error != null)
              _errorBox(_error!)
            else if (s != null) ...[
              // A wallet/currency pair without a QR leaves only the WebView tab,
              // so the tabs would be a dead end. Hide them in that case.
              if (s.hasQr) ...[
                TabBar(
                  controller: _tabs,
                  labelColor: AppColors.primary,
                  unselectedLabelColor: AppColors.muted,
                  indicatorColor: AppColors.primary,
                  tabs: [
                    Tab(text: _t.apTabQr),
                    Tab(text: _t.apTabRedirect),
                  ],
                ),
                SizedBox(
                  height: 430,
                  child: TabBarView(
                    controller: _tabs,
                    children: [
                      _qrTab(s, expired),
                      _linkTab(s),
                    ],
                  ),
                ),
              ] else
                _linkTab(s),
            ],
          ],
        ),
      ),
    );
  }

  Widget _errorBox(String msg) => Padding(
        padding: const EdgeInsets.fromLTRB(20, 30, 20, 40),
        child: Column(
          children: [
            const Icon(Icons.error_outline, color: AppColors.danger, size: 40),
            const SizedBox(height: 12),
            Text(msg,
                textAlign: TextAlign.center,
                style: const TextStyle(color: AppColors.textSub, height: 1.5)),
            const SizedBox(height: 18),
            FilledButton(
              onPressed: _create,
              child: Text(_t.retry),
            ),
          ],
        ),
      );

  Widget _qrTab(AntomSession s, bool expired) {
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(24, 22, 24, 24),
      child: Column(
        children: [
          Stack(
            alignment: Alignment.center,
            children: [
              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(color: AppColors.border),
                  boxShadow: const [
                    BoxShadow(
                      color: Color(0x0F0F172A),
                      blurRadius: 18,
                      offset: Offset(0, 6),
                    ),
                  ],
                ),
                child: QrImageView(
                  data: s.qrText,
                  size: 220,
                  version: QrVersions.auto,
                  backgroundColor: Colors.white,
                  gapless: true,
                ),
              ),
              if (expired)
                Container(
                  width: 248,
                  height: 248,
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.94),
                    borderRadius: BorderRadius.circular(18),
                  ),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      const Icon(Icons.qr_code_2,
                          size: 44, color: AppColors.muted),
                      const SizedBox(height: 10),
                      Text(_t.apQrExpired,
                          style: const TextStyle(
                              fontWeight: FontWeight.w700,
                              color: AppColors.textSub)),
                      const SizedBox(height: 12),
                      FilledButton(
                        onPressed: _create,
                        child: Text(_t.apRefreshQr),
                      ),
                    ],
                  ),
                ),
            ],
          ),
          const SizedBox(height: 14),
          Text(_t.apScanHint,
              style: const TextStyle(
                  fontWeight: FontWeight.w700, color: AppColors.text)),
          const SizedBox(height: 6),
          Text(
            s.amount > 0
                ? _t.apAmountDue(formatInCurrency(s.amount, s.currency))
                : _t.apPayAsShown,
            style: const TextStyle(color: AppColors.textSub, fontSize: 13),
          ),
          if (_countdown.isNotEmpty) ...[
            const SizedBox(height: 4),
            Text(
              expired ? _t.apQrExpiredRefresh : _t.apQrValid(_countdown),
              style: TextStyle(
                fontSize: 12,
                color: expired ? AppColors.danger : AppColors.muted,
              ),
            ),
          ],
          const SizedBox(height: 18),
          Row(
            children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: () => _copy(s.qrText),
                  icon: const Icon(Icons.copy_rounded, size: 18),
                  label: Text(_t.apCopyLink),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: FilledButton.icon(
                  onPressed: _create,
                  icon: const Icon(Icons.refresh_rounded, size: 18),
                  label: Text(_t.apRefresh),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Text(
            _t.apAutoConfirm,
            style: const TextStyle(fontSize: 12, color: AppColors.muted),
          ),
        ],
      ),
    );
  }

  Widget _linkTab(AntomSession s) {
    final link = s.normalUrl.isNotEmpty ? s.normalUrl : s.deepLink;
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(24, 24, 24, 32),
      child: Column(
        children: [
          Container(
            width: 64,
            height: 64,
            decoration: const BoxDecoration(
              color: AppColors.primaryWash,
              shape: BoxShape.circle,
            ),
            child: const Icon(Icons.account_balance_wallet_outlined,
                color: AppColors.primary, size: 30),
          ),
          const SizedBox(height: 16),
          Text(_t.apOpenCashier,
              style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 15)),
          const SizedBox(height: 8),
          Text(
            _t.apOpenCashierBody,
            textAlign: TextAlign.center,
            style: const TextStyle(color: AppColors.textSub, height: 1.5, fontSize: 13),
          ),
          const SizedBox(height: 20),
          SizedBox(
            width: double.infinity,
            child: FilledButton(
              onPressed: link.isEmpty ? null : () => _copy(link),
              child: Text(_t.apCopyPayLink),
            ),
          ),
          if (s.deepLink.isNotEmpty) ...[
            const SizedBox(height: 10),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton(
                onPressed: () => _copy(s.deepLink),
                child: Text(_t.apCopyWalletLink),
              ),
            ),
          ],
        ],
      ),
    );
  }
}
