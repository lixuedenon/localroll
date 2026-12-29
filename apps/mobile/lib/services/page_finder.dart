// apps/mobile/lib/services/page_finder.dart
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:image/image.dart' as img;

/// Paper in a photo, for phones without a scanner of their own (Android
/// without Google services, beta.240): its four corners are looked for, and
/// the page is straightened. All on the phone, no extra library.
abstract final class PageFinder {
  /// The corners found in the photo at [path] — top left, top right, bottom
  /// right, bottom left, as parts (0–1) of the upright photo — or null.
  static Future<List<math.Point<double>>?> find(String path) => Isolate.run(() {
        final im = _load(path, 480);
        return im == null ? null : findIn(im);
      });

  /// The page inside [corners] (0–1), straightened, as a JPEG at [out].
  /// [clean]: the paper made evenly white (off for photos of things).
  static Future<bool> straighten(String path, List<math.Point<double>> corners, String out, {bool clean = true}) => Isolate.run(() {
        final im = _load(path, 0);
        if (im == null) return false;
        var page = warp(im, corners);
        if (clean) page = whiten(page);
        File(out).writeAsBytesSync(img.encodeJpg(page, quality: 90));
        return true;
      });

  static img.Image? _load(String path, int side) {
    var im = img.decodeImage(File(path).readAsBytesSync());
    if (im == null) return null;
    im = img.bakeOrientation(im);
    if (side > 0 && math.max(im.width, im.height) > side) {
      im = im.width >= im.height
          ? img.copyResize(im, width: side, interpolation: img.Interpolation.average)
          : img.copyResize(im, height: side, interpolation: img.Interpolation.average);
    }
    return im;
  }

  /// See [find]. How: strong edges → the straight lines most of them lie on
  /// (Hough) → of all pairs of "standing" and "lying" lines the four-sided
  /// shape that is large and really has edges along its sides.
  static List<math.Point<double>>? findIn(img.Image im) {
    final w = im.width, h = im.height;
    if (w < 40 || h < 40) return null;
    // Grey, a little blurred (paper grain, print).
    var g = Float64List(w * h);
    for (final p in im) {
      g[p.y * w + p.x] = 0.299 * p.r + 0.587 * p.g + 0.114 * p.b;
    }
    g = _blur(_blur(g, w, h, 2), w, h, 2);
    // Edges (Sobel), strongest across their own direction only.
    final gx = Float64List(w * h), gy = Float64List(w * h), mag = Float64List(w * h);
    for (var y = 1; y < h - 1; y++) {
      for (var x = 1; x < w - 1; x++) {
        final i = y * w + x;
        final a = g[i - w - 1], b = g[i - w], c = g[i - w + 1], d = g[i - 1], e = g[i + 1], f = g[i + w - 1], k = g[i + w], l = g[i + w + 1];
        gx[i] = c + 2 * e + l - a - 2 * d - f;
        gy[i] = f + 2 * k + l - a - 2 * b - c;
        mag[i] = math.sqrt(gx[i] * gx[i] + gy[i] * gy[i]);
      }
    }
    final sorted = Float64List.fromList(mag)..sort();
    // Light paper on a light desk has weak edges: looked for again with less
    // asked of them when the strongest alone show no sheet.
    for (final part in const [0.90, 0.78, 0.64]) {
      final q = _four(w, h, gx, gy, mag, math.max(12.0, sorted[(sorted.length * part).floor()]));
      if (q != null) return [for (final p in q) math.Point((p.x / w).clamp(0.0, 1.0), (p.y / h).clamp(0.0, 1.0))];
    }
    return null;
  }

  static List<math.Point<double>>? _four(int w, int h, Float64List gx, Float64List gy, Float64List mag, double strong) {
    final edge = Uint8List(w * h);
    for (var y = 2; y < h - 2; y++) {
      for (var x = 2; x < w - 2; x++) {
        final i = y * w + x;
        if (mag[i] < strong) continue;
        final across = gx[i].abs() > gy[i].abs() ? 1 : w;
        if (mag[i] >= mag[i - across] && mag[i] >= mag[i + across]) edge[i] = 1;
      }
    }
    // Lines: angle in whole degrees, distance in pixels; each edge point
    // votes only near its own direction.
    final diag = math.sqrt(w * w + h * h).ceil();
    final cosT = [for (var t = 0; t < 180; t++) math.cos(t * math.pi / 180)];
    final sinT = [for (var t = 0; t < 180; t++) math.sin(t * math.pi / 180)];
    final acc = Int32List(180 * (2 * diag + 1));
    for (var y = 2; y < h - 2; y++) {
      for (var x = 2; x < w - 2; x++) {
        final i = y * w + x;
        if (edge[i] == 0) continue;
        final dir = (math.atan2(gy[i], gx[i]) * 180 / math.pi).round();
        for (var t = dir - 6; t <= dir + 6; t++) {
          final tt = (t % 180 + 180) % 180;
          final r = (x * cosT[tt] + y * sinT[tt]).round() + diag;
          acc[tt * (2 * diag + 1) + r]++;
        }
      }
    }
    List<(int, double, double)> best(bool standing) {
      final out = <(int, double, double)>[];
      final least = (standing ? h : w) * 0.14;
      final taken = <(double, double)>[];
      final all = <(int, int, int)>[];
      for (var t = 0; t < 180; t++) {
        final up = t <= 45 || t >= 135;
        if (up != standing) continue;
        for (var r = 0; r <= 2 * diag; r++) {
          final v = acc[t * (2 * diag + 1) + r];
          if (v >= least) all.add((v, t, r - diag));
        }
      }
      all.sort((a, b) => b.$1.compareTo(a.$1));
      for (final (v, t, r) in all) {
        // Lines through nearly the same place count once: compared by where
        // they cross the middle and the two ends of the picture.
        final (double, double) at;
        if (standing) {
          if (cosT[t].abs() < 0.3) continue;
          at = (r / cosT[t], (r - h * sinT[t]) / cosT[t]);
        } else {
          if (sinT[t].abs() < 0.3) continue;
          at = (r / sinT[t], (r - w * cosT[t]) / sinT[t]);
        }
        final near = (standing ? w : h) * 0.035;
        if (taken.any((o) => (o.$1 - at.$1).abs() < near && (o.$2 - at.$2).abs() < near)) continue;
        taken.add(at);
        out.add((v, at.$1, at.$2));
        if (out.length >= 14) break;
      }
      return out;
    }

    final v = best(true), hz = best(false);
    if (v.length < 2 || hz.length < 2) return null;
    // A standing line: x at the top and the bottom; a lying one: y left and
    // right. Where they cross:
    math.Point<double> cross((int, double, double) a, (int, double, double) b) {
      final dx = (a.$3 - a.$2) / h, dy = (b.$3 - b.$2) / w;
      final y = (b.$2 + dy * a.$2) / (1 - dy * dx);
      return math.Point(a.$2 + dx * y, y);
    }

    // How much of the side from [a] to [b] has an edge on it.
    double along(math.Point<double> a, math.Point<double> b) {
      final n = math.max(8, a.distanceTo(b).round());
      final nx = (b.y - a.y) / n, ny = -(b.x - a.x) / n;
      var hit = 0, all = 0;
      for (var i = n ~/ 20; i <= n - n ~/ 20; i++) {
        final x = a.x + (b.x - a.x) * i / n, y = a.y + (b.y - a.y) * i / n;
        all++;
        for (var k = -2; k <= 2; k++) {
          final px = (x + nx * k).round(), py = (y + ny * k).round();
          if (px >= 0 && py >= 0 && px < w && py < h && edge[py * w + px] == 1) {
            hit++;
            break;
          }
        }
      }
      return hit / math.max(1, all);
    }

    List<math.Point<double>>? found;
    var top = 0.0;
    for (var i = 0; i < v.length; i++) {
      for (var j = 0; j < v.length; j++) {
        if (i == j || v[i].$2 + v[i].$3 >= v[j].$2 + v[j].$3) continue;
        for (var k = 0; k < hz.length; k++) {
          for (var l = 0; l < hz.length; l++) {
            if (k == l || hz[k].$2 + hz[k].$3 >= hz[l].$2 + hz[l].$3) continue;
            final q = [cross(v[i], hz[k]), cross(v[j], hz[k]), cross(v[j], hz[l]), cross(v[i], hz[l])];
            final m = math.max(w, h) * 0.02;
            if (q.any((p) => p.x < -m || p.y < -m || p.x > w + m || p.y > h + m)) continue;
            if (!_convex(q)) continue;
            final area = _area(q) / (w * h);
            if (area < 0.12) continue;
            // Opposite sides not too different: a sheet seen from an angle.
            final s = [for (var n = 0; n < 4; n++) q[n].distanceTo(q[(n + 1) % 4])];
            if (math.min(s[0], s[2]) < 0.45 * math.max(s[0], s[2]) || math.min(s[1], s[3]) < 0.45 * math.max(s[1], s[3])) continue;
            final sides = [for (var n = 0; n < 4; n++) along(q[n], q[(n + 1) % 4])];
            final worst = sides.reduce(math.min), mean = sides.reduce((a, b) => a + b) / 4;
            if (worst < 0.35 || mean < 0.55) continue;
            final score = (mean + worst) * math.sqrt(area);
            if (score > top) {
              top = score;
              found = q;
            }
          }
        }
      }
    }
    return found;
  }

  static double _area(List<math.Point<double>> q) {
    var a = 0.0;
    for (var i = 0; i < q.length; i++) {
      final p = q[i], n = q[(i + 1) % q.length];
      a += p.x * n.y - n.x * p.y;
    }
    return a.abs() / 2;
  }

  static bool _convex(List<math.Point<double>> q) {
    for (var i = 0; i < 4; i++) {
      final a = q[i], b = q[(i + 1) % 4], c = q[(i + 2) % 4];
      if ((b.x - a.x) * (c.y - b.y) - (b.y - a.y) * (c.x - b.x) <= 0) return false;
    }
    return true;
  }

  static Float64List _blur(Float64List s, int w, int h, int r) {
    final t = Float64List(w * h), o = Float64List(w * h);
    for (var y = 0; y < h; y++) {
      for (var x = 0; x < w; x++) {
        var a = 0.0;
        for (var k = -r; k <= r; k++) {
          a += s[y * w + (x + k).clamp(0, w - 1)];
        }
        t[y * w + x] = a / (2 * r + 1);
      }
    }
    for (var y = 0; y < h; y++) {
      for (var x = 0; x < w; x++) {
        var a = 0.0;
        for (var k = -r; k <= r; k++) {
          a += t[(y + k).clamp(0, h - 1) * w + x];
        }
        o[y * w + x] = a / (2 * r + 1);
      }
    }
    return o;
  }

  /// The four-sided [c] (0–1) of [im] pulled into a rectangle.
  static img.Image warp(img.Image im, List<math.Point<double>> c, {int maxSide = 3000}) {
    final q = [for (final p in c) math.Point(p.x * (im.width - 1), p.y * (im.height - 1))];
    var w = math.max(q[0].distanceTo(q[1]), q[3].distanceTo(q[2]));
    var h = math.max(q[0].distanceTo(q[3]), q[1].distanceTo(q[2]));
    final k = math.min(1.0, maxSide / math.max(w, h));
    w = math.max(8, w * k);
    h = math.max(8, h * k);
    final ow = w.round(), oh = h.round();
    // The square (0–1) to the four points: x = (a·u + b·v + c) / (g·u + h·v + 1).
    final dx1 = q[1].x - q[2].x, dx2 = q[3].x - q[2].x, dx3 = q[0].x - q[1].x + q[2].x - q[3].x;
    final dy1 = q[1].y - q[2].y, dy2 = q[3].y - q[2].y, dy3 = q[0].y - q[1].y + q[2].y - q[3].y;
    final det = dx1 * dy2 - dx2 * dy1;
    final pg = det == 0 ? 0.0 : (dx3 * dy2 - dx2 * dy3) / det, ph = det == 0 ? 0.0 : (dx1 * dy3 - dx3 * dy1) / det;
    final pa = q[1].x - q[0].x + pg * q[1].x, pb = q[3].x - q[0].x + ph * q[3].x, pc = q[0].x;
    final pd = q[1].y - q[0].y + pg * q[1].y, pe = q[3].y - q[0].y + ph * q[3].y, pf = q[0].y;
    final src = im.convert(format: img.Format.uint8, numChannels: 3);
    final s = src.data!.toUint8List(), sw = src.width, sh = src.height;
    final o = Uint8List(ow * oh * 3);
    var at = 0;
    for (var y = 0; y < oh; y++) {
      final v = (y + 0.5) / oh;
      for (var x = 0; x < ow; x++) {
        final u = (x + 0.5) / ow;
        final z = pg * u + ph * v + 1;
        final fx = ((pa * u + pb * v + pc) / z).clamp(0.0, sw - 1.001), fy = ((pd * u + pe * v + pf) / z).clamp(0.0, sh - 1.001);
        final ix = fx.floor(), iy = fy.floor();
        final ax = fx - ix, ay = fy - iy;
        final i = (iy * sw + ix) * 3, j = i + sw * 3;
        for (var n = 0; n < 3; n++) {
          final t = s[i + n] * (1 - ax) + s[i + 3 + n] * ax;
          final b = s[j + n] * (1 - ax) + s[j + 3 + n] * ax;
          o[at++] = (t * (1 - ay) + b * ay).round();
        }
      }
    }
    return img.Image.fromBytes(width: ow, height: oh, bytes: o.buffer, numChannels: 3);
  }

  /// Shadows evened out: each place is measured against the paper around it
  /// (the lightest in a small field), so the paper is white and colours stay.
  static img.Image whiten(img.Image im) {
    const cells = 24;
    final w = im.width, h = im.height;
    final cw = math.max(1, (w / cells).ceil()), ch = math.max(1, (h / cells).ceil());
    final nx = (w / cw).ceil(), ny = (h / ch).ceil();
    final src = im.convert(format: img.Format.uint8, numChannels: 3);
    final s = src.data!.toUint8List();
    var paper = Float64List(nx * ny);
    for (var cy = 0; cy < ny; cy++) {
      for (var cx = 0; cx < nx; cx++) {
        final hist = Int32List(256);
        var n = 0;
        for (var y = cy * ch; y < math.min(h, (cy + 1) * ch); y += 2) {
          for (var x = cx * cw; x < math.min(w, (cx + 1) * cw); x += 2) {
            final i = (y * w + x) * 3;
            hist[(s[i] * 77 + s[i + 1] * 150 + s[i + 2] * 29) >> 8]++;
            n++;
          }
        }
        var left = (n * 0.15).ceil(), lum = 255;
        while (lum > 0 && (left -= hist[lum]) > 0) {
          lum--;
        }
        paper[cy * nx + cx] = lum.toDouble();
      }
    }
    // A field full of print or a picture is not paper: at least nearly as
    // light as its neighbours.
    for (var round = 0; round < 2; round++) {
      final p = Float64List.fromList(paper);
      for (var y = 0; y < ny; y++) {
        for (var x = 0; x < nx; x++) {
          var m = 0.0;
          for (var dy = -1; dy <= 1; dy++) {
            for (var dx = -1; dx <= 1; dx++) {
              m = math.max(m, paper[(y + dy).clamp(0, ny - 1) * nx + (x + dx).clamp(0, nx - 1)]);
            }
          }
          p[y * nx + x] = math.max(paper[y * nx + x], m * 0.92);
        }
      }
      paper = p;
    }
    final o = Uint8List(w * h * 3);
    for (var y = 0; y < h; y++) {
      final fy = ((y + 0.5) / ch - 0.5).clamp(0.0, ny - 1.0);
      final y0 = fy.floor(), y1 = math.min(ny - 1, y0 + 1), ay = fy - y0;
      for (var x = 0; x < w; x++) {
        final fx = ((x + 0.5) / cw - 0.5).clamp(0.0, nx - 1.0);
        final x0 = fx.floor(), x1 = math.min(nx - 1, x0 + 1), ax = fx - x0;
        final a = paper[y0 * nx + x0] * (1 - ax) + paper[y0 * nx + x1] * ax;
        final b = paper[y1 * nx + x0] * (1 - ax) + paper[y1 * nx + x1] * ax;
        // Never more than about twice as light: a dark page stays dark.
        final k = math.min(2.2, 250 / math.max(1.0, a * (1 - ay) + b * ay));
        final i = (y * w + x) * 3;
        for (var n = 0; n < 3; n++) {
          o[i + n] = math.min(255, (s[i + n] * k).round());
        }
      }
    }
    return img.Image.fromBytes(width: w, height: h, bytes: o.buffer, numChannels: 3);
  }
}
