// apps/desktop/lib/services/web_downloads.dart
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:localroll_core/localroll_core.dart';

import '../app_services.dart';
import '../l10n/l10n.dart';
import 'bg_tasks.dart';
import 'net_helper.dart';
import 'tool_outputs.dart';

/// Where one web address stands (a finished one leaves the list: it is in
/// the tools' record then).
enum WebState { reading, ready, queued, running, failed }

/// What a download is at, as the helper (1.8.0+) tells.
class WebStep {
  WebStep(Map<String, Object?> m)
      : step = (m['step'] as num?)?.toInt() ?? 0,
        done = (m['done'] as num?)?.toInt() ?? 0,
        total = (m['total'] as num?)?.toInt() ?? 0,
        speed = (m['speed'] as num?)?.toInt() ?? 0,
        eta = (m['eta'] as num?)?.toInt() ?? -1;

  /// 1 reading, 2 downloading, 3 putting together; 0: an older helper.
  final int step;

  /// Bytes; [total] 0: the site does not say.
  final int done, total, speed;

  /// Seconds left, -1: not known.
  final int eta;
}

/// One web address on the page "Download video and audio".
class WebItem {
  WebItem(this.url);

  final String url;
  String? title, site;
  double seconds = 0;

  /// What the site offers is known.
  bool known = false;
  List<int> heights = const [];

  WebState state = WebState.reading;

  /// The reading tools are being fetched (first use): percent, else -1.
  double toolPct = -1;
  NetError? error;

  /// What was asked for (null: nothing yet).
  bool? audio;
  String fmt = 'mp3';
  int height = 1080;

  BgTask? task;

  /// Where the download is.
  WebStep? step;

  /// As it is on the site, nothing is made of it: two steps.
  int get steps => audio == true && fmt == 'orig' ? 2 : 3;
  int? _probeId;
  bool _probing = false;

  /// Sound only at this address.
  bool get soundOnly => known && heights.isEmpty;

  String get label => title ?? url;
}

/// Downloads [url] into [dir] through the network helper, as a background
/// task; the file made, null when cancelled before it began. Throws
/// [NetError].
Future<String?> webFetch(
  AppServices s, {
  required String url,
  required String title,
  required bool audio,
  required String fmt,
  required int height,
  required String dir,
  bool aside = false,
  VoidCallback? open,
  void Function(BgTask t)? started,
  void Function(WebStep s)? step,
}) async {
  Directory(dir).createSync(recursive: true);
  int? callId;
  return BgTasks.instance.run<String>(
    title: tr('nh.task', {'title': title}),
    aside: aside,
    open: open,
    job: (t) async {
      started?.call(t);
      t.cancellable(() {
        final id = callId;
        if (id != null) unawaited(s.net.cancel(id));
      });
      // No word from the helper for 2 minutes: said on the card (it can
      // still be cancelled).
      Timer? quiet;
      void heard() {
        quiet?.cancel();
        if (t.still) {
          t.still = false;
          t.note = null;
        }
        quiet = Timer(const Duration(minutes: 2), () => t.waitForUser(tr('nh.stuck')));
      }

      heard();
      try {
        final r = await s.net.call(
          'fetch',
          {'url': url, 'what': audio ? 'audio' : 'video', 'fmt': fmt, 'height': height, 'dir': dir, 'ffmpeg': s.ffmpeg.ffmpeg ?? ''},
          (pct, text) {
            heard();
            t.setProgress(pct / 100);
          },
          (id) => callId = id,
          (m) {
            final st = WebStep(m);
            if (st.step > 0) step?.call(st);
          },
        );
        return '${r['path']}';
      } finally {
        quiet?.cancel();
      }
    },
  );
}

/// The web addresses being read, waiting and downloading. Goes on when its
/// page is left; one is read and one downloaded at a time.
class WebDownloads extends ChangeNotifier {
  WebDownloads(this.s);

  final AppServices s;
  final List<WebItem> items = [];

  /// Addresses taken since the start (the clipboard's is not offered twice).
  final Set<String> _seen = {};

  /// The page is on the screen.
  bool shown = false;

  /// Opens the page (set by it).
  VoidCallback? openPage;

  bool _reading = false, _fetching = false;
  DateTime _told = DateTime(2000);

  static final _address = RegExp(r'''https?://[^\s<>"'，。、；！）】》」]+''', caseSensitive: false);

  /// The web addresses in [text], each once.
  static List<String> addressesIn(String text) => {
        for (final m in _address.allMatches(text)) m[0]!.replaceAll(RegExp(r'[.,;!]+$'), ''),
      }.where((u) => (Uri.tryParse(u)?.host ?? '').isNotEmpty).toList();

  /// Addresses to take from the clipboard by itself: only when it holds
  /// nothing but addresses (one a line, a shared title may stand beside),
  /// and never one of the home network or with a password in it.
  List<String> fromClipboard(String text) {
    if (text.length > 4000) return const [];
    final lines = [for (final l in text.split('\n')) if (l.trim().isNotEmpty) l];
    if (lines.isEmpty || lines.length > 10 || lines.any((l) => l.length > 1000 || addressesIn(l).length != 1)) return const [];
    return [for (final u in addressesIn(text)) if (!_seen.contains(u) && _public(Uri.parse(u))) u];
  }

  static bool _public(Uri u) {
    final h = u.host.toLowerCase();
    if (u.userInfo.isNotEmpty || !h.contains('.') || h.endsWith('.local') || h.endsWith('.lan')) return false;
    return InternetAddress.tryParse(h) == null;
  }

  /// Takes [urls] in: each is read at once.
  void add(List<String> urls) {
    for (final u in urls) {
      _seen.add(u);
      if (items.any((i) => i.url == u)) continue;
      items.add(WebItem(u));
    }
    notifyListeners();
    unawaited(_read());
  }

  /// Downloads [i] with the quality chosen last (may still be reading).
  void start(WebItem i, {required bool audio}) {
    i
      ..audio = audio
      ..fmt = audio ? s.settings.webAudio : 'mp4'
      ..height = audio ? 0 : s.settings.webHeight
      ..error = null
      ..state = WebState.queued;
    notifyListeners();
    unawaited(_fetch());
  }

  void retry(WebItem i) {
    i.error = null;
    if (i.audio != null) {
      i.state = WebState.queued;
      unawaited(_fetch());
    } else {
      i.state = WebState.reading;
      unawaited(_read());
    }
    notifyListeners();
  }

  /// Takes [i] off the list, stopping what is being done for it.
  void remove(WebItem i) {
    items.remove(i);
    i.task?.cancel();
    final p = i._probeId;
    if (i._probing && p != null) unawaited(s.net.cancel(p));
    // Broken off: the part that was kept goes too.
    if (i.state == WebState.failed && (i.error?.kept ?? false)) {
      unawaited(s.net.call('forget', _asked(i)).then((_) {}, onError: (Object e) => DiagLog.log('net', 'forget: $e')));
    }
    notifyListeners();
  }

  static Map<String, Object?> _asked(WebItem i) =>
      {'url': i.url, 'what': i.audio! ? 'audio' : 'video', 'fmt': i.fmt, 'height': i.height};

  Future<void> _read() async {
    if (_reading) return;
    _reading = true;
    try {
      while (true) {
        final i = items.where((x) => x.state == WebState.reading && !x.known).firstOrNull;
        if (i == null) break;
        i._probing = true;
        try {
          final r = await s.net.call('probe', {'url': i.url}, (pct, text) {
            if (text.isEmpty || i.toolPct.round() == pct.round()) return;
            i.toolPct = pct;
            notifyListeners();
          }, (id) => i._probeId = id);
          i
            ..title = '${r['title']}'
            ..site = '${r['site']}'
            ..seconds = (r['seconds'] as num?)?.toDouble() ?? 0
            ..heights = [for (final h in (r['heights'] as List? ?? const [])) (h as num).toInt()]
            ..known = true;
          if (i.state == WebState.reading) i.state = WebState.ready;
        } catch (e) {
          DiagLog.log('net', 'probe: $e');
          // Already asked for: the download says itself whether it works.
          if (i.state == WebState.reading) {
            i
              ..error = e is NetError ? e : NetError('$e')
              ..state = WebState.failed;
          }
        }
        i
          .._probing = false
          ..toolPct = -1;
        notifyListeners();
      }
    } finally {
      _reading = false;
    }
  }

  Future<void> _fetch() async {
    if (_fetching) return;
    _fetching = true;
    try {
      while (true) {
        final i = items.where((x) => x.state == WebState.queued).firstOrNull;
        if (i == null) break;
        i.state = WebState.running;
        notifyListeners();
        try {
          final path = await webFetch(
            s,
            url: i.url,
            title: i.label,
            audio: i.audio!,
            fmt: i.fmt,
            height: i.height,
            dir: toolsFolderOf(s) ?? '${Directory.systemTemp.path}${Platform.pathSeparator}Keepnear',
            aside: true,
            open: openPage,
            started: (t) {
              i.task = t;
              notifyListeners();
            },
            step: (st) {
              // Twice a second is enough to look at.
              final now = DateTime.now();
              final next = i.step?.step != st.step;
              if (!next && now.difference(_told) < const Duration(milliseconds: 500)) return;
              _told = now;
              i.step = st;
              notifyListeners();
            },
          );
          if (path != null) {
            await s.tools.saved([path], tool: 'web');
            DiagLog.log('net', 'got ${path.split(Platform.pathSeparator).last}');
          }
          items.remove(i);
        } catch (e) {
          if (e is NetError && e.cancelled) {
            items.remove(i);
          } else {
            DiagLog.log('net', 'fetch: $e');
            i
              ..error = e is NetError ? e : NetError('$e')
              ..state = WebState.failed;
          }
        }
        // On its page the result is seen there: no line in the corner.
        final t = i.task;
        i
          ..task = null
          ..step = null;
        if (shown && t != null) BgTasks.instance.dismiss(t);
        notifyListeners();
      }
    } finally {
      _fetching = false;
    }
  }
}
