// apps/mobile/lib/ui/transfer_page.dart
import 'package:flutter/material.dart';
import 'package:photo_manager/photo_manager.dart';

import '../l10n/l10n.dart';
import '../services/background_transfer.dart';
import '../services/desktop_client.dart';
import '../services/discovery.dart';
import '../services/mobile_settings.dart';
import '../services/outside.dart';
import '../services/uploader.dart';
import 'cleanup_page.dart';
import 'home_look.dart';
import 'theme.dart';

/// Connects to the PC, sends the selected assets and shows per-file progress.
/// Pops with `true` when everything finished so the selection can be cleared.
class TransferPage extends StatefulWidget {
  const TransferPage({
    super.key,
    required this.settings,
    required this.discovery,
    required this.desktop,
    required this.assets,
    this.limits = UploadLimits.none,
    this.phone,
    this.step,
    this.edited = const {},
  });

  /// Edited since the PC got them (cleanup page): sent beside the old ones.
  final Set<String> edited;

  /// "2 / 3" when sending to several, one after the other (beta.200).
  final String? step;

  /// Sending to a nearby phone instead of a PC ([desktop] then just names it).
  final NearbyPhone? phone;

  final MobileSettings settings;
  final DesktopDiscovery discovery;
  final PairedDesktop desktop;
  final List<AssetEntity> assets;
  final UploadLimits limits;

  @override
  State<TransferPage> createState() => _TransferPageState();
}

class _TransferPageState extends State<TransferPage> {
  DesktopClient? _client;
  Uploader? _uploader;
  String? _error;

  @override
  void initState() {
    super.initState();
    _start(widget.assets);
  }

  Future<void> _start(List<AssetEntity> assets) async {
    setState(() => _error = null);
    try {
      final phone = widget.phone;
      if (phone != null) {
        _client ??= await connectToPhone(widget.settings, phone);
        if (_client == null) throw Exception(tr('send.phone_gone', {'name': phone.name}));
      } else {
        _client ??= await connectToDesktop(
          widget.settings,
          widget.desktop,
          discovered: widget.discovery.found,
        );
      }
      final up = Uploader(
        client: _client!,
        settings: widget.settings,
        desktop: widget.desktop,
        assets: assets,
        limits: widget.limits,
        toPhone: phone != null,
        edited: widget.edited,
        reconnect: _again,
      );
      setState(() => _uploader = up);
      await up.run();
    } catch (e) {
      if (mounted) setState(() => _error = e.toString().replaceFirst('Exception: ', ''));
    }
  }

  /// The other side is looked for anew while the transfer waits for it. Not
  /// over mobile data unless it was going over it already.
  Future<DesktopClient?> _again() async {
    final was = _client;
    if (was == null || !mounted) return null;
    final phone = widget.phone;
    final DesktopClient? c;
    if (phone != null) {
      c = await connectToPhone(widget.settings, phone);
    } else {
      if (!was.outside && await Outside.onCellular()) return null;
      c = await connectToDesktop(widget.settings, widget.desktop, discovered: widget.discovery.found);
    }
    if (!mounted) {
      c?.close();
      return null;
    }
    if (c != null) _client = c;
    return c;
  }

  @override
  void dispose() {
    _uploader?.cancel();
    _client?.close();
    super.dispose();
  }

  bool get _busy {
    final up = _uploader;
    return up != null && up.running && !up.finished;
  }

  /// Stop (or leave) mid-transfer: say what happens, then stop cleanly.
  Future<bool> _confirmStop() async {
    final up = _uploader;
    if (up == null || !_busy) return true;
    final stop = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        icon: const Icon(Icons.pause_circle_outline_rounded, size: 32),
        title: Text(tr('transfer.stop_title')),
        content: Text(tr('transfer.stop_body', {'done': up.doneCount + up.skippedCount, 'pc': widget.desktop.name})),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('transfer.keep_going'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('transfer.stop'))),
        ],
      ),
    );
    if (stop == true) up.cancel();
    return stop == true;
  }

  @override
  Widget build(BuildContext context) {
    final up = _uploader;
    return PopScope(
      canPop: !_busy,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop) return;
        final navigator = Navigator.of(context);
        if (await _confirmStop()) navigator.pop(false);
      },
      child: _scaffold(up),
    );
  }

  Widget _scaffold(Uploader? up) {
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.step == null
            ? tr('transfer.title', {'name': widget.desktop.name})
            : '${tr('transfer.title', {'name': widget.desktop.name})}  ${widget.step}'),
        actions: [
          if (up != null)
            ListenableBuilder(
              listenable: up,
              builder: (context, _) => _busy
                  ? TextButton.icon(
                      style: barButton,
                      onPressed: _confirmStop,
                      icon: const Icon(Icons.stop_circle_outlined),
                      label: Text(tr('transfer.stop')),
                    )
                  : const SizedBox.shrink(),
            ),
        ],
      ),
      body: _error != null
          ? _errorView()
          : up == null
              ? Center(child: Column(mainAxisSize: MainAxisSize.min, children: [
                  const CircularProgressIndicator(),
                  const SizedBox(height: 12),
                  Text(tr('transfer.connecting')),
                ]))
              : ListenableBuilder(listenable: up, builder: (context, _) => _progressView(up)),
    );
  }

  Widget _errorView() => Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.wifi_off, size: 48),
              const SizedBox(height: 12),
              Text(_error!, textAlign: TextAlign.center),
              const SizedBox(height: 16),
              FilledButton(onPressed: () => _start(widget.assets), child: Text(tr('common.retry'))),
            ],
          ),
        ),
      );

  /// The network is gone: it waits at the photo it was at (beta.250).
  Widget _waitingBox(Uploader up) {
    final theme = Theme.of(context);
    final name = widget.phone?.name ?? widget.desktop.name;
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
                tr('transfer.waiting_body', {'done': up.doneCount + up.skippedCount, 'left': up.items.length - up.processedCount}),
                style: theme.textTheme.bodySmall,
              ),
            ]),
          ),
        ]),
        const SizedBox(height: 8),
        Wrap(spacing: 8, runSpacing: 4, children: [
          FilledButton(onPressed: up.retryNow, child: Text(tr('transfer.try_now'))),
          OutlinedButton(onPressed: up.cancel, child: Text(tr('transfer.stop_now'))),
        ]),
      ]),
    );
  }

  Widget _progressView(Uploader up) {
    final theme = Theme.of(context);
    final summary = up.finished
        ? tr('transfer.summary', {'done': up.doneCount, 'skipped': up.skippedCount}) +
            (up.failedCount > 0 ? tr('transfer.summary_failed', {'failed': up.failedCount}) : '')
        : tr('transfer.sending');
    final total = up.items.length;
    final processed = up.processedCount;
    final left = up.timeLeft;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (up.finished)
                // A clear "it's over" — like LocalSend's done screen.
                Row(children: [
                  Icon(
                    up.failedCount == 0 && up.stopReason == StopReason.none
                        ? Icons.check_circle_rounded
                        : up.failedCount > 0
                            ? Icons.error_outline_rounded
                            : Icons.pause_circle_outline_rounded,
                    size: 44,
                    color: up.failedCount == 0 && up.stopReason == StopReason.none
                        ? LrColors.verified
                        : up.failedCount > 0
                            ? LrColors.danger
                            : LrColors.safelight,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(
                        tr(up.failedCount > 0
                            ? 'transfer.title_partly'
                            : up.stopReason != StopReason.none
                                ? 'transfer.title_stopped'
                                : 'transfer.title_all_done'),
                        style: theme.textTheme.titleLarge?.copyWith(fontWeight: FontWeight.w700),
                      ),
                      const SizedBox(height: 2),
                      Text(summary, style: theme.textTheme.bodyMedium),
                    ]),
                  ),
                ])
              else
                Text(summary, style: theme.textTheme.titleSmall),
              if (up.finished && up.stopReason != StopReason.none)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    tr(switch (up.stopReason) {
                      StopReason.size => 'transfer.stopped_size',
                      StopReason.time => 'transfer.stopped_time',
                      StopReason.battery => 'transfer.stopped_battery',
                      StopReason.pcUnavailable => 'transfer.stopped_pc',
                      StopReason.pcFull => 'transfer.stopped_pc_full',
                      StopReason.phoneFull => 'transfer.stopped_phone_full',
                      StopReason.declined => 'transfer.stopped_declined',
                      StopReason.noAnswer => 'transfer.stopped_no_answer',
                      StopReason.noNetwork => 'transfer.stopped_network',
                      _ => 'transfer.stopped_user',
                    }) +
                        (up.stopReason == StopReason.declined && up.declineReason != null
                            ? '\n${tr('transfer.their_reason', {'reason': up.declineReason!})}'
                            : ''),
                    style: theme.textTheme.bodySmall,
                  ),
                ),
              if (total > 1) ...[
                const SizedBox(height: 10),
                LinearProgressIndicator(
                  value: total == 0
                      ? null
                      : (processed + up.items.where((i) => i.state == UploadState.uploading).fold<double>(0, (a, i) => a + (i.fraction ?? 0))) / total,
                  minHeight: 6,
                  borderRadius: BorderRadius.circular(3),
                ),
                const SizedBox(height: 6),
                Text(
                  [
                    tr('transfer.count', {'done': processed, 'total': total}),
                    if (!up.finished && up.speed > 0) '${formatSize(up.speed.round())}/s',
                    if (left != null) tr('transfer.time_left', {'time': _formatDuration(left)}),
                  ].join(' · '),
                  style: theme.textTheme.bodySmall,
                ),
              ],
            ],
          ),
        ),
        if (up.waitingSince != null && !up.finished) _waitingBox(up),
        // Big batches take hours: say how to keep it going.
        if (!up.finished && total >= 200)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Row(children: [
              Icon(Icons.power_rounded, size: 18, color: theme.colorScheme.primary),
              const SizedBox(width: 8),
              Expanded(child: Text(tr('transfer.long_tip'), style: theme.textTheme.bodySmall)),
            ]),
          ),
        if (up.finished && up.noSpaceCount > 0)
          Container(
            margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: theme.colorScheme.errorContainer.withValues(alpha: 0.3),
              borderRadius: BorderRadius.circular(12),
            ),
            child: Row(children: [
              Icon(Icons.sd_storage_rounded, color: theme.colorScheme.error),
              const SizedBox(width: 10),
              Expanded(
                child: Text(tr('transfer.no_space_summary', {'count': up.noSpaceCount}),
                    style: theme.textTheme.bodySmall),
              ),
            ]),
          ),
        if (!up.finished && up.backgroundMode != BackgroundMode.none)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Row(
              children: [
                Icon(
                  up.backgroundMode == BackgroundMode.short ? Icons.info_outline : Icons.lock_clock,
                  size: 18,
                  color: theme.colorScheme.primary,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    tr(up.backgroundMode == BackgroundMode.short ? 'transfer.keep_open' : 'transfer.background_ok'),
                    style: theme.textTheme.bodySmall,
                  ),
                ),
              ],
            ),
          ),
        Expanded(
          child: ListView.builder(
            itemCount: up.items.length,
            itemBuilder: (context, i) => _ItemTile(item: up.items[i]),
          ),
        ),
        if (up.finished)
          SafeArea(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Wrap(
                alignment: WrapAlignment.end,
                spacing: 8,
                runSpacing: 8,
                children: [
                  // Stopped after waiting for the network: the rest.
                  if (up.stopReason == StopReason.noNetwork)
                    OutlinedButton(
                      onPressed: () => _start([
                        for (final i in up.items)
                          if (i.state == UploadState.waiting || i.state == UploadState.failed) i.asset,
                      ]),
                      child: Text(tr('transfer.send_rest', {'n': up.items.length - up.doneCount - up.skippedCount})),
                    )
                  else if (up.failedCount > 0)
                    OutlinedButton(
                      onPressed: () => _start(
                        up.items.where((i) => i.state == UploadState.failed).map((i) => i.asset).toList(),
                      ),
                      child: Text(tr('transfer.retry_failed')),
                    ),
                  // Free up space: only after a backup to a PC, never after
                  // sending to another phone.
                  if (widget.phone == null && up.doneCount + up.skippedCount > 0)
                    OutlinedButton.icon(
                      onPressed: () => Navigator.of(context).pushReplacement(MaterialPageRoute(
                        builder: (_) => CleanupPage(
                          settings: widget.settings,
                          discovery: widget.discovery,
                          desktop: widget.desktop,
                        ),
                      )),
                      icon: const Icon(Icons.cleaning_services_rounded, size: 18),
                      label: Text(tr('home.cleanup')),
                    ),
                  FilledButton(
                    onPressed: () => Navigator.of(context).pop(up.failedCount == 0),
                    child: Text(tr('transfer.done')),
                  ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}

/// "2 h 05 min" / "12 min" / "< 1 min".
String _formatDuration(Duration d) {
  if (d.inMinutes < 1) return tr('transfer.under_minute');
  if (d.inHours < 1) return tr('transfer.minutes', {'m': d.inMinutes});
  return tr('transfer.hours', {'h': d.inHours, 'm': (d.inMinutes % 60).toString().padLeft(2, '0')});
}

class _ItemTile extends StatelessWidget {
  const _ItemTile({required this.item});

  final UploadItem item;

  @override
  Widget build(BuildContext context) {
    final (icon, label) = switch (item.state) {
      UploadState.waiting => (Icons.schedule, tr('state.waiting')),
      UploadState.preparing => (Icons.hourglass_top, tr('state.preparing')),
      // Nothing confirmed yet: "sending", the bar moving by itself.
      UploadState.uploading when item.sent == 0 => (Icons.upload, tr('files.sending')),
      UploadState.uploading => (Icons.upload, '${((item.fraction ?? 0) * 100).toStringAsFixed(0)}%'),
      UploadState.verifying => (Icons.verified_outlined, tr('state.verifying')),
      UploadState.done => (Icons.check_circle, tr('state.saved')),
      UploadState.skipped => (Icons.check_circle_outline, tr('state.skipped')),
      UploadState.failed => (Icons.error_outline, item.error ?? tr('state.failed')),
    };
    return ListTile(
      dense: true,
      leading: Icon(icon, color: item.state == UploadState.failed ? Theme.of(context).colorScheme.error : null),
      title: Text(item.name.isEmpty ? '…' : item.name, overflow: TextOverflow.ellipsis),
      subtitle: item.state == UploadState.uploading
          ? LinearProgressIndicator(value: item.sent == 0 ? null : item.fraction)
          : Text(label, maxLines: 2, overflow: TextOverflow.ellipsis),
      trailing: item.state == UploadState.uploading ? Text(label) : null,
    );
  }
}
