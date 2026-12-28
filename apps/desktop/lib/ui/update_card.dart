// apps/desktop/lib/ui/update_card.dart
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:localroll_core/localroll_core.dart';

import '../app_services.dart';
import '../l10n/l10n.dart';
import '../services/update_restart.dart';
import '../services/updater.dart';
import 'format.dart';
import 'title_bar.dart';

/// Starts the installer [path] into this very folder and closes Keepnear
/// (it closes what still runs from the folder, then opens it again).
Future<bool> installSetup(AppServices s, String path) async {
  final dir = File(Platform.resolvedExecutable).parent.path;
  try {
    await Process.start(path, ['/SILENT', '/SUPPRESSMSGBOXES', '/NORESTART', '/CLOSEAPPLICATIONS', '/DIR=$dir'],
        mode: ProcessStartMode.detached);
    DiagLog.log('ui', 'installer started for $dir; quitting');
    await UpdateRestart.closing(s.settings.dataDir);
    await quitNow(s);
    return true;
  } catch (e) {
    DiagLog.log('ui', 'installer did not start: $e');
    return false;
  }
}

/// Settings → About: a newer Keepnear, taken from another own PC.
class UpdateCard extends StatefulWidget {
  const UpdateCard({super.key, required this.services});

  final AppServices services;

  @override
  State<UpdateCard> createState() => _UpdateCardState();
}

class _UpdateCardState extends State<UpdateCard> {
  Updater get u => widget.services.updater;

  @override
  void initState() {
    super.initState();
    unawaited(u.check(quiet: true));
  }

  Future<void> _install() async {
    final f = u.file;
    if (f == null) return;
    if (await installSetup(widget.services, f.path) || !mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(tr('up.failed'))));
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: u,
        builder: (context, _) {
          final theme = Theme.of(context);
          final v = shortVersion(u.version ?? '');
          final name = u.from?.name ?? 'GitHub';
          final mine = tr('up.mine', {'v': shortVersion(u.mine)});
          Widget check() => OutlinedButton(onPressed: () => unawaited(u.check()), child: Text(tr('up.check')));
          Widget github() => OutlinedButton(onPressed: () => unawaited(u.fetch(github: true)), child: Text(tr('up.github')));
          final (IconData icon, String title, String sub, List<Widget> buttons) = switch (u.step) {
            UpdateStep.idle => (Icons.system_update_alt_rounded, tr('up.title'), mine, [check()]),
            UpdateStep.checking => (Icons.system_update_alt_rounded, tr('up.checking'), mine, const <Widget>[]),
            UpdateStep.latest => (Icons.check_circle_outline_rounded, tr('up.latest'), mine, [check()]),
            UpdateStep.found => (
                Icons.system_update_alt_rounded,
                tr('up.new', {'v': v}),
                '$mine\n${tr('up.from', {'name': name})}${u.size > 0 ? ' · ${formatBytes(u.size)}' : ''}',
                [FilledButton(onPressed: () => unawaited(u.fetch()), child: Text(tr('up.go')))]
              ),
            UpdateStep.nobody => (Icons.desktop_access_disabled_rounded, tr('up.nobody'), tr('up.nobody_sub'), [check(), github()]),
            UpdateStep.unknown => (Icons.help_outline_rounded, tr('up.unknown'), tr('up.unknown_sub'), [check(), github()]),
            UpdateStep.fetching => (
                Icons.download_rounded,
                tr(u.preparing ? 'up.preparing' : 'up.fetching', {'name': name}),
                '${(u.progress * 100).round()}%${u.size > 0 && !u.preparing ? ' · ${formatBytes(u.size)}' : ''}',
                [OutlinedButton(onPressed: u.cancel, child: Text(tr('common.cancel')))]
              ),
            UpdateStep.ready => (
                Icons.check_circle_outline_rounded,
                tr('up.ready', {'v': v}),
                tr('up.ready_sub'),
                [
                  TextButton(onPressed: u.later, child: Text(tr('update.later'))),
                  FilledButton(onPressed: () => unawaited(_install()), child: Text(tr('update.install'))),
                ]
              ),
            UpdateStep.failed => (Icons.error_outline_rounded, tr('up.failed'), tr('up.failed_sub'), [check(), github()]),
          };
          return Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
            child: Row(children: [
              Icon(icon, size: 24, color: theme.colorScheme.primary),
              const SizedBox(width: 16),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(title, style: theme.textTheme.titleSmall),
                  if (u.step == UpdateStep.fetching || u.step == UpdateStep.checking)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      child: LinearProgressIndicator(value: u.step == UpdateStep.fetching && u.progress > 0 ? u.progress : null),
                    ),
                  const SizedBox(height: 2),
                  Text(sub, style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant)),
                ]),
              ),
              const SizedBox(width: 12),
              Wrap(spacing: 8, runSpacing: 8, children: buttons),
            ]),
          );
        },
      );
}
