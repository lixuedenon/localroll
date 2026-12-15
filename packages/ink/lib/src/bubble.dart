// packages/ink/lib/src/bubble.dart
import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'ink_mark.dart';

/// Callout bubbles: a box (square, rounded, cloud, oval, thought) with a
/// tail pointing somewhere, words inside. points: two corners of the box,
/// then the tail's tip (0–1 of the picture). The screen pen (overlay.cpp)
/// draws them with the same numbers.
class Bubbles {
  Bubbles._();

  static const int square = 0, round = 1, cloud = 2, oval = 3, thought = 4;
  static const int kinds = 5;

  /// Fill: none, see-through, solid.
  static const int fillNone = 0, fillHalf = 1, fillSolid = 2;

  /// The box (pixels).
  static Rect body(List<Offset> px) => Rect.fromPoints(px[0], px[1]);

  /// Where the tail starts: the box's edge on the way to [tip].
  static Offset edge(Rect r, int kind, Offset tip) {
    final c = r.center, v = tip - c;
    final hw = math.max(r.width / 2, 0.5), hh = math.max(r.height / 2, 0.5);
    if (v.distance < 1e-6) return c;
    final double s;
    if (kind == square || kind == round) {
      s = math.min(v.dx.abs() < 1e-6 ? double.infinity : hw / v.dx.abs(), v.dy.abs() < 1e-6 ? double.infinity : hh / v.dy.abs());
    } else {
      s = 1 / math.sqrt((v.dx / hw) * (v.dx / hw) + (v.dy / hh) * (v.dy / hh));
    }
    return c + v * math.min(s, 1.0);
  }

  /// The tip is outside the box (else no tail).
  static bool tailShows(Rect r, int kind, Offset tip) => (tip - r.center).distance > (edge(r, kind, tip) - r.center).distance + 2;

  /// The default tip for a new bubble: down and to the left of the box.
  static Offset defaultTip(Offset a, Offset b) {
    final r = Rect.fromPoints(a, b);
    return Offset(r.left + r.width * 0.25, r.bottom + r.height * 0.55);
  }

  static Path _cloud(Rect r) {
    final c = r.center, hw = r.width / 2, hh = r.height / 2, m = math.min(r.width, r.height);
    final per = math.pi * (hw + hh);
    final n = (per / math.max(m * 0.32, 1)).round().clamp(8, 28);
    final path = Path();
    for (var k = 0; k <= n; k++) {
      final a = 2 * math.pi * k / n;
      final p = Offset(c.dx + hw * math.cos(a), c.dy + hh * math.sin(a));
      if (k == 0) {
        path.moveTo(p.dx, p.dy);
        continue;
      }
      final am = 2 * math.pi * (k - 0.5) / n;
      final q = Offset(c.dx + hw * 1.18 * math.cos(am), c.dy + hh * 1.18 * math.sin(am));
      path.quadraticBezierTo(q.dx, q.dy, p.dx, p.dy);
    }
    return path..close();
  }

  /// The whole outline: box and tail as one shape (thought bubbles: the box,
  /// and their little circles in [dots]).
  static Path outline(Rect r, int kind, Offset tip, {List<Rect>? dots}) {
    final m = math.min(r.width, r.height);
    final Path box = switch (kind) {
      round => Path()..addRRect(RRect.fromRectAndRadius(r, Radius.circular(m * 0.22))),
      cloud => _cloud(r),
      oval || thought => Path()..addOval(r),
      _ => Path()..addRect(r),
    };
    if (!tailShows(r, kind, tip)) return box;
    final e = edge(r, kind, tip);
    if (kind == thought) {
      final d = tip - e;
      for (final (f, k) in const [(0.3, 0.10), (0.65, 0.065), (1.0, 0.04)]) {
        final p = e + d * f, rad = math.max(m * k, 2.0);
        dots?.add(Rect.fromCircle(center: p, radius: rad));
      }
      return box;
    }
    final v = tip - r.center;
    final u = v / v.distance;
    final n = Offset(-u.dy, u.dx);
    final bw = math.max(m * 0.14, 3.0);
    final bc = e - u * (bw * 1.2);
    final tail = Path()
      ..moveTo((bc + n * bw).dx, (bc + n * bw).dy)
      ..lineTo(tip.dx, tip.dy)
      ..lineTo((bc - n * bw).dx, (bc - n * bw).dy)
      ..close();
    return Path.combine(PathOperation.union, box, tail);
  }

  /// Where the words go inside the box.
  static Rect textArea(Rect r, int kind) => kind == square || kind == round ? r.deflate(math.min(r.width, r.height) * 0.12) : Rect.fromCenter(center: r.center, width: r.width * 0.68, height: r.height * 0.62);

  /// The words, as big as fits the box.
  static TextPainter words(InkMark i, Rect r) {
    final area = textArea(r, i.bubble);
    final text = (i.text ?? '').isEmpty ? ' ' : i.text!;
    final lines = '\n'.allMatches(text).length + 1;
    var fs = math.max(area.height / (lines * 1.3), 8.0);
    TextPainter lay(double size) => TextPainter(
          text: TextSpan(
            text: text,
            style: TextStyle(color: textColor(i), fontSize: size, fontWeight: FontWeight.w600, height: 1.2),
          ),
          textAlign: TextAlign.center,
          textDirection: TextDirection.ltr,
        )..layout();
    var tp = lay(fs);
    if (tp.width > area.width && tp.width > 0) {
      fs = math.max(fs * area.width / tp.width, 8.0);
      tp = lay(fs);
    }
    return tp;
  }

  /// Solid: black or white, whichever shows; else the bubble's colour.
  static Color textColor(InkMark i) {
    final own = i.textColor;
    if (own != null) return Color(own);
    final c = Color(i.color);
    if (i.fill != fillSolid) return c;
    return c.computeLuminance() > 0.6 ? const Color(0xFF111111) : const Color(0xFFFFFFFF);
  }

  /// Fill paint (null: none).
  static Paint? fillPaint(InkMark i) {
    if (i.fill == fillNone) return null;
    final c = Color(i.color);
    return Paint()
      ..color = c.withValues(alpha: c.a * (i.fill == fillHalf ? 0.3 : 1.0))
      ..style = PaintingStyle.fill
      ..isAntiAlias = true;
  }
}
