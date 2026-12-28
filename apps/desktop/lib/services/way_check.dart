// apps/desktop/lib/services/way_check.dart
import 'dart:convert';
import 'dart:io';

/// How this PC's own way to the router is, right now (beta.234). Found by
/// hand once: a transfer at 0.9 MB/s, both PCs with a strong Wi-Fi, and one
/// of them took 1.2 seconds to its router while the other took 3 ms.
class WayState {
  const WayState({this.avg, this.max, this.lost = 0, this.asked = 0, this.wifi, this.about = '', this.diskSlow = false});

  /// Milliseconds to the router and back; null: not known.
  final int? avg;
  final int? max;
  final int lost;
  final int asked;

  /// Over Wi-Fi; null: Windows does not say.
  final bool? wifi;

  /// Band, link speed, signal (for the log).
  final String about;

  /// Writing what arrives took long a moment ago.
  final bool diskSlow;

  /// So slow that it is felt (a home router answers in a few ms).
  bool get bad => (avg ?? 0) >= 80;

  Map<String, dynamic> toJson() => {
        'avg': ?avg,
        'max': ?max,
        'lost': lost,
        'asked': asked,
        'wifi': ?wifi,
        'about': about,
        'disk': diskSlow,
      };

  static WayState? fromJson(Map<String, dynamic> j) {
    int? n(String k) => j[k] is num ? (j[k] as num).toInt() : null;
    return WayState(
      avg: n('avg'),
      max: n('max'),
      lost: n('lost') ?? 0,
      asked: n('asked') ?? 0,
      wifi: j['wifi'] is bool ? j['wifi'] as bool : null,
      about: j['about'] is String ? j['about'] as String : '',
      diskSlow: j['disk'] == true,
    );
  }

  WayState withDisk(bool slow) =>
      WayState(avg: avg, max: max, lost: lost, asked: asked, wifi: wifi, about: about, diskSlow: slow);

  @override
  String toString() => '${avg == null ? 'router not known' : 'router $avg ms, at most $max ms, $lost of $asked lost'}'
      '${about.isEmpty ? '' : ' ($about)'}${diskSlow ? ', disk slow' : ''}';
}

/// Where a slow transfer is slow.
enum SlowAt { here, there, both, disk }

/// Named only when it is clear: one PC is slow to its router and the other
/// much less so.
SlowAt? slowAt(WayState here, WayState? there) {
  final a = here.avg ?? 0, b = there?.avg ?? 0;
  final otherBad = there != null && there.bad;
  if (here.bad && otherBad) {
    if (a > b * 4) return SlowAt.here;
    if (b > a * 4) return SlowAt.there;
    return SlowAt.both;
  }
  // Without word from the other one it may be the router itself.
  if (here.bad) return there?.avg == null ? null : SlowAt.here;
  if (otherBad) return here.avg == null ? null : SlowAt.there;
  if (there != null && there.diskSlow) return SlowAt.disk;
  return null;
}

class WayCheck {
  WayCheck._();
  static final WayCheck instance = WayCheck._();

  Future<WayState>? _now;
  WayState? _last;
  DateTime _at = DateTime.fromMillisecondsSinceEpoch(0);

  /// Takes some seconds; asked again within [fresh]: the same answer.
  Future<WayState> look({Duration fresh = const Duration(seconds: 20)}) {
    final last = _last;
    if (last != null && DateTime.now().difference(_at) < fresh) return Future.value(last);
    return _now ??= _look().then((v) {
      _last = v;
      _at = DateTime.now();
      return v;
    }).whenComplete(() => _now = null);
  }

  static Future<WayState> _look() async {
    if (!Platform.isWindows) return const WayState();
    final wifi = await _run('netsh', ['wlan', 'show', 'interfaces']);
    final (on, about) = wifiOf(wifi);
    final gw = gatewayOf(await _run('route', ['print', '0.0.0.0']));
    if (gw == null) return WayState(wifi: on, about: about);
    const asked = 6;
    final (avg, max, lost) = pingOf(await _run('ping', ['-n', '$asked', '-w', '3000', gw]), asked);
    return WayState(avg: avg, max: max, lost: avg == null ? 0 : lost, asked: avg == null ? 0 : asked, wifi: on, about: about);
  }

  static Future<String> _run(String exe, List<String> args) async {
    try {
      final r = await Process.run(exe, args, stdoutEncoding: latin1).timeout(const Duration(seconds: 30));
      return '${r.stdout}';
    } catch (_) {
      return '';
    }
  }

  /// The router's address (in any language of Windows): the line of the
  /// default way with the smallest cost.
  static String? gatewayOf(String out) {
    String? best;
    var cost = 1 << 30;
    final line = RegExp(r'^\s*0\.0\.0\.0\s+0\.0\.0\.0\s+(\d+\.\d+\.\d+\.\d+)\s+\d+\.\d+\.\d+\.\d+\s+(\d+)\s*$', multiLine: true);
    for (final m in line.allMatches(out.replaceAll('\r', ''))) {
      final c = int.parse(m[2]!);
      if (c < cost) {
        cost = c;
        best = m[1];
      }
    }
    return best;
  }

  /// (average, longest, lost). Only its answers say TTL=, in all languages.
  static (int?, int?, int) pingOf(String out, int asked) {
    final ms = [
      for (final l in out.split('\n'))
        if (l.contains('TTL='))
          if (RegExp(r'[=<]\s*(\d+)\s*ms').firstMatch(l) case final m?) int.parse(m[1]!),
    ];
    if (ms.isEmpty) return (null, null, asked);
    return ((ms.reduce((a, b) => a + b) / ms.length).round(), ms.reduce((a, b) => a > b ? a : b), (asked - ms.length).clamp(0, asked));
  }

  /// Is it on a Wi-Fi, and how: "5 GHz, 866.7 / 866.7 Mbps, 100%".
  static (bool?, String) wifiOf(String out) {
    if (out.trim().isEmpty) return (null, '');
    final band = RegExp(r'(\d(?:\.\d)?)\s*GHz').firstMatch(out)?[1];
    final speeds = [
      for (final l in out.split('\n'))
        if (l.contains('Mbps'))
          if (RegExp(r':\s*([\d.,]+)\s*$').firstMatch(l.trimRight()) case final m?) m[1]!,
    ];
    final signal = RegExp(r':\s*(\d+)%').firstMatch(out)?[1];
    if (band == null && speeds.isEmpty && signal == null) return (null, '');
    return (
      true,
      [if (band != null) '$band GHz', if (speeds.isNotEmpty) '${speeds.take(2).join(' / ')} Mbps', if (signal != null) '$signal%'].join(', '),
    );
  }
}
