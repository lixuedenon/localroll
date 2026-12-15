// apps/desktop/lib/services/file_tools.dart
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:localroll_core/localroll_core.dart';

import '../app_services.dart';
import 'office_engines.dart';
import 'video_encoders.dart';

export 'tool_outputs.dart' show toolOutPath;

// The "tools" (Home's everyday tools, the Tools page): what they do on this
// PC. Originals are never changed; a new file is made beside them.

// ------------------------------------------------------------- PDF builder

/// A page for [PdfBuilder]: one from a PDF, or one made from a photo.
sealed class PdfPlanPage {
  const PdfPlanPage();
}

class PdfFromDoc extends PdfPlanPage {
  const PdfFromDoc(this.path, this.page,
      {this.turns = 0, this.stamps = const [], this.edits = const [], this.notes = const [], this.marks});

  final String path;

  /// 0-based.
  final int page;

  /// Quarter turns clockwise.
  final int turns;
  final List<PdfStamp> stamps;

  /// Lines of text changed in place.
  final List<PdfTextEdit> edits;

  /// Notes (PDF text annotations) on the page.
  final List<PdfNote> notes;

  /// Keepnear's own marks (their data, [PdfBuilder.cleanMarks]) kept in the
  /// page, so they can be changed again.
  final String? marks;
}

/// A note found in a PDF ([PdfBuilder.notesOf]): page (0-based), where (0–1
/// of the page as shown), its words; [own]: from Keepnear's marks.
class PdfNoteAt {
  const PdfNoteAt(this.page, this.x, this.y, this.text, {this.own = false});

  final int page;
  final double x, y;
  final String text;
  final bool own;
}

/// A note on a page: its icon at [x] [y] (0–1 of the page as shown), its
/// [text] shown by PDF readers on a click; [rgb] its colour (hex).
class PdfNote {
  const PdfNote(this.x, this.y, this.text, {this.rgb = 'E5484D', this.ax, this.ay, this.half});
  final double x, y;
  final String text;
  final String rgb;

  /// A number's note: no icon of its own — the note lies over the number
  /// ([x] [y] its middle), [half] its half width (0–1 of the page width).
  final double? half;

  /// What the note is about (a number's middle, 0–1), when the note's icon
  /// sits beside it ([x], [y]) so as not to hide it.
  final double? ax, ay;
}

/// One line of text changed on a page: the old text in [l] [b] [r] [t]
/// (PDF points, the page's own space) goes; [text] is written at [x],
/// baseline [base], [size] points, in the font file [font]; [rgb] "auto"
/// keeps the old colour.
class PdfTextEdit {
  const PdfTextEdit({
    required this.l,
    required this.b,
    required this.r,
    required this.t,
    required this.x,
    required this.base,
    required this.size,
    required this.font,
    required this.text,
    this.rgb = 'auto',
    this.fake = 0,
    this.hscale = 1,
    this.add = false,
    this.clear = false,
  });

  final double l, b, r, t, x, base, size;

  /// The letters' width × this (squeezed to fit; 1: as is).
  final double hscale;

  /// New words with no old ones to take out (a paragraph that grew).
  final bool add;

  /// Only the old words taken out (none there: fine, not "skipped").
  final bool clear;

  /// A .ttf file, "obj" (the old text's own font) or "objat:x,y" (the
  /// font of the text at that point of the page).
  final String font;
  final String text, rgb;

  /// Drawn bold (1) / slanted (2) because the font file has no such face.
  final int fake;
}

/// One text object of a page and how it looks (lr_pdf.exe --styles).
class PdfTextStyle {
  PdfTextStyle({
    required this.l,
    required this.b,
    required this.r,
    required this.t,
    required this.size,
    required this.weight,
    required this.italic,
    required this.rgb,
    required this.font,
    required this.embedded,
    required this.name,
    required this.text,
  });

  final double l, b, r, t, size;
  final int weight;
  final bool italic;

  /// "rrggbb".
  final String rgb;

  /// Which font of the page (same number: same font).
  final int font;
  final bool embedded;

  /// The font's name, e.g. "ABCDEF+SimSun" or "TimesNewRomanPS-BoldMT".
  final String name;
  final String text;

  bool get bold {
    final n = name.toLowerCase();
    return weight >= 600 || n.contains('bold') || n.contains('heavy') || n.contains('black') || n.contains(',bold');
  }

  bool get slanted => italic || name.toLowerCase().contains('italic') || name.toLowerCase().contains('oblique');
}

/// A picture laid on a page: raw BGRA pixels; where, 0–1 of the page as
/// shown (from the top left).
class PdfStamp {
  const PdfStamp(this.bgra, this.width, this.height, this.rect, {this.angle = 0, this.marks = false});

  final List<int> bgra;
  final int width, height;
  final ui.Rect rect;

  /// Turned about its middle, clockwise as seen (radians).
  final double angle;

  /// Keepnear's marks drawn as one picture: tagged, taken off when they are
  /// changed again.
  final bool marks;
}

/// A page made from a JPEG photo: [pageW]×[pageH] points, the photo at
/// [rect] (points from the bottom left).
class PdfFromJpeg extends PdfPlanPage {
  const PdfFromJpeg(this.jpeg, this.pageW, this.pageH, this.rect);

  final String jpeg;
  final double pageW, pageH;
  final ui.Rect rect;
}

/// lr_pdf.exe (next to the app; pdfium underneath): writes PDFs from pages
/// of other PDFs (turned, signed) and photos. Text stays text.
/// A form field of a PDF (one widget): [type] 1 button, 2 check box,
/// 3 radio button, 4 drop-down, 5 list, 6 text, 7 signature; its box in
/// PDF points (the page's own space).
class PdfField {
  PdfField({
    required this.page,
    required this.type,
    required this.flags,
    required this.l,
    required this.b,
    required this.r,
    required this.t,
    required this.checked,
    required this.selected,
    required this.name,
    required this.alt,
    required this.value,
    required this.options,
  });

  final int page, type, flags;
  final double l, b, r, t;
  final bool checked;
  final int selected;
  final String name, alt, value;
  final List<String> options;

  bool get readOnly => flags & 1 != 0;
  bool get multiline => type == 6 && flags & (1 << 12) != 0;

  /// Something a person fills in (not a button, not a signature).
  bool get fillable => !readOnly && (type == 2 || type == 3 || type == 4 || type == 5 || type == 6);

  /// Its key: page and box (the same in every copy of the file).
  String get key => '$page|${l.toStringAsFixed(2)}|${b.toStringAsFixed(2)}|${r.toStringAsFixed(2)}|${t.toStringAsFixed(2)}';

  /// A name to show: the form's own label, else the last part of its name.
  String get label {
    if (alt.trim().isNotEmpty) return alt.trim();
    final parts = name.split('.');
    return parts.last.replaceAll(RegExp(r'\[\d+\]'), '').trim();
  }
}

class PdfBuilder {
  PdfBuilder._();

  static String get exe => '${File(Platform.resolvedExecutable).parent.path}${Platform.pathSeparator}lr_pdf.exe';

  static bool get available => Platform.isWindows && File(exe).existsSync();

  /// Text edits the last [build] had to leave alone.
  static int lastSkipped = 0;

  /// The text objects of page [index] (0-based) of [pdf], with their looks.
  /// Keepnear's marks put in [pdf] earlier, taken off into [out]: each
  /// page's marks data (0-based page → data); null when it has none (or
  /// they can't be taken off).
  static Future<Map<int, String>?> cleanMarks(String pdf, String out) async {
    if (!available) return null;
    try {
      final r = await Process.run(exe, ['--clean', pdf, out], stdoutEncoding: utf8).timeout(const Duration(seconds: 60));
      final lines = '${r.stdout}'.split('\n').map((l) => l.trim()).where((l) => l.isNotEmpty).toList();
      if (!lines.contains('ok') || !File(out).existsSync()) return null;
      final marks = <int, String>{};
      for (final l in lines) {
        final m = RegExp(r'^marks (\d+) (\S+)$').firstMatch(l);
        if (m != null) marks[int.parse(m.group(1)!)] = m.group(2)!;
      }
      return marks;
    } catch (e) {
      DiagLog.log('tools', 'pdf clean: $e');
      return null;
    }
  }

  /// Every note (PDF text annotation) in [pdf].
  static Future<List<PdfNoteAt>> notesOf(String pdf) async {
    if (!available) return const [];
    try {
      final r = await Process.run(exe, ['--notes', pdf], stdoutEncoding: utf8).timeout(const Duration(seconds: 30));
      final out = <PdfNoteAt>[];
      for (final l in '${r.stdout}'.split('\n')) {
        final m = RegExp(r'^note (\d+) (\S+) (\S+) ([01]) (.*)$').firstMatch(l.trimRight());
        if (m == null) continue;
        out.add(PdfNoteAt(int.parse(m.group(1)!), double.tryParse(m.group(2)!) ?? 0, double.tryParse(m.group(3)!) ?? 0,
            m.group(5)!.replaceAll('\u2028', '\n'),
            own: m.group(4) == '1'));
      }
      return out;
    } catch (e) {
      DiagLog.log('tools', 'pdf notes: $e');
      return const [];
    }
  }

  /// The PDF's form fields (empty: none, or it can't tell).
  static Future<List<PdfField>> formFields(String pdf) async {
    if (!available) return const [];
    final tmp = await Directory.systemTemp.createTemp('lr_fld');
    final out = '${tmp.path}${Platform.pathSeparator}f.txt';
    final list = <PdfField>[];
    String d(String s) {
      try {
        return utf8.decode(base64.decode(s));
      } catch (_) {
        return '';
      }
    }

    try {
      final r = await Process.run(exe, ['--fields', pdf, out]).timeout(const Duration(seconds: 30));
      if ('${r.stdout}'.trim() == 'ok') {
        for (final line in await File(out).readAsLines()) {
          final p = line.split('|');
          if (p.length < 15 || p[0] != 'F') continue;
          final opts = d(p[14]);
          list.add(PdfField(
            page: int.tryParse(p[1]) ?? 0,
            type: int.tryParse(p[3]) ?? -1,
            flags: int.tryParse(p[4]) ?? 0,
            l: double.tryParse(p[5]) ?? 0,
            b: double.tryParse(p[6]) ?? 0,
            r: double.tryParse(p[7]) ?? 0,
            t: double.tryParse(p[8]) ?? 0,
            checked: p[9] == '1',
            selected: int.tryParse(p[10]) ?? -1,
            name: d(p[11]),
            alt: d(p[12]),
            value: d(p[13]),
            options: opts.isEmpty ? const [] : opts.split('\n'),
          ));
        }
      }
    } catch (e) {
      DiagLog.log('tools', 'pdf fields: $e');
    }
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
    return list;
  }

  /// [pdf] with fields set ([PdfField.key] → a String for text, a bool for
  /// a check box / radio button, an int for a choice), saved to [out]
  /// still as a form. Null when done, else why not.
  static Future<String?> formFill(String pdf, Map<String, Object> values, String out) async {
    if (!available) return 'lr_pdf.exe missing';
    final tmp = await Directory.systemTemp.createTemp('lr_fill');
    try {
      final spec = StringBuffer();
      final keys = values.keys.toList()..sort((a, b) => (int.tryParse(a.split('|').first) ?? 0).compareTo(int.tryParse(b.split('|').first) ?? 0));
      for (final k in keys) {
        final v = values[k];
        if (v is String) {
          spec.writeln('$k|text|${[for (final c in utf8.encode(v)) c.toRadixString(16).padLeft(2, '0')].join()}');
        } else if (v is bool) {
          spec.writeln('$k|check|${v ? 1 : 0}');
        } else if (v is int) {
          spec.writeln('$k|pick|$v');
        }
      }
      final f = File('${tmp.path}${Platform.pathSeparator}spec.txt');
      await f.writeAsString(spec.toString());
      final r = await Process.run(exe, ['--fill', pdf, f.path, out]).timeout(const Duration(minutes: 2));
      final said = '${r.stdout}'.trim();
      DiagLog.log('tools', 'pdf form fill: $said');
      return said.startsWith('ok') && File(out).existsSync() ? null : (said.isEmpty ? 'no answer' : said);
    } catch (e) {
      return '$e';
    } finally {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    }
  }

  static Future<List<PdfTextStyle>> styles(String pdf, int index) async => (await stylesAndPictures(pdf, index)).$1;

  /// [styles], and where the page's pictures are (PDF points: l, b, r, t).
  static Future<(List<PdfTextStyle>, List<(double, double, double, double)>)> stylesAndPictures(String pdf, int index) async {
    if (!available) return (const <PdfTextStyle>[], const <(double, double, double, double)>[]);
    final tmp = await Directory.systemTemp.createTemp('lr_sty');
    final out = '${tmp.path}${Platform.pathSeparator}s.txt';
    final list = <PdfTextStyle>[];
    final pics = <(double, double, double, double)>[];
    try {
      final r = await Process.run(exe, ['--styles', pdf, '$index', out]).timeout(const Duration(seconds: 30));
      if ('${r.stdout}'.trim() == 'ok') {
        for (final line in await File(out).readAsLines()) {
          final p = line.split('|');
          if (p.length == 5 && p[0] == 'IMG') {
            final v = [for (final x in p.skip(1)) double.tryParse(x) ?? 0];
            pics.add((v[0], v[1], v[2], v[3]));
            continue;
          }
          if (p.length < 12) continue;
          String text;
          try {
            text = utf8.decode(base64.decode(p[11]));
          } catch (_) {
            text = '';
          }
          list.add(PdfTextStyle(
            l: double.tryParse(p[0]) ?? 0,
            b: double.tryParse(p[1]) ?? 0,
            r: double.tryParse(p[2]) ?? 0,
            t: double.tryParse(p[3]) ?? 0,
            size: double.tryParse(p[4]) ?? 0,
            weight: int.tryParse(p[5]) ?? -1,
            italic: p[6] == '1',
            rgb: p[7],
            font: int.tryParse(p[8]) ?? -1,
            embedded: p[9] != '0',
            name: p[10],
            text: text,
          ));
        }
      }
    } catch (e) {
      DiagLog.log('tools', 'pdf styles: $e');
    }
    try {
      await tmp.delete(recursive: true);
    } catch (_) {}
    return (list, pics);
  }

  /// Writes [pages] to [out]; null when done, else why not.
  /// Prints [pdf] ([pages] 0-based) on [printer]; null when sent, else why not.
  static Future<String?> print(String pdf, String printer, List<int> pages,
      {int copies = 1, bool landscape = false, bool fit = true, bool gray = false, bool duplex = false}) async {
    if (!available) return 'lr_pdf.exe missing';
    try {
      final r = await Process.run(exe, [
        '--print', pdf, printer, '$copies', pages.join(','),
        landscape ? '1' : '0', fit ? '1' : '0', gray ? '1' : '0', duplex ? '1' : '0',
      ], stdoutEncoding: utf8).timeout(const Duration(minutes: 10));
      final said = '${r.stdout}'.trim();
      DiagLog.log('tools', 'print: $said');
      return said.startsWith('ok') ? null : (said.isEmpty ? 'no answer' : said);
    } catch (e) {
      return '$e';
    }
  }

  static Future<String?> build(String out, List<PdfPlanPage> pages) async {
    if (!available) return 'lr_pdf.exe missing';
    lastSkipped = 0;
    final tmp = await Directory.systemTemp.createTemp('lr_pdf');
    try {
      final docs = <String>[];
      final plan = StringBuffer();
      final part = '$out.part';
      plan.writeln('OUT $part');
      var n = 0;
      for (final p in pages) {
        switch (p) {
          case PdfFromDoc():
            var di = docs.indexOf(p.path);
            if (di < 0) {
              docs.add(p.path);
              di = docs.length - 1;
              plan.writeln('DOC ${p.path}');
            }
            plan.writeln('PAGE $di|${p.page}|${p.turns % 4}');
            for (final e in p.edits) {
              final f = File('${tmp.path}${Platform.pathSeparator}t${n++}.txt');
              await f.writeAsString(e.text, encoding: utf8);
              plan.writeln('EDIT ${e.l}|${e.b}|${e.r}|${e.t}|${e.x}|${e.base}|${e.size}|${e.rgb}|${e.font}|${f.path}|${e.fake}|${e.hscale}|${e.add ? 'add' : e.clear ? 'clear' : ''}');
            }
            for (final st in p.stamps) {
              final f = File('${tmp.path}${Platform.pathSeparator}s${n++}.bgra');
              await f.writeAsBytes(st.bgra);
              final r = st.rect;
              plan.writeln('STAMP ${f.path}|${st.width}|${st.height}|${r.left}|${r.top}|${r.width}|${r.height}|${st.angle}|${st.marks ? 'marks' : ''}');
            }
            if (p.marks case final m? when m.isNotEmpty) {
              final f = File('${tmp.path}${Platform.pathSeparator}m${n++}.txt');
              await f.writeAsString(m);
              plan.writeln('MARKS ${f.path}');
            }
            for (final nt in p.notes) {
              final f = File('${tmp.path}${Platform.pathSeparator}n${n++}.txt');
              await f.writeAsString(nt.text, encoding: utf8);
              plan.writeln('NOTE ${nt.x}|${nt.y}|${f.path}|${nt.rgb}|${nt.ax ?? ''}|${nt.ay ?? ''}|${nt.half ?? ''}');
            }
          case PdfFromJpeg():
            final r = p.rect;
            plan.writeln('IMAGE ${p.jpeg}|${p.pageW}|${p.pageH}|${r.left}|${r.top}|${r.width}|${r.height}');
        }
      }
      final planFile = File('${tmp.path}${Platform.pathSeparator}plan.txt');
      await planFile.writeAsString(plan.toString(), encoding: utf8);
      final r = await Process.run(exe, [planFile.path], stdoutEncoding: utf8).timeout(const Duration(minutes: 10));
      final said = '${r.stdout}'.trim();
      if (!said.startsWith('ok')) {
        DiagLog.log('tools', 'pdf not made: $said');
        try {
          await File(part).delete();
        } catch (_) {}
        return said.isEmpty ? 'no answer' : said;
      }
      lastSkipped = int.tryParse(RegExp(r'skipped (\d+)').firstMatch(said)?.group(1) ?? '') ?? 0;
      if (said.contains('fonts')) DiagLog.log('tools', 'pdf made: $said');
      if (await File(out).exists()) await File(out).delete();
      await File(part).rename(out);
      return null;
    } catch (e) {
      return '$e';
    } finally {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    }
  }
}

/// An upright JPEG of a photo (HEIC and others too) no bigger than [max]
/// pixels, and its size.
Future<(String, int, int)?> uprightJpeg(AppServices s, String path, {int max = 2400}) async {
  final f = File(path);
  if (!f.existsSync()) return null;
  final pic = await s.ffmpeg.previewFile(path, size: max, modifiedMs: f.lastModifiedSync().millisecondsSinceEpoch);
  if (pic == null) return null;
  try {
    final codec = await ui.instantiateImageCodec(await pic.readAsBytes());
    final frame = await codec.getNextFrame();
    final w = frame.image.width, h = frame.image.height;
    frame.image.dispose();
    return (pic.path, w, h);
  } catch (_) {
    return null;
  }
}

/// Photos into one PDF: one photo per A4 page (turned to suit the photo),
/// in the order given. Null when done, else why not.
Future<String?> photosToPdf(AppServices s, List<String> photos, String out) async {
  final pages = <PdfPlanPage>[];
  for (final p in photos) {
    final j = await uprightJpeg(s, p);
    if (j == null) continue;
    final (jpg, w, h) = j;
    final landscape = w > h;
    final pw = landscape ? 842.0 : 595.0, ph = landscape ? 595.0 : 842.0;
    const m = 24.0;
    final k = math.min((pw - 2 * m) / w, (ph - 2 * m) / h);
    final iw = w * k, ih = h * k;
    pages.add(PdfFromJpeg(jpg, pw, ph, ui.Rect.fromLTWH((pw - iw) / 2, (ph - ih) / 2, iw, ih)));
  }
  if (pages.isEmpty) return 'no photos';
  return PdfBuilder.build(out, pages);
}

// ------------------------------------------------------------- Office → PDF

/// Word / Excel / PowerPoint files into PDF, by the Microsoft Office on this
/// PC (as "Save as PDF" there). No Office: [available] is false.
class OfficePdf {
  OfficePdf._();

  static const Set<String> word = {'doc', 'docx', 'rtf', 'odt', 'wps'};
  static const Set<String> excel = {'xls', 'xlsx', 'xlsm', 'csv', 'ods', 'et'};
  static const Set<String> powerpoint = {'ppt', 'pptx', 'pps', 'ppsx', 'odp', 'dps'};

  static bool handles(String path) {
    final e = extensionOf(path);
    return word.contains(e) || excel.contains(e) || powerpoint.contains(e);
  }

  /// An office program that can do it is here: Microsoft Office, WPS or
  /// LibreOffice (see [OfficeEngines]).
  static Future<bool> available() async => (await OfficeEngines.installed()).isNotEmpty;

  /// Null when done, else why not.
  static Future<String?> convert(String src, String out) => OfficeEngines.run('pdf', src, out);
}

// ------------------------------------------------------------- video

/// How a video is saved after cutting / joining.
enum VideoOut {
  /// The same picture and sound, not made again (fast; cut at the nearest
  /// key picture).
  original,

  /// ≤1080p, small enough to send.
  smaller,

  /// ≤720p, smaller still (chats, email).
  smallest,

  /// Only the sound, MP3.
  mp3,

  /// A moving picture (GIF), ≤480 px wide, 12 frames a second.
  gif,
}

class VideoTools {
  VideoTools._();

  /// [src] from [fromMs] to [toMs] (null: to the end) into [out]. True: done.
  static Future<bool> cut(AppServices s, String src, String out, VideoOut how, {int fromMs = 0, int? toMs}) async {
    final exe = s.ffmpeg.ffmpeg;
    if (exe == null) return false;
    final range = [
      if (fromMs > 0) ...['-ss', _t(fromMs)],
      if (toMs != null) ...['-to', _t(toMs)],
    ];
    final args = <String>['-hide_banner', '-loglevel', 'error', '-y', ...range, '-i', src];
    switch (how) {
      case VideoOut.original:
        args.addAll(['-map', '0', '-c', 'copy', '-avoid_negative_ts', 'make_zero', '-map_metadata', '0', '-movflags', '+faststart', out]);
      case VideoOut.mp3:
        args.addAll(['-vn', '-c:a', 'libmp3lame', '-q:a', '2', out]);
      case VideoOut.gif:
        args.addAll([
          '-vf', 'fps=12,scale=480:-2:flags=lanczos,split[a][b];[a]palettegen=stats_mode=diff[p];[b][p]paletteuse=dither=bayer:bayer_scale=4',
          '-loop', '0', out,
        ]);
      case VideoOut.smaller:
      case VideoOut.smallest:
        final enc = await s.converter.encoders.best();
        if (enc == null) return false;
        final side = how == VideoOut.smaller ? 1920 : 1280;
        args.addAll([
          '-map', '0:v:0', '-map', '0:a:0?',
          '-vf', "scale='if(gt(iw,ih),min($side,iw),-2)':'if(gt(iw,ih),-2,min($side,ih))',format=nv12",
          ...H264Encoders.args(enc, high: false),
          '-c:a', 'aac', '-b:a', '128k',
          '-map_metadata', '0', '-movflags', '+faststart',
          out,
        ]);
    }
    final ok = await s.ffmpeg.run(args);
    return ok && File(out).existsSync() && File(out).lengthSync() > 0;
  }

  /// Several videos one after another (made again, at ≤1080p, all the same
  /// size so they fit together).
  static Future<bool> join(AppServices s, List<String> videos, String out) async {
    final exe = s.ffmpeg.ffmpeg;
    final enc = await s.converter.encoders.best();
    if (exe == null || enc == null || videos.length < 2) return false;
    final args = <String>['-hide_banner', '-loglevel', 'error', '-y'];
    for (final v in videos) {
      args.addAll(['-i', v]);
    }
    final parts = StringBuffer();
    for (var i = 0; i < videos.length; i++) {
      parts.write('[$i:v:0]scale=1920:1080:force_original_aspect_ratio=decrease,pad=1920:1080:(ow-iw)/2:(oh-ih)/2,setsar=1,fps=30,format=nv12[v$i];');
      parts.write('[$i:a:0]aformat=sample_rates=48000:channel_layouts=stereo[a$i];');
    }
    for (var i = 0; i < videos.length; i++) {
      parts.write('[v$i][a$i]');
    }
    parts.write('concat=n=${videos.length}:v=1:a=1[v][a]');
    args.addAll([
      '-filter_complex', parts.toString(),
      '-map', '[v]', '-map', '[a]',
      ...H264Encoders.args(enc, high: true, width: 1920, height: 1080),
      '-c:a', 'aac', '-b:a', '160k', '-movflags', '+faststart', out,
    ]);
    final ok = await s.ffmpeg.run(args);
    return ok && File(out).existsSync() && File(out).lengthSync() > 0;
  }

  static String _t(int ms) => (ms / 1000).toStringAsFixed(3);
}
