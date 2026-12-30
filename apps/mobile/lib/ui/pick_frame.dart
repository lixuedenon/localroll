// apps/mobile/lib/ui/pick_frame.dart
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:localroll_ink/localroll_ink.dart';

/// What is picked on a picture or page: a frame with one round grip. One
/// finger on the grip makes it larger, smaller and turns it (beta.247).
class PickFrame extends CustomPainter {
  PickFrame(this.corners, {this.grip, super.repaint});

  /// The frame's corners now (null: nothing is picked).
  final List<Offset>? Function() corners;

  /// The corner being dragged; null: the one that is best to reach.
  final int? Function()? grip;

  static const double _reach = 26;

  /// Below right, or the next corner that is on the picture.
  static int best(List<Offset> c, Size size) {
    final in_ = (Offset.zero & size).deflate(4);
    for (final i in const [2, 1, 3, 0]) {
      if (in_.contains(c[i])) return i;
    }
    return 2;
  }

  /// The grip's corner if [p] is on it. A small thing keeps its middle for
  /// moving: there the grip is only taken from outside.
  static int? at(List<Offset> c, Size size, Offset p) {
    final i = best(c, size);
    final mid = (c[0] + c[2]) / 2;
    final d = (p - c[i]).distance;
    return d <= _reach && d < (p - mid).distance ? i : null;
  }

  @override
  void paint(Canvas canvas, Size size) {
    final c = corners();
    if (c == null) return;
    const blue = Color(0xFF2F6BFF);
    final g = c[grip?.call() ?? best(c, size)];
    canvas
      ..drawPath(
          Path()..addPolygon(c, true),
          Paint()
            ..color = blue
            ..style = PaintingStyle.stroke
            ..strokeWidth = 2)
      ..drawCircle(g, 11, Paint()..color = Colors.white)
      ..drawCircle(g, 9, Paint()..color = blue);
  }

  @override
  bool shouldRepaint(PickFrame old) => true;
}

/// The grip dragged from [down] to [to] around [middle].
(double scale, double turn) gripPull(Offset middle, Offset down, Offset to) {
  final a = down - middle, b = to - middle;
  if (a.distance < 1 || b.distance < 1) return (1, 0);
  return (b.distance / a.distance, b.direction - a.direction);
}

/// Straight again when nearly so.
double nearlyStraight(double turn) {
  final q = (turn / (math.pi / 2)).round() * math.pi / 2;
  return (turn - q).abs() < 0.07 ? q : turn;
}

/// Is [p] on what is picked, its inside too?
bool insideMark(InkMark m, Size s, Offset p) => InkGeometry.box(m, s).inflate(8).contains(InkGeometry.untransform(m, s, p));

/// The middle of [m] where it is seen.
Offset middleOf(InkMark m, Size s) => InkGeometry.transform(m, s, InkGeometry.pivot(m, s));
