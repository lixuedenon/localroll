// apps/desktop/lib/ui/slideshow.dart
import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:localroll_core/localroll_core.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:window_manager/window_manager.dart';

import '../app_services.dart';
import '../l10n/l10n.dart';
import '../services/library_index.dart';
import '../services/network.dart' show revealInExplorer;
import '../services/win_dialogs.dart';
import 'app_nav.dart';
import 'lr_dialog.dart';
import 'office_view.dart';
import 'text_window.dart' show isPlainTextPath;
import 'theme.dart';
import 'tools/doc_pages.dart';

/// What can be in a slideshow.
enum SlideKind { photo, video, doc }

/// One thing in the library, described for the slideshow.
class SlideItem {
  const SlideItem({
    required this.path,
    required this.kind,
    required this.when,
    required this.size,
    this.from,
    this.media,
    this.live = false,
    this.shot = false,
  });

  final String path;
  final SlideKind kind;

  /// Taken (photos, videos), else when it came.
  final DateTime when;
  final int size;

  /// Who sent it (family member / device).
  final String? from;
  final MediaItem? media;

  /// A Live Photo (its video was received too).
  final bool live;

  /// A screenshot (by its name, or a phone's PNG).
  final bool shot;

  String get name => path.split(Platform.pathSeparator).last;

  /// Can a document be shown as pages / text?
  static bool showable(String path) {
    final name = path.split(Platform.pathSeparator).last;
    return DocPages.handles(path) || OfficeViewPage.canShow(name) || isPlainTextPath(path);
  }

  static bool looksLikeScreenshot(String name, {bool fromPhone = false}) {
    final n = name.toLowerCase();
    if (const ['screenshot', 'screen shot', '截屏', '截图', '螢幕截圖', 'スクリーンショット'].any(n.contains)) return true;
    return fromPhone && n.endsWith('.png');
  }
}

enum _Date { any, today, week, month, year, last30, range }

enum _Order { oldest, newest, random }

enum _Effect { fade, slide, zoom, random, none }

enum _Video { full, first10, skip }

enum _Fit { contain, cover }

enum _Info { date, dateFrom, name, none }

/// The choices, remembered between slideshows (dataDir/slideshow.json).
class _Prefs {
  _Date date = _Date.any;
  DateTimeRange? range;
  Set<SlideKind> kinds = {SlideKind.photo, SlideKind.video};
  bool noShots = false;
  bool liveOnly = false;
  String? from;
  int? minMb;
  int? maxMb;
  int maxCount = 0; // 0: no limit
  _Order order = _Order.oldest;

  int delay = 5;
  _Effect effect = _Effect.fade;
  int speed = 1; // 0 quick, 1 middle, 2 slow
  _Video video = _Video.full;
  bool mute = true;
  int docPages = 3; // 0: all
  bool music = false;
  String? musicDir;

  /// Volumes 0–100 (beta.202), kept; and what music does while a video's
  /// own sound is on: [duckPause] pauses it, else it goes to a quarter.
  int musicVol = 60;
  int videoVol = 100;
  bool duckPause = false;
  _Fit fit = _Fit.contain;
  _Info info = _Info.date;
  bool loop = true;
  bool awake = true;

  static T _e<T extends Enum>(List<T> v, Object? n, T d) => v.where((x) => x.name == n).firstOrNull ?? d;

  Map<String, Object?> toJson() => {
        'date': date.name,
        if (range != null) 'r0': range!.start.millisecondsSinceEpoch,
        if (range != null) 'r1': range!.end.millisecondsSinceEpoch,
        'kinds': [for (final k in kinds) k.name],
        'noShots': noShots,
        'liveOnly': liveOnly,
        'from': from,
        'minMb': minMb,
        'maxMb': maxMb,
        'maxCount': maxCount,
        'order': order.name,
        'delay': delay,
        'effect': effect.name,
        'speed': speed,
        'video': video.name,
        'mute': mute,
        'docPages': docPages,
        'music': music,
        'musicDir': musicDir,
        'musicVol': musicVol,
        'videoVol': videoVol,
        'duckPause': duckPause,
        'fit': fit.name,
        'info': info.name,
        'loop': loop,
        'awake': awake,
      };

  static _Prefs fromJson(Map<String, Object?> j) {
    final p = _Prefs();
    p.date = _e(_Date.values, j['date'], _Date.any);
    final r0 = j['r0'], r1 = j['r1'];
    if (r0 is int && r1 is int) p.range = DateTimeRange(start: DateTime.fromMillisecondsSinceEpoch(r0), end: DateTime.fromMillisecondsSinceEpoch(r1));
    final k = j['kinds'];
    if (k is List) {
      final got = {for (final x in k) ?SlideKind.values.where((v) => v.name == x).firstOrNull};
      if (got.isNotEmpty) p.kinds = got;
    }
    p.noShots = j['noShots'] == true;
    p.liveOnly = j['liveOnly'] == true;
    p.from = j['from'] as String?;
    p.minMb = (j['minMb'] as num?)?.toInt();
    p.maxMb = (j['maxMb'] as num?)?.toInt();
    p.maxCount = (j['maxCount'] as num?)?.toInt() ?? 0;
    p.order = _e(_Order.values, j['order'], _Order.oldest);
    p.delay = ((j['delay'] as num?)?.toInt() ?? 5).clamp(1, 60);
    p.effect = _e(_Effect.values, j['effect'], _Effect.fade);
    p.speed = ((j['speed'] as num?)?.toInt() ?? 1).clamp(0, 2);
    p.video = _e(_Video.values, j['video'], _Video.full);
    p.mute = j['mute'] != false;
    p.docPages = (j['docPages'] as num?)?.toInt() ?? 3;
    p.music = j['music'] == true;
    p.musicDir = j['musicDir'] as String?;
    p.musicVol = ((j['musicVol'] as num?)?.toInt() ?? 60).clamp(0, 100);
    p.videoVol = ((j['videoVol'] as num?)?.toInt() ?? 100).clamp(0, 100);
    p.duckPause = j['duckPause'] == true;
    p.fit = _e(_Fit.values, j['fit'], _Fit.contain);
    p.info = _e(_Info.values, j['info'], _Info.date);
    p.loop = j['loop'] != false;
    p.awake = j['awake'] != false;
    return p;
  }

  static File _file(AppServices s) => File('${s.settings.dataDir.path}${Platform.pathSeparator}slideshow.json');

  static _Prefs load(AppServices s) {
    try {
      final f = _file(s);
      if (f.existsSync()) {
        final j = jsonDecode(f.readAsStringSync());
        if (j is Map<String, Object?>) return fromJson(j);
      }
    } catch (e) {
      DiagLog.log('ui', 'slideshow choices unreadable: $e');
    }
    return _Prefs();
  }

  void save(AppServices s) {
    try {
      _file(s).writeAsStringSync(jsonEncode(toJson()));
    } catch (_) {}
  }

  Duration get change => Duration(milliseconds: const [350, 700, 1200][speed]);
}

const Set<String> _audioExt = {'mp3', 'wav', 'flac', 'm4a', 'aac', 'ogg', 'wma', 'opus'};

/// Library → 幻灯播放: which ones (like the phone's backup choices: when,
/// what kind, from whom, how big, how many, in what order — documents
/// too), then how (how long each stays, the change, videos, music…), then
/// full screen. [chosen]: the paths selected in the library (none: "the
/// selected ones" can't be picked).
Future<void> showSlideshow(BuildContext context, AppServices s, {required List<SlideItem> all, required Set<String> chosen}) async {
  final p = _Prefs.load(s);
  final list = await showLrDialog<List<SlideItem>>(
    context: context,
    builder: (_) => _Setup(s: s, all: all, chosen: chosen, p: p),
  );
  if (list == null || list.isEmpty || !context.mounted) return;
  p.save(s);
  DiagLog.log('ui', 'slideshow: ${list.length} items, ${p.delay} s each, ${p.effect.name}, music ${p.music ? 'on' : 'off'}');
  await Navigator.of(context).push(PageRouteBuilder<void>(
    opaque: true,
    pageBuilder: (_, _, _) => _SlideshowPage(s: s, items: list, p: p),
    transitionsBuilder: (_, a, _, c) => FadeTransition(opacity: a, child: c),
  ));
}

class _Setup extends StatefulWidget {
  const _Setup({required this.s, required this.all, required this.chosen, required this.p});

  final AppServices s;
  final List<SlideItem> all;
  final Set<String> chosen;
  final _Prefs p;

  @override
  State<_Setup> createState() => _SetupState();
}

class _SetupState extends State<_Setup> {
  _Prefs get p => widget.p;
  late bool _onlyChosen = widget.chosen.isNotEmpty;
  late final TextEditingController _min = TextEditingController(text: p.minMb?.toString() ?? '');
  late final TextEditingController _max = TextEditingController(text: p.maxMb?.toString() ?? '');
  late final TextEditingController _count =
      TextEditingController(text: const [0, 50, 100, 200].contains(p.maxCount) ? '' : p.maxCount.toString());
  late final List<String> _senders = () {
    final out = {for (final i in widget.all) ?i.from}.toList()..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));
    if (p.from != null && !out.contains(p.from)) p.from = null;
    return out;
  }();

  @override
  void dispose() {
    _min.dispose();
    _max.dispose();
    _count.dispose();
    super.dispose();
  }

  bool _dateOk(DateTime t) {
    final now = DateTime.now();
    final today = DateTime(now.year, now.month, now.day);
    return switch (p.date) {
      _Date.any => true,
      _Date.today => !t.isBefore(today),
      _Date.week => !t.isBefore(today.subtract(Duration(days: now.weekday - 1))),
      _Date.month => t.year == now.year && t.month == now.month,
      _Date.year => t.year == now.year,
      _Date.last30 => now.difference(t).inDays < 30,
      _Date.range => p.range == null || (!t.isBefore(p.range!.start) && t.isBefore(p.range!.end.add(const Duration(days: 1)))),
    };
  }

  List<SlideItem> _matching() {
    const mb = 1024 * 1024;
    final out = [
      for (final i in widget.all)
        if ((!_onlyChosen || widget.chosen.contains(i.path)) &&
            p.kinds.contains(i.kind) &&
            !(p.video == _Video.skip && i.kind == SlideKind.video) &&
            _dateOk(i.when) &&
            !(p.noShots && i.shot) &&
            !(p.liveOnly && !i.live) &&
            (p.from == null || i.from == p.from) &&
            (p.minMb == null || i.size >= p.minMb! * mb) &&
            (p.maxMb == null || i.size <= p.maxMb! * mb))
          i,
    ];
    switch (p.order) {
      case _Order.oldest:
        out.sort((a, b) => a.when.compareTo(b.when));
      case _Order.newest:
        out.sort((a, b) => b.when.compareTo(a.when));
      case _Order.random:
        out.shuffle(Random());
    }
    if (p.maxCount > 0 && out.length > p.maxCount) return out.sublist(0, p.maxCount);
    return out;
  }

  // --- small parts ---

  static Widget _label(String t) => Padding(
        padding: const EdgeInsets.only(top: 12, bottom: 5),
        child: Text(t, style: const TextStyle(fontSize: 12.5, color: LrColors.muted)),
      );

  Widget _chips<T>(T value, List<(T, String)> items, void Function(T) pick, {Set<T> off = const {}}) => Wrap(
        spacing: 6,
        runSpacing: 6,
        children: [
          for (final (v, t) in items)
            ChoiceChip(
              label: Text(t, style: const TextStyle(fontSize: 12.5)),
              selected: v == value,
              visualDensity: VisualDensity.compact,
              onSelected: off.contains(v) ? null : (_) => setState(() => pick(v)),
            ),
        ],
      );

  Widget _check(String t, bool v, void Function(bool) set) => InkWell(
        onTap: () => setState(() => set(!v)),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Checkbox(value: v, visualDensity: VisualDensity.compact, onChanged: (x) => setState(() => set(x ?? false))),
          Text(t, style: const TextStyle(fontSize: 13)),
        ]),
      );

  Widget _num(TextEditingController c, String hint, void Function(int?) set) => SizedBox(
        width: 74,
        child: TextField(
          controller: c,
          keyboardType: TextInputType.number,
          inputFormatters: [FilteringTextInputFormatter.digitsOnly],
          style: const TextStyle(fontSize: 13),
          decoration: InputDecoration(isDense: true, hintText: hint, border: const OutlineInputBorder()),
          onChanged: (v) => setState(() => set(int.tryParse(v))),
        ),
      );

  Future<void> _pickRange() async {
    final now = DateTime.now();
    final r = await showDateRangePicker(context: context, firstDate: DateTime(1990), lastDate: now, initialDateRange: p.range);
    if (r == null) return;
    setState(() {
      p.range = r;
      p.date = _Date.range;
    });
  }

  Future<void> _pickMusic() async {
    final d = await WinDialogs.pickFolder(title: tr('slide.music_pick'));
    if (d == null) return;
    setState(() {
      p.musicDir = d;
      p.music = true;
    });
  }

  String _ymd(DateTime t) => '${t.year}-${t.month}-${t.day}';

  @override
  Widget build(BuildContext context) {
    final list = _matching();
    final docs = list.where((i) => i.kind == SlideKind.doc).length;
    final videos = list.where((i) => i.kind == SlideKind.video).length;
    // A rough time: photos and document pages at the chosen pace, videos ~30 s.
    final secs = (list.length - docs - videos) * p.delay + docs * p.delay * (p.docPages == 0 ? 3 : p.docPages) +
        videos * (p.video == _Video.first10 ? 10 : 30);
    final mins = (secs / 60).round();
    final time = mins >= 60 ? tr('slide.hours', {'h': mins ~/ 60, 'm': mins % 60}) : tr('slide.minutes', {'m': max(1, mins)});
    final noneChosen = widget.chosen.isEmpty;

    final which = Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(tr('slide.which'), style: const TextStyle(fontWeight: FontWeight.w700)),
      _label(tr('slide.quick')),
      Wrap(spacing: 6, runSpacing: 6, children: [
        ChoiceChip(
          label: Text(tr('slide.q_all'), style: const TextStyle(fontSize: 12.5)),
          selected: !_onlyChosen && p.date == _Date.any,
          visualDensity: VisualDensity.compact,
          onSelected: (_) => setState(() {
            _onlyChosen = false;
            p.date = _Date.any;
          }),
        ),
        Tooltip(
          message: noneChosen ? tr('slide.q_chosen_none') : tr('slide.q_chosen_tip'),
          child: ChoiceChip(
            label: Text(tr('slide.q_chosen', {'count': widget.chosen.length}), style: const TextStyle(fontSize: 12.5)),
            selected: _onlyChosen,
            visualDensity: VisualDensity.compact,
            // Nothing selected in the library first: can't be picked.
            onSelected: noneChosen ? null : (_) => setState(() => _onlyChosen = !_onlyChosen),
          ),
        ),
        ChoiceChip(
          label: Text(tr('slide.q_30'), style: const TextStyle(fontSize: 12.5)),
          selected: !_onlyChosen && p.date == _Date.last30,
          visualDensity: VisualDensity.compact,
          onSelected: (_) => setState(() {
            _onlyChosen = false;
            p.date = _Date.last30;
          }),
        ),
        ChoiceChip(
          label: Text(tr('slide.q_videos'), style: const TextStyle(fontSize: 12.5)),
          selected: p.kinds.length == 1 && p.kinds.contains(SlideKind.video),
          visualDensity: VisualDensity.compact,
          onSelected: (_) => setState(() {
            p.kinds = {SlideKind.video};
            if (p.video == _Video.skip) p.video = _Video.full;
          }),
        ),
      ]),
      _label(tr('slide.date')),
      _chips<_Date>(p.date, [
        (_Date.any, tr('slide.any')),
        (_Date.today, tr('slide.today')),
        (_Date.week, tr('slide.week')),
        (_Date.month, tr('slide.month')),
        (_Date.year, tr('slide.year')),
        (_Date.last30, tr('slide.q_30')),
        (_Date.range, p.range == null || p.date != _Date.range ? tr('slide.range') : '${_ymd(p.range!.start)} – ${_ymd(p.range!.end)}'),
      ], (v) {
        if (v == _Date.range) {
          unawaited(_pickRange());
        } else {
          p.date = v;
        }
      }),
      _label(tr('slide.kind')),
      Wrap(spacing: 6, runSpacing: 6, children: [
        for (final (k, t) in [
          (SlideKind.photo, tr('slide.k_photo')),
          (SlideKind.video, tr('slide.k_video')),
          (SlideKind.doc, tr('slide.k_doc')),
        ])
          FilterChip(
            label: Text(t, style: const TextStyle(fontSize: 12.5)),
            selected: p.kinds.contains(k),
            visualDensity: VisualDensity.compact,
            onSelected: (on) => setState(() {
              if (on) {
                p.kinds = {...p.kinds, k};
              } else if (p.kinds.length > 1) {
                p.kinds = {...p.kinds}..remove(k);
              }
            }),
          ),
      ]),
      _check(tr('slide.no_shots'), p.noShots, (v) => p.noShots = v),
      _check(tr('slide.live_only'), p.liveOnly, (v) => p.liveOnly = v),
      if (_senders.length > 1) ...[
        _label(tr('slide.from')),
        _chips<String?>(p.from, [(null, tr('slide.from_all')), for (final m in _senders) (m, m)], (v) => p.from = v),
      ],
      _label(tr('slide.size')),
      Row(children: [
        Text(tr('slide.min'), style: const TextStyle(fontSize: 13)),
        const SizedBox(width: 6),
        _num(_min, tr('slide.any'), (v) => p.minMb = v),
        const SizedBox(width: 12),
        Text(tr('slide.max'), style: const TextStyle(fontSize: 13)),
        const SizedBox(width: 6),
        _num(_max, tr('slide.any'), (v) => p.maxMb = v),
        const SizedBox(width: 6),
        const Text('MB', style: TextStyle(fontSize: 13)),
      ]),
      _label(tr('slide.count')),
      Row(children: [
        Flexible(child: _chips<int>(const [0, 50, 100, 200].contains(p.maxCount) ? p.maxCount : -1, [
          (0, tr('slide.any')),
          (50, '50'),
          (100, '100'),
          (200, '200'),
        ], (v) {
          p.maxCount = v;
          _count.clear();
        })),
        const SizedBox(width: 8),
        _num(_count, tr('slide.other_count'), (v) => p.maxCount = v ?? 0),
      ]),
      _label(tr('slide.order')),
      _chips<_Order>(p.order, [
        (_Order.oldest, tr('slide.oldest')),
        (_Order.newest, tr('slide.newest')),
        (_Order.random, tr('slide.random')),
      ], (v) => p.order = v),
    ]);

    final how = Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(tr('slide.how'), style: const TextStyle(fontWeight: FontWeight.w700)),
      _label(tr('slide.delay')),
      Row(children: [
        Expanded(
          child: Slider(
            value: p.delay.toDouble(),
            min: 1,
            max: 30,
            divisions: 29,
            onChanged: (v) => setState(() => p.delay = v.round()),
          ),
        ),
        SizedBox(width: 52, child: Text(tr('slide.secs', {'n': p.delay}), style: const TextStyle(fontWeight: FontWeight.w600))),
      ]),
      _label(tr('slide.effect')),
      _chips<_Effect>(p.effect, [
        (_Effect.fade, tr('slide.e_fade')),
        (_Effect.slide, tr('slide.e_slide')),
        (_Effect.zoom, tr('slide.e_zoom')),
        (_Effect.random, tr('slide.random')),
        (_Effect.none, tr('slide.e_none')),
      ], (v) => p.effect = v),
      _label(tr('slide.speed')),
      _chips<int>(p.speed, [(0, tr('slide.s_quick')), (1, tr('slide.s_mid')), (2, tr('slide.s_slow'))], (v) => p.speed = v),
      _label(tr('slide.video')),
      _chips<_Video>(p.video, [
        (_Video.full, tr('slide.v_full')),
        (_Video.first10, tr('slide.v_10')),
        (_Video.skip, tr('slide.v_skip')),
      ], (v) => p.video = v),
      _check(tr('slide.mute'), p.mute, (v) => p.mute = v),
      _label(tr('slide.doc_pages')),
      _chips<int>(p.docPages, [(1, '1'), (3, '3'), (10, '10'), (0, tr('slide.all_pages'))], (v) => p.docPages = v),
      _label(tr('slide.music')),
      Wrap(spacing: 6, runSpacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [
        ChoiceChip(
          label: Text(tr('slide.music_off'), style: const TextStyle(fontSize: 12.5)),
          selected: !p.music,
          visualDensity: VisualDensity.compact,
          onSelected: (_) => setState(() => p.music = false),
        ),
        ChoiceChip(
          label: Text(
            p.musicDir == null ? tr('slide.music_pick') : tr('slide.music_from', {'name': p.musicDir!.split(Platform.pathSeparator).last}),
            style: const TextStyle(fontSize: 12.5),
          ),
          selected: p.music && p.musicDir != null,
          visualDensity: VisualDensity.compact,
          onSelected: (_) => p.musicDir == null ? unawaited(_pickMusic()) : setState(() => p.music = true),
        ),
        if (p.musicDir != null) TextButton(onPressed: _pickMusic, child: Text(tr('slide.music_change'))),
      ]),
      if (p.music && p.musicDir != null)
        Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Text(tr('slide.music_note'), style: const TextStyle(fontSize: 11.5, color: LrColors.muted)),
        ),
      if (p.music && p.musicDir != null) ...[
        _label(tr('slide.duck')),
        _chips<bool>(p.duckPause, [(false, tr('slide.duck_lower')), (true, tr('slide.duck_pause'))], (v) => p.duckPause = v),
      ],
      _label(tr('slide.fit')),
      _chips<_Fit>(p.fit, [(_Fit.contain, tr('slide.f_contain')), (_Fit.cover, tr('slide.f_cover'))], (v) => p.fit = v),
      _label(tr('slide.info')),
      _chips<_Info>(p.info, [
        (_Info.date, tr('slide.i_date')),
        (_Info.dateFrom, tr('slide.i_date_from')),
        (_Info.name, tr('slide.i_name')),
        (_Info.none, tr('slide.i_none')),
      ], (v) => p.info = v),
      const SizedBox(height: 6),
      _check(tr('slide.loop'), p.loop, (v) => p.loop = v),
      _check(tr('slide.awake'), p.awake, (v) => p.awake = v),
    ]);

    return AlertDialog(
      titlePadding: const EdgeInsets.fromLTRB(22, 18, 12, 0),
      title: Row(children: [
        const Icon(Icons.slideshow_rounded, color: Color(0xFF2F6BFF)),
        const SizedBox(width: 10),
        Text(tr('slide.title')),
        const Spacer(),
        IconButton(onPressed: () => Navigator.pop(context), icon: const Icon(Icons.close_rounded)),
      ]),
      content: SizedBox(
        width: 860,
        height: 600,
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Expanded(
            child: SingleChildScrollView(
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Expanded(child: which),
                const SizedBox(width: 22),
                Expanded(child: how),
              ]),
            ),
          ),
          const Divider(height: 18),
          Text(
            list.isEmpty ? tr('slide.none') : tr('slide.matching', {'count': list.length, 'time': time}),
            style: TextStyle(fontSize: 13, color: list.isEmpty ? const Color(0xFFD14343) : LrColors.muted),
          ),
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: Text(tr('common.cancel'))),
        FilledButton.icon(
          onPressed: list.isEmpty ? null : () => Navigator.pop(context, list),
          icon: const Icon(Icons.play_arrow_rounded),
          label: Text(tr('slide.start')),
        ),
      ],
    );
  }
}

// ------------------------------------------------------------------ player

typedef _SetStateC = ffi.Uint32 Function(ffi.Uint32);
typedef _SetStateD = int Function(int);

/// The screen stays on while the slideshow plays.
class _Awake {
  static _SetStateD? _fn;

  static void set(bool on) {
    if (!Platform.isWindows) return;
    try {
      _fn ??= ffi.DynamicLibrary.open('kernel32.dll').lookupFunction<_SetStateC, _SetStateD>('SetThreadExecutionState');
      // ES_CONTINUOUS | ES_SYSTEM_REQUIRED | ES_DISPLAY_REQUIRED, or back.
      _fn!(on ? 0x80000003 : 0x80000000);
    } catch (_) {}
  }
}

/// The slideshow itself, full screen. Space: pause; ← →: back / on; ↑ ↓:
/// longer / shorter; I: the information; M: music; Esc: out.
class _SlideshowPage extends StatefulWidget {
  const _SlideshowPage({required this.s, required this.items, required this.p});

  final AppServices s;
  final List<SlideItem> items;
  final _Prefs p;

  @override
  State<_SlideshowPage> createState() => _SlideshowPageState();
}

class _SlideshowPageState extends State<_SlideshowPage> {
  _Prefs get p => widget.p;
  List<SlideItem> get items => widget.items;

  int _i = 0;
  int _page = 0;
  bool _paused = false;
  bool _chrome = true;
  bool _infoOn = true;
  Timer? _next;
  Timer? _hide;
  late int _delay = p.delay;
  final FocusNode _focus = FocusNode();
  final Random _rnd = Random();
  _Effect _effectNow = _Effect.fade;

  // Videos.
  late final Player _player = Player();
  late final VideoController _video = VideoController(_player);
  StreamSubscription<bool>? _ended;

  // Music.
  Player? _music;
  bool _musicOn = false;

  /// Paused only because a video's sound is on (not by the user).
  bool _ducked = false;
  StreamSubscription<Playlist>? _songSub;
  String? _song;

  /// The volume panel open above the bar: 'music' / 'video' / null.
  String? _panel;

  /// "Music 70%" for a moment in the middle.
  String? _osd;
  Timer? _osdTimer;

  // Documents: opened ones (the one shown and the next).
  final Map<String, Future<DocPages?>> _docs = {};
  final Map<String, int> _pageCount = {};
  final Map<String, Future<File?>> _stills = {};

  @override
  void initState() {
    super.initState();
    AppNav.instance.fullscreen.value = true;
    unawaited(windowManager.setFullScreen(true).catchError((_) {}));
    if (p.awake) _Awake.set(true);
    _infoOn = p.info != _Info.none;
    _ended = _player.stream.completed.listen((done) {
      if (done && mounted && _cur.kind == SlideKind.video && p.video == _Video.full && !_paused) _go(1);
    });
    if (p.music && p.musicDir != null) unawaited(_startMusic());
    _poke();
    _show();
  }

  @override
  void dispose() {
    _next?.cancel();
    _hide?.cancel();
    unawaited(_ended?.cancel());
    unawaited(_player.dispose());
    unawaited(_songSub?.cancel());
    _osdTimer?.cancel();
    unawaited(_music?.dispose());
    for (final d in _docs.values) {
      unawaited(d.then((x) => x?.dispose()));
    }
    _Awake.set(false);
    AppNav.instance.fullscreen.value = false;
    unawaited(windowManager.setFullScreen(false).catchError((_) {}));
    _focus.dispose();
    super.dispose();
  }

  SlideItem get _cur => items[_i];

  // --- music ---

  Future<void> _startMusic() async {
    final dir = Directory(p.musicDir!);
    final songs = <String>[];
    try {
      await for (final e in dir.list(recursive: true, followLinks: false)) {
        if (e is File && _audioExt.contains(extensionOf(e.path))) songs.add(e.path);
        if (songs.length >= 5000) break;
      }
    } catch (e) {
      DiagLog.log('ui', 'slideshow music folder unreadable: $e');
    }
    if (!mounted) return;
    if (songs.isEmpty) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(tr('slide.music_none'))));
      return;
    }
    songs.shuffle(_rnd);
    final m = Player();
    _music = m;
    _songSub = m.stream.playlist.listen((pl) {
      if (!mounted || pl.medias.isEmpty) return;
      final uri = pl.medias[pl.index.clamp(0, pl.medias.length - 1)].uri;
      setState(() => _song = uri.split(RegExp(r'[\\/]')).last);
    });
    await m.setPlaylistMode(PlaylistMode.loop);
    await m.setVolume(_musicLevel.toDouble());
    await m.open(Playlist([for (final s in songs) Media(s)]), play: !(_videoLoud && p.duckPause));
    _ducked = _videoLoud && p.duckPause;
    if (mounted) setState(() => _musicOn = true);
    DiagLog.log('ui', 'slideshow music: ${songs.length} songs');
  }

  /// A video with its sound on now: the music steps back.
  bool get _videoLoud => _cur.kind == SlideKind.video && !p.mute && p.videoVol > 0;

  /// The music's volume now: the user's, a quarter of it under a video.
  int get _musicLevel => _videoLoud && !p.duckPause ? (p.musicVol / 4).round() : p.musicVol;

  /// Volumes after a change (slide, sound on / off, volume): the video's,
  /// and the music's — lower, or paused and then on again.
  void _levels() {
    unawaited(_player.setVolume(p.mute ? 0 : p.videoVol.toDouble()));
    final m = _music;
    if (m == null) return;
    unawaited(m.setVolume(_musicLevel.toDouble()));
    if (_videoLoud && p.duckPause) {
      if (_musicOn && !_ducked) {
        _ducked = true;
        unawaited(m.pause());
      }
    } else if (_ducked) {
      _ducked = false;
      if (_musicOn) unawaited(m.play());
    }
  }

  void _say(String text) {
    _osdTimer?.cancel();
    setState(() => _osd = text);
    _osdTimer = Timer(const Duration(milliseconds: 1200), () {
      if (mounted) setState(() => _osd = null);
    });
  }

  /// Music louder / quieter by [by] (keys - and =).
  void _musicBy(int by) {
    if (_music == null) return;
    setState(() => p.musicVol = (p.musicVol + by).clamp(0, 100));
    _levels();
    p.save(widget.s);
    _say(tr('slide.music_vol', {'n': p.musicVol}));
  }

  Future<void> _toggleMusic() async {
    final m = _music;
    if (m == null) {
      if (p.musicDir != null) {
        p.music = true;
        await _startMusic();
      }
      return;
    }
    if (_musicOn) {
      await m.pause();
    } else if (!_ducked) {
      await m.play();
    }
    if (mounted) setState(() => _musicOn = !_musicOn);
  }

  // --- moving on ---

  int _pagesOf(SlideItem it) {
    final n = _pageCount[it.path] ?? 1;
    return p.docPages == 0 ? n : min(n, p.docPages);
  }

  void _go(int step) {
    _next?.cancel();
    if (_cur.kind == SlideKind.doc) {
      final pages = _pagesOf(_cur);
      if (step > 0 && _page + 1 < pages) {
        setState(() => _page++);
        _show(samePlace: true);
        return;
      }
      if (step < 0 && _page > 0) {
        setState(() => _page--);
        _show(samePlace: true);
        return;
      }
    }
    var n = _i + step;
    if (n >= items.length) {
      if (!p.loop) {
        unawaited(Navigator.of(context).maybePop());
        return;
      }
      n = 0;
    } else if (n < 0) {
      n = items.length - 1;
    }
    setState(() {
      _i = n;
      _page = step < 0 && items[n].kind == SlideKind.doc ? max(0, _pagesOf(items[n]) - 1) : 0;
      _effectNow = p.effect == _Effect.random ? [_Effect.fade, _Effect.slide, _Effect.zoom][_rnd.nextInt(3)] : p.effect;
    });
    _show();
  }

  /// The current one is on screen: start its video / its timer, get the
  /// next ready.
  void _show({bool samePlace = false}) {
    _next?.cancel();
    final it = _cur;
    if (!samePlace) {
      if (it.kind == SlideKind.video) {
        unawaited(_player.open(Media(it.path), play: !_paused));
      } else {
        unawaited(_player.stop());
      }
      _levels();
    }
    if (!_paused) _arm();
    _prepare((_i + 1) % items.length);
    if (it.kind == SlideKind.doc) unawaited(_docOf(it));
  }

  void _arm() {
    _next?.cancel();
    final it = _cur;
    if (it.kind == SlideKind.video) {
      if (p.video == _Video.first10) _next = Timer(const Duration(seconds: 10), () => _go(1));
      return; // full: when it ends
    }
    _next = Timer(Duration(seconds: _delay), () {
      if (mounted && !_paused) _go(1);
    });
  }

  void _prepare(int i) {
    if (items.isEmpty) return;
    final it = items[i];
    switch (it.kind) {
      case SlideKind.photo:
        final f = _stillOf(it);
        unawaited(f.then((file) {
          if (file != null && mounted) unawaited(precacheImage(FileImage(file), context));
        }));
      case SlideKind.doc:
        unawaited(_docOf(it));
      case SlideKind.video:
        break;
    }
    // Documents no longer near: closed.
    final keep = {_cur.path, it.path};
    for (final k in _docs.keys.where((k) => !keep.contains(k)).toList()) {
      final d = _docs.remove(k);
      unawaited(d?.then((x) => x?.dispose()));
    }
  }

  void _togglePause() {
    setState(() => _paused = !_paused);
    if (_paused) {
      _next?.cancel();
      if (_cur.kind == SlideKind.video) unawaited(_player.pause());
    } else {
      if (_cur.kind == SlideKind.video) unawaited(_player.play());
      _arm();
    }
    _poke();
  }

  void _changeDelay(int by) {
    setState(() => _delay = (_delay + by).clamp(1, 60));
    if (!_paused && _cur.kind != SlideKind.video) _arm();
    _poke();
  }

  void _poke() {
    _hide?.cancel();
    if (!_chrome) setState(() => _chrome = true);
    _hide = Timer(Duration(seconds: _panel == null ? 3 : 6), () {
      if (mounted) {
        setState(() {
          _chrome = false;
          _panel = null;
        });
      }
    });
  }

  KeyEventResult _key(FocusNode _, KeyEvent e) {
    if (e is! KeyDownEvent && e is! KeyRepeatEvent) return KeyEventResult.ignored;
    final k = e.logicalKey;
    if (k == LogicalKeyboardKey.escape) {
      unawaited(Navigator.of(context).maybePop());
    } else if (k == LogicalKeyboardKey.space) {
      _togglePause();
    } else if (k == LogicalKeyboardKey.arrowRight || k == LogicalKeyboardKey.pageDown) {
      _go(1);
    } else if (k == LogicalKeyboardKey.arrowLeft || k == LogicalKeyboardKey.pageUp) {
      _go(-1);
    } else if (k == LogicalKeyboardKey.arrowUp) {
      _changeDelay(1);
    } else if (k == LogicalKeyboardKey.arrowDown) {
      _changeDelay(-1);
    } else if (k == LogicalKeyboardKey.keyI) {
      setState(() => _infoOn = !_infoOn);
    } else if (k == LogicalKeyboardKey.keyM) {
      unawaited(_toggleMusic());
    } else if (k == LogicalKeyboardKey.minus || k == LogicalKeyboardKey.numpadSubtract) {
      _musicBy(-10);
    } else if (k == LogicalKeyboardKey.equal || k == LogicalKeyboardKey.numpadAdd) {
      _musicBy(10);
    } else {
      return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  // --- what is shown ---

  Future<File?> _stillOf(SlideItem it) => _stills.putIfAbsent(it.path, () async {
        if (nativelyDecodableImages.contains(extensionOf(it.name))) return File(it.path);
        final ff = widget.s.ffmpeg;
        final m = it.media;
        if (m != null) return ff.preview(m);
        final st = File(it.path).statSync();
        return ff.previewFile(it.path, size: st.size, modifiedMs: st.modified.millisecondsSinceEpoch);
      });

  Future<DocPages?> _docOf(SlideItem it) => _docs.putIfAbsent(it.path, () async {
        if (!DocPages.handles(it.path)) return null;
        final d = await DocPages.open(widget.s, it.path);
        if (d != null) {
          _pageCount[it.path] = d.count;
        } else {
          DiagLog.log('ui', 'slideshow: ${it.name} not shown as pages');
        }
        return d;
      });

  BoxFit get _fit => p.fit == _Fit.cover ? BoxFit.cover : BoxFit.contain;

  Widget _slide(SlideItem it) {
    switch (it.kind) {
      case SlideKind.photo:
        final pic = FutureBuilder<File?>(
          future: _stillOf(it),
          builder: (_, snap) {
            final f = snap.data;
            if (snap.connectionState != ConnectionState.done) return const SizedBox.expand();
            if (f == null) return _cannot(it);
            return SizedBox.expand(
              child: Image.file(f, fit: _fit, filterQuality: FilterQuality.medium, gaplessPlayback: true, errorBuilder: (_, _, _) => _cannot(it)),
            );
          },
        );
        if (_effectNow != _Effect.zoom) return pic;
        // Slowly closer, for as long as it stays.
        return TweenAnimationBuilder<double>(
          key: ValueKey('z${it.path}'),
          tween: Tween(begin: 1.0, end: 1.08),
          duration: Duration(seconds: _delay) + p.change,
          builder: (_, v, c) => Transform.scale(scale: v, child: c),
          child: pic,
        );
      case SlideKind.video:
        return SizedBox.expand(child: Video(controller: _video, controls: NoVideoControls, fill: Colors.black, fit: _fit));
      case SlideKind.doc:
        return _docSlide(it);
    }
  }

  Widget _cannot(SlideItem it) => Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const Icon(Icons.broken_image_outlined, color: Colors.white38, size: 48),
          const SizedBox(height: 8),
          Text(it.name, style: const TextStyle(color: Colors.white54)),
        ]),
      );

  Widget _paper(Widget child, {double? aspect}) => Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 28, horizontal: 40),
          child: aspect == null
              ? Container(
                  constraints: const BoxConstraints(maxWidth: 1000),
                  decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(6)),
                  child: ClipRRect(borderRadius: BorderRadius.circular(6), child: child),
                )
              : AspectRatio(
                  aspectRatio: aspect,
                  child: Container(color: Colors.white, child: child),
                ),
        ),
      );

  Widget _docSlide(SlideItem it) {
    if (isPlainTextPath(it.path) && !DocPages.handles(it.path)) {
      return _paper(FutureBuilder<String>(
        future: _textOf(it.path),
        builder: (_, snap) => SingleChildScrollView(
          padding: const EdgeInsets.all(28),
          child: Text(snap.data ?? '', style: const TextStyle(fontSize: 18, height: 1.5, color: Color(0xFF222222))),
        ),
      ));
    }
    return FutureBuilder<DocPages?>(
      future: _docOf(it),
      builder: (_, snap) {
        if (snap.connectionState != ConnectionState.done) {
          return Center(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              const CircularProgressIndicator(color: Colors.white54),
              const SizedBox(height: 12),
              Text(tr('slide.opening', {'name': it.name}), style: const TextStyle(color: Colors.white54)),
            ]),
          );
        }
        final d = snap.data;
        if (d == null) {
          // No Office here to make pages: the simple look inside instead.
          if (OfficeViewPage.canShow(it.name)) return _paper(OfficeViewPage(path: it.path, name: it.name));
          return _cannot(it);
        }
        final pg = _page.clamp(0, d.count - 1);
        return _paper(d.view(pg), aspect: d.aspect(pg));
      },
    );
  }

  static final Map<String, Future<String>> _texts = {};

  Future<String> _textOf(String path) => _texts.putIfAbsent(path, () async {
        try {
          final s = await File(path).readAsString();
          return s.length > 6000 ? '${s.substring(0, 6000)}…' : s;
        } catch (_) {
          return '';
        }
      });

  String _infoText(SlideItem it) {
    String two(int v) => v.toString().padLeft(2, '0');
    final t = it.when;
    final date = '${t.year}-${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)}';
    return switch (p.info) {
      _Info.date || _Info.none => date,
      _Info.dateFrom => [date, ?it.from].join(' · '),
      _Info.name => it.name,
    };
  }

  Widget _transition(Widget child, Animation<double> a) {
    switch (_effectNow) {
      case _Effect.none:
        return child;
      case _Effect.slide:
        return SlideTransition(
          position: Tween(begin: const Offset(0.12, 0), end: Offset.zero).animate(CurvedAnimation(parent: a, curve: Curves.easeOutCubic)),
          child: FadeTransition(opacity: a, child: child),
        );
      case _Effect.fade:
      case _Effect.zoom:
      case _Effect.random:
        return FadeTransition(opacity: a, child: child);
    }
  }

  /// The volume panel above the bar (beta.202): music — song, on / off,
  /// next, volume; video — sound on / off, volume. Clicks stay in it.
  Widget _volumePanel() {
    final music = _panel == 'music';
    final vol = music ? p.musicVol : p.videoVol;
    final off = music ? !_musicOn : p.mute;
    const white = TextStyle(color: Colors.white, fontSize: 13);
    return GestureDetector(
      onTap: _poke,
      onDoubleTap: () {},
      child: Container(
        width: 340,
        padding: const EdgeInsets.fromLTRB(14, 8, 8, 6),
        decoration: BoxDecoration(color: const Color(0xEE2A2A2A), borderRadius: BorderRadius.circular(12)),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Row(children: [
            Icon(music ? Icons.music_note_rounded : Icons.movie_outlined, color: Colors.white70, size: 18),
            const SizedBox(width: 8),
            Expanded(
              child: Text(music ? (_song ?? tr('slide.music')) : tr('slide.video_sound'), maxLines: 1, overflow: TextOverflow.ellipsis, style: white),
            ),
            if (music)
              IconButton(
                tooltip: tr('slide.music_next'),
                onPressed: () {
                  unawaited(_music?.next());
                  _poke();
                },
                icon: const Icon(Icons.skip_next_rounded, color: Colors.white, size: 20),
              ),
          ]),
          Row(children: [
            IconButton(
              tooltip: music ? tr('slide.music_toggle') : tr('slide.sound'),
              onPressed: () {
                if (music) {
                  unawaited(_toggleMusic());
                } else {
                  setState(() => p.mute = !p.mute);
                  _levels();
                  p.save(widget.s);
                }
                _poke();
              },
              icon: Icon(
                music ? (off ? Icons.music_off_rounded : Icons.music_note_rounded) : (off ? Icons.volume_off_rounded : Icons.volume_up_rounded),
                color: Colors.white,
                size: 20,
              ),
            ),
            Expanded(
              child: Slider(
                value: vol.toDouble(),
                max: 100,
                divisions: 20,
                onChanged: (v) {
                  setState(() {
                    if (music) {
                      p.musicVol = v.round();
                    } else {
                      p.videoVol = v.round();
                      if (p.mute && v > 0) p.mute = false;
                    }
                  });
                  _levels();
                  _poke();
                },
                onChangeEnd: (_) => p.save(widget.s),
              ),
            ),
            SizedBox(width: 40, child: Text('$vol%', style: white)),
          ]),
          if (music)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Text(tr('slide.vol_keys'), style: const TextStyle(color: Colors.white38, fontSize: 11)),
            ),
        ]),
      ),
    );
  }

  Widget _btn(IconData i, String tip, VoidCallback on, {bool lit = false}) => IconButton(
        tooltip: tip,
        onPressed: () {
          on();
          _poke();
        },
        icon: Icon(i, color: lit ? const Color(0xFF8DB4FF) : Colors.white, size: 24),
      );

  @override
  Widget build(BuildContext context) {
    final it = _cur;
    final pages = it.kind == SlideKind.doc ? _pagesOf(it) : 1;
    return Scaffold(
      backgroundColor: Colors.black,
      body: Focus(
        focusNode: _focus,
        autofocus: true,
        onKeyEvent: _key,
        child: MouseRegion(
          cursor: _chrome ? SystemMouseCursors.basic : SystemMouseCursors.none,
          onHover: (_) => _poke(),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: _togglePause,
            onDoubleTap: () => unawaited(Navigator.of(context).maybePop()),
            child: Stack(children: [
              Positioned.fill(
                child: AnimatedSwitcher(
                  duration: _effectNow == _Effect.none ? Duration.zero : p.change,
                  transitionBuilder: _transition,
                  child: KeyedSubtree(key: ValueKey('$_i/$_page/${it.path}'), child: _slide(it)),
                ),
              ),
              if (_infoOn && p.info != _Info.none)
                Positioned(
                  left: 22,
                  top: 16,
                  child: Text(_infoText(it), style: const TextStyle(color: Colors.white70, fontSize: 15, shadows: [Shadow(blurRadius: 6)])),
                ),
              if (_chrome)
                Positioned(
                  right: 22,
                  top: 16,
                  child: Text(
                    '${_i + 1} / ${items.length}${pages > 1 ? '  ·  ${tr('slide.page', {'n': _page + 1, 'of': pages})}' : ''}',
                    style: const TextStyle(color: Colors.white60, fontSize: 13, shadows: [Shadow(blurRadius: 6)]),
                  ),
                ),
              if (_paused)
                const Center(child: Icon(Icons.pause_circle_outline_rounded, color: Colors.white54, size: 84)),
              AnimatedPositioned(
                duration: const Duration(milliseconds: 200),
                left: 0,
                right: 0,
                bottom: _chrome ? 0 : -80,
                child: Container(
                  color: const Color(0xAA000000),
                  padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 8),
                  child: Row(children: [
                    _btn(Icons.skip_previous_rounded, tr('slide.prev'), () => _go(-1)),
                    _btn(_paused ? Icons.play_arrow_rounded : Icons.pause_rounded, tr('slide.pause'), _togglePause),
                    _btn(Icons.skip_next_rounded, tr('slide.next'), () => _go(1)),
                    const SizedBox(width: 10),
                    _btn(Icons.remove_rounded, tr('slide.shorter'), () => _changeDelay(-1)),
                    Text(tr('slide.secs', {'n': _delay}), style: const TextStyle(color: Colors.white, fontSize: 13)),
                    _btn(Icons.add_rounded, tr('slide.longer'), () => _changeDelay(1)),
                    const SizedBox(width: 10),
                    if (p.musicDir != null)
                      _btn(_musicOn ? Icons.music_note_rounded : Icons.music_off_rounded, tr('slide.music_panel'),
                          () => _music == null ? unawaited(_toggleMusic()) : setState(() => _panel = _panel == 'music' ? null : 'music'),
                          lit: _musicOn || _panel == 'music'),
                    if (it.kind == SlideKind.video)
                      _btn(p.mute ? Icons.volume_off_rounded : Icons.volume_up_rounded, tr('slide.sound'),
                          () => setState(() => _panel = _panel == 'video' ? null : 'video'),
                          lit: _panel == 'video'),
                    const Spacer(),
                    _btn(Icons.info_outline_rounded, tr('slide.info_toggle'), () => setState(() => _infoOn = !_infoOn), lit: _infoOn),
                    _btn(Icons.folder_open_rounded, tr('common.show_in_folder'), () {
                      if (!_paused) _togglePause();
                      unawaited(revealInExplorer(it.path));
                    }),
                    _btn(Icons.close_rounded, tr('slide.exit'), () => unawaited(Navigator.of(context).maybePop())),
                  ]),
                ),
              ),
              if (_chrome && _panel == null)
                Positioned(
                  left: 0,
                  right: 0,
                  bottom: 62,
                  child: Center(
                    child: Text(tr('slide.keys'), style: const TextStyle(color: Colors.white38, fontSize: 11.5)),
                  ),
                ),
              if (_chrome && (_panel == 'music' || (_panel == 'video' && it.kind == SlideKind.video))) Positioned(left: 0, right: 0, bottom: 66, child: Center(child: _volumePanel())),
              if (_osd != null)
                Center(
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                    decoration: BoxDecoration(color: const Color(0xCC222222), borderRadius: BorderRadius.circular(10)),
                    child: Text(_osd!, style: const TextStyle(color: Colors.white, fontSize: 18)),
                  ),
                ),
            ]),
          ),
        ),
      ),
    );
  }
}

/// [items] described for the slideshow (photos and videos of the library).
List<SlideItem> slideItemsOf(LibraryIndex lib, Iterable<MediaItem> items, String? Function(MediaItem) fromOf) => [
      for (final i in items)
        if (i.kind == MediaKind.image || i.kind == MediaKind.video)
          SlideItem(
            path: lib.absPath(i),
            kind: i.kind == MediaKind.video ? SlideKind.video : SlideKind.photo,
            when: DateTime.fromMillisecondsSinceEpoch(i.captureMs > 0 ? i.captureMs : i.receivedMs),
            size: i.size,
            from: fromOf(i),
            media: i,
            live: lib.liveFor(i) != null,
            shot: i.kind == MediaKind.image && SlideItem.looksLikeScreenshot(i.name, fromPhone: i.deviceId != null),
          ),
    ];
