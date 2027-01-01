// packages/core/lib/src/phone_pack.dart
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'models.dart';

/// What a phone holds besides its photos and files (beta.252): contacts,
/// calendar, reminders, and how its photos were sorted. Read from one phone
/// and put into another, iPhone or Android; kept on the PC as a backup.
///
/// The entries are plain maps, the same from both systems:
///  * contact: g f m px sx (names) nk o d t (nickname, company, department,
///    job), ph / em / ur ([[label, value]]), ad ([{l,s,c,r,z,y}]), bd
///    ("1990-05-01" / "--05-01"), im (small picture, base64);
///  * event: t, l, n, u (title, place, notes, address), s / e (ms) or sd / ed
///    (whole days "2026-01-05", the end not included), tz, r (RRULE), al
///    (minutes before), c (calendar);
///  * reminder: t, n, d (due ms), dd (due day), p (priority), x (done), c (list).
class PhonePack {
  PhonePack({
    required this.from,
    required this.atMs,
    this.contacts = const [],
    this.events = const [],
    this.reminders = const [],
    this.albums = const [],
    this.photos = const {},
  });

  final DeviceInfo from;
  final int atMs;
  final List<Map<String, dynamic>> contacts, events, reminders;

  /// Album names; [photos]: asset id -> [favourite 0/1, album numbers…]
  /// (only those with one of them).
  final List<String> albums;
  final Map<String, List<int>> photos;

  bool get hasPersonal => contacts.isNotEmpty || events.isNotEmpty || reminders.isNotEmpty;

  /// Most bytes one may unpack to.
  static const int maxBytes = 256 * 1024 * 1024;

  ({bool favorite, List<String> albums}) sorted(String assetId) {
    final m = photos[assetId];
    if (m == null || m.isEmpty) return (favorite: false, albums: const []);
    return (favorite: m.first == 1, albums: [for (final i in m.skip(1)) if (i >= 0 && i < albums.length) albums[i]]);
  }

  Map<String, dynamic> toJson() => {
        'v': 1,
        'from': from.toJson(),
        'at': atMs,
        'contacts': contacts,
        'events': events,
        'reminders': reminders,
        'albums': albums,
        'photos': photos,
      };

  List<int> pack() => gzip.encode(utf8.encode(jsonEncode(toJson())));

  /// Throws [FormatException] when it is not one.
  factory PhonePack.unpack(List<int> bytes) {
    final out = BytesBuilder(copy: false);
    final sink = gzip.decoder.startChunkedConversion(_Limited(out, maxBytes));
    try {
      const step = 1 << 16;
      for (var i = 0; i < bytes.length; i += step) {
        sink.add(bytes.sublist(i, i + step > bytes.length ? bytes.length : i + step));
      }
      sink.close();
    } on FormatException {
      rethrow;
    } catch (e) {
      throw FormatException('not a phone pack: $e');
    }
    final j = jsonDecode(utf8.decode(out.takeBytes()));
    if (j is! Map<String, dynamic> || j['from'] is! Map<String, dynamic>) throw const FormatException('not a phone pack');
    List<Map<String, dynamic>> maps(String k) => [
          for (final x in (j[k] is List ? j[k] as List : const [])) if (x is Map<String, dynamic>) x,
        ];
    return PhonePack(
      from: DeviceInfo.fromJson(j['from'] as Map<String, dynamic>),
      atMs: (j['at'] as num?)?.toInt() ?? 0,
      contacts: maps('contacts'),
      events: maps('events'),
      reminders: maps('reminders'),
      albums: [for (final a in (j['albums'] is List ? j['albums'] as List : const [])) '$a'],
      photos: {
        if (j['photos'] is Map)
          for (final e in (j['photos'] as Map).entries)
            if (e.value is List) '${e.key}': [for (final n in e.value as List) if (n is num) n.toInt()],
      },
    );
  }

  // ------------------------------------------------------ already there?

  static String _digits(String s) {
    final d = s.replaceAll(RegExp(r'\D'), '');
    return d.length > 9 ? d.substring(d.length - 9) : d;
  }

  static String _s(Object? v) => v is String ? v.trim().toLowerCase() : '';

  static String nameOf(Map<String, dynamic> c) {
    // (Order of the names differs between phones.)
    final n = [_s(c['g']), _s(c['m']), _s(c['f'])].where((x) => x.isNotEmpty).join().replaceAll(RegExp(r'\s'), '');
    return n.isEmpty ? _s(c['o']).replaceAll(RegExp(r'\s'), '') : n;
  }

  static Iterable<String> _reach(Map<String, dynamic> c) sync* {
    for (final k in const ['ph', 'em']) {
      final l = c[k];
      if (l is! List) continue;
      for (final x in l) {
        if (x is! List || x.length < 2) continue;
        final v = k == 'ph' ? _digits('${x[1]}') : _s('${x[1]}');
        if (v.isNotEmpty) yield '$k$v';
      }
    }
  }

  /// Those of [wanted] not among [there]: the same name with a number or
  /// address in common (or with neither) is the same person.
  static List<Map<String, dynamic>> newContacts(List<Map<String, dynamic>> wanted, List<Map<String, dynamic>> there) {
    final known = <String>{}, bare = <String>{};
    void note(Map<String, dynamic> c) {
      final n = nameOf(c);
      bare.add(n);
      for (final r in _reach(c)) {
        known.add('$n|$r');
      }
    }

    there.forEach(note);
    final out = <Map<String, dynamic>>[];
    for (final c in wanted) {
      final n = nameOf(c), r = _reach(c).toList();
      if (n.isEmpty && r.isEmpty) continue;
      if (r.isEmpty ? bare.contains(n) : r.any((x) => known.contains('$n|$x'))) continue;
      note(c);
      out.add(c);
    }
    return out;
  }

  static String _eventKey(Map<String, dynamic> e) => '${_s(e['t'])}|${e['sd'] ?? ((e['s'] as num?)?.toInt() ?? 0) ~/ 60000}';
  static List<Map<String, dynamic>> newEvents(List<Map<String, dynamic>> wanted, List<Map<String, dynamic>> there) {
    final known = {for (final e in there) _eventKey(e)};
    return [for (final e in wanted) if (known.add(_eventKey(e))) e];
  }

  static String _reminderKey(Map<String, dynamic> e) => '${_s(e['t'])}|${e['dd'] ?? ((e['d'] as num?)?.toInt() ?? 0) ~/ 60000}';
  static List<Map<String, dynamic>> newReminders(List<Map<String, dynamic>> wanted, List<Map<String, dynamic>> there) {
    final known = {for (final e in there) _reminderKey(e)};
    return [for (final e in wanted) if (known.add(_reminderKey(e))) e];
  }

  /// Android has no reminders of its own: the open ones as calendar entries
  /// — those with a day on it, the others together on [today].
  static List<Map<String, dynamic>> asEvents(List<Map<String, dynamic>> reminders, {required DateTime today, required String title}) {
    String day(DateTime d) => '${d.year.toString().padLeft(4, '0')}-${d.month.toString().padLeft(2, '0')}-${d.day.toString().padLeft(2, '0')}';
    final out = <Map<String, dynamic>>[];
    final loose = <String>[];
    for (final r in reminders) {
      if (r['x'] == true) continue;
      final dd = r['dd'], d = r['d'];
      if (dd is String && DateTime.tryParse(dd) != null) {
        final next = DateTime.parse('${dd}T12:00:00').add(const Duration(days: 1));
        out.add({'t': r['t'], if (r['n'] != null) 'n': r['n'], 'sd': dd, 'ed': day(next)});
      } else if (d is num) {
        out.add({'t': r['t'], if (r['n'] != null) 'n': r['n'], 's': d.toInt(), 'e': d.toInt() + 30 * 60000, 'al': [0]});
      } else {
        loose.add('• ${r['t'] ?? ''}${_s(r['n']).isEmpty ? '' : ' — ${r['n']}'}');
      }
    }
    if (loose.isNotEmpty) {
      out.add({'t': title, 'n': loose.join('\n'), 'sd': day(today), 'ed': day(DateTime(today.year, today.month, today.day + 1))});
    }
    return out;
  }
}

class _Limited extends ByteConversionSink {
  _Limited(this.out, this.max);

  final BytesBuilder out;
  final int max;

  @override
  void add(List<int> chunk) {
    if (out.length + chunk.length > max) throw const FormatException('too large');
    out.add(chunk);
  }

  @override
  void close() {}
}

/// Files an Android phone has nothing to open with (Apple's own formats).
const Set<String> appleOnlyFiles = {'pages', 'numbers', 'key', 'webloc', 'ibooks', 'mobileconfig', 'numbers-tef', 'pages-tef'};

/// One phone's backup on a PC, as a phone is told of it.
class PhoneBackupInfo {
  const PhoneBackupInfo({
    required this.id,
    required this.name,
    required this.platform,
    required this.atMs,
    this.photos = 0,
    this.videos = 0,
    this.mediaBytes = 0,
    this.contacts = 0,
    this.events = 0,
    this.reminders = 0,
    this.files = 0,
    this.fileBytes = 0,
  });

  final String id, name, platform;

  /// The last whole backup.
  final int atMs;
  final int photos, videos, mediaBytes, contacts, events, reminders, files, fileBytes;

  Map<String, dynamic> toJson() => {
        'id': id, 'name': name, 'platform': platform, 'at': atMs, 'photos': photos, 'videos': videos, 'mediaBytes': mediaBytes, //
        'contacts': contacts, 'events': events, 'reminders': reminders, 'files': files, 'fileBytes': fileBytes,
      };

  factory PhoneBackupInfo.fromJson(Map<String, dynamic> j) {
    int n(String k) => (j[k] as num?)?.toInt() ?? 0;
    return PhoneBackupInfo(
      id: '${j['id']}', name: '${j['name']}', platform: '${j['platform']}', atMs: n('at'), photos: n('photos'), videos: n('videos'), //
      mediaBytes: n('mediaBytes'), contacts: n('contacts'), events: n('events'), reminders: n('reminders'), files: n('files'), fileBytes: n('fileBytes'),
    );
  }
}

/// One photo / video of such a backup.
class PhoneBackupItem {
  const PhoneBackupItem({required this.assetId, required this.name, required this.size, required this.takenMs, this.sha256, this.video = false, this.liveName, this.liveSize = 0, this.liveSha});

  final String assetId, name;
  final int size, takenMs;
  final String? sha256;
  final bool video;

  /// The moving part of a Live Photo.
  final String? liveName;
  final int liveSize;
  final String? liveSha;

  int get bytes => size + liveSize;

  List<Object?> toJson() => [assetId, name, size, takenMs, sha256, video ? 1 : 0, if (liveName != null) ...[liveName, liveSize, liveSha]];

  factory PhoneBackupItem.fromJson(List<dynamic> j) => PhoneBackupItem(
        assetId: j[0] as String,
        name: j[1] as String,
        size: (j[2] as num).toInt(),
        takenMs: (j[3] as num).toInt(),
        sha256: j[4] as String?,
        video: j[5] == 1,
        liveName: j.length > 6 ? j[6] as String? : null,
        liveSize: j.length > 7 ? (j[7] as num).toInt() : 0,
        liveSha: j.length > 8 ? j[8] as String? : null,
      );
}
