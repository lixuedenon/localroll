// apps/mobile/lib/services/uploader.dart
import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:localroll_core/localroll_core.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../l10n/l10n.dart';
import 'background_transfer.dart';
import 'desktop_client.dart';
import 'mobile_settings.dart';
import 'reminders.dart';
import '../ui/cleanup_page.dart' show formatSize;

enum UploadState { waiting, preparing, uploading, verifying, done, skipped, failed }

/// Why a run ended before everything was sent.
enum StopReason { none, user, size, time, battery, pcUnavailable, pcFull, phoneFull, declined, noAnswer, noNetwork }

/// "Stop after X MB / Y minutes", "pause on low battery".
class UploadLimits {
  const UploadLimits({this.maxBytes, this.maxDuration, this.pauseOnLowBattery = false});

  final int? maxBytes;
  final Duration? maxDuration;
  final bool pauseOnLowBattery;

  static const UploadLimits none = UploadLimits();
}

class UploadItem {
  UploadItem(this.asset);

  final AssetEntity asset;
  String name = '';
  UploadState state = UploadState.waiting;
  int sent = 0;
  int total = 0;
  String? error;

  /// Not sent because the phone had no room for the temporary copy.
  bool noSpace = false;

  double? get fraction => total > 0 ? (sent / total).clamp(0.0, 1.0) : null;
}

/// Sends assets one by one in chunks (up to [LrProtocol.chunkSize]).
///
/// Every chunk is its own HTTP request, the desktop keeps partial files, and
/// the final SHA-256 is checked on the PC — so Wi-Fi drops just resume.
class Uploader extends ChangeNotifier {
  Uploader({
    required this.client,
    required this.settings,
    required this.desktop,
    required List<AssetEntity> assets,
    this.limits = UploadLimits.none,
    this.toPhone = false,
    this.edited = const {},
    this.reconnect,
  }) : items = assets.map(UploadItem.new).toList();

  /// Sending to another phone (not a backup): it asks its owner first, and
  /// nothing is marked as backed up here.
  final bool toPhone;

  /// Known to be edited since the PC got them: sent beside the old version.
  final Set<String> edited;

  final UploadLimits limits;

  /// The network is gone: waiting for it at this very photo, nothing is
  /// skipped (beta.250). Null while all is well.
  DateTime? waitingSince;
  Completer<void>? _wake;

  /// Not longer than this; what is left stays unsent, not "failed".
  static Duration waitAtMost = const Duration(minutes: 30);
  static Duration waitStep = const Duration(seconds: 15);

  /// "Try now".
  void retryNow() {
    final w = _wake;
    if (w != null && !w.isCompleted) w.complete();
  }

  /// Set when the run stopped early (shown on the transfer page).
  StopReason stopReason = StopReason.none;

  /// Declined with a reason: what they wrote (plain text).
  String? declineReason;

  /// Replaced when the other side is found again elsewhere ([reconnect]).
  DesktopClient client;

  /// Looks for the other side anew (it has another address, or the phone
  /// changed networks).
  final Future<DesktopClient?> Function()? reconnect;
  final MobileSettings settings;
  final PairedDesktop desktop;
  final List<UploadItem> items;

  bool running = false;
  bool finished = false;
  bool _cancelled = false;

  /// One id for this whole transfer (the other phone asks once for it).
  final String _transfer = randomTransferId();

  /// iOS took the background time back; the rest can be resumed later.
  bool _expired = false;

  /// How the transfer survives leaving the app (shown on the transfer page).
  BackgroundMode backgroundMode = BackgroundMode.none;
  int _current = 0;

  int get doneCount => items.where((i) => i.state == UploadState.done).length;
  int get skippedCount => items.where((i) => i.state == UploadState.skipped).length;
  int get failedCount => items.where((i) => i.state == UploadState.failed).length;
  int get noSpaceCount => items.where((i) => i.noSpace).length;

  /// Finished one way or another (for the overall progress and time left).
  int get processedCount => doneCount + skippedCount + failedCount;

  DateTime? _startedAt;
  int _bytesSent = 0;

  /// Original sizes (photo + Live Photo video), asked once per run, so the
  /// PC can refuse up front when its drive is too full.
  Map<String, int> _sizeHints = const {};

  /// Bytes per second over this run (0 until something was sent).
  double get speed {
    final t = _startedAt;
    if (t == null) return 0;
    final secs = DateTime.now().difference(t).inMilliseconds / 1000;
    return secs < 1 ? 0 : _bytesSent / secs;
  }

  /// Rough time left, from the average time per item so far.
  Duration? get timeLeft {
    final t = _startedAt;
    final n = processedCount;
    if (t == null || n < 3 || finished || waitingSince != null) return null;
    final per = DateTime.now().difference(t).inMilliseconds / n;
    return Duration(milliseconds: (per * (items.length - n)).round());
  }

  void cancel() {
    if (stopReason == StopReason.none) stopReason = StopReason.user;
    _cancelled = true;
    retryNow();
  }

  /// Checked before each item: reached a limit → stop cleanly (the rest
  /// stays unsent for next time).
  Future<bool> _limitReached() async {
    final max = limits.maxBytes;
    if (max != null && _bytesSent >= max) {
      stopReason = StopReason.size;
      return true;
    }
    final t = _startedAt;
    final d = limits.maxDuration;
    if (t != null && d != null && DateTime.now().difference(t) >= d) {
      stopReason = StopReason.time;
      return true;
    }
    if (limits.pauseOnLowBattery) {
      final b = await BackgroundTransfer.battery();
      if (b.level >= 0 && b.level < 20 && !b.charging) {
        stopReason = StopReason.battery;
        return true;
      }
    }
    return false;
  }

  Future<void> run() async {
    if (running) return;
    running = true;
    _startedAt = DateTime.now();
    notifyListeners();
    try {
      await WakelockPlus.enable();
    } catch (_) {}
    unawaited(Reminders.instance.askOnce());
    BackgroundTransfer.onExpired = () {
      _expired = true;
      _cancelled = true;
      retryNow();
    };
    backgroundMode = await BackgroundTransfer.start(
      channel: tr('bg.channel'),
      title: tr('bg.title'),
      text: tr('bg.progress', {'done': 1, 'total': items.length, 'name': ''}),
    );
    notifyListeners();
    try {
      _sizeHints = await BackgroundTransfer.originalSizes([for (final i in items) i.asset.id]);
    } catch (_) {}
    try {
      for (var i = 0; i < items.length && !_cancelled; i++) {
        if (await _limitReached()) break;
        _current = i;
        await _sendOne(items[i], i);
      }
    } finally {
      // Before the background time is given back (iPhone sleeps at once).
      if (stopReason != StopReason.user) {
        await Reminders.instance.ended(
          to: desktop.name,
          done: doneCount,
          complete: processedCount == items.length && failedCount == 0,
          backup: !toPhone && desktop.id == settings.current?.id,
        );
      }
      await BackgroundTransfer.stop(success: failedCount == 0 && !_cancelled);
      BackgroundTransfer.onExpired = null;
      try {
        await WakelockPlus.disable();
      } catch (_) {}
      try {
        // photo_manager copies originals into a cache on iOS; free that space.
        await PhotoManager.clearFileCache();
      } catch (_) {}
      try {
        if (!toPhone) await settings.recordBackup(desktop.id, doneCount);
      } catch (_) {}
      running = false;
      finished = true;
      final errors = {for (final i in items) if (i.state == UploadState.failed && i.error != null) i.error!};
      DiagLog.log('send', 'to ${desktop.name}${toPhone ? ' (phone)' : ''}: ${items.length} items, $doneCount sent, '
          '$skippedCount skipped, $failedCount failed, stop: ${stopReason.name}'
          '${errors.isEmpty ? '' : ' — ${errors.take(3).join(' / ')}'}');
      notifyListeners();
    }
  }

  Future<void> _sendOne(UploadItem it, int index) async {
    final a = it.asset;
    try {
      it.state = UploadState.preparing;
      notifyListeners();
      final title = await a.titleAsync;
      it.name = title.isNotEmpty ? title : 'asset_${a.id.hashCode}';
      _reportBackground(it);

      // Edited since it was sent: the PC has another version of it.
      final before = toPhone ? null : settings.markOf(desktop.id, a.id);
      final fresh = !toPhone && (edited.contains(a.id) || (before != null && before.modified != modifiedSeconds(a)));

      final sentPhoto = await _sendFile(
        it,
        FileOffer(
          id: '$index',
          assetId: a.id,
          name: it.name,
          kind: a.type == AssetType.video ? MediaKind.video : MediaKind.image,
          createdMs: a.createDateTime.millisecondsSinceEpoch,
          modifiedMs: a.modifiedDateTime.millisecondsSinceEpoch,
          // Photo and its Live Photo video together: the room both need.
          sizeHint: _sizeHints[a.id],
          private: !settings.shareWithFamily,
          fresh: fresh,
        ),
        // Original bytes, no transcoding. Downloads from iCloud if needed.
        () => a.originFile,
      );

      // Live Photo: the moving part is a separate MOV. Without it the PC
      // would hold only a still, and cleanup would delete the motion for good.
      String? sentLive;
      if (a.isLivePhoto) {
        final movName = await a.titleAsyncWithSubtype;
        sentLive = await _sendFile(
          it,
          FileOffer(
            id: '$index-live',
            assetId: liveCompanionId(a.id),
            name: movName.isNotEmpty && movName != it.name ? movName : _movName(it.name),
            kind: MediaKind.video,
            createdMs: a.createDateTime.millisecondsSinceEpoch,
            modifiedMs: a.modifiedDateTime.millisecondsSinceEpoch,
            private: !settings.shareWithFamily,
            fresh: fresh,
          ),
          () => a.originFileWithSubtype,
        );
      }
      if (!toPhone) {
        // Only what really went over now is known to be like this there.
        final whole = sentPhoto != null && (!a.isLivePhoto || sentLive != null);
        await settings.markSent(desktop.id, a.id,
            mark: whole
                ? SentMark(modifiedSeconds(a), SentMark.short(sentPhoto), sentLive == null ? '' : SentMark.short(sentLive))
                : null);
      }
      if (sentPhoto == null && it.state != UploadState.done) it.state = UploadState.skipped;
    } on _NoSpace catch (e) {
      it
        ..state = UploadState.failed
        ..noSpace = true
        ..error = e.bytes > 0 ? tr('err.phone_space_size', {'size': formatSize(e.bytes)}) : tr('err.phone_space');
    } catch (e) {
      if (_cancelled && (!_expired || stopReason == StopReason.noNetwork) && e is! LrHttpException) {
        // Stopped by the user: not a failure, it simply waits for next time
        // (the part already on the PC is kept and resumed).
        it
          ..state = UploadState.waiting
          ..error = null;
        notifyListeners();
        return;
      }
      it.state = UploadState.failed;
      it.error = e is LrHttpException ? e.message : e.toString().replaceFirst('Exception: ', '');
      // The PC can't store anything right now (library drive unplugged):
      // stop instead of failing every remaining item; they stay unsent.
      if (e is LrHttpException && e.body['error'] == 'library_offline') {
        stopReason = StopReason.pcUnavailable;
        _cancelled = true;
      }
      // Not enough space on the PC: stop before anything is half-sent.
      if (e is LrHttpException && e.body['error'] == 'disk_full') {
        stopReason = StopReason.pcFull;
        _cancelled = true;
      }
      // The other phone has no room: stop there too.
      if (e is LrHttpException && e.body['error'] == 'phone_full') {
        stopReason = StopReason.phoneFull;
        _cancelled = true;
      }
      // Someone on the PC clicked "Decline": stop, the rest stay unsent.
      if (e is LrHttpException && e.body['error'] == 'declined') {
        stopReason = StopReason.declined;
        final r = (e.body['reason'] as String?)?.trim();
        declineReason = (r == null || r.isEmpty) ? null : r;
        _cancelled = true;
      }
      // Nobody answered "Accept / Decline" there in time.
      if (e is LrHttpException && e.body['error'] == 'no_answer') {
        stopReason = StopReason.noAnswer;
        _cancelled = true;
      }
    }
    notifyListeners();
  }

  static String _movName(String photoName) {
    final dot = photoName.lastIndexOf('.');
    return '${dot > 0 ? photoName.substring(0, dot) : photoName}.MOV';
  }

  /// Offers one file and uploads it unless the PC already has it.
  /// Its SHA-256, or null when it was there already (nothing sent).
  Future<String?> _sendFile(UploadItem it, FileOffer offer, Future<File?> Function() open) async {
    // Ask first: if the PC already has it we skip without reading the file.
    Future<SessionResponse> ask() => _patiently(() => client.createSession(toPhone
        ? SessionRequest(files: [offer], from: settings.deviceInfo, batch: items.length, transfer: _transfer)
        : SessionRequest(files: [offer], owner: settings.ownerName)));
    var session = await ask();
    var result = session.results[offer.id] ?? const OfferResult(status: OfferStatus.ready);
    if (result.status == OfferStatus.duplicate) return null;

    // iOS first exports the original to a temporary copy, which needs free
    // space. On a nearly full phone check before trying, so one big video
    // is skipped (and named at the end) instead of failing the whole batch.
    if (Platform.isIOS) {
      final live = isLiveCompanion(offer.assetId);
      final need = await BackgroundTransfer.originalSize(livePhotoIdOf(offer.assetId), live: live);
      final free = await BackgroundTransfer.freeSpace();
      if (need > 0 && free >= 0 && free < need + _spareBytes) throw _NoSpace(need);
    }

    File? file;
    try {
      file = await open();
    } catch (e) {
      if (await _phoneIsFull()) throw const _NoSpace(-1);
      rethrow;
    }
    if (file == null) {
      if (await _phoneIsFull()) throw const _NoSpace(-1);
      throw Exception(tr('err.no_original'));
    }
    try {
      it.total = await file.length();
      for (var again = 0;; again++) {
        try {
          return await _upload(session.sessionId, offer, file, result.offset, it);
        } on LrHttpException catch (e) {
          // It was started anew while we waited: it does not know this
          // transfer any more, but what had arrived.
          if (e.body['error'] != 'unknown_session' || again >= 3) rethrow;
          session = await ask();
          result = session.results[offer.id] ?? const OfferResult(status: OfferStatus.ready);
          if (result.status == OfferStatus.duplicate) return null;
        }
      }
    } finally {
      // Free the temporary copy right away: a 5 000-photo backup must never
      // need 5 000 copies' worth of space at once.
      await discardTemporaryCopy(file);
    }
  }

  static int modifiedSeconds(AssetEntity a) => a.modifiedDateTime.millisecondsSinceEpoch ~/ 1000;

  /// [f] until the network is there again: not one photo is given up
  /// because of it. After half an hour the whole run stops, and what is
  /// left stays unsent.
  Future<T> _patiently<T>(Future<T> Function() f) async {
    while (true) {
      try {
        final r = await f();
        _online();
        return r;
      } on LrHttpException {
        _online();
        rethrow;
      } catch (_) {
        await _waitForNetwork();
      }
    }
  }

  void _online() {
    if (waitingSince == null) return;
    waitingSince = null;
    notifyListeners();
  }

  Future<void> _waitForNetwork() async {
    if (_cancelled) throw Exception(tr(_expired ? 'err.background_expired' : 'err.cancelled'));
    final since = waitingSince ??= DateTime.now();
    notifyListeners();
    if (DateTime.now().difference(since) >= waitAtMost) {
      stopReason = StopReason.noNetwork;
      _cancelled = true;
      throw Exception(tr('err.cancelled'));
    }
    final w = _wake = Completer<void>();
    // Quickly at first: mostly the Wi-Fi is back in a moment.
    final waited = DateTime.now().difference(since);
    final step = waited < waitStep * 2 ? waitStep ~/ 5 : waitStep;
    await w.future.timeout(step, onTimeout: () {});
    _wake = null;
    final again = reconnect;
    if (!_cancelled && again != null && (w.isCompleted || waited >= waitStep)) {
      try {
        final c = await again();
        if (c != null) {
          final old = client;
          client = c;
          old.close();
        }
      } catch (_) {
        // Not there yet.
      }
    }
    if (_cancelled) throw Exception(tr(_expired ? 'err.background_expired' : 'err.cancelled'));
  }

  /// Keep this much free beyond the file itself, for iOS and other apps.
  static const int _spareBytes = 300 * 1024 * 1024;

  static Future<bool> _phoneIsFull() async {
    final free = await BackgroundTransfer.freeSpace();
    return free >= 0 && free < _spareBytes;
  }

  /// Deletes [file] only if it is a temporary export inside this app's own
  /// temp folder (iOS). Android hands us the real file in the gallery — that
  /// is never touched.
  static Future<void> discardTemporaryCopy(File file) async {
    if (!Platform.isIOS) return;
    try {
      final tmp = Directory.systemTemp.resolveSymbolicLinksSync();
      final path = file.resolveSymbolicLinksSync();
      if (path.startsWith('$tmp${Platform.pathSeparator}')) await file.delete();
    } catch (_) {}
  }

  Future<String> _upload(String sessionId, FileOffer offer, File file, int startOffset, UploadItem it) async {
    final total = it.total;
    final raf = await file.open();
    try {
      var offset = startOffset > total ? 0 : startOffset;
      var hasher = await _hashPrefix(raf, offset);
      it
        ..state = UploadState.uploading
        ..sent = offset;
      notifyListeners();

      var retries = 0;
      var restarted = false;
      while (true) {
        while (offset < total) {
          if (_cancelled) throw Exception(tr(_expired ? 'err.background_expired' : 'err.cancelled'));
          await raf.setPosition(offset);
          final chunk = await raf.read(min(_piece.size, total - offset));
          final clock = Stopwatch()..start();
          try {
            final newOffset = await client.putChunk(sessionId, offer.id, offset, total, chunk);
            _piece.took(chunk.length, clock.elapsed);
            if (newOffset == offset + chunk.length) {
              hasher.add(chunk);
              offset = newOffset;
              _bytesSent += chunk.length;
            } else {
              offset = newOffset;
              hasher = await _hashPrefix(raf, offset);
            }
            retries = 0;
            _online();
          } on LrHttpException catch (e) {
            if (e.status != 409) rethrow;
            // Out of sync (e.g. previous response lost): continue from the PC's offset.
            offset = (e.body['offset'] as num).toInt();
            hasher = await _hashPrefix(raf, offset);
          } catch (e) {
            // Network hiccup (Wi-Fi off and on again): back off, ask the PC
            // where we are, continue.
            if (++retries > _netRetries) rethrow;
            await _waitForNetwork();
            offset = await _patiently(() => client.status(sessionId, offer.id));
            hasher = await _hashPrefix(raf, offset);
          }
          it.sent = offset;
          notifyListeners();
          _reportBackground(it);
        }

        it.state = UploadState.verifying;
        notifyListeners();
        final CompleteResponse res;
        final sha = hasher.finish();
        try {
          res = await client.complete(
            sessionId,
            offer.id,
            CompleteRequest(size: total, sha256: sha),
          );
        } on LrHttpException catch (e) {
          final code = e.body['error'];
          final at = (e.body['offset'] as num?)?.toInt();
          if (e.status == 409 && at != null && at <= total && ++retries <= _netRetries) {
            // The PC has a different amount than we sent: continue from there.
            offset = at;
          } else if (e.status == 422 && code == 'sha256_mismatch' && !restarted) {
            // The PC dropped a damaged copy: send it once more from the start.
            restarted = true;
            offset = 0;
          } else {
            rethrow;
          }
          _online();
          hasher = await _hashPrefix(raf, offset);
          it
            ..state = UploadState.uploading
            ..sent = offset;
          notifyListeners();
          continue;
        } catch (e) {
          // The answer was lost (Wi-Fi): asking again is safe — the PC
          // answers "saved" for a file it already kept.
          // (A short copy there is answered with 409 and resumed above.)
          if (++retries > _netRetries) rethrow;
          await _waitForNetwork();
          // There again? (What it says about the file does not matter.)
          try {
            await _patiently(() => client.status(sessionId, offer.id));
          } on LrHttpException catch (_) {}
          continue;
        }
        _online();
        if (!res.saved) throw Exception(res.error != null ? serverErrorText(res.error!) : tr('err.save_failed'));
        it.state = UploadState.done;
        return sha;
      }
    } finally {
      await raf.close();
    }
  }

  /// Small first, larger where that is faster: the bar moves with what has
  /// arrived (beta.228).
  final PieceSize _piece = PieceSize(most: LrProtocol.chunkSize);

  /// The PC says it has another amount: continued from there, this often.
  static const int _netRetries = 12;

  void _reportBackground(UploadItem it) {
    final n = items.length;
    final overall = n == 0 ? 0.0 : (_current + (it.fraction ?? 0)) / n;
    BackgroundTransfer.update(
      title: tr('bg.title'),
      text: tr('bg.progress', {'done': _current + 1, 'total': n, 'name': it.name}),
      progress: overall,
    );
  }

  /// SHA-256 state of the first [length] bytes (needed when resuming).
  Future<StreamingSha256> _hashPrefix(RandomAccessFile raf, int length) async {
    final h = StreamingSha256();
    if (length <= 0) return h;
    await raf.setPosition(0);
    var done = 0;
    while (done < length) {
      final block = await raf.read(min(4 * 1024 * 1024, length - done));
      if (block.isEmpty) break;
      h.add(block);
      done += block.length;
    }
    return h;
  }
}

/// The phone has no room for the temporary copy of this original.
class _NoSpace implements Exception {
  const _NoSpace(this.bytes);

  /// Size of the original, or -1 if unknown.
  final int bytes;
}
