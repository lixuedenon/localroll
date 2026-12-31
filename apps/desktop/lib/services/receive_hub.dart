// apps/desktop/lib/services/receive_hub.dart
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:localroll_core/localroll_core.dart' show RecentSpeed;

enum TransferState {
  receiving,
  verifying,
  saved,
  failed,

  /// Offered again but already here: not saved twice.
  alreadyHad,

  /// Ended before it was all here (see [StopWhy]); not going on now.
  stopped,
}

/// Why a file stopped coming.
enum StopWhy {
  /// The other side was cancelled, or paused, by its person.
  cancelled,
  paused,

  /// Nothing came for a while: switched off, network gone. It goes on by
  /// itself when the other side is back.
  broken,
}

class TransferProgress {
  TransferProgress({
    required this.key,
    required this.deviceName,
    required this.fileName,
    required this.total,
    this.deviceId = '',
  });

  final String key;
  final String deviceName;

  /// Who sent it (names are not unique).
  final String deviceId;
  final String fileName;

  /// Total size, or 0 while unknown.
  int total;
  int received = 0;
  TransferState state = TransferState.receiving;
  String? error;
  StopWhy? why;
  DateTime? stoppedAt;

  /// The transfer it is a part of (PCs since beta.234 say).
  InJob? job;
  DateTime updated = DateTime.now();

  /// Coming in, or being checked, right now.
  bool get going => state == TransferState.receiving || state == TransferState.verifying;

  /// Where the file was saved (for "Show in folder").
  String? savedPath;

  double? get fraction => total > 0 ? (received / total).clamp(0.0, 1.0) : null;
}

/// A whole transfer coming in ("Trip", 30 files), as its sender counts it:
/// both PCs show the same (beta.234; until then this side showed how far the
/// one file was, 82 % here while it was 11 % over there).
class InJob {
  InJob({required this.id, required this.deviceId, required this.deviceName, required this.title, required this.files, required this.bytes});

  final String id;
  final String deviceId;
  final String deviceName;
  final String title;
  final int files;
  final int bytes;

  /// Files done with / bytes there, as last told by the sender.
  int done = 0;
  int sent = 0;
  bool over = false;
  DateTime updated = DateTime.now();
  final RecentSpeed _recent = RecentSpeed();

  /// The files on their way now.
  final Set<TransferProgress> coming = {};

  double get fraction => bytes > 0 ? (sent / bytes).clamp(0.0, 1.0) : (files > 0 ? (done / files).clamp(0.0, 1.0) : 0);
  double get speed => _recent.value ?? 0;
}

/// Live view of incoming transfers for the "接收" page.
class ReceiveHub extends ChangeNotifier {
  ReceiveHub({this.brokenAfter = const Duration(seconds: 15)});

  /// No data for this long: the line is broken (until beta.230 such a file
  /// stayed "in progress" until Keepnear was closed, and held up the notes
  /// that wait for everything to be here).
  final Duration brokenAfter;

  /// All of it is here and only the sender's checksum is waited for: it may
  /// be reading a big file for that.
  static const Duration checkWait = Duration(minutes: 10);

  final Map<String, TransferProgress> _byKey = {};
  Timer? _look;
  bool _hadJobs = false;
  DateTime _lastNotify = DateTime.fromMillisecondsSinceEpoch(0);

  List<TransferProgress> get transfers {
    final list = _byKey.values.toList()..sort((a, b) => b.updated.compareTo(a.updated));
    return list;
  }

  int get savedCount => _byKey.values.where((t) => t.state == TransferState.saved).length;

  final Map<String, InJob> _jobs = {};

  InJob openJob(String id, {required String deviceId, required String deviceName, required String title, required int files, required int bytes}) {
    final old = _jobs[id];
    final j = old != null && old.files == files && old.bytes == bytes
        ? old
        : InJob(id: id, deviceId: deviceId, deviceName: deviceName, title: title, files: files, bytes: bytes);
    j
      ..over = false
      ..updated = DateTime.now();
    if (_jobs.length > 100) _jobs.removeWhere((_, x) => !going(x));
    return _jobs[id] = j;
  }

  /// [done] files and [sent] bytes of it are here, says its sender; [t]
  /// goes on now.
  void jobAt(InJob j, int done, int sent, TransferProgress t) {
    j
      ..done = done
      ..sent = sent
      ..updated = DateTime.now()
      ..coming.add(t)
      .._recent.add(sent);
    t.job = j;
  }

  void endJob(InJob j) {
    j.over = true;
    _notify(force: true);
  }

  /// Is it still coming in? Between two files too.
  bool going(InJob j) {
    j.coming.removeWhere((t) => !t.going);
    if (j.over) return false;
    if (j.coming.isNotEmpty) return true;
    // (The last ones are on their way together.)
    final last = j.done + 4 >= j.files;
    return j.done > 0 && DateTime.now().difference(j.updated) < (last ? const Duration(seconds: 2) : brokenAfter);
  }

  List<InJob> get jobs => [for (final j in _jobs.values) if (going(j)) j];

  TransferProgress track(String key, String deviceName, String fileName, int total, {String deviceId = ''}) {
    final t = _byKey.putIfAbsent(
      key,
      () => TransferProgress(key: key, deviceName: deviceName, fileName: fileName, total: total, deviceId: deviceId),
    );
    if (total > 0) t.total = total;
    t.state = TransferState.receiving;
    t.error = null;
    t.why = null;
    t.updated = DateTime.now();
    _watch();
    _notify(force: true);
    return t;
  }

  /// Is a stopped one still worth a line on the card?
  bool shown(TransferProgress t) {
    final at = t.stoppedAt;
    if (t.state != TransferState.stopped || at == null) return false;
    final since = DateTime.now().difference(at);
    return since < (t.why == StopWhy.broken ? const Duration(seconds: 45) : const Duration(seconds: 6));
  }

  /// The sender's person stopped it.
  void stop(String key, StopWhy why) {
    final t = _byKey[key];
    if (t == null || !(t.state == TransferState.receiving || t.state == TransferState.stopped)) return;
    _stop(t, why);
    _notify(force: true);
  }

  void _stop(TransferProgress t, StopWhy why) {
    t
      ..state = TransferState.stopped
      ..why = why
      ..stoppedAt = DateTime.now();
  }

  /// Looks after the ones coming in, only while there are any.
  void _watch() {
    _look ??= Timer.periodic(const Duration(seconds: 1), (_) {
      final now = DateTime.now();
      var changed = false;
      var any = false;
      for (final t in _byKey.values) {
        if (t.state == TransferState.receiving) {
          final all = t.total > 0 && t.received >= t.total;
          if (now.difference(t.updated) > (all ? checkWait : brokenAfter)) {
            _stop(t, StopWhy.broken);
            changed = true;
          }
          any = true;
        } else if (t.state == TransferState.stopped && t.stoppedAt != null) {
          if (shown(t)) {
            any = true;
          } else {
            t.stoppedAt = null;
            changed = true;
          }
        }
      }
      if (_jobs.values.any(going)) {
        any = true;
        changed = true;
      } else if (_hadJobs) {
        changed = true;
      }
      _hadJobs = _jobs.values.any(going);
      if (!any) {
        _look?.cancel();
        _look = null;
      }
      if (changed) _notify(force: true);
    });
  }

  @override
  void dispose() {
    _look?.cancel();
    _look = null;
    super.dispose();
  }

  /// Offered, but this PC already has it (nothing is transferred).
  void alreadyHad(String key, String deviceName, String fileName, int total, {String deviceId = ''}) {
    final t = _byKey.putIfAbsent(
      key,
      () => TransferProgress(key: key, deviceName: deviceName, fileName: fileName, total: total, deviceId: deviceId),
    );
    t
      ..state = TransferState.alreadyHad
      ..received = t.total
      ..updated = DateTime.now();
    _notify(force: true);
  }

  void progress(TransferProgress t, int received) {
    t.received = received;
    t.updated = DateTime.now();
    // It was only slow.
    if (t.state == TransferState.stopped && t.why == StopWhy.broken) {
      t.state = TransferState.receiving;
      _watch();
    }
    _notify();
  }

  void setState(TransferProgress t, TransferState state, {String? error}) {
    t.state = state;
    t.error = error;
    t.updated = DateTime.now();
    _notify(force: true);
  }

  /// Texts sent from other devices, newest last (shown in a text window).
  final List<ReceivedText> texts = [];

  /// [guest]: shown in the corner, not in the clipboard yet (beta.250).
  void textReceived(String from, String text, {bool guest = false}) {
    texts.add(ReceivedText(from, text, DateTime.now(), guest: guest));
    if (texts.length > 500) texts.removeAt(0);
    _notify(force: true);
  }

  /// Ordinary files from other PCs saved this run (newest last).
  final List<String> savedFiles = [];

  void fileSaved(String path) {
    savedFiles.add(path);
    if (savedFiles.length > 200) savedFiles.removeAt(0);
    _notify(force: true);
  }

  void clearFinished() {
    _byKey.removeWhere((_, t) =>
        t.state == TransferState.saved ||
        t.state == TransferState.failed ||
        t.state == TransferState.alreadyHad ||
        t.state == TransferState.stopped);
    _notify(force: true);
  }

  /// Progress updates arrive per network packet; repaint at most ~10x/s.
  void _notify({bool force = false}) {
    final now = DateTime.now();
    if (force || now.difference(_lastNotify).inMilliseconds > 100) {
      _lastNotify = now;
      notifyListeners();
    }
  }
}

class ReceivedText {
  ReceivedText(this.from, this.text, this.time, {this.guest = false});

  final bool guest;

  final String from;
  final String text;
  final DateTime time;
}
