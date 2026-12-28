// apps/desktop/lib/ui/send_update.dart
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:localroll_core/localroll_core.dart';

import '../app_services.dart';
import '../l10n/l10n.dart';
import '../services/bg_tasks.dart';
import 'lr_dialog.dart';
import 'device_state.dart';
import 'send_paths.dart';

/// Settings → 「把 Keepnear 更新发给别的电脑」: choose paired PCs, the newest
/// installer is fetched (once; kept for next time), then sent. A PC not on
/// now gets it when it is (as any send); there Keepnear offers to install it.
Future<void> sendUpdateToPcs(BuildContext context, AppServices s) async {
  final pcs = s.settings.peers.values.toList()..sort((a, b) => a.name.compareTo(b.name));
  if (pcs.isEmpty) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(tr('update.no_pcs'))));
    return;
  }
  final chosen = <String>{for (final p in pcs) p.id};
  final ok = await showLrDialog<bool>(
    context: context,
    builder: (c) => StatefulBuilder(
      builder: (c, set) => AlertDialog(
        title: Text(tr('update.send_title')),
        content: SizedBox(
          width: 460,
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(tr('update.send_body')),
            const SizedBox(height: 10),
            for (final p in pcs)
              CheckboxListTile(
                value: chosen.contains(p.id),
                onChanged: (v) => set(() => v == true ? chosen.add(p.id) : chosen.remove(p.id)),
                title: Text(p.name),
                subtitle: Text(s.isOnline(p.id) ? deviceAtText(deviceAt(s, p.id)) : tr('update.offline')),
                controlAffinity: ListTileControlAffinity.leading,
                dense: true,
              ),
          ]),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: Text(tr('common.cancel'))),
          FilledButton(onPressed: chosen.isEmpty ? null : () => Navigator.pop(c, true), child: Text(tr('update.send_go'))),
        ],
      ),
    ),
  );
  if (ok != true || chosen.isEmpty || !context.mounted) return;
  final ids = chosen.toList();
  final file = await BgTasks.instance.run<File?>(
    title: tr('update.fetching'),
    ok: (f) => f != null,
    job: (t) => s.updater.prepare(onProgress: t.setProgress),
  );
  if (file == null || !context.mounted) {
    if (context.mounted) ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(tr('update.fetch_failed'))));
    return;
  }
  final n = await sendPathsTo(context, s, ids, [file.path]);
  DiagLog.log('ui', 'update sent to $n PC(s)');
  if (context.mounted && n > 0) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(tr('update.sent', {'count': n}))));
  }
}
