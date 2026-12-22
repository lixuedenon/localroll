// apps/desktop/lib/ui/remote_pcs.dart
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;

import '../app_services.dart';
import '../l10n/l10n.dart';
import '../services/peers.dart';
import '../services/settings.dart';
import 'lr_dialog.dart';
import 'send_page.dart' show peerErrorText;
import 'theme.dart';

/// Settings → 联网功能 → 异地电脑 (beta.211): PCs in other homes.
///
/// The PC whose router port is open ("reach it from outside" on) gives out
/// an invitation code; a friend pastes it into their Keepnear, both check
/// the same three symbols and this PC allows. The friend's PC then sends
/// here from afar (through its network helper); it may only exchange files.
class RemotePcCard extends StatelessWidget {
  const RemotePcCard({super.key, required this.services});

  final AppServices services;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: Listenable.merge([services.settings, services.peers, services.server, services.net]),
        builder: (context, _) {
          final small = Theme.of(context).textTheme.bodySmall;
          final s = services.settings;
          // Paired from afar: we reach them (they gave us a code) or they reach us.
          final mine = [for (final p in s.peers.values) if (p.afar) p];
          final theirs = [for (final d in s.trusted.values) if (d.remote && !(s.peers[d.id]?.afar ?? false)) d];
          final canInvite = services.server.outsideEndpoint != null;
          return Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 8, 12),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                const Icon(Icons.public_rounded),
                const SizedBox(width: 12),
                Text(tr('rp.title'), style: const TextStyle(fontWeight: FontWeight.w600)),
              ]),
              Text(tr('rp.why'), style: small),
              const SizedBox(height: 6),
              for (final p in mine)
                _row(context, p.name, services.peers.isOnline(p.id), () => _forget(context, () => services.peers.forget(p))),
              for (final d in theirs)
                _row(context, d.name, services.server.isOnline(d.id), () => _forget(context, () => _drop(d))),
              const SizedBox(height: 8),
              Wrap(spacing: 8, runSpacing: 8, children: [
                OutlinedButton.icon(
                  icon: const Icon(Icons.forward_to_inbox_rounded, size: 18),
                  label: Text(tr('rp.invite')),
                  onPressed: canInvite ? () => unawaited(_invite(context)) : null,
                ),
                OutlinedButton.icon(
                  icon: const Icon(Icons.login_rounded, size: 18),
                  label: Text(tr('rp.join')),
                  onPressed: services.net.enabled ? () => unawaited(_join(context)) : null,
                ),
              ]),
              if (!canInvite) Padding(padding: const EdgeInsets.only(top: 4), child: Text(tr('rp.invite_needs'), style: small)),
            ]),
          );
        },
      );

  Widget _row(BuildContext context, String name, bool online, VoidCallback remove) => Padding(
        padding: const EdgeInsets.only(top: 2),
        child: Row(children: [
          Icon(Icons.computer_rounded, size: 18, color: online ? LrColors.verified : LrColors.muted),
          const SizedBox(width: 8),
          Flexible(child: Text(name, style: const TextStyle(fontSize: 13))),
          const SizedBox(width: 8),
          Text(tr(online ? 'rp.online' : 'rp.offline'), style: TextStyle(fontSize: 12, color: online ? LrColors.verified : LrColors.muted)),
          const Spacer(),
          TextButton(onPressed: remove, child: Text(tr('rp.remove'))),
        ]),
      );

  Future<void> _drop(TrustedDevice d) async {
    await services.settings.update((s) => s.trusted.remove(d.id));
    await services.server.outsideChanged();
  }

  Future<void> _forget(BuildContext context, Future<void> Function() go) async {
    final yes = await showLrDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        content: Text(tr('rp.remove_ask')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: Text(tr('common.cancel'))),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: Text(tr('rp.remove'))),
        ],
      ),
    );
    if (yes == true) await go();
  }

  Future<void> _invite(BuildContext context) async {
    final code = services.server.newInvite();
    if (code == null) return;
    await showLrDialog<void>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(tr('rp.invite_title')),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(tr('rp.invite_body'), style: const TextStyle(height: 1.5)),
            const SizedBox(height: 12),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(color: Theme.of(c).colorScheme.surfaceContainerHighest, borderRadius: BorderRadius.circular(8)),
              child: SelectableText(code, style: const TextStyle(fontFamily: 'Consolas', fontSize: 13)),
            ),
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c), child: Text(tr('common.close'))),
          FilledButton.icon(
            icon: const Icon(Icons.copy_rounded, size: 18),
            label: Text(tr('rp.copy')),
            onPressed: () {
              unawaited(Clipboard.setData(ClipboardData(text: code)));
              ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(tr('rp.copied'))));
            },
          ),
        ],
      ),
    );
  }

  Future<void> _join(BuildContext context) async {
    final m = ScaffoldMessenger.maybeOf(context);
    final peer = await showLrDialog<PeerPc>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _JoinDialog(peers: services.peers),
    );
    if (peer != null) m?.showSnackBar(SnackBar(content: Text(tr('rp.joined', {'name': peer.name}))));
  }
}

class _JoinDialog extends StatefulWidget {
  const _JoinDialog({required this.peers});

  final PeerDirectory peers;

  @override
  State<_JoinDialog> createState() => _JoinDialogState();
}

class _JoinDialogState extends State<_JoinDialog> {
  final _code = TextEditingController();
  bool _busy = false;
  bool _cancelled = false;
  List<String>? _emoji;
  String _name = '';
  String? _error;

  @override
  void dispose() {
    _cancelled = true;
    _code.dispose();
    super.dispose();
  }

  Future<void> _go() async {
    setState(() {
      _busy = true;
      _error = null;
      _emoji = null;
    });
    try {
      final p = await widget.peers.joinRemote(
        _code.text,
        onWaiting: (e, name) {
          if (mounted) {
            setState(() {
              _emoji = e;
              _name = name;
            });
          }
        },
        cancelled: () => _cancelled,
      );
      if (mounted && p != null) Navigator.pop(context, p);
    } on PeerError catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _emoji = null;
          _error = _text(e.code);
        });
      }
    }
  }

  static String _text(String code) => switch (code) {
        'invite_bad' => tr('rp.err_bad'),
        'invite_own' => tr('rp.err_own'),
        'invite_invalid' => tr('rp.err_used'),
        'already_paired' => tr('rp.err_paired'),
        'cert_unusable' => tr('rp.err_cert'),
        'helper_old' => tr('rp.err_helper_old'),
        'helper_off' || 'upgrade_required' => tr('rp.err_helper'),
        'cannot_reach' || 'peer_offline' => tr('rp.err_reach'),
        _ => peerErrorText(code),
      };

  @override
  Widget build(BuildContext context) {
    final e = _emoji;
    return AlertDialog(
      title: Text(tr('rp.join_title')),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 460),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          TextField(
            controller: _code,
            enabled: !_busy,
            minLines: 2,
            maxLines: 4,
            decoration: InputDecoration(labelText: tr('rp.join_paste'), border: const OutlineInputBorder()),
          ),
          if (_busy && e == null) ...[
            const SizedBox(height: 14),
            Row(children: [
              const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
              const SizedBox(width: 10),
              Flexible(child: Text(tr('rp.connecting'))),
            ]),
          ],
          if (e != null) ...[
            const SizedBox(height: 14),
            Text(tr('rp.waiting', {'name': _name}), style: const TextStyle(height: 1.5)),
            const SizedBox(height: 8),
            Center(child: Text(e.join('  '), style: const TextStyle(fontSize: 34))),
          ],
          if (_error != null) ...[
            const SizedBox(height: 12),
            Text(_error!, style: const TextStyle(color: LrColors.danger)),
          ],
        ]),
      ),
      actions: [
        TextButton(
          onPressed: () {
            _cancelled = true;
            Navigator.pop(context);
          },
          child: Text(tr('common.cancel')),
        ),
        if (!_busy) FilledButton(onPressed: () => unawaited(_go()), child: Text(tr('rp.join_go'))),
      ],
    );
  }
}
