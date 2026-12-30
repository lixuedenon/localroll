// apps/desktop/lib/services/library_filter.dart
import 'package:localroll_core/localroll_core.dart';

/// Kinds of files the library can show on their own.
enum LibType {
  photo,
  video,
  pdf,
  word,
  excel,
  slides,
  text,
  audio,
  zip,
  other;

  static const Map<String, LibType> _byExt = {
    'pdf': pdf,
    'doc': word, 'docx': word, 'odt': word, 'rtf': word, 'pages': word, 'wps': word,
    'xls': excel, 'xlsx': excel, 'xlsm': excel, 'ods': excel, 'csv': excel, 'tsv': excel, 'numbers': excel, 'et': excel,
    'ppt': slides, 'pptx': slides, 'odp': slides, 'key': slides, 'dps': slides,
    'txt': text, 'md': text, 'log': text, 'srt': text, 'json': text, 'xml': text,
    'mp3': audio, 'm4a': audio, 'wav': audio, 'flac': audio, 'aac': audio, 'ogg': audio, 'wma': audio, 'opus': audio,
    'zip': zip, 'rar': zip, '7z': zip, 'tar': zip, 'gz': zip,
  };

  static LibType ofName(String name) =>
      _byExt[extensionOf(name).toLowerCase()] ??
      switch (MediaKind.fromName(name)) {
        MediaKind.image => photo,
        MediaKind.video => video,
        MediaKind.other => other,
      };

  /// What the "Documents" tab holds.
  static const Set<LibType> documents = {pdf, word, excel, slides, text};
}

enum LibWhen { any, today, week, month, year, lastYear, range }

/// Sizes: each up to the next one's start.
enum LibSize {
  under1m(0, 1 << 20),
  to10m(1 << 20, 10 << 20),
  to100m(10 << 20, 100 << 20),
  to1g(100 << 20, 1 << 30),
  over1g(1 << 30, 1 << 62);

  const LibSize(this.from, this.to);
  final int from, to;
}

/// How the library is ordered.
enum LibSort { taken, received, size, name }

/// The conditions chosen in the library (beta.246). Within one row any of
/// the chosen ones will do; the rows all have to fit.
class LibraryFilter {
  final Set<LibType> types = {};

  /// The day it arrived counts, not the day it was taken.
  bool byReceived = false;
  LibWhen when = LibWhen.any;

  /// With [LibWhen.range]: first and last day.
  DateTime? first, last;
  final Set<LibSize> sizes = {};

  /// Who sent it (FamilyDirectory.keyOf).
  final Set<String> senders = {};

  /// Smart albums (their label keys).
  final Set<String> looks = {};

  int get count => types.length + (when == LibWhen.any ? 0 : 1) + sizes.length + senders.length + looks.length;
  bool get isEmpty => count == 0;

  void clear() {
    types.clear();
    when = LibWhen.any;
    first = last = null;
    sizes.clear();
    senders.clear();
    looks.clear();
  }

  /// From (in it) and to (no longer in it); null: no end on that side.
  (DateTime?, DateTime?) span(DateTime now) {
    final today = DateTime(now.year, now.month, now.day);
    return switch (when) {
      LibWhen.any => (null, null),
      LibWhen.today => (today, null),
      LibWhen.week => (DateTime(now.year, now.month, now.day - 6), null),
      LibWhen.month => (DateTime(now.year, now.month), null),
      LibWhen.year => (DateTime(now.year), null),
      LibWhen.lastYear => (DateTime(now.year - 1), DateTime(now.year)),
      LibWhen.range => (first, last == null ? null : DateTime(last!.year, last!.month, last!.day + 1)),
    };
  }

  /// Everything but [looks] (those are looked up by the page).
  bool fits({required LibType type, required DateTime taken, required DateTime received, required int size, required String sender, DateTime? now}) {
    if (types.isNotEmpty && !types.contains(type)) return false;
    if (sizes.isNotEmpty && !sizes.any((s) => size >= s.from && size < s.to)) return false;
    if (senders.isNotEmpty && !senders.contains(sender)) return false;
    if (when != LibWhen.any) {
      final (a, b) = span(now ?? DateTime.now());
      final t = byReceived ? received : taken;
      if (a != null && t.isBefore(a)) return false;
      if (b != null && !t.isBefore(b)) return false;
    }
    return true;
  }
}
