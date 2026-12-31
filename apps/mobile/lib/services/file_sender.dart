// apps/mobile/lib/services/file_sender.dart
import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:localroll_core/localroll_core.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../l10n/l10n.dart';
import 'background_transfer.dart';
import 'desktop_client.dart';
import 'discovery.dart';
import 'mobile_settings.dart';
import 'net_wait.dart';
import 'outside.dart';
import 'reminders.dart';
import 'send_turns.dart';

enum FileSendState { connecting, sending, done, failed, stopped }

/// Sends ordinary files (a scan, a PDF, anything picked in Files) to a PC
/// or a nearby phone: the same protocol as photos — resumable chunks and a
/// SHA-256 check, and (beta.251) the same waiting for a lost network and
/// the same protection when the app is left. A PC sorts them by kind (documents into "Documents",
/// photos/videos into the library, the rest into "Other files"); a phone
/// asks its owner first, then keeps them in Files / Download.
class FileSender extends ChangeNotifier with NetWait {
  FileSender({
    required this.settings,
    required this.discovery,
    required this.files,
    this.desktop,
    this.phone,
    this.quiet = false,
  }) : assert(desktop != null || phone != null);

  final MobileSettings settings;
  final DesktopDiscovery discovery;
  final List<File> files;
  final PairedDesktop? desktop;
  final NearbyPhone? phone;

  /// One of many small ones that are tried again anyway: no notification of
  /// its own, no waiting.
  final bool quiet;

  String get targetName => phone?.name ?? desktop!.name;

  FileSendState state = FileSendState.connecting;
  int done = 0;
  int skipped = 0;
  int sentBytes = 0;
  int totalBytes = 0;
  String? current;

  /// Why it stopped (readable), and the other side's own words if it
  /// declined with a reason.
  String? error;
  String? reason;
  bool _cancel = false, _expired = false, _gone = false;

  /// How it survives leaving the app.
  BackgroundMode backgroundMode = BackgroundMode.none;

  /// One id for this whole transfer, also when tried again (a new one after
  /// a "no": that is to be asked anew).
  String _transfer = randomTransferId();
  bool _dataOk = false;

  @override
  late DesktopClient client;

  @override
  Future<DesktopClient?> Function()? get reconnect =>
      () => findAgain(settings, discovery, pc: desktop, phone: phone, dataOk: _dataOk, onlyPhotos: false);

  @override
  bool get stopped => _cancel || _expired || _gone;

  @override
  Exception get stoppedError =>
      Exception(tr(_gone ? 'transfer.stopped_network' : _expired ? 'err.background_expired' : 'transfer.stopped_user'));

  @override
  void networkGone() => _gone = true;

  void cancel() {
    _cancel = true;
    retryNow();
    notifyListeners();
  }

  static String nameOf(File f) => nameOfPath(f.path);
  static String nameOfPath(String path) => path.split(Platform.pathSeparator).last.split('/').last;

  /// Sends; again after it failed or was stopped: what is there already is
  /// not sent twice.
  Future<void> run() async {
    state = FileSendState.connecting;
    done = skipped = sentBytes = totalBytes = 0;
    error = reason = current = null;
    waitingSince = null;
    _cancel = _expired = _gone = false;
    notifyListeners();
    if (!quiet) {
      SendTurns.instance.begin();
      try {
        await WakelockPlus.enable();
      } catch (_) {}
      unawaited(Reminders.instance.askOnce());
      backgroundMode = await BackgroundTransfer.start(
        this,
        byHand: true,
        onExpired: () {
          _expired = true;
          retryNow();
        },
        channel: tr('bg.channel'),
        title: tr('bg.title'),
        text: tr('bg.progress', {'done': 1, 'total': files.length, 'name': nameOf(files.first)}),
      );
    }
    DesktopClient? c;
    try {
      _dataOk = await Outside.onCellular();
      final offers = <FileOffer>[];
      for (var i = 0; i < files.length; i++) {
        final f = files[i];
        final st = await f.stat();
        final name = nameOf(f);
        totalBytes += st.size;
        final mtime = st.modified.millisecondsSinceEpoch;
        offers.add(FileOffer(
          id: 'f$i',
          assetId: 'file:${shortKey('${f.path}|${st.size}|$mtime')}',
          name: name,
          kind: MediaKind.fromName(name),
          createdMs: mtime,
          modifiedMs: mtime,
          size: st.size,
          // Family group: like photos, "only me" unless shared.
          private: !settings.shareWithFamily,
          target: LrProtocol.targetFiles,
          relPath: name,
        ));
      }
      notifyListeners();
      final p = phone;
      c = p != null
          ? await connectToPhone(settings, p)
          : await connectToDesktop(settings, desktop!, discovered: discovery.found);
      if (c == null) throw Exception(tr('send.phone_gone', {'name': targetName}));
      client = c;
      if (_cancel) throw stoppedError;
      state = FileSendState.sending;
      notifyListeners();
      Future<SessionResponse> ask() => _keep(() => client.createSession(SessionRequest(
        files: offers,
        owner: p == null ? settings.ownerName : null,
        from: p == null ? null : settings.deviceInfo,
        batch: p == null ? null : offers.length,
        transfer: p == null ? null : _transfer,
      )));
      var session = await ask();
      for (var i = 0; i < files.length; i++) {
        if (stopped) throw stoppedError;
        final offer = offers[i];
        var r = session.results[offer.id];
        if (r == null || r.status == OfferStatus.duplicate) {
          skipped++;
          sentBytes += offer.size ?? 0;
          notifyListeners();
          continue;
        }
        current = offer.name;
        notifyListeners();
        final before = sentBytes;
        for (var again = 0;; again++) {
          sentBytes = before;
          try {
            await _sendOne(session.sessionId, offer, files[i], r!.offset);
            break;
          } on LrHttpException catch (e) {
            // Started anew there while we waited: asked once more, what
            // had arrived stays.
            if (e.body['error'] != 'unknown_session' || again >= 3) rethrow;
            session = await ask();
            r = session.results[offer.id] ?? const OfferResult(status: OfferStatus.ready);
            if (r.status == OfferStatus.duplicate) break;
          }
        }
        sentBytes = before + (offer.size ?? 0);
        done++;
        notifyListeners();
      }
      state = FileSendState.done;
      DiagLog.log('send', 'files to $targetName: $done sent, $skipped already there');
    } catch (e) {
      state = _cancel || _gone ? FileSendState.stopped : FileSendState.failed;
      if (e is LrHttpException) {
        error = e.message;
        if (e.status == 403) _transfer = randomTransferId();
        final r = (e.body['reason'] as String?)?.trim();
        reason = (r == null || r.isEmpty) ? null : r;
      } else {
        final s = e.toString();
        error = s.startsWith('Exception: ') ? s.substring(11) : s;
      }
      DiagLog.log('send', 'files to $targetName failed: $error');
    } finally {
      if (c != null) client.close();
      waitingSince = null;
      if (!_cancel && !quiet) await Reminders.instance.ended(to: targetName, done: done, complete: state == FileSendState.done);
      if (!quiet) {
        SendTurns.instance.end();
        if (await BackgroundTransfer.stop(this, success: state == FileSendState.done)) {
          try {
            await WakelockPlus.disable();
          } catch (_) {}
        }
      }
      current = null;
      notifyListeners();
    }
  }

  /// Small ones that are tried again anyway do not wait here.
  Future<T> _keep<T>(Future<T> Function() f) => quiet ? f() : patiently(f);

  final PieceSize _piece = PieceSize(most: LrProtocol.chunkSize);

  Future<void> _sendOne(String sid, FileOffer offer, File f, int offset) async {
    final size = offer.size ?? await f.length();
    final before = sentBytes;
    var pos = offset;
    sentBytes = before + pos;
    var retries = 0;
    final raf = await f.open();
    try {
      while (pos < size) {
        if (stopped) throw stoppedError;
        final n = min(_piece.size, size - pos);
        await raf.setPosition(pos);
        final chunk = await raf.read(n);
        final clock = Stopwatch()..start();
        try {
          pos = await client.putChunk(sid, offer.id, pos, size, chunk);
          _piece.took(n, clock.elapsed);
          retries = 0;
          online();
        } on LrHttpException catch (e) {
          if (e.status != 409) rethrow;
          // The same answer for ever: not for ever tried.
          if (++retries > 12) rethrow;
          pos = (e.body['offset'] as num?)?.toInt() ?? await _keep(() => client.status(sid, offer.id));
        } catch (_) {
          // Lost: wait for the network, ask where we are, go on.
          if (quiet || ++retries > 12) rethrow;
          await waitForNetwork();
          pos = await patiently(() => client.status(sid, offer.id));
        }
        sentBytes = before + pos;
        notifyListeners();
        _report(offer.name);
      }
    } finally {
      await raf.close();
    }
    final sha = await sha256OfFile(f);
    final res = await _keep(() => client.complete(sid, offer.id, CompleteRequest(size: size, sha256: sha)));
    if (!res.saved) throw Exception(serverErrorText(res.error ?? 'not_saved'));
    sentBytes = before + size;
  }

  void _report(String name) {
    if (quiet) return;
    unawaited(BackgroundTransfer.update(
      this,
      title: tr('bg.title'),
      text: tr('bg.progress', {'done': done + skipped + 1, 'total': files.length, 'name': name}),
      progress: totalBytes == 0 ? -1 : (sentBytes / totalBytes).clamp(0.0, 1.0),
    ));
  }
}
