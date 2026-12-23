// apps/desktop/lib/ui/remote_pcs.dart
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;

import '../app_services.dart';
import '../l10n/l10n.dart';
import '../services/peers.dart';
import '../services/settings.dart';
import 'lr_dialog.dart';
import 'net_ui.dart' show ensureNetHelper, showOutsideSteps;
import 'send_page.dart' show peerErrorText;
import 'theme.dart';

/// Settings → 联网功能 → 异地电脑 (beta.211): PCs in other homes.
///
/// One button on both sides (beta.214): Keepnear looks whether this PC can
/// be reached — directly (beta.217, most homes) or through an open port.
/// It can: an invitation code to send, from either side. It cannot: asks
/// for the other side's code. Then both check the same three symbols,
/// the inviting PC allows, and files go both ways.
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
          return Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 8, 12),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                const Icon(Icons.public_rounded),
                const SizedBox(width: 12),
                Text(tr('rp.title'), style: const TextStyle(fontWeight: FontWeight.w600)),
              ]),
              Text(tr('rp.why'), style: small),
              Text(tr('rp.meet'), style: small),
              const SizedBox(height: 6),
              for (final p in mine)
                _row(context, p.name, services.peers.isOnline(p.id), () => _forget(context, () => services.peers.forget(p))),
              for (final d in theirs)
                _row(context, d.name, services.server.isOnline(d.id), () => _forget(context, () => _drop(d))),
              const SizedBox(height: 8),
              OutlinedButton.icon(
                icon: const Icon(Icons.add_link_rounded, size: 18),
                label: Text(tr('rp.connect')),
                onPressed: () => unawaited(connectRemotePc(context, services)),
              ),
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
}

/// "Connect a PC in another home" (beta.214).
Future<void> connectRemotePc(BuildContext context, AppServices s) async {
  if (!await ensureNetHelper(context, s)) return;
  if (!context.mounted) return;
  final m = ScaffoldMessenger.maybeOf(context);
  // Someone asks with our code: this dialog makes way for that question.
  final asked = Completer<void>();
  void look() {
    if (!asked.isCompleted && s.server.pairRequests.value.any((p) => p.remote)) asked.complete();
  }

  s.server.pairRequests.addListener(look);
  try {
    final peer = await showLrDialog<PeerPc>(
      context: context,
      barrierDismissible: false,
      closeWhen: asked.future,
      builder: (_) => _ConnectDialog(services: s),
    );
    if (peer != null) m?.showSnackBar(SnackBar(content: Text(tr('rp.joined', {'name': peer.name}))));
  } finally {
    s.server.pairRequests.removeListener(look);
  }
}

enum _Page { checking, give, take, none }

class _ConnectDialog extends StatefulWidget {
  const _ConnectDialog({required this.services});

  final AppServices services;

  @override
  State<_ConnectDialog> createState() => _ConnectDialogState();
}

class _ConnectDialogState extends State<_ConnectDialog> {
  final _code = TextEditingController();
  _Page _page = _Page.checking;

  /// Our own code, made once per dialog.
  String? _mine;
  bool _copied = false;

  /// "Reach it from outside" was off and only turned on for the look: off
  /// again when it did not lead to anything.
  bool _turnedOn = false;
  bool _joined = false;

  bool _busy = false;
  bool _cancelled = false;
  List<String>? _emoji;
  String _name = '';
  String? _error;

  /// Found, but the two networks let nothing through: one home opens a port.
  bool _needPort = false;

  AppServices get _s => widget.services;

  @override
  void initState() {
    super.initState();
    unawaited(_check());
  }

  @override
  void dispose() {
    _cancelled = true;
    _code.dispose();
    // On stays on once a code was given out (it must work later); not when
    // this side joined with the other's code instead.
    if (_turnedOn && (_mine == null || _joined && !_copied)) unawaited(_s.net.setOutside(false));
    super.dispose();
  }

  Future<void> _check() async {
    setState(() {
      _page = _Page.checking;
      _error = null;
    });
    var open = false;
    try {
      if (!_s.net.outsideOn) {
        _turnedOn = true;
        await _s.net.setOutside(true);
      }
      open = await _s.net.canInvite();
    } catch (_) {}
    if (!mounted || _page != _Page.checking) return;
    if (open) {
      _give();
    } else {
      setState(() => _page = _Page.take);
    }
  }

  /// Our code: from now on this PC can be reached.
  void _give() {
    final code = _mine ??= _s.server.newInvite();
    setState(() {
      if (code == null) {
        // No public address known: a code would lead nowhere.
        _page = _Page.none;
      } else {
        _error = null;
        _page = _Page.give;
      }
    });
  }

  Future<void> _go() async {
    setState(() {
      _busy = true;
      _error = null;
      _emoji = null;
    });
    try {
      final p = await _s.peers.joinRemote(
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
      if (p != null) _joined = true;
      if (mounted && p != null) Navigator.pop(context, p);
    } on PeerError catch (e) {
      if (mounted) {
        setState(() {
          _busy = false;
          _emoji = null;
          _error = _text(e.code);
          _needPort = e.code == 'no_direct';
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
        'no_direct' => tr('rp.err_direct'),
        'cannot_reach' || 'peer_offline' => tr('rp.err_reach'),
        _ => peerErrorText(code),
      };

  Widget _link(String text, VoidCallback? go) => TextButton(
        style: TextButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 4), visualDensity: VisualDensity.compact),
        onPressed: go,
        child: Text(text),
      );

  Widget _spin(String text) => Row(children: [
        const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
        const SizedBox(width: 10),
        Flexible(child: Text(text)),
      ]);

  List<Widget> _body(BuildContext context) {
    const line = TextStyle(height: 1.5);
    final e = _emoji;
    switch (_page) {
      case _Page.checking:
        return [
          _spin(tr('rp.checking')),
          const SizedBox(height: 10),
          _link(tr('rp.have_code'), () => setState(() => _page = _Page.take)),
        ];
      case _Page.give:
        return [
          Row(children: [
            const Icon(Icons.check_circle_rounded, size: 18, color: LrColors.verified),
            const SizedBox(width: 8),
            Flexible(child: Text(tr('rp.check_ok'))),
          ]),
          const SizedBox(height: 10),
          Text(tr('rp.give_body'), style: line),
          const SizedBox(height: 10),
          Container(
            width: double.infinity,
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(color: Theme.of(context).colorScheme.surfaceContainerHighest, borderRadius: BorderRadius.circular(8)),
            child: SelectableText(_mine ?? '', maxLines: 5, style: const TextStyle(fontFamily: 'Consolas', fontSize: 13)),
          ),
          const SizedBox(height: 10),
          Text(tr('rp.give_any'), style: line),
          _link(tr('rp.have_code'), () => setState(() => _page = _Page.take)),
        ];
      case _Page.take:
        return [
          Text(tr('rp.take_body'), style: line),
          const SizedBox(height: 12),
          TextField(
            controller: _code,
            enabled: !_busy,
            autofocus: true,
            minLines: 2,
            maxLines: 4,
            decoration: InputDecoration(labelText: tr('rp.their_code'), hintText: 'KN1-…', border: const OutlineInputBorder()),
          ),
          if (_busy && e == null) ...[const SizedBox(height: 14), _spin(tr('rp.connecting'))],
          if (e != null) ...[
            const SizedBox(height: 14),
            Text(tr('rp.waiting', {'name': _name}), style: line),
            const SizedBox(height: 8),
            Center(child: Text(e.join('  '), style: const TextStyle(fontSize: 34))),
          ],
          if (_error != null) ...[
            const SizedBox(height: 12),
            Text(_error!, style: const TextStyle(color: LrColors.danger)),
          ],
          if (!_busy) ...[
            const SizedBox(height: 6),
            Wrap(children: [
              if (_needPort) _link(tr('nh.out_steps'), () => setState(() => _page = _Page.none)),
              if (_mine != null)
                _link(tr('rp.give_title'), _give)
              else ...[
                _link(tr('rp.no_code'), () => setState(() => _page = _Page.none)),
                _link(tr('rp.sure_open'), _give),
              ],
            ]),
          ],
        ];
      case _Page.none:
        return [
          Text(tr('rp.none_body'), style: line),
          const SizedBox(height: 10),
          Wrap(spacing: 8, runSpacing: 8, children: [
            OutlinedButton(onPressed: () => unawaited(_check()), child: Text(tr('rp.again'))),
            OutlinedButton(
              onPressed: () {
                // The port in the steps must stay the same from here on.
                _turnedOn = false;
                unawaited(showOutsideSteps(context, _s.net));
              },
              child: Text(tr('nh.out_steps')),
            ),
          ]),
          const SizedBox(height: 6),
          _link(tr('rp.have_code'), () => setState(() => _page = _Page.take)),
        ];
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        title: Text(tr(switch (_page) {
          _Page.checking => 'rp.connect',
          _Page.give => 'rp.give_title',
          _Page.take => 'rp.take_title',
          _Page.none => 'rp.none_title',
        })),
        content: ConstrainedBox(
          constraints: const BoxConstraints(minWidth: 400, maxWidth: 460),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: _body(context)),
        ),
        actions: [
          TextButton(
            onPressed: () {
              _cancelled = true;
              Navigator.pop(context);
            },
            child: Text(tr(_page == _Page.give ? 'common.close' : 'common.cancel')),
          ),
          if (_page == _Page.give)
            FilledButton.icon(
              icon: Icon(_copied ? Icons.check_rounded : Icons.copy_rounded, size: 18),
              label: Text(tr(_copied ? 'rp.copied' : 'rp.copy')),
              onPressed: () {
                unawaited(Clipboard.setData(ClipboardData(text: _mine ?? '')));
                setState(() => _copied = true);
              },
            ),
          if (_page == _Page.take && !_busy) FilledButton(onPressed: () => unawaited(_go()), child: Text(tr('rp.go'))),
        ],
      );
}
