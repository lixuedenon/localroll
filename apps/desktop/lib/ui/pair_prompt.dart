// apps/desktop/lib/ui/pair_prompt.dart
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:localroll_core/localroll_core.dart';
import 'package:window_manager/window_manager.dart';

import '../l10n/l10n.dart';
import '../server/phone_backups.dart';
import '../server/transfer_server.dart';
import 'app_nav.dart';
import 'device_badge.dart';
import 'net_ui.dart' show ownerSaysYes;
import 'theme.dart';
import 'lr_dialog.dart';

/// Shows an Allow / Deny dialog for each phone that taps this PC.
class PairPrompter {
  PairPrompter(this.server) {
    server.pairRequests.addListener(_onChange);
    server.phones.asks.addListener(_onRestore);
  }

  final TransferServer server;
  final Set<String> _shown = {};

  void dispose() {
    server.pairRequests.removeListener(_onChange);
    server.phones.asks.removeListener(_onRestore);
  }

  final Set<RestoreAsk> _restores = {};
  void _onRestore() {
    for (final a in server.phones.asks.value) {
      if (_restores.add(a)) unawaited(_showRestore(a));
    }
  }

  /// A new phone wants the backup of another one (beta.252).
  Future<void> _showRestore(RestoreAsk a) async {
    await _toFront();
    final ctx = AppNav.instance.navigatorKey.currentContext;
    if (ctx == null || !ctx.mounted) return;
    final ok = await showLrDialog<bool>(
      context: ctx,
      barrierDismissible: false,
      closeWhen: a.answer.future,
      builder: (c) => AlertDialog(
        title: Text(tr('np.ask_title', {'phone': a.phoneName, 'old': a.info.name})),
        content: SizedBox(width: 420, child: Text(tr('np.ask_body'))),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: Text(tr('pair.deny'))),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: Text(tr('np.ask_allow'))),
        ],
      ),
    );
    _restores.remove(a);
    if (!a.answer.isCompleted) a.answer.complete(ok ?? false);
  }

  void _onChange() {
    for (final p in server.pairRequests.value) {
      if (_shown.add(p.id)) _show(p);
    }
  }

  Future<void> _toFront() async {
    // The window may be minimised (started with Windows) or behind others:
    // bring it to the front so the Allow / Deny question is actually seen.
    try {
      if (await windowManager.isMinimized()) await windowManager.restore();
      await windowManager.show();
      await windowManager.setAlwaysOnTop(true);
      await windowManager.focus();
      Future<void>.delayed(const Duration(seconds: 2), () => windowManager.setAlwaysOnTop(false));
    } catch (_) {}
  }

  Future<void> _show(PendingPair p) async {
    await _toFront();
    final ctx = AppNav.instance.navigatorKey.currentContext;
    if (ctx == null || !ctx.mounted) return;
    // 'family' / 'guest' / null (deny).
    final choice = await showLrDialog<String>(
      context: ctx,
      barrierDismissible: false,
      builder: (_) => _PairDialog(request: p),
    );
    // A PC from another home: this PC's owner confirms (beta.225).
    final ok = choice != null && (!p.remote || await ownerSaysYes());
    await server.answerPair(p, allow: ok, family: choice == 'family');
  }
}

class _PairDialog extends StatefulWidget {
  const _PairDialog({required this.request});

  final PendingPair request;

  @override
  State<_PairDialog> createState() => _PairDialogState();
}

class _PairDialogState extends State<_PairDialog> {
  Timer? _timeout;

  /// A friend's PC: what it is called here (beta.250).
  late final TextEditingController _name = TextEditingController(text: widget.request.device.name);

  @override
  void initState() {
    super.initState();
    // Nobody answered in time: close as "deny" (the phone sees "expired").
    final left = LrProtocol.pairApprovalTimeout - DateTime.now().difference(widget.request.created);
    _timeout = Timer(left.isNegative ? Duration.zero : left, () {
      // This dialog only (not whatever opened over it).
      if (mounted) closeDialogRoute(ModalRoute.of(context));
    });
  }

  @override
  void dispose() {
    _timeout?.cancel();
    _name.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final p = widget.request;
    final theme = Theme.of(context);
    final friend = p.remote && !p.known;
    return AlertDialog(
      contentPadding: const EdgeInsets.fromLTRB(28, 28, 28, 8),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 380),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            DeviceBadge(
              icon: p.fromPc ? p.device.icon : 'phone',
              color: p.device.color ?? LrColors.verified.toARGB32(),
              size: 64,
            ),
            const SizedBox(height: 16),
            Text(tr(p.known ? 'rp.ask_known' : p.remote ? 'rp.ask' : p.fromPc ? 'pair.ask_pc' : 'pair.ask', {'name': p.device.name}),
                textAlign: TextAlign.center, style: theme.textTheme.titleLarge),
            const SizedBox(height: 20),
            // The same three symbols are on the phone.
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 14),
              decoration: BoxDecoration(
                color: LrColors.ink,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: LrColors.line),
              ),
              child: Text(p.emoji.join('  '), style: const TextStyle(fontSize: 40)),
            ),
            const SizedBox(height: 12),
            Text(tr(friend ? 'rp.call_first' : p.fromPc ? 'pair.check_pc' : 'pair.check'),
                textAlign: TextAlign.center, style: friend ? theme.textTheme.bodyMedium : theme.textTheme.bodySmall),
            if (friend) ...[
              const SizedBox(height: 16),
              TextField(
                controller: _name,
                maxLength: 40,
                decoration: InputDecoration(labelText: tr('rp.name_here'), counterText: '', border: const OutlineInputBorder()),
              ),
            ],
            const SizedBox(height: 16),
            // Family: what it sends arrives straight away (backups).
            // Guest: each transfer waits for "Accept" here.
            // From afar (beta.211): a guest that only exchanges files.
            Text(tr(p.known ? 'rp.ask_known_note' : p.remote ? 'rp.ask_note' : 'pair.family_or_guest'),
                textAlign: TextAlign.center, style: theme.textTheme.bodySmall?.copyWith(color: LrColors.muted)),
          ],
        ),
      ),
      actionsAlignment: MainAxisAlignment.center,
      actions: [
        TextButton(onPressed: () => Navigator.of(context).pop(), child: Text(tr(friend ? 'rp.differ' : 'pair.deny'))),
        if (p.remote)
          FilledButton(
              onPressed: () {
                p.nameHere = _name.text;
                Navigator.of(context).pop('guest');
              },
              child: Text(tr(friend ? 'rp.same_allow' : 'rp.allow')))
        else ...[
          OutlinedButton(onPressed: () => Navigator.of(context).pop('guest'), child: Text(tr('pair.allow_guest'))),
          FilledButton(onPressed: () => Navigator.of(context).pop('family'), child: Text(tr('pair.allow_family'))),
        ],
      ],
    );
  }
}
