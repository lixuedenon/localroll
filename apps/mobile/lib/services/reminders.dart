// apps/mobile/lib/services/reminders.dart
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:localroll_core/localroll_core.dart' show DiagLog;

import '../l10n/l10n.dart';
import 'mobile_settings.dart';

/// Notifications (beta.239), made on this phone only — nothing goes through
/// a server:
///  * not backed up for 7 days (comes without Keepnear being open);
///  * a transfer ended or stopped, something arrived — while Keepnear still
///    runs but is not on screen.
class Reminders {
  Reminders._();
  static final Reminders instance = Reminders._();

  static const MethodChannel _ch = MethodChannel('localroll/notify');
  static const int days = 7;

  MobileSettings? settings;

  /// Asks once whether Keepnear may notify (the first time something is
  /// sent, so the question makes sense).
  Future<void> askOnce() async {
    final s = settings;
    if (s == null || s.notifyAsked) return;
    await s.setNotifyAsked();
    try {
      final ok = await _ch.invokeMethod<bool>('ask');
      DiagLog.log('notify', 'asked: ${ok == true ? 'allowed' : 'not (yet) allowed'}');
    } catch (_) {}
  }

  /// May Keepnear notify now? (null: can't tell)
  Future<bool?> allowed() async {
    try {
      return await _ch.invokeMethod<bool>('allowed');
    } catch (_) {
      return null;
    }
  }

  bool get _away {
    final s = WidgetsBinding.instance.lifecycleState;
    return s != null && s != AppLifecycleState.resumed && s != AppLifecycleState.inactive;
  }

  Future<void> _show(String id, String title, String body) async {
    if (!_away) return; // on screen: it is seen there
    try {
      await _ch.invokeMethod<void>('show', {'id': id, 'channel': tr('tell.title'), 'title': title, 'body': body});
    } catch (e) {
      DiagLog.log('notify', 'not shown: $e');
    }
  }

  /// A transfer to [to] ended.
  Future<void> ended({required String to, required int done, required bool complete, bool backup = false}) async {
    if (!(settings?.tellEnded ?? false)) return;
    if (complete && done == 0) return;
    await _show(
      'ended',
      tr(complete ? (backup ? 'tell.backup_done' : 'tell.sent') : 'tell.stopped'),
      tr(complete ? 'tell.sent_body' : 'tell.stopped_body', {'n': done, 'name': to}),
    );
  }

  Future<void> arrived({required String from, int count = 0}) async {
    if (!(settings?.tellArrived ?? false)) return;
    await _show('arrived', count > 0 ? tr('tell.got', {'n': count}) : tr('tell.got_text'), tr('tell.got_from', {'name': from}));
  }

  /// When the next "not backed up for 7 days" is due: 7 days after [from]
  /// at 7 in the evening. One set already for the same backup stays; one
  /// that is over is set anew from [now]. Null: nothing to change.
  static DateTime? next({required DateTime from, required DateTime now, required int setAt, required int setFrom}) {
    DateTime evening(DateTime d) => DateTime(d.year, d.month, d.day + days, 19);
    if (setFrom == from.millisecondsSinceEpoch && setAt > now.millisecondsSinceEpoch) return null;
    final at = evening(from);
    return at.isAfter(now) ? at : evening(now);
  }

  /// Sets (or takes away) the reminder. Called when Home has counted;
  /// [pending]: photos not on the backup PC yet.
  Future<void> plan({required int pending}) async {
    final s = settings;
    final pc = s?.current;
    if (s == null) return;
    if (pc == null || !s.tellBackup) {
      if (s.remindAt.$1 == 0) return;
      await s.setRemindAt(0, 0);
      try {
        await _ch.invokeMethod<void>('unplan');
      } catch (_) {}
      return;
    }
    if (pending == 0) await s.setAllSafe(pc.id);
    final now = DateTime.now();
    final last = s.lastBackup(pc.id)?.time.millisecondsSinceEpoch ?? 0;
    final safe = s.allSafeMs(pc.id);
    final (setAt, setFrom) = s.remindAt;
    // Never backed up: counted from now, then kept.
    var from = last > safe ? last : safe;
    if (from == 0) from = setFrom != 0 ? setFrom : now.millisecondsSinceEpoch;
    final at = next(from: DateTime.fromMillisecondsSinceEpoch(from), now: now, setAt: setAt, setFrom: setFrom);
    final ms = at?.millisecondsSinceEpoch ?? setAt;
    if (at != null) await s.setRemindAt(ms, from);
    try {
      // Told again even if unchanged: the language, or the permission, may
      // be new.
      await _ch.invokeMethod<void>('plan', {
        'at': ms,
        'channel': tr('tell.title'),
        'title': tr('tell.not_backed_up', {'n': days}),
        'body': tr('tell.open'),
      });
    } catch (e) {
      DiagLog.log('notify', 'reminder not set: $e');
    }
  }
}
