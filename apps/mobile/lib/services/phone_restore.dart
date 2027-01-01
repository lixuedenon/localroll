// apps/mobile/lib/services/phone_restore.dart
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:localroll_core/localroll_core.dart';
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../l10n/l10n.dart';
import 'background_transfer.dart';
import 'desktop_client.dart';
import 'discovery.dart';
import 'media_saver.dart';
import 'mobile_settings.dart';
import 'net_wait.dart';
import 'outside.dart';
import 'phone_extras.dart';
import 'phone_mover.dart' show MoveState, MoveStep;
import 'reminders.dart';
import 'send_turns.dart';

/// How much of the photos comes back.
enum RestoreScope { all, year, chosen }

/// The backup of a whole phone back from the PC (beta.252), into this phone:
/// contacts, calendar, reminders, photos in their albums, files. What is
/// here already is passed over; stopped or cut off, it goes on from there.
class PhoneRestore extends ChangeNotifier with NetWait {
  PhoneRestore({
    required this.settings,
    required this.discovery,
    required this.pc,
    required this.info,
    PhoneExtras? extras,
    MediaSaver? saver,
    Future<Directory> Function()? dataDir,
    Future<Directory> Function()? tempDir,
    Future<int> Function()? freeSpace,
    Future<DesktopClient> Function()? connect,
  })  : extras = extras ?? PhoneExtras.instance,
        _saver = saver ?? MediaSaver(),
        _dataDir = dataDir ?? getApplicationSupportDirectory,
        _tempDir = tempDir ?? getTemporaryDirectory,
        _freeSpace = freeSpace ?? BackgroundTransfer.freeSpace,
        _connectTo = connect;

  final MobileSettings settings;
  final DesktopDiscovery discovery;
  final PairedDesktop pc;
  final PhoneBackupInfo info;
  final PhoneExtras extras;
  final MediaSaver _saver;
  final Future<Directory> Function() _dataDir, _tempDir;
  final Future<int> Function() _freeSpace;
  final Future<DesktopClient> Function()? _connectTo;

  /// Kept free on this phone.
  static const int keepFree = 500 * 1024 * 1024;

  PhonePack? pack;
  List<PhoneBackupItem> _media = const [];
  List<(String, int, int)> _files = const [];
  int room = -1;
  RestoreScope scope = RestoreScope.all;
  bool withExtras = true, withFiles = true;

  MoveState state = MoveState.ready;
  MoveStep step = MoveStep.extras;
  final Set<MoveStep> finished = {};
  PackResult? result;
  String? error, current;
  int done = 0, total = 0, doneBytes = 0, totalBytes = 0, failed = 0;
  BackgroundMode backgroundMode = BackgroundMode.none;
  bool _cancel = false, _expired = false, _gone = false, _dataOk = false;

  @override
  late DesktopClient client;
  bool _open = false;

  @override
  Future<DesktopClient?> Function()? get reconnect =>
      _connectTo ?? () => findAgain(settings, discovery, pc: pc, dataOk: _dataOk, onlyPhotos: false);

  @override
  bool get stopped => _cancel || _expired || _gone;
  @override
  Exception get stoppedError => Exception(tr(_gone ? 'transfer.stopped_network' : _expired ? 'err.background_expired' : 'transfer.stopped_user'));
  @override
  void networkGone() => _gone = true;

  void cancel() {
    _cancel = true;
    retryNow();
    notifyListeners();
  }

  Future<void> _connect() async {
    if (_open) client.close();
    client = await (_connectTo?.call() ?? connectToDesktop(settings, pc, discovered: discovery.found));
    _open = true;
  }

  @visibleForTesting
  Future<void> client0() => _connect();

  @override
  void dispose() {
    if (_open) client.close();
    super.dispose();
  }

  /// The PC's person allows it, then the list comes. False: not allowed.
  Future<bool> ask() async {
    await _connect();
    if (!await client.askPhone(info.id)) return false;
    await load();
    return true;
  }

  Future<void> load() async {
    final (media, files) = await client.phoneItems(info.id);
    pack = await client.phonePack(info.id);
    _had = await _readHad();
    final here = <String>{};
    if (info.id == settings.deviceId) {
      // This very phone: what is still on it stays as it is.
      final n = await PhotoManager.getAssetCount(type: RequestType.common);
      if (n > 0) here.addAll([for (final a in await PhotoManager.getAssetListRange(start: 0, end: n, type: RequestType.common)) a.id]);
    }
    _media = [for (final m in media) if (!_had.contains(m.assetId) && !here.contains(m.assetId)) m];
    _files = [for (final f in files) if (!_had.contains(_fileKey(f))) f];
    room = await _freeSpace();
    if (room >= 0) room = room < keepFree ? 0 : room - keepFree;
    // The most that fits is offered first.
    scope = RestoreScope.values.firstWhere((s) => fits(s) && (s == RestoreScope.all || mediaOf(s).isNotEmpty), orElse: () => RestoreScope.chosen);
    notifyListeners();
  }

  List<PhoneBackupItem> mediaOf(RestoreScope s) {
    if (s == RestoreScope.all) return _media;
    final now = DateTime.now();
    final year = DateTime(now.year - 1, now.month, now.day).millisecondsSinceEpoch;
    final p = pack;
    return [
      for (final m in _media)
        if (s == RestoreScope.year ? m.takenMs >= year : p != null && p.photos.containsKey(m.assetId)) m,
    ];
  }

  int bytesOf(RestoreScope s) => mediaOf(s).fold(0, (n, m) => n + m.bytes);
  int get fileCount => _files.length;
  int get fileBytes => _files.fold(0, (n, f) => n + f.$2);
  bool fits(RestoreScope s) => room < 0 || bytesOf(s) + (withFiles ? fileBytes : 0) <= room;
  int get missing => bytesOf(scope) + (withFiles ? fileBytes : 0) - room;

  void choose({RestoreScope? scope, bool? withExtras, bool? withFiles}) {
    this.scope = scope ?? this.scope;
    this.withExtras = withExtras ?? this.withExtras;
    this.withFiles = withFiles ?? this.withFiles;
    notifyListeners();
  }

  // ------------------------------------------------ what came back already

  Set<String> _had = {};
  static String _fileKey((String, int, int) f) => 'f:${shortKey('${f.$1}|${f.$2}|${f.$3}')}';
  Future<File> _hadFile() async => File('${(await _dataDir()).path}/back_${shortKey('${pc.id}|${info.id}')}.txt');
  Future<Set<String>> _readHad() async {
    try {
      final f = await _hadFile();
      return await f.exists() ? (await f.readAsString()).split('\n').where((l) => l.isNotEmpty).toSet() : {};
    } catch (_) {
      return {};
    }
  }

  Future<void> _note(String key) async {
    if (_had.add(key)) await (await _hadFile()).writeAsString('$key\n', mode: FileMode.append, flush: true);
  }

  /// New ids here, to be told to the PC: no need to send them there again.
  final List<(String, String)> _pairs = [];

  Future<void> _tellPairs({bool all = false}) async {
    if (_pairs.isEmpty || (!all && _pairs.length < 50)) return;
    final some = [..._pairs];
    try {
      await client.phoneTaken(info.id, some);
      _pairs.removeRange(0, some.length);
      for (final (_, now) in some) {
        await settings.markSent(pc.id, now);
      }
    } catch (e) {
      // Only means that they are sent (and recognised) again one day.
      DiagLog.log('restore', 'the PC was not told: $e');
    }
  }

  // ------------------------------------------------------------ restoring

  Future<void> run() async {
    if (state == MoveState.running) return;
    state = MoveState.running;
    _cancel = _expired = _gone = false;
    error = null;
    waitingSince = null;
    done = doneBytes = failed = 0;
    notifyListeners();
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
      title: tr('np.restoring'),
      text: pc.name,
    );
    try {
      _dataOk = await Outside.onCellular();
      if (!_open) await _connect();
      final media = mediaOf(scope).where((m) => !_had.contains(m.assetId)).toList();
      final files = withFiles ? _files.where((f) => !_had.contains(_fileKey(f))).toList() : const <(String, int, int)>[];
      total = media.length + files.length;
      totalBytes = media.fold(0, (n, m) => n + m.bytes) + files.fold(0, (n, f) => n + f.$2);
      step = MoveStep.extras;
      notifyListeners();
      final p = pack;
      if (withExtras && p != null && p.hasPersonal && result == null) {
        result = await extras.putIn(p, title: 'Keepnear · ${info.name}', remindersTitle: tr('np.reminders'));
      }
      finished.add(MoveStep.extras);
      step = MoveStep.photos;
      // (A moving part stored on its own, on Android, is no photo of theirs.)
      _saver.onStored = (o, a) {
        if (!isLiveCompanion(o.assetId)) _pairs.add((o.assetId, a.id));
      };
      if (media.isNotEmpty && _connectTo == null && !(await PhotoManager.requestPermissionExtend()).hasAccess) throw Exception(tr('np.no_photos'));
      for (final m in media) {
        await _one(m.name, m.bytes, () => _photo(m));
        await _tellPairs();
      }
      await _tellPairs(all: true);
      finished.add(MoveStep.photos);
      step = MoveStep.files;
      for (final f in files) {
        await _one(f.$1.split('/').last, f.$2, () => _file(f));
      }
      finished.add(MoveStep.files);
      state = MoveState.done;
    } catch (e) {
      state = _cancel ? MoveState.stopped : MoveState.failed;
      if (!_cancel) error = e is LrHttpException ? e.message : '$e'.replaceFirst('Exception: ', '');
    } finally {
      await _saver.flushAll();
      await _tellPairs(all: true);
      current = null;
      waitingSince = null;
      DiagLog.log('restore', '${info.name} from ${pc.name}: ${state.name}, $done of $total, $failed failed${error == null ? '' : ' — $error'}');
      if (!_cancel) await Reminders.instance.arrived(from: pc.name, count: done);
      SendTurns.instance.end();
      if (await BackgroundTransfer.stop(this, success: state == MoveState.done)) {
        try {
          await WakelockPlus.disable();
        } catch (_) {}
      }
      notifyListeners();
    }
  }

  Future<void> _one(String name, int bytes, Future<void> Function() f) async {
    if (stopped) throw stoppedError;
    final free = await _freeSpace();
    // (A copy of its own until the photo library has taken it.)
    if (free >= 0 && free < bytes * 2 + keepFree ~/ 2) throw Exception(tr('err.phone_space'));
    current = name;
    final before = doneBytes;
    _told = 0;
    notifyListeners();
    try {
      await f();
      done++;
    } on _Lost {
      failed++;
    } on LrHttpException catch (e) {
      // Not allowed any more, the PC's library not there…: all of it.
      if (e.status == 403 || e.status == 503 || e.status == 401 || e.status == 507) rethrow;
      failed++;
    }
    doneBytes = before + bytes;
    notifyListeners();
    unawaited(BackgroundTransfer.update(this,
        title: tr('np.restoring'), text: '$done / $total', progress: totalBytes == 0 ? -1 : (doneBytes / totalBytes).clamp(0.0, 1.0)));
  }

  int _told = 0;

  /// Fetches one into our own folder and checks it.
  Future<File> _fetch(String name, int size, String? sha, Future<bool> Function(File to, void Function(int) onBytes) get) async {
    final dir = Directory('${(await _tempDir()).path}/restore');
    await dir.create(recursive: true);
    final part = File('${dir.path}/${shortKey('$name|$size|$sha')}.part');
    for (var bad = 0;; bad++) {
      final ok = await patiently(() async {
        try {
          return await get(part, (n) {
            if (n - _told < 512 * 1024) return;
            doneBytes += n - _told;
            _told = n;
            notifyListeners();
          });
        } on FileSystemException {
          // Not the network: this phone cannot write.
          throw LrHttpException(507, const {'error': 'phone_full'});
        }
      });
      if (!ok) throw const _Lost();
      final whole = await part.exists() && await part.length() == size && (sha == null || await sha256OfFile(part) == sha.toLowerCase());
      if (whole) {
        final to = File('${dir.path}/${shortKey(part.path)}_${name.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_')}');
        return part.rename(to.path);
      }
      // Cut off with no error: goes on; longer or damaged: once more.
      if (!await part.exists() || await part.length() >= size) {
        if (await part.exists()) await part.delete();
        if (bad >= 2) throw const _Lost();
      } else if (bad >= 20) {
        throw const _Lost();
      }
      if (stopped) throw stoppedError;
    }
  }

  Future<void> _photo(PhoneBackupItem m) async {
    final f = await _fetch(m.name, m.size, m.sha256, (to, n) => client.phoneFile(info.id, to, asset: m.assetId, onBytes: n, stop: () => stopped));
    File? live;
    if (m.liveName != null) {
      _told = 0;
      try {
        live = await _fetch(m.liveName!, m.liveSize, m.liveSha, (to, n) => client.phoneFile(info.id, to, asset: m.assetId, live: true, onBytes: n, stop: () => stopped));
      } on _Lost {
        // The still alone.
      }
    }
    final how = pack?.sorted(m.assetId) ?? (favorite: false, albums: const <String>[]);
    FileOffer offer(String id, String name, int size, MediaKind kind) => FileOffer(
        id: id, assetId: id, name: name, kind: kind, createdMs: m.takenMs, modifiedMs: m.takenMs, size: size, albums: how.albums, favorite: how.favorite);
    final from = Sender(pc.id, pc.name);
    await _saver.save(f, offer(m.assetId, m.name, m.size, m.video ? MediaKind.video : MediaKind.image), from: from, liveComing: live != null);
    if (live != null) await _saver.save(live, offer(liveCompanionId(m.assetId), m.liveName!, m.liveSize, MediaKind.video), from: from);
    await _note(m.assetId);
  }

  Future<void> _file((String, int, int) f) async {
    final name = f.$1.split('/').last;
    final got = await _fetch(name, f.$2, null, (to, n) => client.phoneFile(info.id, to, rel: f.$1, onBytes: n, stop: () => stopped));
    await _saver.save(
        got, FileOffer(id: f.$1, assetId: f.$1, name: name, kind: MediaKind.fromName(name), createdMs: f.$3, modifiedMs: f.$3, size: f.$2, target: LrProtocol.targetFiles, relPath: f.$1.contains('/') ? f.$1 : '${info.name}/${f.$1}', albums: const []),
        from: Sender(pc.id, pc.name));
    await _note(_fileKey(f));
  }
}

/// It is not (whole) on the PC any more: passed over.
class _Lost implements Exception {
  const _Lost();
}
