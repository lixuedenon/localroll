// apps/desktop/lib/ui/send_update.dart
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:localroll_core/localroll_core.dart';

import '../app_services.dart';
import '../l10n/l10n.dart';
import '../services/bg_tasks.dart';
import 'lr_dialog.dart';
import 'device_state.dart';
import 'send_paths.dart';

/// The newest Windows installer (the same address every release).
const String kSetupUrl = 'https://github.com/lixuedenon/localroll/releases/latest/download/Keepnear-Setup.exe';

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
    job: (t) => _fetch(s, t),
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

/// The installer, in the data folder (kept: it waits there for PCs that are
/// off, and the next time it is fetched only if GitHub has another one).
Future<File?> _fetch(AppServices s, BgTask t) async {
  final dir = Directory('${s.settings.dataDir.path}${Platform.pathSeparator}updates')..createSync(recursive: true);
  final out = File('${dir.path}${Platform.pathSeparator}Keepnear-Setup.exe');
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 20);
  try {
    final req = await client.getUrl(Uri.parse(kSetupUrl));
    final res = await req.close();
    if (res.statusCode != 200) {
      DiagLog.log('ui', 'update fetch: HTTP ${res.statusCode}');
      await res.drain<void>();
      return null;
    }
    final total = res.contentLength;
    // The same size as the one kept: it is that one.
    if (total > 0 && out.existsSync() && out.lengthSync() == total) {
      await res.drain<void>();
      DiagLog.log('ui', 'update fetch: kept one is current ($total bytes)');
      return out;
    }
    final part = File('${out.path}.part');
    final sink = part.openWrite();
    var got = 0;
    await for (final chunk in res) {
      sink.add(chunk);
      got += chunk.length;
      if (total > 0) t.setProgress(got / total);
    }
    await sink.close();
    if (total > 0 && got != total) {
      DiagLog.log('ui', 'update fetch: got $got of $total');
      return null;
    }
    if (out.existsSync()) out.deleteSync();
    part.renameSync(out.path);
    DiagLog.log('ui', 'update fetch: $got bytes');
    return out;
  } catch (e) {
    DiagLog.log('ui', 'update fetch failed: $e');
    return null;
  } finally {
    client.close(force: true);
  }
}
