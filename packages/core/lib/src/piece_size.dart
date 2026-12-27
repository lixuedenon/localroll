// packages/core/lib/src/piece_size.dart

/// How much of a file is sent at a time. Small pieces make the progress
/// move and a break cheap; but every piece also costs a wait of its own
/// (the way there and back, the other PC's disk). Until beta.222 a piece
/// was always "2 seconds' worth": where that wait alone took 2-3 seconds,
/// pieces shrank to the smallest and the speed with them (150 MB in ten
/// minutes over a good Wi-Fi).
///
/// Now: smaller only as long as that costs no speed. The first ones are
/// small (beta.228): over a slow line one photo was a single piece, and the
/// sender's bar stood at 0 % until all of it was there.
class PieceSize {
  PieceSize({required this.most, DateTime Function()? now}) : _now = now ?? DateTime.now;

  /// Never more than this at a time.
  final int most;
  final DateTime Function() _now;

  static const int least = 256 * 1024;

  int _size = least;
  int get size => _size > most ? most : _size;

  /// Bytes per second seen with each size, and when.
  final Map<int, (double, DateTime)> _seen = {};

  double? _rate(int size) {
    final r = _seen[size];
    // The line may be another one by now.
    return r == null || _now().difference(r.$2) > const Duration(seconds: 40) ? null : r.$1;
  }

  /// A piece of [bytes] took [time], everything included.
  void took(int bytes, Duration time) {
    // The end of a file says nothing about this size.
    if (bytes < size) return;
    final ms = time.inMilliseconds < 1 ? 1 : time.inMilliseconds;
    final rate = bytes * 1000 / ms;
    final before = _rate(size);
    // One odd piece does not decide.
    _seen[size] = (before == null ? rate : (before + rate) / 2, _now());
    final here = _rate(size)!;
    final up = size * 2, down = size ~/ 2;
    if (up <= most) {
      final more = _rate(up);
      // Quick; or not known (any more) whether more at a time is faster.
      if (ms < 1000 || (more == null ? ms < 8000 : more > here * 1.25)) {
        _size = up;
        return;
      }
    }
    if (ms > 1500 && down >= least) {
      final less = _rate(down);
      // Smaller as long as it is as fast; unknown: tried when this is slow.
      if (less == null ? ms > 4000 : less * 1.25 >= here) _size = down;
    }
  }
}

/// The speed now, not the average since the start: that one still said
/// 517 KB/s when hardly anything moved any more (beta.222).
class RecentSpeed {
  RecentSpeed({DateTime Function()? now}) : _now = now ?? DateTime.now;

  final DateTime Function() _now;
  final List<(DateTime, int)> _at = [];

  static const Duration window = Duration(seconds: 8);

  void clear() => _at.clear();

  /// [bytes] have arrived in all.
  void add(int bytes) {
    final now = _now();
    if (_at.isNotEmpty && bytes < _at.last.$2) _at.clear();
    if (_at.isNotEmpty && _at.last.$2 == bytes) return;
    _at.add((now, bytes));
    // One older than the window stays: from there on is counted.
    while (_at.length > 2 && now.difference(_at[1].$1) > window) {
      _at.removeAt(0);
    }
  }

  /// Bytes per second; null: not known yet. Sinks while nothing arrives.
  double? get value {
    if (_at.length < 2) return null;
    final ms = _now().difference(_at.first.$1).inMilliseconds;
    return ms < 300 ? null : (_at.last.$2 - _at.first.$2) * 1000 / ms;
  }
}
