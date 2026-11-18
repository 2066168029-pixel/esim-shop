import 'dart:io' show Platform;
import 'dart:math' as math;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:intl/intl.dart';
import 'package:provider/provider.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:url_launcher/url_launcher.dart';
import '../api.dart';
import '../alipay_app.dart';
import '../alipay_h5.dart';
import '../antom_pay_sheet.dart';
import '../currency.dart';
import '../i18n.dart';
import '../service.dart' show ApiService;
import '../store.dart';
import '../theme.dart';
import '../pay_icons.dart';
import '../widgets.dart';

class OrderDetailScreen extends StatefulWidget {
  final String orderNo;

  /// Payment channel picked at checkout ('alipay' / 'paypal' / ...), if any.
  ///
  /// Alipay is paid on this page (H5 cashier), so the user should not have to
  /// find "pay now" again after placing the order.
  final String autoPay;

  /// When true, the screen closes itself once the order reaches a paid state
  /// and pops `true`. The BLE card writer uses this so a quota purchase returns
  /// straight to the writer, which then refreshes the slot allowance. Normal
  /// navigation leaves it false and behaves exactly as before.
  final bool popOnPaid;

  const OrderDetailScreen({
    super.key,
    required this.orderNo,
    this.autoPay = '',
    this.popOnPaid = false,
  });
  @override
  State<OrderDetailScreen> createState() => _OrderDetailScreenState();
}

class _OrderDetailScreenState extends State<OrderDetailScreen> {
  Order? _order;
  String? _err;

  /// Language pack for the current session. Every user-visible string on this
  /// screen goes through it, so switching language never leaves Chinese behind.
  L get t => context.read<AppState>().t;

  /// Guards the PayPal capture button while the request is in flight, so a
  /// double tap cannot fire two captures.
  bool _busyPay = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  /// First load after checkout: if the user picked Alipay, jump straight into
  /// the H5 cashier instead of leaving a pending order on screen.
  bool _autoPayPending = false;

  Future<void> _load() async {
    setState(() { _order = null; _err = null; });
    try {
      final o = await context.read<AppState>().api.order(widget.orderNo);
      setState(() => _order = o);
      if (!_autoPayPending && widget.autoPay == 'alipay' && _isUnpaid(o)) {
        _autoPayPending = true;
        // Let the page settle before opening a full-screen route.
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _payWithAlipayH5(o);
        });
      }
      _popIfPaid();
    } catch (e) {
      setState(() => _err = '$e');
    }
  }

  /// Close the screen and report success once the order has settled.
  ///
  /// Only active when the caller asked for it ([OrderDetailScreen.popOnPaid]).
  void _popIfPaid() {
    if (!widget.popOnPaid || !mounted) return;
    final st = _order?.status;
    if (st == 'paid' || st == 'fulfilled') {
      Navigator.of(context).pop(true);
    }
  }

  bool _isUnpaid(Order o) => o.status != 'paid' && o.status != 'fulfilled';

  Future<void> _refreshUsage(int esimId) async {
    try {
      final e = await context.read<AppState>().api.refreshUsage(esimId);
      _snack(t.usedSnack(e.dataUsedMb.toStringAsFixed(1)));
      _load();
    } catch (e) {
      _snack('$e', error: true);
    }
  }

  void _snack(String m, {bool error = false}) {
    ScaffoldMessenger.of(context).hideCurrentSnackBar();
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(m),
      backgroundColor: error ? AppColors.danger : AppColors.success,
      behavior: SnackBarBehavior.floating,
    ));
  }

  void _showQr(Esim e) {
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (_) => _QrSheet(esim: e, onCopied: () => _snack(t.activateCodeCopied)),
    );
  }

  /// Open the "pay now" sheet for a still-pending order. Loads the enabled
  /// channels from the backend so it always mirrors the admin settings.
  Future<void> _payNow(Order o) async {
    List<PaymentGateway> gateways = [];
    try {
      gateways = await context.read<AppState>().api.paymentGateways();
    } catch (_) {}
    if (!mounted) return;
    showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (_) => _PaySheet(
        order: o,
        gateways: gateways,
        onPayPal: _payWithPayPal,
        onAlipay: _payWithAlipay,
        onAntom: _payWithAntom,
        onStripe: _payWithStripe,
        onDone: () => _load(),
      ),
    );
  }

  /// Alipay Global (Antom) cashier.
  ///
  /// The backend creates a payment session and returns both a QR payload
  /// (`order_code_form.codes[TEXT]`) and the hosted cashier URL. The sheet
  /// offers the QR first — a scan from the wallet is one tap for the buyer and
  /// needs nothing from the WebView — with the H5 cashier as the fallback when
  /// the wallet/currency pair does not produce a QR.
  ///
  /// Settlement is decided by polling our own order status, never by the page,
  /// so no native SDK and no URL-scheme callback is needed on iOS.
  Future<void> _payWithAntom(Order o) async {
    final api = context.read<AppState>().api;

    final outcome = await showAntomPaySheet(
      context,
      create: () async => AntomSession.fromCreate(await api.antomCreate(
        o.orderNo,
        terminalType: 'WAP',
        osType: Platform.isIOS ? 'IOS' : 'ANDROID',
      )),
      checkStatus: () => api.antomStatus(o.orderNo),
    );

    await _load();
    if (!mounted) return;
    if (outcome == AntomPayOutcome.paid) {
      _snack(t.odPaySuccess);
    } else {
      _snack(t.odPayKept);
    }
  }

  /// Stripe Checkout.
  ///
  /// The server creates the session (amount comes from our order row, never
  /// from the client) and hands back the hosted URL. Stripe settles through
  /// its webhook, so like Alipay we open the page and poll for the result.
  Future<void> _payWithStripe(Order o) async {
    final api = context.read<AppState>().api;
    Map<String, dynamic> res;
    try {
      res = await api.stripeCreate(o.orderNo);
    } catch (e) {
      _snack('$e', error: true);
      return;
    }
    final url = (res['url'] as String?) ?? '';
    if (url.isEmpty) {
      _snack(t.odStripeFailed, error: true);
      return;
    }
    if (!mounted) return;

    final result = await Navigator.push<AlipayH5Result>(
      context,
      MaterialPageRoute(
        builder: (_) => AlipayH5PayPage(
          title: t.odStripeTitle,
          hostedUrl: url,
          checkStatus: () async => await api.stripeStatus(o.orderNo),
        ),
      ),
    );
    await _load();
    if (!mounted) return;
    if (result == AlipayH5Result.paid) {
      _snack(t.odPaySuccess);
    } else {
      _snack(t.odPayKept);
    }
  }

  /// Alipay via the official **App-pay SDK**.
  ///
  /// Why not H5: the H5 cashier at mclient.alipay.com is only a launcher page
  /// ("加载中") that hands off through `alipays://`. Inside a Flutter WebView
  /// that hand-off is unreliable on real devices -- the user sees a blank
  /// page and nothing happens. The App-pay SDK is the supported path: the
  /// backend signs `alipay.trade.app.pay`, the native SDK opens the Alipay
  /// app, and the app comes back with the result.
  ///
  /// The SDK result is a *UI hint only*: settlement still comes from Alipay's
  /// async notify, so we always re-read the order from the server afterwards.
  Future<void> _payWithAlipay(Order o) async {
    final api = context.read<AppState>().api;

    Map<String, dynamic> res;
    try {
      res = await api.alipayAppCreate(o.orderNo);
    } catch (e) {
      // Older builds / no App-pay route on the server: fall back to H5 so the
      // user is not stuck, but tell them what happened.
      _snack('${t.odAlipayFallback} ($e)');
      await _payWithAlipayH5(o);
      return;
    }

    final orderInfo = (res["order_info"] as String?) ?? "";
    if (orderInfo.isEmpty) {
      _snack(t.odAlipayFailed, error: true);
      return;
    }

    if (!mounted) return;
    final r = await AlipayAppPay.pay(orderInfo, t);
    if (!mounted) return;

    if (r.cancelled) {
      _snack(r.friendlyMessage(t));
      await _load();
      return;
    }

    // 9000 / 8000 / 其它：一律以服务端状态为准。付完立刻查一次，未到账则
    // 短轮询几秒 —— 异步通知通常 1-3 秒内到达。
    _snack(r.friendlyMessage(t));
    final settled = await _awaitSettlement(api, o.orderNo);
    await _load();
    if (!mounted) return;
    if (settled) {
      _snack(t.odPaySuccess);
    } else {
      _snack(t.odPayUnconfirmed);
    }
  }

  /// Poll the settlement state for a short while after returning from Alipay.
  ///
  /// We deliberately do not trust the SDK's 9000: the notify can lag, and a
  /// forged success on the client must never hand out an eSIM.
  Future<bool> _awaitSettlement(ApiService api, String orderNo) async {
    for (var i = 0; i < 10; i++) {
      try {
        final st = await api.alipayStatus(orderNo);
        if (st == 'paid' || st == 'fulfilled') return true;
      } catch (_) {
        // Network hiccup: keep trying, the notify will settle it server-side.
      }
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      if (!mounted) return false;
    }
    return false;
  }

  /// Legacy H5 cashier. Kept as a fallback only.
  Future<void> _payWithAlipayH5(Order o) async {
    final api = context.read<AppState>().api;
    Map<String, dynamic> res;
    try {
      res = await api.alipayCreate(o.orderNo);
    } catch (e) {
      _snack('$e', error: true);
      return;
    }
    final orderString = res['order_string'] as String? ?? '';
    final chargeUrl = res['charge_url'] as String? ?? '';
    if (orderString.isEmpty || chargeUrl.isEmpty) {
      _snack(t.odAlipayFailed, error: true);
      return;
    }
    if (!mounted) return;

    final result = await Navigator.push<AlipayH5Result>(
      context,
      MaterialPageRoute(
        builder: (_) => AlipayH5PayPage(
          chargeUrl: chargeUrl,
          orderString: orderString,
          checkStatus: () async => (await api.alipayStatus(o.orderNo)),
        ),
      ),
    );
    await _load();
    if (!mounted) return;
    if (result == AlipayH5Result.paid) {
      _snack(t.odPaySuccess);
    } else {
      _snack(t.odPayKept);
    }
  }

  Future<void> _payWithPayPal(Order o) async {
    final api = context.read<AppState>().api;
    try {
      final res = await api.paypalCreate(o.orderNo);
      final url = res['approve_url'] as String? ?? '';
      if (url.isEmpty) {
        _snack(t.odPaypalFailed, error: true);
        return;
      }
      final uri = Uri.tryParse(url);
      if (uri != null) {
        await launchUrl(uri, mode: LaunchMode.externalApplication);
      }

      // PayPal only authorises in the browser. The money is not taken until the
      // order is captured, and the backend will not settle it on its own. Ask
      // the user to confirm once they are back, then capture.
      if (!mounted) return;
      final ok = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: Text(t.odPaypalDoneTitle),
          content: Text(t.odPaypalDoneBody),
          actions: [
            TextButton(onPressed: () => Navigator.pop(c, false), child: Text(t.later)),
            FilledButton(onPressed: () => Navigator.pop(c, true), child: Text(t.confirmPayment)),
          ],
        ),
      );
      if (ok != true) {
        _snack(t.odOrderKept);
        await _load();
        return;
      }

      await _capturePayPal(o);
    } catch (e) {
      _snack('$e', error: true);
    }
  }

  /// Capture a PayPal authorisation and settle the order.
  ///
  /// The backend is idempotent, so pressing this twice is safe: the second call
  /// returns already=true instead of charging again.
  Future<void> _capturePayPal(Order o) async {
    final api = context.read<AppState>().api;
    setState(() => _busyPay = true);
    try {
      final r = await api.paypalCapture(o.orderNo);
      final status = r['status'] as String? ?? '';
      if (status == 'paid' || status == 'fulfilled' || r['ok'] == true) {
        _snack(t.odPaySuccess);
        await _load();
      } else {
        _snack('${t.odPayKept} ($status)', error: true);
        await _load();
      }
    } catch (e) {
      _snack('${t.confirmPayment}: $e', error: true);
      await _load();
    } finally {
      if (mounted) setState(() => _busyPay = false);
    }
  }

  /// Cancel a still-pending order, with a confirmation step.
  Future<void> _cancelOrder(Order o) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(t.cancelOrderTitle),
        content: Text(t.cancelOrderBody),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: Text(t.back)),
          FilledButton(
            style: FilledButton.styleFrom(backgroundColor: AppColors.danger),
            onPressed: () => Navigator.pop(c, true),
            child: Text(t.cancelOrderConfirm),
          ),
        ],
      ),
    );
    if (ok != true) return;
    if (!mounted) return;

    try {
      final api = context.read<AppState>().api;
      await api.cancelOrder(o.orderNo);
      if (!mounted) return;
      _snack(t.orderCancelled);
      await _load();
    } catch (e) {
      if (mounted) _snack('${t.cancelOrderTitle}: $e', error: true);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.bg,
      appBar: AppBar(title: Text(t.orderDetail)),
      body: _err != null
          ? ErrorBox(_err!)
          : _order == null
              ? loadingBox()
              : RefreshIndicator(onRefresh: _load, color: AppColors.primary, child: _content(_order!)),
    );
  }

  Widget _content(Order o) {
    final pending = o.status == 'pending';
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        // Awaiting-payment banner + CTA
        if (pending) _pendingCard(o),

        // Active eSIM hero card (per eSIM)
        ...o.esims.map((e) => _esimHero(o, e)),

        // Order summary
        AppCard(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(child: Text(t.orderNo(o.orderNo), style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 14.5))),
                  StatusChip(o.status),
                ],
              ),
              const SizedBox(height: 6),
              Text(o.createdAt != null ? DateFormat('yyyy-MM-dd HH:mm').format(o.createdAt!.toLocal()) : '',
                  style: const TextStyle(color: AppColors.muted, fontSize: 12)),
              Text(o.email, style: const TextStyle(color: AppColors.muted, fontSize: 12)),
              const Divider(height: 24),
              ...o.items.map((i) => Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Row(
                      children: [
                        Expanded(child: Text('${i.title} x ${i.quantity}', style: const TextStyle(fontSize: 13.5))),
                        Text(formatInCurrency(i.unitPrice * i.quantity, o.currency), style: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600)),
                      ],
                    ),
                  )),
              if (o.discount > 0)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Row(children: [
                    Text(t.discountLabel(o.couponCode), style: const TextStyle(color: AppColors.success, fontSize: 13.5)),
                    const Spacer(),
                    Text('-${formatInCurrency(o.discount, o.currency)}', style: const TextStyle(fontSize: 13.5, color: AppColors.success)),
                  ]),
                ),
              const Divider(height: 24),
              Row(children: [
                Text(t.totalLabel, style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 15)),
                const Spacer(),
                Text(formatInCurrency(o.total, o.currency),
                    style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 19, color: AppColors.primary)),
              ]),
              if (o.items.any((i) => i.kind == 'physical_sim')) ...[
                const SizedBox(height: 12),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(color: AppColors.warn.withValues(alpha: 0.1), borderRadius: BorderRadius.circular(12)),
                  child: Text(
                    '${t.shipsTo(o.shipName, o.shipAddress)}'
                    '${o.trackingNo.isNotEmpty ? '\n${t.trackingNo(o.trackingNo)}' : ''}',
                    style: const TextStyle(fontSize: 12.5, color: AppColors.text),
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }

  /// Banner shown while an order is still awaiting payment.
  Widget _pendingCard(Order o) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: Container(
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: AppColors.warn.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(AppRadii.big),
          border: Border.all(color: AppColors.warn.withValues(alpha: 0.4)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(children: [
              const Icon(Icons.hourglass_bottom, color: AppColors.warn, size: 20),
              const SizedBox(width: 8),
              Text(t.unpaid, style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 15)),
              const Spacer(),
                Text(formatInCurrency(o.total, o.currency), style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 16)),
            ]),
            const SizedBox(height: 6),
            Text(t.payToReceive, style: const TextStyle(fontSize: 12.5, color: AppColors.textSub)),
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton(
                onPressed: _busyPay ? null : () => _payNow(o),
                child: _busyPay
                    ? const SizedBox(
                        height: 18,
                        width: 18,
                        child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                      )
                    : Text(t.payNowBtn),
              ),
            ),
            const SizedBox(height: 8),
            SizedBox(
              width: double.infinity,
              child: TextButton(
                onPressed: _busyPay ? null : () => _cancelOrder(o),
                child: Text(t.cancelOrderTitle, style: const TextStyle(color: AppColors.danger, fontSize: 13)),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Big blue active-eSIM card with usage ring + action buttons (Onlylink style).
  Widget _esimHero(Order o, Esim e) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: Container(
        decoration: BoxDecoration(
          gradient: AppColors.heroBlue,
          borderRadius: BorderRadius.circular(AppRadii.big),
          boxShadow: const [BoxShadow(color: Color(0x330A66FF), blurRadius: 24, offset: Offset(0, 12))],
        ),
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.sim_card, color: AppColors.gold, size: 22),
                const SizedBox(width: 8),
                Text(o.items.isNotEmpty ? o.items.first.title : 'eSIM',
                    style: const TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.w700)),
                const Spacer(),
                StatusChip(e.status),
              ],
            ),
            const SizedBox(height: 14),
            Row(
              children: [
                SizedBox(
                  width: 84, height: 84,
                  child: _UsageRing(usedMb: e.dataUsedMb, totalGb: _planGb(o)),
                ),
                const SizedBox(width: 16),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(t.dataBalance, style: const TextStyle(color: Colors.white70, fontSize: 12)),
                      Text(_remainingLabel(o, e), style: const TextStyle(color: Colors.white, fontSize: 22, fontWeight: FontWeight.w800, letterSpacing: -0.5)),
                      const SizedBox(height: 6),
                      Text(t.usedMb(e.dataUsedMb.toStringAsFixed(1)),
                          style: const TextStyle(color: Colors.white70, fontSize: 12)),
                      if (e.expiresAt != null)
                        Text(t.validUntil(DateFormat('yyyy-MM-dd').format(e.expiresAt!.toLocal())),
                            style: const TextStyle(color: Colors.white70, fontSize: 12)),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 16),
            Row(
              children: [
                Expanded(
                  child: ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: Colors.white, foregroundColor: AppColors.primary,
                      minimumSize: const Size(0, 44),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                    ),
                    onPressed: () => _showQr(e),
                    child: Text(t.viewQr, style: const TextStyle(fontWeight: FontWeight.w800)),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: ElevatedButton(
                    style: ElevatedButton.styleFrom(
                      backgroundColor: AppColors.orange, foregroundColor: Colors.white,
                      minimumSize: const Size(0, 44),
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                    ),
                    onPressed: () => _refreshUsage(e.id),
                    child: Text(t.refreshUsage, style: const TextStyle(fontWeight: FontWeight.w800)),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  double _planGb(Order o) {
    // matches the first esim's plan data
    return o.esims.isNotEmpty ? 10 : 10;
  }

  String _remainingLabel(Order o, Esim e) {
    // remaining = total - used (we don't store total GB on esim, approximate by _planGb)
    final totalMb = _planGb(o) * 1024;
    final remaining = (totalMb - e.dataUsedMb).clamp(0, totalMb);
    return '${(remaining / 1024).toStringAsFixed(1)} GB';
  }
}

class _UsageRing extends StatelessWidget {
  final double usedMb;
  final double totalGb;
  const _UsageRing({required this.usedMb, required this.totalGb});
  @override
  Widget build(BuildContext context) {
    final totalMb = math.max(totalGb * 1024, 1);
    final fraction = (usedMb / totalMb).clamp(0.0, 1.0);
    return Stack(
      alignment: Alignment.center,
      children: [
        SizedBox(
          width: 84, height: 84,
          child: CircularProgressIndicator(
            value: fraction,
            strokeWidth: 7,
            backgroundColor: Colors.white24,
            valueColor: const AlwaysStoppedAnimation(Colors.white),
          ),
        ),
        Column(mainAxisSize: MainAxisSize.min, children: [
          Text('${(fraction * 100).toStringAsFixed(0)}%', style: const TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w800)),
        ]),
      ],
    );
  }
}

class _PaySheet extends StatelessWidget {
  final Order order;
  final List<PaymentGateway> gateways;
  final Future<void> Function(Order) onPayPal;
  final Future<void> Function(Order) onAlipay;
  final Future<void> Function(Order) onAntom;
  final Future<void> Function(Order) onStripe;
  final VoidCallback onDone;
  const _PaySheet({
    required this.order,
    required this.gateways,
    required this.onPayPal,
    required this.onAlipay,
    required this.onAntom,
    required this.onStripe,
    required this.onDone,
  });

  static const _icons = <String, IconData>{
    'alipay': Icons.account_balance_wallet,
    'antom': Icons.public,
    'wechat': Icons.chat_bubble,
    'paypal': Icons.account_balance,
    'stripe': Icons.credit_card,
    'bank': Icons.account_balance,
    'custom': Icons.payments,
    'mock': Icons.credit_card,
  };

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: EdgeInsets.fromLTRB(20, 20, 20, 20 + MediaQuery.of(context).padding.bottom),
      decoration: const BoxDecoration(color: Colors.white, borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Center(
            child: Container(width: 40, height: 4, decoration: BoxDecoration(color: AppColors.border, borderRadius: BorderRadius.circular(2))),
          ),
          const SizedBox(height: 18),
          Row(children: [
            Text(context.read<AppState>().t.choosePayment, style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
            const Spacer(),
            Text(formatInCurrency(order.total, order.currency), style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800, color: AppColors.primary)),
          ]),
          const SizedBox(height: 14),
          if (gateways.isEmpty)
            Text(context.read<AppState>().t.noPaymentMethods, style: const TextStyle(color: AppColors.muted)),
          ...gateways.map((g) => _row(context, g)),
        ],
      ),
    );
  }

  Widget _row(BuildContext context, PaymentGateway g) {
    final icon = _icons[g.provider] ?? Icons.payments;
    return ListTile(
      contentPadding: EdgeInsets.zero,
      leading: SizedBox(
        width: 34,
        child: PayIcons.iconUrl(g.provider).isNotEmpty
            ? Center(child: PayIcon(provider: g.provider, size: 26))
            : Icon(icon, color: AppColors.primary, size: 26),
      ),
      title: Text(g.label, style: const TextStyle(fontWeight: FontWeight.w700)),
      trailing: const Icon(Icons.chevron_right, color: AppColors.muted),
      onTap: () async {
        Navigator.pop(context);
        if (g.provider == 'paypal') {
          await onPayPal(order);
          return;
        }
        // Alipay settles server-side (async notify). Its H5 cashier is the only
        // channel that can actually take money inside the app, so it gets a
        // real payment screen instead of the "instructions" sheet.
        if (g.provider == 'alipay') {
          await onAlipay(order);
          return;
        }
        // International Alipay (Antom) has its own gateway and credentials.
        if (g.provider == 'antom') {
          await onAntom(order);
          return;
        }
        // Stripe Checkout: server creates the session, we open its hosted URL.
        if (g.provider == 'stripe') {
          await onStripe(order);
          return;
        }
        await _showInstructions(context, g);
      },
    );
  }

  Future<void> _showInstructions(BuildContext context, PaymentGateway g) async {
    await showModalBottomSheet(
      context: context,
      backgroundColor: Colors.transparent,
      isScrollControlled: true,
      builder: (_) => Container(
        padding: EdgeInsets.fromLTRB(20, 20, 20, 20 + MediaQuery.of(context).padding.bottom),
        decoration: const BoxDecoration(color: Colors.white, borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Center(
              child: Container(width: 40, height: 4, decoration: BoxDecoration(color: AppColors.border, borderRadius: BorderRadius.circular(2))),
            ),
            const SizedBox(height: 18),
            Text(context.read<AppState>().t.payWith(g.label), style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
            const SizedBox(height: 14),
            if (g.qrUrl.isNotEmpty) ...[
              Center(
                child: Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(16), border: Border.all(color: AppColors.border)),
                  child: Image.network(g.qrUrl, width: 200, height: 200,
                      errorBuilder: (_, _, _) => const SizedBox(width: 200, height: 200, child: Icon(Icons.broken_image, color: AppColors.muted)),
                      loadingBuilder: (_, child, p) => p == null ? child : const SizedBox(width: 200, height: 200, child: Center(child: CircularProgressIndicator(strokeWidth: 2)))),
                ),
              ),
              const SizedBox(height: 14),
            ],
            Text(
              g.instructions.isNotEmpty
                  ? g.instructions
                  : context.read<AppState>().t.payInstructions(formatInCurrency(order.total, order.currency)),
              style: const TextStyle(fontSize: 13.5, height: 1.5),
            ),
            const SizedBox(height: 8),
            Text(context.read<AppState>().t.orderNo(order.orderNo), style: const TextStyle(fontSize: 12, color: AppColors.muted)),
            const SizedBox(height: 16),
            SizedBox(
              width: double.infinity,
              child: ElevatedButton(
                onPressed: () => Navigator.pop(context),
                child: Text(context.read<AppState>().t.gotIt),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _QrSheet extends StatelessWidget {
  final Esim esim;
  final VoidCallback onCopied;
  const _QrSheet({required this.esim, required this.onCopied});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: EdgeInsets.fromLTRB(20, 20, 20, 20 + MediaQuery.of(context).padding.bottom),
      decoration: const BoxDecoration(color: Colors.white, borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(width: 40, height: 4, decoration: BoxDecoration(color: AppColors.border, borderRadius: BorderRadius.circular(2))),
          const SizedBox(height: 18),
          Text(context.read<AppState>().t.scanQrToActivate, style: const TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
          const SizedBox(height: 18),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(18), border: Border.all(color: AppColors.border)),
            child: QrImageView(data: esim.lpaCode, size: 220, version: QrVersions.auto, backgroundColor: Colors.white),
          ),
          const SizedBox(height: 16),
          _kv(context, 'ICCID', esim.iccid),
          _kv(context, context.read<AppState>().t.activationCode, esim.lpaCode, copyable: true),
          const SizedBox(height: 16),
          ElevatedButton.icon(
            onPressed: () {
              Clipboard.setData(ClipboardData(text: esim.lpaCode));
              onCopied();
            },
            icon: const Icon(Icons.copy, size: 18),
            label: Text(context.read<AppState>().t.copyActivationCode),
          ),
          const SizedBox(height: 10),
          Text(context.read<AppState>().t.installSteps,
              style: const TextStyle(fontSize: 11.5, color: AppColors.muted), textAlign: TextAlign.center),
        ],
      ),
    );
  }

  Widget _kv(BuildContext context, String k, String v, {bool copyable = false}) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: Row(
          children: [
            SizedBox(width: 66, child: Text(k, style: const TextStyle(color: AppColors.textSub, fontSize: 13))),
            Expanded(child: Text(v, style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600))),
            if (copyable)
              InkWell(
                onTap: () {
                  Clipboard.setData(ClipboardData(text: v));
                  onCopied();
                },
                child: const Icon(Icons.copy, size: 15, color: AppColors.muted),
              ),
          ],
        ),
      );
}
