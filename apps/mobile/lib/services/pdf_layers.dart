// apps/mobile/lib/services/pdf_layers.dart
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';
import 'package:localroll_core/localroll_core.dart';
import 'package:localroll_ink/localroll_ink.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'pdf_pages.dart';
import 'pdf_writer.dart';

/// A signature, picture or date laid on a page: its middle and the width it
/// takes there, as parts (0–1) of the page.
class Laid {
  const Laid(this.sig, this.at, this.w, {this.turn = 0, this.day, this.look = 0, this.hand = false});

  final Signature sig;
  final Offset at;
  final double w;

  /// Quarter turns clockwise on the page.
  final int turn;

  /// A typed date: its day and its look (see [DateLook]).
  final DateTime? day;
  final int look;

  /// ... in the handwriting letters (beta.246).
  final bool hand;

  Laid moved({Offset? at, double? w}) => Laid(sig, at ?? this.at, w ?? this.w, turn: turn, day: day, look: look, hand: hand);

  /// The same place and letter height with another picture ([k]: this much
  /// higher).
  Laid withPicture(Signature s, {DateTime? day, int look = 0, bool hand = false, double k = 1}) {
    final n = turn.isOdd ? w * k : w * k * (s.width / s.height) / (sig.width / sig.height);
    return Laid(s, at, n, turn: turn, day: day, look: look, hand: hand);
  }

  /// [aspect]: the page's width / height.
  Rect rect(double aspect) {
    final r = turn.isOdd ? sig.width / sig.height : sig.height / sig.width;
    return Rect.fromCenter(center: at, width: w, height: w * r * aspect);
  }

  void paint(Canvas c, Size size) {
    final r = rect(size.width / size.height);
    final odd = turn.isOdd;
    final bw = r.width * size.width, bh = r.height * size.height;
    c
      ..save()
      ..translate(r.center.dx * size.width, r.center.dy * size.height)
      ..rotate(turn * math.pi / 2)
      ..drawImageRect(
        sig.image,
        Rect.fromLTWH(0, 0, sig.width.toDouble(), sig.height.toDouble()),
        Rect.fromCenter(center: Offset.zero, width: odd ? bh : bw, height: odd ? bw : bh),
        Paint()..filterQuality = FilterQuality.high,
      )
      ..restore();
  }
}

/// A page of the PDF being worked on.
class WorkPage {
  WorkPage(this.path, this.index, {this.turns = 0, List<Laid>? laid, List<Note>? notes})
      : laid = laid ?? [],
        notes = notes ?? [];

  String path;
  int index;

  /// Quarter turns clockwise, on top of how the file shows it.
  int turns;
  List<Laid> laid;
  List<Note> notes;

  bool get touched => laid.isNotEmpty || notes.any((n) => n.inks.isNotEmpty);

  /// Notes and [Laid] are replaced, never changed: sharing them is enough.
  WorkPage copy() => WorkPage(path, index, turns: turns, laid: List.of(laid), notes: List.of(notes));

  /// What is on it, for the page turned once clockwise. [aspect]: the
  /// page's width / height before.
  void turnLayers(double aspect) {
    laid = [
      for (final l in laid) Laid(l.sig, Offset(1 - l.at.dy, l.at.dx), l.rect(aspect).height, turn: (l.turn + 1) % 4, day: l.day, look: l.look, hand: l.hand),
    ];
    notes = [
      for (final n in notes) Note.fromJson(n.toJson())..inks = [for (final m in n.inks) turnedMark(m, aspect)],
    ];
  }
}

/// [m] as it is on the page turned once clockwise.
InkMark turnedMark(InkMark m, double aspect) {
  Offset cw(Offset p) => Offset(1 - p.dy, p.dx);
  final o = m.copy()
    ..dx = -m.dy
    ..dy = m.dx
    ..width = m.width / aspect
    ..size = m.size / aspect;
  if (!m.isStamp || m.points.isEmpty) {
    return o..points = [for (final p in m.points) cw(p)];
  }
  // Words and signs turn around their middle, which goes where it was.
  final s = Size(1000 * aspect, 1000);
  final mid = InkGeometry.pivot(m, s), first = Offset(m.points.first.dx * s.width, m.points.first.dy * s.height);
  final to = Offset(s.height - mid.dy, mid.dx) + (first - mid);
  return o
    ..points = [Offset(to.dx / s.height, to.dy / s.width)]
    ..rotation = m.rotation + math.pi / 2;
}

/// How a date can be written.
class DateLook {
  DateLook._();

  static const List<String> _months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

  static const double handSize = 104;

  /// month/day/year · Dec 29, 2026 · 2026-12-29 · 年月日 · day/month/year
  static const int count = 5;

  static String text(DateTime d, int look) {
    String two(int v) => v.toString().padLeft(2, '0');
    return switch (look) {
      0 => '${two(d.month)}/${two(d.day)}/${d.year}',
      1 => '${_months[d.month - 1]} ${d.day}, ${d.year}',
      3 => '${d.year}年${d.month}月${d.day}日',
      4 => '${two(d.day)}/${two(d.month)}/${d.year}',
      _ => '${d.year}-${two(d.month)}-${two(d.day)}',
    };
  }

  /// The usual one where the phone is set to; not sure: 2026-12-29, which
  /// nobody can misread.
  static int usual(ui.Locale l) => switch (l.countryCode) {
        'US' => 0,
        'CN' || 'TW' || 'HK' || 'MO' || 'JP' => 3,
        'GB' || 'FR' || 'ES' || 'IT' || 'PT' || 'BR' || 'MX' || 'AU' || 'NZ' || 'IE' || 'IN' => 4,
        _ => 2,
      };

  static const TextStyle _printed = TextStyle(fontSize: 96, color: Color(0xFF111111), height: 1.1);

  /// By hand: its own Chinese letters are in the second font.
  static TextStyle handStyle(double size, Color color) =>
      TextStyle(fontFamily: 'DateHand', fontFamilyFallback: const ['DateHandCn'], fontSize: size, color: color);

  /// A little room around each "/", which looks much like a 1 there.
  static TextSpan _byHand(String t) => TextSpan(style: handStyle(handSize, const Color(0xFF111111)), children: [
        for (var i = 0; i < t.length; i++)
          TextSpan(text: t[i], style: t[i] == '/' || (i + 1 < t.length && t[i + 1] == '/') ? const TextStyle(letterSpacing: 13) : null),
      ]);

  static Future<Signature> picture(DateTime d, int look, {bool hand = false}) async {
    final tp = TextPainter(
      text: hand ? _byHand(text(d, look)) : TextSpan(text: text(d, look), style: _printed),
      textDirection: TextDirection.ltr,
    )..layout();
    // Both pictures equally high with their digits on the same line: the
    // date stays as large when the letters are changed.
    const h = 106.0, line = 85.0, side = 6.0;
    final up = hand ? line - tp.computeDistanceToActualBaseline(TextBaseline.alphabetic) : 0.0;
    final rec = ui.PictureRecorder();
    tp.paint(Canvas(rec), Offset(side, up));
    final im = await rec.endRecording().toImage((tp.width + 2 * side).ceil(), hand ? h.ceil() : tp.height.ceil());
    tp.dispose();
    final png = await im.toByteData(format: ui.ImageByteFormat.png);
    return Signature(im, png!.buffer.asUint8List());
  }
}

/// The signature kept for the next time (this app's own folder; it can be
/// removed), and how dates are wanted.
class SignKept {
  SignKept._();

  static Signature? _now;

  static Future<File> _file() async => File('${(await getApplicationSupportDirectory()).path}/signature.png');

  static Future<Signature?> load() async {
    if (_now != null) return _now;
    try {
      final f = await _file();
      if (await f.exists()) _now = await pictureOf(await f.readAsBytes());
    } catch (e) {
      DiagLog.error('pdf', e);
    }
    return _now;
  }

  static Future<void> save(Signature s) async {
    _now = s;
    try {
      final f = await _file();
      final part = File('${f.path}.part');
      await part.parent.create(recursive: true);
      await part.writeAsBytes(s.png, flush: true);
      await part.rename(f.path);
    } catch (e) {
      DiagLog.error('pdf', e);
    }
  }

  static Future<void> forget() async {
    _now = null;
    final f = await _file();
    if (await f.exists()) await f.delete();
  }

  /// Tests: as after a restart.
  static void drop() => _now = null;

  static Future<bool> withDate() async => (await SharedPreferences.getInstance()).getBool('sign_with_date') ?? false;
  static Future<void> setWithDate(bool v) async => (await SharedPreferences.getInstance()).setBool('sign_with_date', v);

  /// Dates in the handwriting letters (the usual) or printed ones.
  static Future<bool> hand() async => (await SharedPreferences.getInstance()).getBool('date_hand') ?? true;
  static Future<void> setHand(bool v) async => (await SharedPreferences.getInstance()).setBool('date_hand', v);

  static Future<int> look() async => (await SharedPreferences.getInstance()).getInt('date_look') ?? DateLook.usual(ui.PlatformDispatcher.instance.locale);
  static Future<void> setLook(int v) async => (await SharedPreferences.getInstance()).setInt('date_look', v);
}

Future<Signature> pictureOf(Uint8List png) async => Signature((await (await ui.instantiateImageCodec(png)).getNextFrame()).image, png);

/// What was drawn and signed on a PDF saved by this phone, so that it can
/// still be changed later: its pages without any of it, and the drawings and
/// signatures one by one. Kept in this app's own folder only; the PDF itself
/// (what others get) has everything in it for good.
///
/// Found by the PDF's exact content: renaming or moving it changes nothing;
/// once changed elsewhere, it is taken as it is.
class PdfLayers {
  PdfLayers._();

  static int _busy = 0;

  static Future<Directory> _root() async => Directory('${(await getApplicationSupportDirectory()).path}/pdf_layers');

  static Future<String> _name(File pdf) async => '${await pdf.length()}_${await sha256OfFile(pdf)}';

  /// The pages of [path] with what is on them; null: nothing kept.
  static Future<List<WorkPage>?> open(String path) async {
    try {
      final root = await _root();
      if (!await root.exists()) return null;
      final size = await File(path).length();
      // The size first: most files are never read through.
      if (!await root.list().any((d) => d.path.split('/').last.startsWith('${size}_'))) return null;
      final dir = Directory('${root.path}/${await _name(File(path))}');
      final f = File('${dir.path}/layers.json');
      if (!await f.exists()) return null;
      final j = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      final base = '${dir.path}/base.pdf';
      final list = (j['pages'] as List).cast<Map<String, dynamic>>();
      if (await PdfPages.count(base) != list.length) return null;
      final pics = <Signature>[];
      for (var i = 0; i < (j['pictures'] as int); i++) {
        pics.add(await pictureOf(await File('${dir.path}/$i.png').readAsBytes()));
      }
      double d(Object? v) => (v as num).toDouble();
      return [
        for (final (i, p) in list.indexed)
          WorkPage(
            base,
            i,
            turns: p['turns'] as int,
            notes: [for (final n in p['notes'] as List) Note.fromJson(n as Map<String, dynamic>)],
            laid: [
              for (final l in (p['laid'] as List).cast<Map<String, dynamic>>())
                Laid(
                  pics[l['pic'] as int],
                  Offset(d(l['x']), d(l['y'])),
                  d(l['w']),
                  turn: l['turn'] as int,
                  day: l['day'] == null ? null : DateTime.parse(l['day'] as String),
                  look: l['look'] as int? ?? 0,
                  hand: l['hand'] == true,
                ),
            ],
          ),
      ];
    } catch (e) {
      DiagLog.log('pdf', 'layers not read: $e');
      return null;
    }
  }

  /// While a PDF is written and put in its place nothing is cleared away.
  static Future<T> saving<T>(Future<T> Function() run) async {
    _busy++;
    try {
      return await run();
    } finally {
      _busy--;
    }
  }

  /// [pdf] was written from [pages]: kept for changing later. False: not
  /// possible (the PDF is fine, but what is on it stays).
  static Future<bool> keep(File pdf, List<WorkPage> pages) async {
    if (!pages.any((p) => p.touched)) return true;
    Directory? part;
    try {
      final root = await _root();
      part = Directory('${root.path}/.part_${DateTime.now().microsecondsSinceEpoch}');
      await part.create(recursive: true);
      final base = '${part.path}/base.pdf';
      final one = pages.first.path;
      final whole = pages.indexed.every((e) => e.$2.path == one && e.$2.index == e.$1) && await PdfPages.count(one) == pages.length;
      if (whole) {
        await File(one).copy(base);
      } else if (!await PdfWriter.write([for (final p in pages) PdfOutPage(p.path, p.index)], base)) {
        throw StateError('base not written');
      }
      final pics = <Signature>[];
      int pic(Signature s) {
        final i = pics.indexWhere((x) => identical(x, s));
        if (i >= 0) return i;
        pics.add(s);
        return pics.length - 1;
      }

      final list = [
        for (final p in pages)
          {
            'turns': p.turns,
            'notes': [for (final n in p.notes) if (n.inks.isNotEmpty) n.toJson()],
            'laid': [
              for (final l in p.laid)
                {'pic': pic(l.sig), 'x': l.at.dx, 'y': l.at.dy, 'w': l.w, 'turn': l.turn, if (l.day != null) 'day': l.day!.toIso8601String(), 'look': l.look, if (l.hand) 'hand': true},
            ],
          },
      ];
      for (final (i, s) in pics.indexed) {
        await File('${part.path}/$i.png').writeAsBytes(s.png);
      }
      await File('${part.path}/layers.json').writeAsString(jsonEncode({'v': 1, 'pictures': pics.length, 'pages': list}), flush: true);
      final dir = Directory('${root.path}/${await _name(pdf)}');
      if (await dir.exists()) await dir.delete(recursive: true);
      await part.rename(dir.path);
      return true;
    } catch (e) {
      DiagLog.log('pdf', 'layers not kept: $e');
      try {
        if (part != null && await part.exists()) await part.delete(recursive: true);
      } catch (_) {}
      return false;
    }
  }

  /// Removes what belongs to none of [pdfs] (every PDF still in "My files"
  /// or its "Recently deleted").
  static Future<void> sweep(Iterable<String> pdfs) async {
    if (_busy > 0) return;
    try {
      final root = await _root();
      if (!await root.exists()) return;
      final sizes = <String>{};
      for (final p in pdfs) {
        final f = File(p);
        if (await f.exists()) sizes.add('${await f.length()}');
      }
      if (_busy > 0) return;
      await for (final d in root.list()) {
        if (!sizes.contains(d.path.split('/').last.split('_').first)) await d.delete(recursive: true);
      }
    } catch (e) {
      DiagLog.log('pdf', 'layers not cleared: $e');
    }
  }
}
