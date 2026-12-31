// apps/mobile/lib/ui/waiting_box.dart
import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../services/pending_sends.dart';
import 'cleanup_page.dart' show formatSize;
import 'theme.dart';

/// The network is gone: it waits at the photo (beta.250) or file it was at.
class WaitingBox extends StatelessWidget {
  const WaitingBox({super.key, required this.name, required this.done, required this.left, required this.onRetry, required this.onStop});

  final String name;
  final int done, left;
  final VoidCallback onRetry, onStop;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: LrColors.safelight.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: LrColors.safelight.withValues(alpha: 0.5)),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Icon(Icons.wifi_off_rounded, color: LrColors.safelight, size: 22),
          const SizedBox(width: 10),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(tr('transfer.waiting_title', {'name': name}), style: theme.textTheme.titleSmall),
              const SizedBox(height: 2),
              Text(
                tr('transfer.waiting_body', {'done': done, 'left': left}),
                style: theme.textTheme.bodySmall,
              ),
            ]),
          ),
        ]),
        const SizedBox(height: 8),
        Wrap(spacing: 8, runSpacing: 4, children: [
          FilledButton(onPressed: onRetry, child: Text(tr('transfer.try_now'))),
          OutlinedButton(onPressed: onStop, child: Text(tr('transfer.stop_now'))),
        ]),
      ]),
    );
  }
}

/// Photos that waited for a PC could go now, over mobile data: go?
class WaitingCard extends StatelessWidget {
  const WaitingCard({super.key, required this.sends});

  final PendingSends sends;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: sends,
        builder: (context, _) => Column(children: [
          for (final a in sends.asks.values)
            Container(
              width: double.infinity,
              margin: const EdgeInsets.fromLTRB(12, 8, 12, 0),
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: LrColors.surface,
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: LrColors.safelight.withValues(alpha: 0.6)),
              ),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(tr('wait.title', {'n': a.count, 'pc': a.pc.name}), style: Theme.of(context).textTheme.titleSmall),
                const SizedBox(height: 4),
                Text(
                  a.bytes == null ? tr('wait.data') : tr('wait.data_size', {'size': formatSize(a.bytes!)}),
                  style: Theme.of(context).textTheme.bodySmall,
                ),
                const SizedBox(height: 8),
                Wrap(spacing: 8, runSpacing: 4, children: [
                  FilledButton(onPressed: () => sends.sendNow(a.pc.id), child: Text(tr('wait.go'))),
                  OutlinedButton(onPressed: () => sends.later(a.pc.id), child: Text(tr('wait.later'))),
                ]),
              ]),
            ),
        ]),
      );
}
