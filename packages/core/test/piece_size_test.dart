// packages/core/test/piece_size_test.dart
import 'package:localroll_core/localroll_core.dart';
import 'package:test/test.dart';

const mb = 1024 * 1024;

/// Sends 150 MB: every piece waits [wait] seconds, then [line] bytes/s.
/// Returns the whole time and the size at the end.
(double, int) send(double wait, double line, {double Function(int i)? wobble}) {
  var now = DateTime(2026);
  final p = PieceSize(most: 8 * mb, now: () => now);
  var left = 150 * mb, i = 0;
  var secs = 0.0;
  while (left > 0) {
    final n = p.size < left ? p.size : left;
    final t = (wait + n / line) * (wobble?.call(i++) ?? 1);
    now = now.add(Duration(microseconds: (t * 1e6).round()));
    secs += t;
    left -= n;
    p.took(n, Duration(microseconds: (t * 1e6).round()));
  }
  return (secs, p.size);
}

void main() {
  test('a wait with every piece: never ends in tiny pieces', () {
    for (final wait in [0.05, 0.5, 1.0, 2.0, 3.0, 5.0]) {
      for (final line in [2.5e6, 8e6, 40e6]) {
        final best = 150 * mb / (8 * mb) * wait + 150 * mb / line;
        final (secs, _) = send(wait, line);
        expect(secs, lessThan(best * 1.8 + 15), reason: 'wait $wait line $line: $secs s, best $best s');
      }
    }
  });

  test('one photo over a slow line: the bar moves several times (beta.228)', () {
    final p = PieceSize(most: 8 * mb);
    var left = 4 * mb, steps = 0;
    while (left > 0) {
      final n = p.size < left ? p.size : left;
      p.took(n, Duration(milliseconds: 120 + n ~/ 1000)); // 1 MB/s
      left -= n;
      steps++;
    }
    expect(steps, greaterThanOrEqualTo(4));
  });

  test('uneven times do not pull it down either', () {
    double w(int i) => const [1.0, 0.6, 1.7, 0.8, 1.3, 2.2, 0.7][i % 7];
    for (final wait in [1.0, 3.0]) {
      final best = 150 * mb / (8 * mb) * wait + 150 * mb / 2.5e6;
      final (secs, _) = send(wait, 2.5e6, wobble: w);
      expect(secs, lessThan(best * 3), reason: 'wait $wait: $secs s, best $best s');
    }
  });

  test('a slow line without waits: small pieces, no speed lost', () {
    final (secs, size) = send(0.05, 100e3);
    expect(size, lessThanOrEqualTo(mb));
    expect(secs, lessThan(150 * mb / 100e3 * 1.3));
  });

  test('the speed shown is the one of the last seconds', () {
    var now = DateTime(2026);
    final s = RecentSpeed(now: () => now);
    var got = 0;
    s.add(0);
    for (var i = 0; i < 60; i++) {
      now = now.add(const Duration(seconds: 1));
      s.add(got += 1000000);
    }
    expect(s.value, closeTo(1000000, 1000));
    for (var i = 0; i < 6; i++) {
      now = now.add(const Duration(seconds: 3));
      s.add(got += 240000);
    }
    expect(s.value, closeTo(80000, 2000));
    // Nothing more: it sinks.
    now = now.add(const Duration(seconds: 60));
    expect(s.value, lessThan(20000));
  });
}
