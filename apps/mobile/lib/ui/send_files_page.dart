// apps/mobile/lib/ui/send_files_page.dart
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../services/background_transfer.dart';
import '../services/discovery.dart';
import '../services/file_sender.dart';
import '../services/mobile_settings.dart';
import 'cleanup_page.dart' show formatSize;
import 'meet_phone.dart';
import 'send_flow.dart' show okOnMobileData;
import 'send_target.dart';
import 'theme.dart';
import 'waiting_box.dart';

/// Where to send [files]: the chooser when phones are nearby (or no PC is
/// set), else the current PC. Null when cancelled.
Future<FileSender?> pickFileTarget(
  BuildContext context,
  MobileSettings settings,
  DesktopDiscovery discovery,
  List<File> files,
) async {
  PairedDesktop? desktop = settings.current;
  NearbyPhone? phone;
  // Only one place it can go: straight there. More than one (two PCs, or a
  // phone nearby): ask every time.
  if (discovery.phones.isNotEmpty || desktop == null || settings.desktops.length > 1) {
    final t = await chooseSendTarget(context, settings, discovery);
    if (t is NearbyPhone) {
      phone = t;
      desktop = null;
    } else if (t is PairedDesktop) {
      desktop = t;
    } else {
      return null;
    }
  }
  if (phone != null) {
    if (!context.mounted || !await meetPhone(context, settings, phone)) return null;
  } else if (context.mounted && !await okOnMobileData(context, settings, desktop!, what: tr('send.n_files', {'n': files.length}), onlyPhotos: false)) {
    return null;
  }
  return FileSender(settings: settings, discovery: discovery, files: files, desktop: desktop, phone: phone);
}

/// Sending ordinary files, with progress and a clear end.
class SendFilesPage extends StatefulWidget {
  const SendFilesPage({super.key, required this.sender});

  final FileSender sender;

  @override
  State<SendFilesPage> createState() => _SendFilesPageState();
}

class _SendFilesPageState extends State<SendFilesPage> {
  FileSender get s => widget.sender;

  @override
  void initState() {
    super.initState();
    unawaited(s.run());
  }

  /// Once more; the phone may be on mobile data by now.
  Future<void> _again() async {
    final pc = s.desktop;
    if (pc != null && !await okOnMobileData(context, s.settings, pc, what: tr('send.n_files', {'n': s.files.length}), onlyPhotos: false)) return;
    await s.run();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: s,
      builder: (context, _) {
        final theme = Theme.of(context);
        final busy = s.state == FileSendState.connecting || s.state == FileSendState.sending;
        final ok = s.state == FileSendState.done;
        final halted = s.state == FileSendState.stopped;
        final n = s.done + s.skipped;
        return PopScope(
          canPop: !busy,
          child: Scaffold(
            appBar: AppBar(title: Text(tr('files.sending_to', {'name': s.targetName})), automaticallyImplyLeading: !busy),
            body: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Row(children: [
                  Icon(
                    busy ? Icons.upload_rounded : (ok ? Icons.check_circle_rounded : halted ? Icons.pause_circle_outline_rounded : Icons.error_outline_rounded),
                    size: 40,
                    color: busy || halted ? LrColors.safelight : (ok ? LrColors.verified : LrColors.danger),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Text(
                      busy
                          ? tr(s.state == FileSendState.connecting ? 'files.connecting' : 'files.sending')
                          : ok
                              ? tr('files.done', {'count': s.done, 'name': s.targetName})
                              : tr(halted ? 'files.stopped' : 'files.failed'),
                      style: theme.textTheme.titleLarge,
                    ),
                  ),
                ]),
                const SizedBox(height: 20),
                LinearProgressIndicator(
                  value: s.totalBytes == 0 || s.sentBytes == 0 && s.state == FileSendState.sending ? null : (s.sentBytes / s.totalBytes).clamp(0.0, 1.0),
                  minHeight: 6,
                ),
                const SizedBox(height: 8),
                Text('${formatSize(s.sentBytes)} / ${formatSize(s.totalBytes)}', style: const TextStyle(color: LrColors.muted)),
                if (s.current != null) Text(s.files.length > 1 ? '${n + 1} / ${s.files.length} · ${s.current!}' : s.current!, overflow: TextOverflow.ellipsis, style: const TextStyle(color: LrColors.muted)),
                if (s.skipped > 0) Text(tr('files.already', {'count': s.skipped}), style: const TextStyle(color: LrColors.muted)),
                if (s.error != null) ...[
                  const SizedBox(height: 16),
                  Text(s.error!, style: TextStyle(color: halted ? null : LrColors.danger)),
                  if (s.reason != null) Text(tr('transfer.their_reason', {'reason': s.reason!})),
                ],
                const SizedBox(height: 12),
                if (busy && s.waitingSince != null)
                  WaitingBox(name: s.targetName, done: n, left: s.files.length - n, onRetry: s.retryNow, onStop: s.cancel)
                else if (busy && (s.backgroundMode == BackgroundMode.service || s.backgroundMode == BackgroundMode.continued))
                  Text(tr('transfer.background_ok'), style: theme.textTheme.bodySmall)
                else if (busy && s.backgroundMode == BackgroundMode.short)
                  Text(tr('transfer.keep_open'), style: theme.textTheme.bodySmall),
                Expanded(child: ListView(children: [
                for (final f in s.files)
                  ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.description_outlined),
                    title: Text(FileSender.nameOf(f), overflow: TextOverflow.ellipsis),
                  ),
                ])),
                if (!busy && !ok) ...[
                  SizedBox(width: double.infinity, height: 52, child: FilledButton(onPressed: () => unawaited(_again()), child: Text(tr('files.again')))),
                  const SizedBox(height: 8),
                ],
                SizedBox(
                  width: double.infinity,
                  height: 52,
                  child: busy
                      ? OutlinedButton(onPressed: s.cancel, child: Text(tr('common.cancel')))
                      : ok
                          ? FilledButton(onPressed: () => Navigator.of(context).pop(ok), child: Text(tr('common.ok')))
                          : OutlinedButton(onPressed: () => Navigator.of(context).pop(ok), child: Text(tr('files.close'))),
                ),
              ]),
            ),
          ),
        );
      },
    );
  }
}
