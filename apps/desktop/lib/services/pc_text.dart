// apps/desktop/lib/services/pc_text.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:localroll_core/localroll_core.dart' show DiagLog, ZipReader, extensionOf;
import 'package:pdfrx/pdfrx.dart';

import '../l10n/l10n.dart';
import 'pc_files.dart';

/// "Also search the words inside files" for Find files on this PC: Windows
/// Search first; where it doesn't answer (it hangs on some PCs), Keepnear
/// reads the files itself (PDF, Word, Excel, PowerPoint, OpenDocument,
/// text; scans have no words), one by one in the background, adding each
/// file found as it goes. What was read is kept (packed, per file) so the
/// next search is quick. One search at a time (the page or the phone).
class PcTextSearch extends ChangeNotifier {
  PcTextSearch(this.pc, this.cacheDir);

  final PcFiles pc;
  final Directory Function() cacheDir;

  /// The words searched now (as typed), and the files whose words match.
  String words = '';
  final Set<String> hits = {};

  /// Files Windows Search found that the list doesn't have.
  final List<PcFile> more = [];

  /// Reading the files ourselves: how far.
  bool running = false;
  int done = 0;
  int total = 0;

  /// Windows Search didn't answer this run: not asked again until restart.
  bool windowsBroken = false;

  /// How it was searched: 'windows' or 'own' ('' : not yet).
  String via = '';

  int _gen = 0;
  String _key = '';

  /// Enough typed to search inside: 2 letters / digits, or 1 CJK character.
  static bool enough(String w) {
    final t = w.trim();
    if (t.isEmpty) return false;
    if (RegExp(r'[぀-ヿ㐀-鿿가-힯豈-﫿]').hasMatch(t)) return true;
    return t.length >= 2;
  }

  static const Set<String> _zipXml = {'docx', 'docm', 'dotx', 'xlsx', 'xlsm', 'xltx', 'pptx', 'pptm', 'ppsx', 'potx', 'odt', 'ods', 'odp'};
  static const Set<String> _plain = {'txt', 'md', 'log', 'csv'};

  /// Files Keepnear can read the words of.
  static bool canRead(String name) {
    final e = extensionOf(name);
    return e == 'pdf' || _zipXml.contains(e) || _plain.contains(e);
  }

  static String norm(String s) => s.toLowerCase().replaceAll(RegExp(r'\s+'), '');

  /// Searches [w] in [among] (the files the other choices leave; only
  /// these are read ourselves). Same words and files as now: kept going.
  void start(String w, List<PcFile> among) {
    w = w.trim();
    final readable = [for (final f in among) if (canRead(f.name)) f];
    final key = '$w|${readable.length}|${readable.isEmpty ? '' : readable.first.path}|${readable.isEmpty ? '' : readable.last.path}';
    if (key == _key) return;
    _key = key;
    stopped = false;
    final sameWords = w == words;
    words = w;
    if (!sameWords) {
      hits.clear();
      more.clear();
      via = '';
    }
    final gen = ++_gen;
    if (!enough(w)) {
      running = false;
      notifyListeners();
      return;
    }
    unawaited(_run(gen, w, readable, sameWords && via == 'windows'));
  }

  /// Stopped by the user: what was found stays; not started again for the
  /// same words and files.
  bool stopped = false;

  void stop() {
    _gen++;
    if (running) stopped = true;
    running = false;
    notifyListeners();
  }

  /// The page closed: stop, and start afresh next time.
  void leave() {
    _gen++;
    _key = '';
    running = false;
  }

  /// One line on how the words inside are being searched (null: nothing to say).
  String? note() {
    if (words.isEmpty) return null;
    if (!enough(words)) return tr('pcfiles.inside_short');
    if (stopped) return tr('pcfiles.inside_stopped', {'done': done, 'total': total});
    if (running && via != 'own') return tr('pcfiles.inside_windows');
    if (running) return tr('pcfiles.inside_reading', {'done': done, 'total': total});
    if (via == 'own') return tr('pcfiles.inside_read', {'total': total});
    return null;
  }

  Future<void> _run(int gen, String w, List<PcFile> files, bool haveWindows) async {
    if (haveWindows) return;
    final t0 = DateTime.now();
    if (!windowsBroken) {
      running = true;
      done = 0;
      total = 0;
      notifyListeners();
      final got = await pc.searchContents(w);
      if (gen != _gen) return;
      if (got != null) {
        via = 'windows';
        final have = {for (final f in pc.files) f.path.toLowerCase()};
        for (final f in got) {
          hits.add(f.path);
          if (!have.contains(f.path.toLowerCase())) more.add(f);
        }
        running = false;
        DiagLog.log('library', 'pc files: words inside "$w" via Windows Search: ${got.length} in ${DateTime.now().difference(t0).inMilliseconds} ms');
        notifyListeners();
        return;
      }
      windowsBroken = true;
      DiagLog.log('library', 'pc files: Windows Search did not answer; Keepnear reads the files itself');
    }
    via = 'own';
    running = true;
    done = 0;
    total = files.length;
    notifyListeners();
    final want = norm(w);
    var read = 0, cached = 0, found = 0;
    final dir = cacheDir();
    try {
      dir.createSync(recursive: true);
    } catch (_) {}
    var last = DateTime.now();
    for (final f in files) {
      if (gen != _gen) {
        DiagLog.log('library', 'pc files: reading words stopped at $done/$total');
        return;
      }
      final (text, fromCache) = await _textOf(f, dir, () => gen != _gen);
      if (fromCache) {
        cached++;
      } else {
        read++;
      }
      if (text != null && text.contains(want) && hits.add(f.path)) found++;
      done++;
      if (DateTime.now().difference(last).inMilliseconds > 300) {
        last = DateTime.now();
        notifyListeners();
      }
    }
    if (gen != _gen) return;
    running = false;
    DiagLog.log('library',
        'pc files: words inside "$w" read by Keepnear: $found of $total files ($read read, $cached kept) in ${DateTime.now().difference(t0).inSeconds} s');
    notifyListeners();
  }

  // --- reading one file ---

  static String _id(PcFile f) {
    var h = 0xcbf29ce484222325;
    for (final c in utf8.encode('${f.path}|${f.size}|${f.modified.millisecondsSinceEpoch}|t1')) {
      h ^= c;
      h = (h * 0x100000001b3) & 0x7fffffffffffffff;
    }
    return h.toRadixString(16);
  }

  /// The file's words (normalised); null: can't be read. Whether kept.
  static Future<(String?, bool)> _textOf(PcFile f, Directory dir, bool Function() stopped) async {
    final keep = File('${dir.path}${Platform.pathSeparator}${_id(f)}.gz');
    try {
      if (keep.existsSync()) return (utf8.decode(gzip.decode(keep.readAsBytesSync()), allowMalformed: true), true);
    } catch (_) {}
    String? text;
    final e = extensionOf(f.name);
    try {
      if (e == 'pdf') {
        text = await _pdf(f.path, stopped).timeout(const Duration(seconds: 40));
      } else if (f.size <= 200 * 1024 * 1024) {
        final p = f.path;
        text = await Isolate.run(() => _zipXml.contains(e) ? _office(p) : _plainText(p));
      }
    } catch (err) {
      DiagLog.log('library', 'pc files: words not read: ${f.name}: $err');
    }
    if (stopped() && text == null) return (null, false);
    try {
      keep.writeAsBytesSync(gzip.encode(utf8.encode(norm(text ?? ''))));
    } catch (_) {}
    return (text == null ? null : norm(text), false);
  }

  static const int _maxChars = 400000;

  static Future<String?> _pdf(String path, bool Function() stopped) async {
    PdfDocument? doc;
    try {
      doc = await PdfDocument.openFile(path);
      final b = StringBuffer();
      for (final page in doc.pages.take(500)) {
        if (stopped()) return null;
        try {
          b.writeln((await page.loadText()).fullText);
        } catch (_) {}
        if (b.length > _maxChars) break;
      }
      return b.toString();
    } finally {
      try {
        await doc?.dispose();
      } catch (_) {}
    }
  }

  static final _tags = RegExp(r'<[^>]+>');

  static String _xmlText(String xml) => xml
      .replaceAll(RegExp(r'</(w:p|a:p|text:p|text:h|row|si)>'), '\n')
      .replaceAll(_tags, ' ')
      .replaceAllMapped(RegExp(r'&#(x?)([0-9a-fA-F]+);'), (m) {
        final n = int.tryParse(m[2]!, radix: m[1]!.isEmpty ? 10 : 16);
        return n == null ? '' : String.fromCharCode(n);
      })
      .replaceAll('&lt;', '<')
      .replaceAll('&gt;', '>')
      .replaceAll('&quot;', '"')
      .replaceAll('&apos;', "'")
      .replaceAll('&amp;', '&');

  static final _parts = RegExp(
      r'^(word/(document|header\d*|footer\d*|footnotes|endnotes)\.xml|xl/sharedStrings\.xml|xl/worksheets/sheet\d+\.xml|ppt/(slides|notesSlides)/[^/]+\.xml|content\.xml)$');

  static String? _office(String path) {
    final zip = ZipReader.open(File(path).readAsBytesSync());
    if (zip == null) return null;
    final b = StringBuffer();
    for (final n in zip.names) {
      if (!_parts.hasMatch(n)) continue;
      final d = zip.read(n);
      if (d == null) continue;
      b.writeln(_xmlText(utf8.decode(d, allowMalformed: true)));
      if (b.length > _maxChars) break;
    }
    return b.toString();
  }

  static String? _plainText(String path) {
    final r = File(path).openSync();
    try {
      return utf8.decode(r.readSync(2 * 1024 * 1024), allowMalformed: true);
    } finally {
      r.closeSync();
    }
  }
}
