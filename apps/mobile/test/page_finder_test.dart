// apps/mobile/test/page_finder_test.dart
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:localroll_mobile/services/page_finder.dart';

/// A desk with a sheet of paper on it (corners [q]), with lines of "print",
/// a shadow over it and noise.
img.Image desk(List<math.Point<double>> q, {int w = 900, int h = 1200, int desk = 110, int paper = 225, int seed = 1, bool grain = true}) {
  final r = math.Random(seed);
  final im = img.Image(width: w, height: h, numChannels: 3);
  bool inside(double x, double y) {
    for (var i = 0; i < 4; i++) {
      final a = q[i], b = q[(i + 1) % 4];
      if ((b.x * w - a.x * w) * (y - a.y * h) - (b.y * h - a.y * h) * (x - a.x * w) < 0) return false;
    }
    return true;
  }

  for (final p in im) {
    var v = desk.toDouble();
    if (grain) v += 14 * math.sin(p.y / 9 + math.sin(p.x / 40)); // wood
    if (inside(p.x + 0.5, p.y + 0.5)) {
      v = paper.toDouble();
      // Print: rows of short dashes, away from the edges.
      final cx = p.x / w, cy = p.y / h;
      final inner = cx > 0.32 && cx < 0.68 && cy > 0.3 && cy < 0.7;
      if (inner && (p.y ~/ 11).isEven && (p.x ~/ 7) % 4 != 0) v = 60;
    }
    v *= 1 - 0.35 * (p.x / w); // light from the left
    v += r.nextInt(17) - 8;
    final n = v.round().clamp(0, 255);
    p.setRgb(n, n, n);
  }
  return im;
}

double off(List<math.Point<double>> a, List<math.Point<double>> b) => [for (var i = 0; i < 4; i++) a[i].distanceTo(b[i])].reduce(math.max);

void main() {
  img.Image small(img.Image im) => img.copyResize(im, height: 480, interpolation: img.Interpolation.average);

  const straight = [math.Point(0.15, 0.12), math.Point(0.86, 0.12), math.Point(0.86, 0.9), math.Point(0.15, 0.9)];
  const tilted = [math.Point(0.22, 0.10), math.Point(0.90, 0.20), math.Point(0.80, 0.93), math.Point(0.08, 0.82)];
  const seen = [math.Point(0.25, 0.2), math.Point(0.76, 0.18), math.Point(0.93, 0.88), math.Point(0.07, 0.9)];

  test('the sheet is found: straight, turned, seen from an angle, on wood, on a dark or light desk (beta.240)', () {
    for (final (name, q) in [('straight', straight), ('tilted', tilted), ('seen', seen)]) {
      for (final (d, p) in [(110, 225), (40, 235), (175, 240)]) {
        final got = PageFinder.findIn(small(desk(q, desk: d, paper: p)));
        expect(got, isNotNull, reason: '$name on $d');
        expect(off(got!, q), lessThan(0.03), reason: '$name on $d: $got');
      }
    }
  });

  test('no sheet: nothing is made up', () {
    expect(PageFinder.findIn(small(desk(const [math.Point(0.5, 0.5), math.Point(0.5, 0.5), math.Point(0.5, 0.5), math.Point(0.5, 0.5)]))), isNull);
    expect(PageFinder.findIn(img.Image(width: 300, height: 400)), isNull);
  });

  test('straightened: the paper fills the page and is evenly white, print stays dark', () async {
    final dir = Directory.systemTemp.createTempSync('lr_page');
    addTearDown(() => dir.deleteSync(recursive: true));
    final f = File('${dir.path}/a.jpg')..writeAsBytesSync(img.encodeJpg(desk(seen), quality: 95));
    final q = await PageFinder.find(f.path);
    expect(q, isNotNull);
    expect(await PageFinder.straighten(f.path, q!, '${dir.path}/b.jpg'), isTrue);
    final page = img.decodeJpg(File('${dir.path}/b.jpg').readAsBytesSync())!;
    num at(double x, double y) => page.getPixel((x * page.width).round(), (y * page.height).round()).luminance;
    for (final (x, y) in [(0.05, 0.05), (0.95, 0.05), (0.05, 0.95), (0.95, 0.95), (0.5, 0.06)]) {
      expect(at(x, y), greaterThan(225), reason: '$x $y');
    }
    var dark = 0;
    for (final p in page) {
      if (p.luminance < 130) dark++;
    }
    expect(dark / (page.width * page.height), greaterThan(0.03));
  });
}
