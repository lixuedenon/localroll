// apps/desktop/lib/ui/away_page.dart
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:localroll_core/localroll_core.dart';

import '../app_services.dart';
import '../l10n/l10n.dart';
import '../services/net_helper.dart';
import '../services/win_dialogs.dart';
import 'file_drop_zone.dart';
import 'library_picker.dart';
import 'lr_dialog.dart';
import 'net_ui.dart' show turnOutside, ownerSaysYes;
import 'remote_pcs.dart' show connectRemotePc, removeRemotePc;
import 'send_page.dart' show jobStatus;
import 'send_paths.dart';
import 'theme.dart';

/// Device [id] is linked now, but from another network.
bool isAway(AppServices s, String id) => s.server.linkedFromOutside(id) || s.peers.linkedFar(id);

/// A PC in another home (paired with an invitation code): never here.
bool isFriend(AppServices s, String id) =>
    (s.settings.trusted[id]?.remote ?? false) || (s.settings.peers[id]?.afar ?? false);

/// The left bar's "remote" part (beta.225): reaching this PC from outside
/// and all that is somewhere else — the own devices away from home, friends'
/// PCs. What is in this network stays on "Send and receive".
class AwayPage extends StatelessWidget {
  const AwayPage({super.key, required this.services});

  final AppServices services;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: Listenable.merge([services.net, services.settings, services.peers, services.server, services.sender]),
        builder: (context, _) {
          final s = services, st = s.settings;
          final ids = {...st.trusted.keys, ...st.peers.keys};
          final friends = [for (final id in ids) if (isFriend(s, id)) id];
          // Own: phones, and PCs that can come from outside too.
          final mine = [
            for (final id in ids)
              if (!isFriend(s, id) &&
                  (!isDesktopPlatform(st.trusted[id]?.platform ?? 'windows') ||
                      st.trusted[id]?.outsideCert != null ||
                      st.peers[id]?.p2p != null))
                id,
          ];
          int order(String a, String b) {
            final d = (isAway(s, b) ? 1 : 0) - (isAway(s, a) ? 1 : 0);
            return d != 0 ? d : s.deviceName(a).toLowerCase().compareTo(s.deviceName(b).toLowerCase());
          }

          mine.sort(order);
          friends.sort(order);
          final theme = Theme.of(context);
          return Scaffold(
            backgroundColor: _page,
            body: ListView(padding: const EdgeInsets.fromLTRB(28, 22, 28, 28), children: [
              Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
                Text(tr('nav.away'), style: theme.textTheme.headlineMedium?.copyWith(fontWeight: FontWeight.w800, color: Colors.white)),
                const SizedBox(width: 14),
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.only(bottom: 5),
                    child: Text(tr('away.hint'), overflow: TextOverflow.ellipsis, style: const TextStyle(color: _soft, fontSize: 13.5)),
                  ),
                ),
              ]),
              const SizedBox(height: 18),
              _SwitchCard(services: s),
              const SizedBox(height: 16),
              _card([
                Row(children: [
                  Expanded(child: _title(tr('away.mine'))),
                  if (s.net.outsideOn) TextButton(onPressed: () => unawaited(_allow(context)), child: Text(tr('nh.out_devices'))),
                ]),
                if (mine.isEmpty) _none(),
                for (final id in mine) _Row(services: s, id: id, friend: false),
              ]),
              const SizedBox(height: 16),
              _card([
                _title(tr('away.friends')),
                Padding(padding: const EdgeInsets.only(top: 2, bottom: 6), child: Text(tr('rp.why'), style: const TextStyle(color: _soft, fontSize: 13))),
                for (final id in friends) _Row(services: s, id: id, friend: true),
                const SizedBox(height: 10),
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: FilledButton.icon(
                    icon: const Icon(Icons.add_link_rounded, size: 18),
                    label: Text(tr('rp.connect')),
                    onPressed: () => unawaited(connectRemotePc(context, s)),
                  ),
                ),
              ]),
              if (s.net.outsideEvents.isNotEmpty) ...[
                const SizedBox(height: 16),
                _card([
                  _title(tr('nh.out_recent')),
                  const SizedBox(height: 4),
                  for (final (t, what) in s.net.outsideEvents.take(8))
                    Text('${_hm(t)}  ${what == '!brake' ? tr('nh.out_braked') : what}', style: const TextStyle(color: _soft, fontSize: 13, height: 1.6)),
                ]),
              ],
            ]),
          );
        },
      );

  /// Which devices may come from outside.
  Future<void> _allow(BuildContext context) => showLrDialog<void>(
        context: context,
        builder: (c) => AlertDialog(
          title: Text(tr('nh.out_devices')),
          content: SizedBox(
            width: 420,
            child: ListenableBuilder(
              listenable: Listenable.merge([services.net, services.settings]),
              builder: (c, _) => Column(mainAxisSize: MainAxisSize.min, children: [
                for (final d in services.settings.trusted.values.where((d) => d.secure))
                  if (!isDesktopPlatform(d.platform) || d.outsideCert != null)
                    CheckboxListTile(
                      controlAffinity: ListTileControlAffinity.leading,
                      title: Text(d.name),
                      subtitle: d.outsideCert == null ? Text(tr('nh.out_needs_home')) : null,
                      value: d.outsideCert != null && d.outsideOn,
                      onChanged: d.outsideCert == null
                          ? null
                          : (v) async {
                              if (v == true && !await ownerSaysYes(c)) return;
                              await services.net.allowFromOutside(d, v == true);
                            },
                    ),
              ]),
            ),
          ),
          actions: [FilledButton(onPressed: () => Navigator.pop(c), child: Text(tr('common.ok')))],
        ),
      );
}

const Color _page = Color(0xFF081424);
const Color _soft = Color(0xFF8EA4BA);
const Color _green = Color(0xFF3EE08A);

String _hm(DateTime t) => '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

Widget _title(String t) => Text(t, style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800, color: Colors.white));

Widget _none() => Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Text(tr('dev.none'), style: const TextStyle(color: _soft, fontSize: 13)),
    );

Widget _card(List<Widget> children) => Container(
      padding: const EdgeInsets.fromLTRB(20, 16, 16, 16),
      decoration: BoxDecoration(
        color: const Color(0x0BFFFFFF),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: const Color(0x17FFFFFF)),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
    );

/// "Reach this PC from outside": on / off, whether it works, when it goes
/// off by itself.
class _SwitchCard extends StatefulWidget {
  const _SwitchCard({required this.services});

  final AppServices services;

  @override
  State<_SwitchCard> createState() => _SwitchCardState();
}

class _SwitchCardState extends State<_SwitchCard> {
  NetHelper get net => widget.services.net;
  bool _busy = false;

  Future<void> _toggle(bool on) async {
    setState(() => _busy = true);
    try {
      await turnOutside(on, widget.services, context);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _days(int d) async {
    // Longer open: the owner says so; shorter: nothing to ask.
    final longer = d == 0 || (net.offAfterDays != 0 && d > net.offAfterDays);
    if (longer && !await ownerSaysYes(context)) return;
    net.offAfterDays = d;
  }

  @override
  Widget build(BuildContext context) {
    final on = net.outsideOn;
    final (ok, text) = net.directOnline
        ? (true, tr('away.ready'))
        : _busy
            ? (false, tr('away.preparing'))
            : (false, net.outsideError == null ? tr('away.not_ready') : tr('nh.failed', {'why': net.outsideError!}));
    return _card([
      Row(children: [
        const Icon(Icons.travel_explore_rounded, color: Colors.white),
        const SizedBox(width: 12),
        Expanded(child: _title(tr('nh.out_title'))),
        if (_busy) const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
        const SizedBox(width: 8),
        Switch(value: on, onChanged: _busy ? null : (v) => unawaited(_toggle(v))),
      ]),
      Text(tr('nh.out_why'), style: const TextStyle(color: _soft, fontSize: 13, height: 1.5)),
      if (on) ...[
        const SizedBox(height: 10),
        Row(children: [
          Icon(ok ? Icons.check_circle_rounded : Icons.hourglass_top_rounded, size: 18, color: ok ? _green : LrColors.safelight),
          const SizedBox(width: 8),
          Expanded(child: Text(text, style: TextStyle(fontSize: 13.5, color: ok ? _green : Colors.white))),
        ]),
        const SizedBox(height: 6),
        Row(children: [
          Expanded(child: Text(tr('away.auto_off'), style: const TextStyle(color: Colors.white, fontSize: 13.5))),
          DropdownButton<int>(
            value: net.offAfterDays,
            underline: const SizedBox.shrink(),
            borderRadius: BorderRadius.circular(12),
            items: [
              for (final d in NetHelper.offAfterChoices)
                DropdownMenuItem(value: d, child: Text(d == 0 ? tr('away.never') : d == 1 ? tr('away.d1') : tr('away.days', {'n': d}))),
            ],
            onChanged: (d) => d == null ? null : unawaited(_days(d)),
          ),
        ]),
      ],
    ]);
  }
}

class _Row extends StatelessWidget {
  const _Row({required this.services, required this.id, required this.friend});

  final AppServices services;
  final String id;
  final bool friend;

  Future<void> _send(BuildContext context, String what) async {
    final List<String> paths = switch (what) {
      'library' => await pickFromLibrary(context, services, files: true) ?? const [],
      'folder' => [?await WinDialogs.pickFolder(title: tr('send.folder'))],
      _ => await WinDialogs.pickFiles(title: tr('send.files')),
    };
    if (paths.isEmpty || !context.mounted) return;
    await sendPathsTo(context, services, [id], paths);
  }

  @override
  Widget build(BuildContext context) {
    final s = services;
    final pc = isDesktopPlatform(s.settings.trusted[id]?.platform ?? 'windows');
    final online = s.isOnline(id), away = isAway(s, id);
    final job = s.sender.jobs.where((j) => j.peer.id == id && !j.over).firstOrNull;
    final (String text, Color color) = job != null
        ? jobStatus(job)
        : friend
            ? (tr(online ? 'rp.online' : 'rp.offline'), online ? _green : _soft)
            : away
                ? (tr('away.now_away'), _green)
                : (tr(online ? 'away.now_home' : 'rp.offline'), _soft);
    // Here: sent to from "Send and receive".
    final canSend = friend || away;
    return FileDropZone(
      enable: canSend,
      onDrop: (paths) => unawaited(sendPathsTo(context, s, [id], paths)),
      builder: (context, drop) => Container(
        margin: const EdgeInsets.only(top: 8),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        decoration: BoxDecoration(
          color: drop ? const Color(0x1AFFC94A) : const Color(0x0BFFFFFF),
          borderRadius: BorderRadius.circular(14),
          border: Border.all(color: drop ? const Color(0xFFFFC94A) : const Color(0x17FFFFFF)),
        ),
        child: Row(children: [
          Icon(pc ? Icons.computer_rounded : Icons.smartphone_rounded, size: 26, color: online ? _green : _soft),
          const SizedBox(width: 14),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(s.deviceName(id), overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700, color: Colors.white)),
              const SizedBox(height: 2),
              Text(text, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 13, color: color)),
            ]),
          ),
          if (friend) TextButton(onPressed: () => unawaited(removeRemotePc(context, s, id)), child: Text(tr('rp.remove'))),
          if (canSend)
            PopupMenuButton<String>(
              tooltip: tr('dev.send'),
              onSelected: (v) => unawaited(_send(context, v)),
              itemBuilder: (_) => [
                PopupMenuItem(value: 'files', child: Text(tr('send.files_pc'))),
                PopupMenuItem(value: 'library', child: Text(tr('send.files_library'))),
                PopupMenuItem(value: 'folder', child: Text(tr('send.folder'))),
              ],
              child: Container(
                padding: const EdgeInsets.fromLTRB(18, 9, 10, 9),
                decoration: BoxDecoration(borderRadius: BorderRadius.circular(12), color: const Color(0xFF1F7AF0)),
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  Text(tr('dev.send'), style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w700)),
                  const Icon(Icons.arrow_drop_down_rounded, color: Colors.white, size: 20),
                ]),
              ),
            ),
        ]),
      ),
    );
  }
}
