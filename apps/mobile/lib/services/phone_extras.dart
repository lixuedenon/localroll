// apps/mobile/lib/services/phone_extras.dart
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:localroll_core/localroll_core.dart';
import 'package:photo_manager/photo_manager.dart';

/// What of a phone besides photos and files moves along.
enum Extra { contacts, calendar, reminders }

enum ExtraAccess {
  yes,
  no,

  /// Not asked yet.
  ask,

  /// This phone has no such thing (reminders on Android).
  none;

  static ExtraAccess of(Object? v) => values.firstWhere((x) => x.name == v, orElse: () => no);
}

/// A folder the person picked in Files; [id] opens it again.
class PickedFolder {
  const PickedFolder(this.id, this.name);

  final String id, name;
}

/// One file in it.
class FolderFile {
  const FolderFile(this.folder, this.rel, this.size, this.modifiedMs, [this._doc]);

  final PickedFolder folder;

  /// Path inside the folder, with '/'.
  final String rel;
  final int size, modifiedMs;
  final String? _doc;

  String get name => rel.split('/').last;
}

/// Contacts, calendar, reminders, folders (beta.252): the system's own, read
/// and added through AppDelegate.swift / PhoneExtras.kt. Each is asked for
/// only when the person moves or backs up a whole phone.
class PhoneExtras {
  const PhoneExtras();

  static PhoneExtras instance = const PhoneExtras();
  static const _ch = MethodChannel('localroll/extras');

  Future<T?> _call<T>(String m, [Map<String, Object?>? a]) async {
    try {
      return await _ch.invokeMethod<T>(m, a);
    } catch (e) {
      DiagLog.log('extras', '$m ${a?['what'] ?? ''}: $e');
      return null;
    }
  }

  Future<ExtraAccess> access(Extra what, {bool ask = false}) async => ExtraAccess.of(await _call<String>('access', {'what': what.name, 'ask': ask}));

  static List<Map<String, dynamic>>? _maps(String? json) {
    if (json == null) return null;
    final l = jsonDecode(json);
    return l is List ? [for (final x in l) if (x is Map<String, dynamic>) x] : null;
  }

  /// Null: could not be read (or may not).
  Future<List<Map<String, dynamic>>?> read(Extra what) async => _maps(await _call<String>('read', {'what': what.name}));

  /// How many went in. [title]: the calendar / list made for them.
  Future<int> add(Extra what, List<Map<String, dynamic>> items, {String title = 'Keepnear'}) async =>
      items.isEmpty ? 0 : await _call<int>('add', {'what': what.name, 'json': jsonEncode(items), 'title': title}) ?? 0;

  Future<void> openSettings() => _call<void>('openSettings');

  Future<List<PickedFolder>> folders() async => [
        for (final f in await _call<List<Object?>>('folders') ?? const [])
          if (f is Map) PickedFolder('${f['id']}', '${f['name']}'),
      ];

  Future<PickedFolder?> pickFolder() async {
    final f = await _call<Map<Object?, Object?>>('pickFolder');
    return f == null ? null : PickedFolder('${f['id']}', '${f['name']}');
  }

  Future<void> dropFolder(PickedFolder f) => _call<void>('dropFolder', {'id': f.id});

  /// Null: it cannot be opened any more.
  Future<List<FolderFile>?> filesIn(PickedFolder f) async {
    final l = _maps(await _call<String>('listFolder', {'id': f.id}));
    return l == null
        ? null
        : [
            for (final m in l)
              FolderFile(f, '${m['rel']}', (m['size'] as num?)?.toInt() ?? 0, (m['at'] as num?)?.toInt() ?? 0, m['doc'] as String?),
          ];
  }

  /// A copy to read, in a folder of its own ([done] removes both).
  Future<File?> open(FolderFile f) async {
    final p = await _call<String>('openFile', {'id': f.folder.id, 'rel': f.rel, 'doc': ?f._doc});
    return p == null ? null : File(p);
  }

  static Future<void> done(File copy) async {
    try {
      if (copy.parent.path.split('/').last.startsWith('move-')) await copy.parent.delete(recursive: true);
    } catch (_) {}
  }

  // ------------------------------------------------------------ the pack

  /// The albums people made, and the favourites: [PhonePack.albums/photos].
  static Future<(List<String>, Map<String, List<int>>)> sortedPhotos(List<AssetEntity> all) async {
    final names = <String>[];
    final of = <String, List<int>>{for (final a in all) if (a.isFavorite) a.id: [1]};
    try {
      for (final p in await PhotoManager.getAssetPathList(hasAll: false, type: RequestType.common)) {
        if (p.isAll || p.name.isEmpty || p.name.startsWith('Keepnear')) continue;
        if (Platform.isIOS) {
          // Albums of the person's own, not Screenshots, Selfies…
          if (p.albumType != 1 || p.albumTypeEx?.darwin?.type != PMDarwinAssetCollectionType.album) continue;
        } else if (p.name == 'Camera') {
          continue;
        }
        final n = await p.assetCountAsync;
        if (n == 0) continue;
        final i = names.length;
        names.add(p.name);
        for (final a in await p.getAssetListRange(start: 0, end: n)) {
          (of[a.id] ??= [0]).add(i);
        }
      }
    } catch (e) {
      DiagLog.log('extras', 'albums: $e');
    }
    return (names, of);
  }

  /// Reads what is [wanted] and allowed.
  Future<PhonePack> collect(DeviceInfo me, Set<Extra> wanted, {List<String> albums = const [], Map<String, List<int>> photos = const {}}) async {
    Future<List<Map<String, dynamic>>> get(Extra e) async =>
        wanted.contains(e) && await access(e) == ExtraAccess.yes ? await read(e) ?? const [] : const [];
    return PhonePack(
      from: me,
      atMs: DateTime.now().millisecondsSinceEpoch,
      contacts: await get(Extra.contacts),
      events: await get(Extra.calendar),
      reminders: await get(Extra.reminders),
      albums: albums,
      photos: photos,
    );
  }

  /// Puts [p] into this phone: only what it does not have yet. Asks for
  /// each of them first.
  Future<PackResult> putIn(PhonePack p, {required String title, required String remindersTitle}) async {
    final r = PackResult();
    Future<void> one(Extra e, Extra shownAs, List<Map<String, dynamic>> items, List<Map<String, dynamic>> Function(List<Map<String, dynamic>> wanted, List<Map<String, dynamic>> there) fresh) async {
      if (items.isEmpty) return;
      if (await access(e, ask: true) != ExtraAccess.yes) {
        r.refused.add(shownAs);
        return;
      }
      final there = await read(e);
      if (there == null) {
        r.failed.add(shownAs);
        return;
      }
      final wanted = fresh(items, there);
      final n = await add(e, wanted, title: title);
      r.added[shownAs] = n;
      r.had[shownAs] = items.length - wanted.length;
      if (n < wanted.length) r.failed.add(shownAs);
      DiagLog.log('extras', '${e.name}: $n of ${wanted.length} put in, ${items.length - wanted.length} were here');
    }

    await one(Extra.contacts, Extra.contacts, p.contacts, PhonePack.newContacts);
    await one(Extra.calendar, Extra.calendar, p.events, PhonePack.newEvents);
    if (await access(Extra.reminders) == ExtraAccess.none) {
      await one(Extra.calendar, Extra.reminders, PhonePack.asEvents(p.reminders, today: DateTime.now(), title: remindersTitle), PhonePack.newEvents);
      r.remindersInCalendar = r.added.containsKey(Extra.reminders);
    } else {
      await one(Extra.reminders, Extra.reminders, p.reminders, PhonePack.newReminders);
    }
    return r;
  }
}

/// What became of a pack on this phone.
class PackResult {
  final Map<Extra, int> added = {}, had = {};
  final Set<Extra> refused = {}, failed = {};
  bool remindersInCalendar = false;

  bool get nothing => added.isEmpty && refused.isEmpty && failed.isEmpty;
}
