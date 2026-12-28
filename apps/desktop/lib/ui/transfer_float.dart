// apps/desktop/lib/ui/transfer_float.dart
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:window_manager/window_manager.dart';

import '../app_services.dart';
import '../l10n/l10n.dart';
import '../services/bg_tasks.dart';
import '../services/peers.dart';
import '../services/receive_hub.dart';
import 'app_nav.dart';
import 'format.dart';
import 'light_look.dart';
import 'slow_note.dart';
import 'transfers_panel.dart';

/// While something is sent or received: a card at the bottom right with how
/// far it is (collapsible to a small bar), on top of whatever page is open;
/// the taskbar button shows the progress too. "Done" for a few seconds, then
/// it goes.
class TransferFloat extends StatefulWidget {
  const TransferFloat({super.key, required this.services});

  final AppServices services;

  @override
  State<TransferFloat> createState() => _TransferFloatState();
}

/// One line of the card: a send job, or what one device is sending here.
class _Row {
  _Row({required this.title, required this.done, required this.total, required this.fraction, this.job, this.speed = 0, this.outgoing = true, this.task, this.checking = false, this.stopped, this.into});

  final String title;
  final int done;
  final int total;
  final double fraction;
  final SendJob? job;
  final double speed;

  /// Incoming, ended before it was all here: why (says so for a moment).
  final StopWhy? stopped;

  /// Incoming: the whole transfer, as its sender counts it.
  final InJob? into;

  /// Incoming: everything is here, being read once more to be sure.
  final bool checking;
  final bool outgoing;

  /// A background job (making a recording, a PDF…) instead of a transfer.
  final BgTask? task;
}

class _TransferFloatState extends State<TransferFloat> {
  bool _small = false;
  bool _wasActive = false;
  bool _cutShort = false;
  DateTime? _doneAt;
  Timer? _hide;
  double _lastBar = -2;

  AppServices get s => widget.services;

  @override
  void dispose() {
    _hide?.cancel();
    unawaited(_taskbar(-1));
    super.dispose();
  }

  Future<void> _taskbar(double v) async {
    // Only when it changes by a percent or more (the taskbar is a system call).
    if ((v - _lastBar).abs() < 0.01) return;
    _lastBar = v;
    try {
      await windowManager.setProgressBar(v);
    } catch (_) {}
  }

  List<_Row> _rows() {
    final rows = <_Row>[
      for (final j in s.sender.jobs)
        if (j.active || j.state == SendJobState.waiting || (j.state == SendJobState.held && j.brokenNow))
          _Row(
            title: tr('float.to', {'name': j.peer.name, 'what': j.title}),
            done: j.processed,
            total: j.files.length,
            fraction: j.fraction.toDouble(),
            job: j,
            speed: j.speed,
          ),
    ];
    // Incoming: one line per device.
    final byDevice = <String, List<TransferProgress>>{};
    // A whole transfer from a PC: one line each, both PCs show the same.
    final jobs = s.hub.jobs;
    for (final t in s.hub.transfers) {
      if (t.going && !jobs.contains(t.job)) (byDevice[t.deviceName] ??= []).add(t);
    }
    // Stopped a moment ago (one line per device, unless more is coming).
    final stopped = <String, List<TransferProgress>>{};
    for (final t in s.hub.transfers) {
      if (s.hub.shown(t) && !byDevice.containsKey(t.deviceName) && !jobs.any((j) => j.deviceName == t.deviceName)) (stopped[t.deviceName] ??= []).add(t);
    }
    // Jobs put aside (making a recording, a PDF…), done ones too until closed.
    for (final t in BgTasks.instance.listed) {
      rows.add(_Row(title: t.title, done: 0, total: 0, fraction: t.over ? 1 : (t.progress > 0 ? t.progress : 0), task: t));
    }
    for (final i in jobs) {
      rows.add(_Row(
        title: tr('in.job', {'name': i.deviceName, 'what': i.title}),
        done: i.done,
        total: i.files,
        fraction: i.fraction,
        speed: i.speed,
        outgoing: false,
        into: i,
        checking: i.coming.isNotEmpty && i.coming.every((t) => t.state == TransferState.verifying),
      ));
    }
    byDevice.forEach((name, list) {
      final total = list.fold<int>(0, (a, t) => a + t.total);
      final got = list.fold<int>(0, (a, t) => a + t.received);
      rows.add(_Row(
        title: tr('float.from', {'name': name, 'count': list.length}),
        done: got,
        total: total,
        fraction: total > 0 ? (got / total).clamp(0.0, 1.0) : 0,
        outgoing: false,
        checking: list.every((t) => t.state == TransferState.verifying),
      ));
    });
    stopped.forEach((name, list) {
      final why = list.first.why ?? StopWhy.broken;
      final same = list.where((t) => t.why == why).toList();
      // Of a whole transfer: how much of all.
      final whole = same.first.job;
      final total = whole != null && whole.bytes > 0 ? whole.bytes : same.fold<int>(0, (a, t) => a + t.total);
      final got = whole != null && whole.bytes > 0 ? whole.sent : same.fold<int>(0, (a, t) => a + t.received);
      rows.add(_Row(
        title: tr(switch (why) { StopWhy.cancelled => 'in.cancelled', StopWhy.paused => 'in.paused', StopWhy.broken => 'in.broken' }, {'name': name}),
        done: got,
        total: total,
        fraction: total > 0 ? (got / total).clamp(0.0, 1.0) : 0,
        outgoing: false,
        stopped: why,
      ));
    });
    return rows;
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: Listenable.merge([s.hub, s.sender, BgTasks.instance, AppNav.instance.fullscreen]),
        builder: (context, _) {
          final rows = _rows();
          final active = rows.isNotEmpty;
          if (active) _cutShort = rows.every((r) => r.stopped != null);
          if (!active && _wasActive && _cutShort) {
            // Nothing was finished: no "all done".
            _wasActive = false;
            unawaited(_taskbar(-1));
          }
          if (active) {
            _wasActive = true;
            _doneAt = null;
            _hide?.cancel();
            final all = rows.fold<double>(0, (a, r) => a + r.fraction) / rows.length;
            unawaited(_taskbar(all));
          } else if (_wasActive) {
            // Just finished: "Done" for 5 seconds.
            _wasActive = false;
            _doneAt = DateTime.now();
            unawaited(_taskbar(-1));
            _hide = Timer(const Duration(seconds: 5), () {
              if (mounted) setState(() => _doneAt = null);
            });
          }
          if (AppNav.instance.fullscreen.value || (!active && _doneAt == null)) return const SizedBox.shrink();
          return Positioned(
            right: 18,
            bottom: 18,
            child: Material(
              type: MaterialType.transparency,
              child: Theme(
                data: LightLook.theme(Theme.of(context)),
                child: !active ? _done() : (_small ? _pill(rows) : _card(rows)),
              ),
            ),
          );
        },
      );

  Widget _done() => _box(
        width: 260,
        child: Row(children: [
          const Icon(Icons.check_circle_rounded, color: Color(0xFF16A34A)),
          const SizedBox(width: 10),
          Expanded(child: Text(tr('float.done'), style: const TextStyle(fontWeight: FontWeight.w700, color: LightLook.text))),
        ]),
      );

  Widget _pill(List<_Row> rows) {
    final all = rows.fold<double>(0, (a, r) => a + r.fraction) / rows.length;
    return GestureDetector(
      onTap: () => setState(() => _small = false),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
          decoration: BoxDecoration(
            color: const Color(0xFF1C2433),
            borderRadius: BorderRadius.circular(22),
            boxShadow: const [BoxShadow(color: Color(0x401F3B70), blurRadius: 18, offset: Offset(0, 6))],
          ),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            const Icon(Icons.swap_vert_rounded, color: Colors.white, size: 18),
            const SizedBox(width: 8),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 220),
              child: Text(rows.length == 1 ? rows.first.title : tr('float.n_going', {'count': rows.length}),
                  maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Colors.white, fontSize: 13)),
            ),
            const SizedBox(width: 10),
            SizedBox(
              width: 64,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: LinearProgressIndicator(value: all, minHeight: 6, backgroundColor: const Color(0xFF3A475D), color: const Color(0xFF4F9BFF)),
              ),
            ),
            const SizedBox(width: 8),
            Text('${(all * 100).round()}%', style: const TextStyle(color: Colors.white, fontSize: 13)),
          ]),
        ),
      ),
    );
  }

  Widget _card(List<_Row> rows) => _box(
        width: 380,
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Row(children: [
            const Icon(Icons.swap_vert_rounded, color: LightLook.blue, size: 20),
            const SizedBox(width: 6),
            Text(tr('float.title', {'count': rows.length}), style: const TextStyle(fontWeight: FontWeight.w700, color: LightLook.text)),
            const Spacer(),
            TextButton(onPressed: () => setState(() => _small = true), child: Text(tr('float.collapse'))),
            TextButton(
              onPressed: () {
                final ctx = AppNav.instance.navigatorKey.currentContext;
                if (ctx != null) unawaited(showTransfers(ctx, s));
              },
              child: Text(tr('float.all')),
            ),
          ]),
          for (final r in rows.take(4)) _line(r),
          if (rows.length > 4)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(tr('float.more', {'count': rows.length - 4}), style: const TextStyle(color: LightLook.muted, fontSize: 12)),
            ),
        ]),
      );

  Widget _taskLine(BgTask t) {
    final status = switch (t.state) {
      BgState.queued => tr('task.queued'),
      BgState.running => t.still ? (t.note ?? '') : (t.progress > 0 ? '${(t.progress * 100).round()}%' : tr('task.working')),
      BgState.done => tr('task.done'),
      BgState.failed => tr('task.failed'),
      BgState.cancelled => tr('task.cancelled'),
    };
    final color = t.state == BgState.done ? const Color(0xFF16A34A) : (t.state == BgState.failed ? const Color(0xFFDC2626) : LightLook.muted);
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          Icon(t.over ? (t.state == BgState.done ? Icons.check_circle_rounded : Icons.error_outline_rounded) : Icons.auto_awesome_motion_rounded,
              size: 15, color: color),
          const SizedBox(width: 6),
          Expanded(child: Text(t.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13, color: LightLook.text))),
          if (t.state == BgState.done && t.open != null)
            InkWell(
              onTap: () {
                BgTasks.instance.dismiss(t);
                t.open!();
              },
              child: Padding(padding: const EdgeInsets.all(3), child: Text(tr('task.show'), style: const TextStyle(fontSize: 12, color: LightLook.blue))),
            ),
          if (!t.over && (t.onCancel != null || t.state == BgState.queued))
            InkWell(
              onTap: t.cancel,
              child: Padding(padding: const EdgeInsets.all(3), child: Text(tr('common.cancel'), style: const TextStyle(fontSize: 12, color: LightLook.muted))),
            ),
          if (t.over)
            InkWell(
              onTap: () => BgTasks.instance.dismiss(t),
              child: const Padding(padding: EdgeInsets.all(3), child: Icon(Icons.close_rounded, size: 15, color: LightLook.muted)),
            ),
        ]),
        if (!t.over && !t.still) ...[
          const SizedBox(height: 6),
          ClipRRect(
            borderRadius: BorderRadius.circular(5),
            child: LinearProgressIndicator(
              value: t.state == BgState.queued || t.progress <= 0 ? null : t.progress,
              minHeight: 7,
              backgroundColor: const Color(0xFFE8EEF8),
              color: LightLook.blue,
            ),
          ),
        ],
        const SizedBox(height: 4),
        Text(status, style: TextStyle(fontSize: 11.5, color: color)),
      ]),
    );
  }

  Widget _line(_Row r) {
    final t = r.task;
    if (t != null) return _taskLine(t);
    final cut = r.stopped;
    if (cut != null) return _stoppedLine(r, cut);
    final j = r.job;
    // The line broke: stays here and says that it goes on by itself.
    final broken = j != null && j.brokenAt != null;
    final pct = {'pct': ((j?.fraction ?? 0) * 100).floor()};
    final left = broken
        ? tr('xfer.broken', pct)
        : j != null && j.justResumed && j.state == SendJobState.sending
            ? tr('xfer.resumed', {'pct': (j.resumedFrom * 100).floor()})
            : r.into != null
        ? '${r.done} / ${r.total} · ${formatBytes(r.into!.sent)} / ${formatBytes(r.into!.bytes)} · ${(r.fraction * 100).floor()}%'
        : r.outgoing
        ? '${r.done} / ${r.total} · ${formatBytes(j?.sentBytes ?? 0)} / ${formatBytes(j?.totalBytes ?? 0)}'
        : '${formatBytes(r.done)} / ${formatBytes(r.total)}';
    final slow = j != null && j.slow;
    String right = '';
    if (broken) {
      // Nothing: no speed, no time left.
    } else if (j != null ? j.checking : r.checking) {
      right = tr('xfer.checking');
    } else if (j != null && r.speed > 0) {
      final rest = (j.totalBytes - j.sentBytes) / r.speed;
      right = '${formatBytes(r.speed.round())}/s · ${tr('float.left', {'time': _time(rest)})}';
    } else if (r.into != null && r.speed > 0) {
      right = '${formatBytes(r.speed.round())}/s · ${tr('float.left', {'time': _time((r.into!.bytes - r.into!.sent) / r.speed)})}';
    } else if (j != null && j.state == SendJobState.waiting) {
      right = tr('float.waiting');
    }
    return Padding(
      padding: const EdgeInsets.only(top: 8),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          Icon(r.outgoing ? Icons.north_east_rounded : Icons.south_west_rounded, size: 15, color: LightLook.muted),
          const SizedBox(width: 6),
          Expanded(child: Text(r.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13, color: LightLook.text))),
          if (j != null) ...[
            if (!broken) InkWell(
              onTap: () => s.sender.pause(j),
              child: Padding(padding: const EdgeInsets.all(3), child: Text(tr('float.pause'), style: const TextStyle(fontSize: 12, color: LightLook.blue))),
            ),
            InkWell(
              onTap: () => s.sender.cancel(j),
              child: Padding(padding: const EdgeInsets.all(3), child: Text(tr('common.cancel'), style: const TextStyle(fontSize: 12, color: LightLook.muted))),
            ),
          ],
        ]),
        const SizedBox(height: 6),
        ClipRRect(
          borderRadius: BorderRadius.circular(5),
          child: LinearProgressIndicator(value: j != null && j.state == SendJobState.sending && j.fraction == 0 && !broken ? null : r.fraction, minHeight: 7, backgroundColor: const Color(0xFFE8EEF8), color: broken || slow ? LightLook.amberText : LightLook.blue),
        ),
        const SizedBox(height: 4),
        Row(children: [
          Expanded(child: Text(left, style: TextStyle(fontSize: 11.5, color: broken ? LightLook.amberText : LightLook.muted))),
          Text(right, style: const TextStyle(fontSize: 11.5, color: LightLook.muted)),
        ]),
        if (r.into != null && nowComing(r.into!) != null)
          Text(nowComing(r.into!)!, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 11.5, color: LightLook.muted)),
        if (j != null && !broken && (j.slowWhere != null || (slow && j.looking)))
          SlowNote(services: s, job: j)
        else if (slow) Text(tr('xfer.slow'), style: const TextStyle(fontSize: 11.5, color: LightLook.amberText)),
      ]),
    );
  }

  Widget _stoppedLine(_Row r, StopWhy why) => Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Row(children: [
            Icon(why == StopWhy.broken ? Icons.link_off_rounded : Icons.cancel_outlined,
                size: 16, color: why == StopWhy.broken ? LightLook.amberText : LightLook.muted),
            const SizedBox(width: 6),
            Expanded(child: Text(r.title, maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13, color: LightLook.text))),
          ]),
          if (why != StopWhy.cancelled) ...[
            const SizedBox(height: 6),
            ClipRRect(
              borderRadius: BorderRadius.circular(5),
              child: LinearProgressIndicator(value: r.fraction, minHeight: 7, backgroundColor: const Color(0xFFE8EEF8), color: const Color(0xFFA9B4C6)),
            ),
          ],
          const SizedBox(height: 4),
          Text(
            why == StopWhy.cancelled
                ? tr('in.cancelled_sub')
                : tr(why == StopWhy.paused ? 'in.paused_sub' : 'in.broken_sub', {'got': formatBytes(r.done), 'total': formatBytes(r.total)}),
            style: const TextStyle(fontSize: 11.5, color: LightLook.muted),
          ),
        ]),
      );

  static String _time(double secs) {
    if (secs.isNaN || secs.isInfinite) return '—';
    final s = secs.round();
    if (s < 60) return tr('float.secs', {'n': s});
    if (s < 3600) return tr('float.mins', {'n': (s / 60).ceil()});
    return tr('float.hours', {'n': (s / 3600).toStringAsFixed(1)});
  }

  Widget _box({required double width, required Widget child}) => Container(
        width: width,
        padding: const EdgeInsets.fromLTRB(16, 10, 12, 14),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: const Color(0xFFE3E8F2)),
          boxShadow: const [BoxShadow(color: Color(0x401F3B70), blurRadius: 30, offset: Offset(0, 10))],
        ),
        child: child,
      );
}
