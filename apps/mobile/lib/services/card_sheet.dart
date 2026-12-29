// apps/mobile/lib/services/card_sheet.dart
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';

/// Both sides of a card on one A4 page (beta.240): in its true size when it
/// has the shape of a bank or ID card (85.6 × 54 mm), else as large as fits;
/// with words across each side ("only for renting…") if wanted.
abstract final class CardSheet {
  /// A4 at 300 dpi.
  static const Size page = Size(2480, 3508);
  static const double _mm = 300 / 25.4;

  /// Where a picture of [w] × [h] goes, [n]th of [of] on the page.
  static Rect place(double w, double h, int n, int of) {
    final ratio = w / h;
    final double cw, ch;
    if ((ratio - 85.6 / 54).abs() < 0.22) {
      cw = 85.6 * _mm;
      ch = cw / ratio;
    } else {
      final k = math.min(page.width * 0.72 / w, page.height * 0.36 / h);
      cw = w * k;
      ch = h * k;
    }
    final centre = of == 1 ? page.height * 0.28 : page.height * (n == 0 ? 0.26 : 0.66);
    return Rect.fromCenter(center: Offset(page.width / 2, centre), width: cw, height: ch);
  }

  static Future<ui.Image> _read(String path) async {
    final c = await ui.instantiateImageCodec(await File(path).readAsBytes());
    return (await c.getNextFrame()).image;
  }

  /// The page as a PNG. [note]: the words across each side, '' for none.
  static Future<Uint8List> draw(List<String> sides, {String note = ''}) async {
    final rec = ui.PictureRecorder();
    final canvas = Canvas(rec);
    canvas.drawRect(Offset.zero & page, Paint()..color = const Color(0xFFFFFFFF));
    for (var i = 0; i < sides.length; i++) {
      final im = await _read(sides[i]);
      final at = place(im.width.toDouble(), im.height.toDouble(), i, sides.length);
      canvas.drawImageRect(im, Offset.zero & Size(im.width.toDouble(), im.height.toDouble()), at, Paint()..filterQuality = FilterQuality.high);
      im.dispose();
      if (note.trim().isNotEmpty) _across(canvas, at, note.trim());
    }
    final pic = await rec.endRecording().toImage(page.width.round(), page.height.round());
    final png = await pic.toByteData(format: ui.ImageByteFormat.png);
    pic.dispose();
    return png!.buffer.asUint8List();
  }

  /// [text] slanted over the whole of [r], again and again: it can't be cut
  /// off, and the card stays readable under it.
  static void _across(Canvas canvas, Rect r, String text) {
    final size = r.width / 17;
    final p = TextPainter(
      text: TextSpan(text: text, style: TextStyle(fontSize: size, color: const Color(0x73B3261E), fontWeight: FontWeight.w600)),
      textDirection: TextDirection.ltr,
      maxLines: 1,
    )..layout();
    canvas.save();
    canvas.clipRect(r);
    canvas.translate(r.center.dx, r.center.dy);
    canvas.rotate(-math.pi / 9);
    final reach = r.longestSide * 0.75;
    var row = 0;
    for (var y = -reach; y < reach; y += size * 3.1, row++) {
      for (var x = -reach - (row.isOdd ? p.width * 0.6 : 0); x < reach; x += p.width + size * 2.2) {
        p.paint(canvas, Offset(x, y));
      }
    }
    canvas.restore();
    p.dispose();
  }
}
