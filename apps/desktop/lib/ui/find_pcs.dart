// apps/desktop/lib/ui/find_pcs.dart
import 'dart:async';

import 'package:flutter/material.dart';

import '../app_services.dart';
import '../l10n/l10n.dart';
import '../services/peers.dart';
import '../services/settings.dart' show PeerPc;
import 'device_badge.dart';
import 'lr_dialog.dart';
import 'net_check.dart';
import 'send_page.dart' show peerErrorText;
import 'theme.dart';

/// "Search for unpaired PCs" (beta.213): searches right in a dialog and
/// lists what it finds there, each with "Pair" — before, the dialog closed
/// and the result sat at the bottom of the page. Nothing found: what to
/// check, search again, the connection check.
Future<void> showFindPcs(BuildContext context, AppServices s) async {
  final r = await showLrDialog<Object>(context: context, builder: (_) => _FindDialog(services: s));
  if (!context.mounted) return;
  if (r is FoundPc) await pairFoundPc(context, s, r);
  if (r == 'net') await showNetCheck(context, s);
}

/// Unpaired PCs found nearby (hidden ones included when [hidden]).
List<FoundPc> unpairedPcs(AppServices s, {bool hidden = true}) => [
      for (final f in s.peers.found)
        if (!s.settings.peers.containsKey(f.id) && (hidden || !s.settings.hiddenPeers.contains(f.id))) f,
    ];

class _FindDialog extends StatefulWidget {
  const _FindDialog({required this.services});

  final AppServices services;

  @override
  State<_FindDialog> createState() => _FindDialogState();
}

class _FindDialogState extends State<_FindDialog> {
  @override
  void initState() {
    super.initState();
    unawaited(widget.services.peers.scan());
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: Listenable.merge([widget.services.peers, widget.services.settings, widget.services.server]),
        builder: (context, _) {
          final s = widget.services;
          final found = unpairedPcs(s);
          final scanning = s.peers.scanning;
          // The paired ones too: "nothing found" looked as if they were
          // not there (beta.219).
          final paired = scanning ? const <PeerPc>[] : s.settings.peers.values.where((p) => !p.afar).toList();
          final someHere = paired.any((p) => s.isOnline(p.id));
          return AlertDialog(
            title: Text(scanning && found.isEmpty
                ? tr('find.searching')
                : found.isEmpty
                    ? tr('find.no_new')
                    : tr('find.title', {'count': found.length})),
            content: ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 380, maxWidth: 460),
              child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                if (scanning && found.isEmpty) const Center(child: Padding(padding: EdgeInsets.all(16), child: CircularProgressIndicator())),
                for (final f in found)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(color: Theme.of(context).dividerColor),
                      ),
                      child: Row(children: [
                        DeviceBadge(icon: f.info?.icon, color: f.info?.color, size: 36),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                            Text(f.name, style: const TextStyle(fontWeight: FontWeight.w600)),
                            Text(f.hosts.first, style: const TextStyle(color: LrColors.muted, fontSize: 12)),
                          ]),
                        ),
                        FilledButton(onPressed: () => Navigator.pop(context, f), child: Text(tr('send.pair'))),
                      ]),
                    ),
                  ),
                for (final p in paired)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: Row(children: [
                      DeviceBadge(icon: p.icon, color: p.color, size: 30),
                      const SizedBox(width: 12),
                      Expanded(child: Text(p.name, maxLines: 1, overflow: TextOverflow.ellipsis)),
                      const SizedBox(width: 8),
                      Text(tr(s.isOnline(p.id) ? 'find.paired_on' : 'find.paired_off'),
                          style: TextStyle(fontSize: 12, color: s.isOnline(p.id) ? LrColors.verified : LrColors.muted)),
                    ]),
                  ),
                if (!scanning && found.isEmpty && !someHere) Text(tr('find.check'), style: const TextStyle(height: 1.6)),
              ]),
            ),
            actions: [
              if (!scanning && found.isEmpty)
                TextButton(
                  onPressed: () => Navigator.pop(context, 'net'),
                  child: Text(tr('net.title')),
                ),
              TextButton(
                onPressed: scanning ? null : () => unawaited(s.peers.scan(insist: true)),
                child: Text(tr('find.again')),
              ),
              TextButton(onPressed: () => Navigator.pop(context), child: Text(tr('common.close'))),
            ],
          );
        },
      );
}

/// Pairs with a PC found nearby: waits for "Allow" over there, the same
/// three symbols on both screens.
Future<void> pairFoundPc(BuildContext context, AppServices s, FoundPc f) async {
  if (s.settings.hiddenPeers.contains(f.id)) {
    await s.settings.update((x) => x.hiddenPeers.remove(f.id));
  }
  if (!context.mounted) return;
  final emoji = ValueNotifier<List<String>?>(null);
  var cancelled = false;
  // Closes this dialog itself when pairing ends (not whatever opened over it).
  final finished = Completer<void>();
  final messenger = ScaffoldMessenger.maybeOf(context);
  final dialog = showLrDialog<void>(
    context: context,
    barrierDismissible: false,
    closeWhen: finished.future,
    builder: (ctx) => AlertDialog(
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 380),
        child: ValueListenableBuilder<List<String>?>(
          valueListenable: emoji,
          builder: (_, e, _) => Column(mainAxisSize: MainAxisSize.min, children: [
            Text(tr('send.pair_wait', {'name': f.name}), textAlign: TextAlign.center, style: Theme.of(ctx).textTheme.titleMedium),
            const SizedBox(height: 18),
            if (e == null)
              const CircularProgressIndicator()
            else
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 14),
                decoration: BoxDecoration(
                  color: LrColors.ink,
                  borderRadius: BorderRadius.circular(14),
                  border: Border.all(color: LrColors.line),
                ),
                child: Text(e.join('  '), style: const TextStyle(fontSize: 40)),
              ),
            const SizedBox(height: 12),
            Text(tr('send.pair_check'), textAlign: TextAlign.center, style: Theme.of(ctx).textTheme.bodySmall),
          ]),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () {
            cancelled = true;
            Navigator.pop(ctx);
          },
          child: Text(tr('common.cancel')),
        ),
      ],
    ),
  );
  try {
    final p = await s.peers.pair(f, onWaiting: (e) => emoji.value = e, cancelled: () => cancelled);
    finished.complete();
    if (cancelled) return;
    if (p != null) messenger?.showSnackBar(SnackBar(content: Text(tr('send.paired_ok', {'name': p.name}))));
  } on PeerError catch (e) {
    if (!finished.isCompleted) finished.complete();
    messenger?.showSnackBar(SnackBar(content: Text(peerErrorText(e.code))));
  } finally {
    if (!finished.isCompleted) finished.complete();
    unawaited(dialog.whenComplete(emoji.dispose));
  }
}

/// Above the transfer list (beta.213): unpaired PCs nearby, with "Pair"
/// (one: pairs; several: the list) and "Ignore" (not shown again).
class UnpairedBanner extends StatelessWidget {
  const UnpairedBanner({super.key, required this.services});

  final AppServices services;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: Listenable.merge([services.peers, services.settings]),
        builder: (context, _) {
          final found = unpairedPcs(services, hidden: false);
          if (found.isEmpty) return const SizedBox.shrink();
          return Container(
            margin: const EdgeInsets.only(bottom: 12),
            padding: const EdgeInsets.fromLTRB(14, 8, 8, 8),
            decoration: BoxDecoration(
              color: LrColors.safelight.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: LrColors.safelight.withValues(alpha: 0.6)),
            ),
            child: Row(children: [
              const Icon(Icons.radar_rounded, color: LrColors.safelight),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  tr('find.banner', {'count': found.length, 'names': found.map((f) => f.name).join('、')}),
                  style: const TextStyle(color: LrColors.safelight, fontWeight: FontWeight.w600),
                ),
              ),
              TextButton(
                onPressed: () => unawaited(services.settings.update((x) {
                  for (final f in found) {
                    x.hiddenPeers.add(f.id);
                  }
                })),
                child: Text(tr('find.ignore'), style: const TextStyle(color: LrColors.muted)),
              ),
              const SizedBox(width: 6),
              FilledButton(
                style: FilledButton.styleFrom(backgroundColor: LrColors.safelight, foregroundColor: const Color(0xFF2B1A00)),
                onPressed: () {
                  if (found.length == 1) {
                    unawaited(pairFoundPc(context, services, found.first));
                  } else {
                    unawaited(showFindPcs(context, services));
                  }
                },
                child: Text(tr('send.pair')),
              ),
            ]),
          );
        },
      );
}
