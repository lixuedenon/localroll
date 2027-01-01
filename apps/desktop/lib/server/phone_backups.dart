// apps/desktop/lib/server/phone_backups.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:localroll_core/localroll_core.dart';

import '../services/library_index.dart';
import '../services/temp_files.dart';

/// A phone asks for the backup of another one (a new phone): allowed here.
class RestoreAsk {
  RestoreAsk(this.phoneId, this.phoneName, this.info);

  final String phoneId, phoneName;
  final PhoneBackupInfo info;
  final Completer<bool> answer = Completer();
}

/// Whole phones (beta.252). Their photos are in the library and their files
/// in "Other files" as always; here is what else a phone holds ([PhonePack]:
/// contacts, calendar, how photos were sorted), in
/// .localroll/phones/<phone>/<time>.gz (the last [keep]), and handing it all
/// back to a phone — to another one only when allowed on this PC.
class PhoneBackups {
  PhoneBackups(this.library, this.otherFolder);

  final LibraryIndex library;

  /// "Other files" in the library.
  final Future<String> Function() otherFolder;

  static const int keep = 10;
  static const int maxPack = 64 * 1024 * 1024;

  /// The questions open now (the UI shows a dialog for each).
  final ValueNotifier<List<RestoreAsk>> asks = ValueNotifier(const []);
  final Map<String, DateTime> _allowed = {};

  static final _sep = Platform.pathSeparator;
  Directory get _root => Directory('${library.metaDir}${_sep}phones');
  Directory _dir(String id) => Directory('${_root.path}$_sep${shortKey(id)}');

  bool mayRead(String phoneId, String backupId) {
    if (phoneId == backupId) return true;
    final until = _allowed['$phoneId|$backupId'];
    return until != null && until.isAfter(DateTime.now());
  }

  /// Allowed for three days (a big one takes its time, and a break).
  void allow(String phoneId, String backupId) => _allowed['$phoneId|$backupId'] = DateTime.now().add(const Duration(days: 3));

  void forget(String phoneId) {
    _allowed.removeWhere((k, _) => k.startsWith('$phoneId|') || k.endsWith('|$phoneId'));
    for (final a in asks.value) {
      if (a.phoneId == phoneId && !a.answer.isCompleted) a.answer.complete(false);
    }
  }

  /// The person at this PC says yes or no; no answer in 2 minutes: no.
  Future<bool> ask(String phoneId, String phoneName, PhoneBackupInfo info) async {
    if (mayRead(phoneId, info.id)) return true;
    final a = asks.value.where((x) => x.phoneId == phoneId && x.info.id == info.id).firstOrNull ?? RestoreAsk(phoneId, phoneName, info);
    if (!asks.value.contains(a)) {
      if (asks.value.length >= 3) return false;
      asks.value = [...asks.value, a];
    }
    final ok = await a.answer.future.timeout(const Duration(minutes: 2), onTimeout: () => false);
    asks.value = [for (final x in asks.value) if (x != a) x];
    if (!a.answer.isCompleted) a.answer.complete(false);
    if (ok) allow(phoneId, info.id);
    DiagLog.log('phones', '$phoneName ${ok ? 'may' : 'may not'} take the backup of ${info.name}');
    return ok;
  }

  Future<Map<String, dynamic>?> _note(String id) async {
    try {
      final j = jsonDecode(await File('${_dir(id).path}${_sep}info.json').readAsString());
      return j is Map<String, dynamic> && j['id'] == id ? j : null;
    } catch (_) {
      return null;
    }
  }

  /// Takes a phone's [bytes] (a packed [PhonePack]); the folder in "Other
  /// files" its files go to.
  Future<String> put(DeviceInfo phone, List<int> bytes) async {
    final p = PhonePack.unpack(bytes);
    final d = _dir(phone.id);
    await d.create(recursive: true);
    final old = await _note(phone.id);
    // A name of its own, kept also when the phone is renamed.
    var folder = old?['folder'] is String ? old!['folder'] as String : '';
    if (folder.isEmpty) {
      final root = await otherFolder();
      final base = sanitizeFileName('${phone.name} - ${DateTime.now().year}');
      folder = base;
      for (var n = 2; await Directory('$root$_sep$folder').exists(); n++) {
        folder = '$base ($n)';
      }
    }
    final at = DateTime.now().millisecondsSinceEpoch;
    final part = File('${d.path}$_sep$at.part');
    await part.writeAsBytes(bytes, flush: true);
    await part.rename('${d.path}$_sep$at.gz');
    final tmp = File('${d.path}${_sep}info.tmp');
    await tmp.writeAsString(
        jsonEncode({
          'id': phone.id,
          'name': phone.name,
          'platform': phone.platform,
          'at': at,
          'folder': folder,
          'contacts': p.contacts.length,
          'events': p.events.length,
          'reminders': p.reminders.length,
        }),
        flush: true);
    await tmp.rename('${d.path}${_sep}info.json');
    final packs = await _packs(phone.id);
    for (final f in packs.skip(keep)) {
      try {
        await f.delete();
      } catch (_) {}
    }
    DiagLog.log('phones', '${phone.name}: backed up (${p.contacts.length} contacts, ${p.events.length} events, ${p.reminders.length} reminders, ${p.photos.length} photos sorted)');
    return folder;
  }

  /// Newest first.
  Future<List<File>> _packs(String id) async {
    final d = _dir(id);
    if (!await d.exists()) return const [];
    final l = [await for (final f in d.list()) if (f is File && f.path.endsWith('.gz')) f];
    int at(File f) => int.tryParse(f.path.split(_sep).last.replaceAll('.gz', '')) ?? 0;
    return l..sort((a, b) => at(b).compareTo(at(a)));
  }

  /// The newest that can be read (one cut by a power failure is passed over).
  Future<List<int>?> pack(String id) async {
    for (final f in await _packs(id)) {
      try {
        final b = await f.readAsBytes();
        PhonePack.unpack(b);
        return b;
      } catch (e) {
        DiagLog.log('phones', 'a backup that cannot be read passed over: $e');
      }
    }
    return null;
  }

  /// Under which id [phone] sent [i] (null: it did not).
  static String? _assetOf(MediaItem i, String phone) {
    if (i.deviceId == phone && i.assetId != null) return i.assetId;
    for (final k in i.also) {
      if (k.startsWith('$phone|')) {
        final a = k.substring(phone.length + 1);
        if (!isLiveCompanion(a)) return a;
      }
    }
    return null;
  }

  /// Its photos and videos, newest first.
  List<PhoneBackupItem> items(String id) {
    final out = <PhoneBackupItem>[];
    for (final i in library.items) {
      final a = _assetOf(i, id);
      if (a == null || isLiveCompanion(a)) continue;
      // Edited and sent again: the newest version.
      if (!identical(library.findByAsset(id, a), i)) continue;
      final live = library.findByAsset(id, liveCompanionId(a));
      out.add(PhoneBackupItem(
        assetId: a,
        name: i.name,
        size: i.size,
        takenMs: i.captureMs,
        sha256: i.sha256,
        video: i.kind == MediaKind.video,
        liveName: live?.name,
        liveSize: live?.size ?? 0,
        liveSha: live?.sha256,
      ));
    }
    return out..sort((a, b) => b.takenMs.compareTo(a.takenMs));
  }

  Future<Directory?> _filesOf(String id) async {
    final f = (await _note(id))?['folder'];
    if (f is! String || f.isEmpty || f != sanitizeFileName(f) || f == '.' || f == '..') return null;
    final d = Directory('${await otherFolder()}$_sep$f');
    return await d.exists() ? d : null;
  }

  /// Its files: [path ('/' inside), size, changed (ms)].
  Future<List<(String, int, int)>> files(String id) async {
    final d = await _filesOf(id);
    if (d == null) return const [];
    final out = <(String, int, int)>[];
    await for (final f in d.list(recursive: true, followLinks: false)) {
      if (f is! File || isTempFileName(f.path.split(_sep).last) || f.path.endsWith('.part')) continue;
      try {
        final st = await f.stat();
        out.add((f.path.substring(d.path.length + 1).replaceAll(_sep, '/'), st.size, st.modified.millisecondsSinceEpoch));
      } catch (_) {}
    }
    return out;
  }

  /// The file behind [asset] (or its moving part) or [rel] of that phone.
  Future<File?> file(String id, {String? asset, bool live = false, String? rel}) async {
    if (asset != null) {
      final i = library.findByAsset(id, live ? liveCompanionId(asset) : asset);
      if (i == null || !i.ownedBy(id)) return null;
      final f = File(library.absPath(i));
      return await f.exists() ? f : null;
    }
    final d = await _filesOf(id);
    if (d == null || rel == null) return null;
    final segs = rel.split('/');
    if (segs.any((s) => s.isEmpty || s == '.' || s == '..' || s.contains(r'\') || s.contains(':'))) return null;
    final f = File([d.path, ...segs].join(_sep));
    return await f.exists() ? f : null;
  }

  Future<PhoneBackupInfo?> info(String id) async {
    final n = await _note(id);
    if (n == null) return null;
    var photos = 0, videos = 0, bytes = 0;
    for (final i in items(id)) {
      i.video ? videos++ : photos++;
      bytes += i.bytes;
    }
    final f = await files(id);
    int k(String x) => (n[x] as num?)?.toInt() ?? 0;
    return PhoneBackupInfo(
      id: id,
      name: '${n['name']}',
      platform: '${n['platform']}',
      atMs: k('at'),
      photos: photos,
      videos: videos,
      mediaBytes: bytes,
      contacts: k('contacts'),
      events: k('events'),
      reminders: k('reminders'),
      files: f.length,
      fileBytes: f.fold(0, (s, x) => s + x.$2),
    );
  }

  /// Every phone backed up as a whole, newest first.
  Future<List<PhoneBackupInfo>> list() async {
    if (!await _root.exists()) return const [];
    final out = <PhoneBackupInfo>[];
    await for (final d in _root.list()) {
      if (d is! Directory) continue;
      try {
        final j = jsonDecode(await File('${d.path}${_sep}info.json').readAsString());
        final i = await info('${(j as Map)['id']}');
        if (i != null) out.add(i);
      } catch (_) {}
    }
    return out..sort((a, b) => b.atMs.compareTo(a.atMs));
  }

  /// [phone] holds these photos of [backup] now, under ids of its own: no
  /// need to send them here again. How many were noted.
  Future<int> taken(String phone, String backup, List<(String, String)> pairs) async {
    var n = 0;
    for (final (old, now) in pairs) {
      if (now.isEmpty || now.contains('|') || now.length > 200) continue;
      final i = library.findByAsset(backup, old);
      if (i == null) continue;
      await library.addAlias(i, phone, now);
      final l = library.findByAsset(backup, liveCompanionId(old));
      if (l != null) await library.addAlias(l, phone, liveCompanionId(now));
      n++;
    }
    return n;
  }
}
