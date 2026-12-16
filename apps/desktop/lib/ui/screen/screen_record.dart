// apps/desktop/lib/ui/screen/screen_record.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:localroll_core/localroll_core.dart';
import 'package:window_manager/window_manager.dart';

import '../../app_services.dart';
import '../../l10n/l10n.dart';
import '../../services/annotations.dart';
import '../../services/bg_tasks.dart';
import '../../services/camera_bubble.dart';
import '../../services/library_index.dart';
import '../../services/loopback.dart';
import '../../services/mic.dart';
import '../../services/pen_overlay.dart';
import '../../services/peers.dart';
import '../../services/player_memory.dart';
import '../../services/recordings.dart';
import '../../services/screen_pick.dart';
import '../../services/video_encoders.dart';
import '../../services/win_screen.dart';
import '../app_nav.dart';
import '../player/ink_editor.dart';
import '../player/ink_paint.dart';
import '../player/narration.dart';
import '../player/narration_dialogs.dart';
import '../player/snapshot.dart';
import '../send_page.dart';
import '../theme.dart';
import 'camera_button.dart';
import 'float_panel.dart';
import 'pen_bar.dart';
import 'recordings_view.dart';
import 'screen_editor.dart';
import '../lr_dialog.dart';
import '../../services/child_procs.dart';

/// What is recorded.
enum ScreenMode { screen, window, area }

/// Where a screen recording's raw material is kept (the filmed parts
/// without the pen's marks, the sounds, the marks, the clicks), so the video
/// can be made again and changed: `<data>\screen_sessions\<id>`.
Directory screenSessionFolder(Directory dataDir, String id) =>
    Directory('${dataDir.path}${Platform.pathSeparator}screen_sessions${Platform.pathSeparator}$id');

/// The choice made before recording.
class ScreenSetup {
  const ScreenSetup({
    required this.mode,
    required this.screen,
    this.window,
    this.area,
    required this.fps,
    required this.mic,
    this.system = false,
    this.micVol = 1,
    this.sysVol = 1,
    this.duck = true,
    this.mouse = true,
  });

  /// The mouse pointer in the video (off: no pointer and no click rings).
  final bool mouse;

  /// Also the sound the PC plays; how loud the voice / the PC (1 = as it
  /// is); the PC's sound lowered while speaking.
  final bool system;
  final double micVol, sysVol;
  final bool duck;

  final ScreenMode mode;
  final ScreenInfo screen;
  final WindowInfo? window;

  /// The area (screen pixels), for [ScreenMode.area].
  final Rect? area;
  final int fps;
  final String? mic;
}

/// ffmpeg's Windows screen copy (gdigrab) in real pixels: told it handles
/// display scaling itself, so 125 % / 150 % screens line up with the
/// windows' places (else it records the wrong part). Checked once against
/// the screens' size; what is still off is scaled.
class _Gdi {
  _Gdi._();

  static const Map<String, String> env = {'__COMPAT_LAYER': 'HighDpiAware'};
  static double? _k;
  static Rect? _for;

  /// Union of all screens (pixels).
  static Rect desktop() {
    final all = WinScreen.screens();
    if (all.isEmpty) return Rect.zero;
    return all.skip(1).fold(all.first.rect, (r, x) => r.expandToInclude(x.rect));
  }

  /// gdigrab's pixels per real pixel (1 when it sees the real pixels).
  static Future<double> scale(String exe) async {
    final d = desktop();
    if (_k != null && _for == d) return _k!;
    var k = 1.0;
    final f = File('${Directory.systemTemp.path}${Platform.pathSeparator}lr_gdi_${DateTime.now().microsecondsSinceEpoch}.png');
    try {
      await Process.run(exe, ['-hide_banner', '-loglevel', 'error', '-y', '-f', 'gdigrab', '-draw_mouse', '0', '-i', 'desktop', '-frames:v', '1', f.path],
          environment: env);
      if (f.existsSync()) {
        final b = await f.readAsBytes();
        if (b.length > 24 && d.width > 0) {
          final w = (b[16] << 24) | (b[17] << 16) | (b[18] << 8) | b[19];
          if (w > 0 && (w - d.width).abs() > 2) k = w / d.width;
          DiagLog.log('screen', 'desktop ${d.width.round()}x${d.height.round()}, gdigrab sees $w wide${k == 1 ? '' : ' (scale ${k.toStringAsFixed(3)})'}');
        }
      }
    } catch (_) {
    } finally {
      try {
        if (f.existsSync()) f.deleteSync();
      } catch (_) {}
    }
    _for = d;
    return _k = k;
  }

  /// ffmpeg's input options for [r] (real screen pixels).
  static List<String> input(Rect r, double k, {required int fps, bool mouse = true}) {
    final w = (r.width * k).round() ~/ 2 * 2, h = (r.height * k).round() ~/ 2 * 2;
    return [
      '-f', 'gdigrab', if (fps > 0) ...['-framerate', '$fps'], '-draw_mouse', mouse ? '1' : '0',
      '-offset_x', '${(r.left * k).round()}', '-offset_y', '${(r.top * k).round()}', '-video_size', '${w}x$h',
      '-i', 'desktop',
    ];
  }

  /// A still of [screen] (LocalRoll kept out of it).
  static Future<File?> still(String exe, ScreenInfo screen) async {
    final k = await scale(exe);
    final shot = File('${Directory.systemTemp.path}${Platform.pathSeparator}lr_still_${DateTime.now().microsecondsSinceEpoch}.png');
    WinScreen.excludeFromCapture(true);
    try {
      await Process.run(exe, ['-hide_banner', '-loglevel', 'error', '-y', ...input(screen.rect, k, fps: 0, mouse: false), '-frames:v', '1', shot.path],
          environment: env);
    } finally {
      WinScreen.excludeFromCapture(false);
    }
    return shot.existsSync() ? shot : null;
  }
}

/// The screen pen's "Save as screenshot": the screen under the mouse with
/// what is drawn on it (LocalRoll's toolbar left out), into the
/// screenshots, named after the program in front.
Future<File?> savePenShot(AppServices s) async {
  final exe = s.ffmpeg.ffmpeg;
  final screens = WinScreen.screens();
  if (exe == null || screens.isEmpty) return null;
  final c = WinScreen.cursor();
  final scr = screens.firstWhere((x) => x.rect.contains(c), orElse: () => screens.first);
  final w = WinScreen.windowAt(WinScreen.windows(), scr.rect.center);
  var program = w == null ? '' : sanitizeFileName(programOf(w.title));
  if (program.isEmpty) program = tr('recs.whole_screen');
  final k = await _Gdi.scale(exe);
  final sep = Platform.pathSeparator;
  final png = File('${Directory.systemTemp.path}${sep}lr_pen_${DateTime.now().microsecondsSinceEpoch}.png');
  try {
    await Process.run(exe, ['-hide_banner', '-loglevel', 'error', '-y', ..._Gdi.input(scr.rect, k, fps: 0, mouse: false), '-frames:v', '1', png.path],
        environment: _Gdi.env);
    if (!png.existsSync()) return null;
    final dir = s.recordings.folder(RecKind.shot);
    await Directory(dir).create(recursive: true);
    final out = LibraryIndex.uniquePath(dir, sanitizeFileName('${recName(program, tr('recs.name_pen'), DateTime.now())}.jpg'));
    final r = await Process.run(exe, ['-hide_banner', '-loglevel', 'error', '-y', '-i', png.path, '-q:v', '2', out]);
    if (r.exitCode != 0 || !File(out).existsSync()) await png.copy(out);
    return Snapshots.done(s, File(out), kind: RecKind.shot, source: program);
  } catch (e) {
    DiagLog.log('pen', 'screenshot not saved: $e');
    return null;
  } finally {
    try {
      if (png.existsSync()) png.deleteSync();
    } catch (_) {}
  }
}

/// ffmpeg filming a part of the screen (Windows' own screen copy) into a
/// file at good quality; how far it has got (to line it up with the voice).
class _Capture {
  Process? _p;
  int _outMs = 0;
  DateTime? _at;
  final StringBuffer _err = StringBuffer();

  Future<bool> start(String exe, Rect area, int fps, String enc, File out, {bool mouse = true}) async {
    final k = await _Gdi.scale(exe);
    final w = area.width.round() ~/ 2 * 2, h = area.height.round() ~/ 2 * 2;
    final p = _p = await ChildProcs.start(exe, [
      '-hide_banner', '-loglevel', 'error', '-y',
      ..._Gdi.input(area, k, fps: fps, mouse: mouse),
      // Back to real pixels when gdigrab saw others.
      '-vf', [if (k != 1) 'scale=$w:$h', 'format=nv12'].join(','),
      ...H264Encoders.args(enc, high: true, width: w, height: h, fps: fps.toDouble()),
      '-g', '${fps * 2}',
      '-progress', 'pipe:1', '-stats_period', '0.1',
      out.path,
    ], environment: _Gdi.env);
    p.stderr.transform(const Utf8Decoder(allowMalformed: true)).listen(_err.write);
    p.stdout.transform(const Utf8Decoder(allowMalformed: true)).transform(const LineSplitter()).listen((line) {
      if (line.startsWith('out_time_us=') || line.startsWith('out_time_ms=')) {
        final v = int.tryParse(line.substring(line.indexOf('=') + 1));
        if (v != null && v > 0) {
          _outMs = v ~/ 1000;
          _at = DateTime.now();
        }
      }
    });
    var ended = false;
    unawaited(p.exitCode.then((_) => ended = true));
    for (var i = 0; i < 100 && !ended; i++) {
      if (_at != null) return true;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    if (_at != null) return true;
    DiagLog.log('screen', 'capture did not start: ${_err.toString().trim().split('\n').last}');
    p.kill();
    _p = null;
    return false;
  }

  /// How much video there is now (ms).
  int get recordedMs => _at == null ? 0 : _outMs + DateTime.now().difference(_at!).inMilliseconds;

  Future<void> stop() async {
    final p = _p;
    _p = null;
    if (p == null) return;
    try {
      p.stdin.write('q');
      await p.stdin.flush();
      await p.stdin.close();
    } catch (_) {}
    try {
      await p.exitCode.timeout(const Duration(seconds: 10));
    } catch (_) {
      p.kill();
    }
  }
}

/// One stretch of video filmed between pauses.
class _Part {
  _Part(this.file, this.startT, this.headMs, {this.still = false});

  final File file;

  /// Its picture at [headMs] held for its length (made by editing: the
  /// picture waits while a stretch is spoken again, longer).
  final bool still;

  /// When it starts in the recording.
  final int startT;

  /// The file's own start that came before (cut).
  final int headMs;
  int lengthMs = 0;
}

/// A click, for the circle on it.
class _Click {
  const _Click(this.t, this.at, this.right);

  final int t;
  final Offset at;
  final bool right;
}

/// The screen recorder: one at a time, across LocalRoll.
class ScreenRecorder extends ChangeNotifier {
  ScreenRecorder._();

  static final ScreenRecorder instance = ScreenRecorder._();

  AppServices? _s;

  /// 3, 2, 1 before it starts (0: not counting).
  int countdown = 0;

  /// Set up, waiting for "Start" to be clicked.
  bool armed = false;
  bool recording = false;
  bool paused = false;

  /// Drawing on the screen now (the window covers it, with a still of it).
  bool pen = false;
  File? penPicture;
  InkEditor? editor;

  /// One page of marks for each window drawn on: switching to another
  /// window hides them, coming back shows them again.
  final Map<int, InkEditor> _pages = {};
  final Map<String, int> _inkPage = {};
  int _page = 0;

  /// The window in use over time (not LocalRoll's own): whose page shows.
  final List<(int, int)> _front = [];
  int _own = 0, _firstPage = 0;

  /// Pen marks fade after 3 seconds (else they stay until deleted).
  bool fade = false;

  /// The screen pen's layer is used (marks on the real screen, recorded as
  /// they are); without the helper, the old way (a still to draw on).
  bool usesOverlay = false;
  Rect? _framed;

  /// The controls are in the floating panel (LocalRoll's window untouched).
  bool _floating = false;

  void _onOverlay() {
    final on = PenOverlay.instance.draw;
    if (!recording || on == pen) return;
    pen = on;
    _placeBar();
    notifyListeners();
  }

  ScreenSetup? setup;
  final Stopwatch clock = Stopwatch();
  final _Capture _cap = _Capture();
  MicRecorder? _mic;
  Directory? _dir;
  final List<_Part> _parts = [];
  final List<({File file, int headMs, int lengthMs})> _voice = [];
  int _voiceStart = 0, _voiceHead = 0;
  File? _voiceFile;

  /// The sound the PC plays, in parts between pauses like the voice.
  LoopbackRecorder? _sys;
  final List<({File file, int headMs, int lengthMs})> _sysParts = [];
  int _sysStart = 0, _sysHead = 0;
  File? _sysFile;
  final List<_Click> _clicks = [];
  final List<(int, Rect)> _windowAt = [];
  final Map<String, NarrationInk> _inks = {};
  final Map<String, bool> _fades = {};

  /// The screen pen's marks are kept apart from the picture (drawn in when
  /// the video is made, so they can be changed later). False when Windows
  /// could not keep them out of the recording (then they are filmed).
  bool _apart = false;

  /// The pen's marks as the helper reports them: its id → the key of the
  /// mark's current version in [_inks], and when it last changed.
  final Map<String, String> _inkKey = {};
  final Map<String, int> _changedAt = {};
  final Set<String> _drawingKeys = {};
  int _inkSeq = 0;

  /// White / black board over time: (when, 0 none / 1 white / 2 black, where).
  final List<(int, int, Rect)> _boards = [];
  Set<String> _lastIds = {};
  Timer? _poll;
  Rect? _savedWindow;
  bool _left = false, _right = false;
  bool _hkR = false, _hkP = false, _hkD = false;

  /// The area being filmed (screen pixels).
  Rect get area {
    final s = setup!;
    return s.mode == ScreenMode.area && s.area != null ? s.area! : s.screen.rect;
  }

  int get elapsedMs => clock.elapsedMilliseconds;
  double level() => _mic?.level() ?? 0;

  /// How loud the PC's sound is now (null: not recorded).
  /// Remembered choices (the camera's).
  PlayerMemory? get memory => _s?.player;

  double? systemLevel() => _sys == null ? null : _sys!.level();

  /// Global keys (also while LocalRoll is in the background):
  /// Ctrl+Shift+R start / stop, Ctrl+Shift+P pause, Ctrl+Shift+D pen.
  void watchKeys(AppServices s) {
    _s = s;
    PenSession.instance.services = s;
    PenOverlay.instance.toggleKey = s.player.penKey;
    if (!Platform.isWindows) return;
    Timer.periodic(const Duration(milliseconds: 40), (_) {
      final mod = WinScreen.down(0x11) && WinScreen.down(0x10);
      final r = mod && WinScreen.down(0x52), p = mod && WinScreen.down(0x50), d = mod && WinScreen.down(0x44);
      if (r && !_hkR) unawaited(armed ? go() : (recording || countdown > 0 ? stop() : startQuick()));
      if (p && !_hkP && recording) unawaited(togglePause());
      if (d && !_hkD) unawaited(recording ? togglePen() : (countdown > 0 || armed ? Future.value() : PenSession.instance.toggle()));
      _hkR = r;
      _hkP = p;
      _hkD = d;
    });
  }

  /// Ctrl+Shift+R while not recording: the last choice, at once.
  Future<void> startQuick() async {
    final s = _s;
    if (s == null || recording || armed || countdown > 0) return;
    final screens = WinScreen.screens();
    if (screens.isEmpty) return;
    final m = s.player;
    final scr = screens[m.screenIndex.clamp(0, screens.length - 1)];
    // The keys are quick: no waiting for "Start".
    if (await begin(ScreenSetup(mode: ScreenMode.screen, screen: scr, fps: m.screenFps, mic: m.screenMic ? m.mic : null, mouse: m.screenMouse))) await go();
  }

  /// Start: LocalRoll shrinks to the bar (kept out of the video), 3-2-1,
  /// then the screen and the voice are recorded.
  Future<bool> begin(ScreenSetup su) async {
    final s = _s;
    final exe = s?.ffmpeg.ffmpeg;
    if (s == null || exe == null || recording || armed || countdown > 0) return false;
    if (await s.converter.encoders.best() == null) return false;
    setup = su;
    final id = DateTime.now().millisecondsSinceEpoch.toRadixString(36);
    _dir = await Directory.systemTemp.createTemp('lr_screen_$id');
    _parts.clear();
    _voice.clear();
    _sysParts.clear();
    _sys = null;
    _clicks.clear();
    _windowAt.clear();
    _inks.clear();
    _fades.clear();
    _inkKey.clear();
    _changedAt.clear();
    _drawingKeys.clear();
    _boards.clear();
    _apart = false;
    _pages.clear();
    _inkPage.clear();
    _front.clear();
    _lastIds = {};
    clock.reset();
    paused = false;
    pen = false;
    editor = null;
    _own = WinScreen.ownWindow();
    final fg = WinScreen.foreground();
    _page = fg == _own ? 0 : fg;

    // The bar: small, on top, at the top of the screen recorded, never in the video.
    final fromPen = PenSession.instance.active;
    final fromFloating = fromPen && PenSession.instance.floating;
    if (fromPen) {
      // Drawing on the screen already: the recording takes the pen over.
      _savedWindow = PenSession.instance.savedWindow;
      PenSession.instance.handOver();
    } else {
      _savedWindow = WinScreen.ownPlaceRect();
    }
    final o = PenOverlay.instance;
    PenSession.prepareHelper(recording: true);
    usesOverlay = PenOverlay.available && (o.running || await o.start());
    // beta.198: the pen helper's own toolbar is the recording bar too (one
    // toolbar for drawing on the screen, with a red part for recording);
    // LocalRoll's window stays as it is — it can be recorded like any other.
    if (fromFloating) await FloatPanel.instance.stop();
    _floating = usesOverlay;
    if (_floating) {
      await PenSession.instance.attachRecordingBar();
      removeListener(_tellBar);
      addListener(_tellBar);
    }
    if (_floating) {
      _savedWindow = null;
      // LocalRoll in front is a window like any other (its own marks).
      if (fg == _own) _page = _own;
    } else {
      AppNav.instance.fullscreen.value = true;
      await windowManager.setMinimumSize(const Size(200, 40));
      // The toolbar is moved by its grip only; never resized.
      await windowManager.setResizable(false);
      WinScreen.excludeFromCapture(true);
    }
    if (usesOverlay) {
      o.setDraw(false);
      // A window: the marks follow it (its dialogs too); else one layer.
      o.setPerWindow(su.mode == ScreenMode.window);
      // What is recorded: a breathing red frame round the area / window
      // (never in the video).
      o.border(su.mode == ScreenMode.area ? su.area : (su.mode == ScreenMode.window && su.window != null ? WinScreen.windowRect(su.window!.handle) : null));
      o.removeListener(_onOverlay);
      o.addListener(_onOverlay);
    }
    if (!_floating) {
      _placeBar();
      AppNav.instance.navigatorKey.currentState?.push(MaterialPageRoute(settings: const RouteSettings(name: 'screen-record'), builder: (_) => const ScreenRecordPage()));
    }
    // A window: in front, so nothing else is filmed over it.
    if (su.mode == ScreenMode.window && su.window != null) {
      WinScreen.bringToFront(su.window!.handle);
      _page = su.window!.handle;
      if (usesOverlay) {
        o.page(su.window!.handle);
        o.lockPage(su.window!.handle);
      }
    }
    _firstPage = _page;
    // The camera bubble (when switched on): bottom right of what is filmed.
    final camArea = su.mode == ScreenMode.window && su.window != null ? (WinScreen.windowRect(su.window!.handle) ?? area) : area;
    await CameraBubble.instance.begin(s.player, camArea, su.screen.scale);
    // Ready: the bar shows a breathing "Start" until it is clicked.
    armed = true;
    _told = '';
    notifyListeners();
    return true;
  }

  /// "Start" clicked (or Ctrl+Shift+R): the sound and the film start, 3-2-1.
  Future<bool> go() async {
    final s = _s;
    final exe = s?.ffmpeg.ffmpeg;
    final su = setup;
    final dir = _dir;
    if (!armed || s == null || exe == null || su == null || dir == null) return false;
    final enc = await s.converter.encoders.best();
    if (enc == null) return false;
    armed = false;
    final mic = su.mic == null ? null : (_mic = MicRecorder(exe));
    final listening = mic == null ? Future.value(true) : _startVoice();
    if (su.system) _sys = LoopbackRecorder();
    final hearing = _sys == null ? Future.value(true) : _startSystem();
    if (usesOverlay) {
      // The pen's marks stay out of the picture; drawn in when it is made.
      final o = PenOverlay.instance;
      o.onReport = _onReport;
      _apart = true;
      o.capture(false);
    }
    final filming = _cap.start(exe, area, su.fps, enc, File('${dir.path}${Platform.pathSeparator}part_0.mkv'), mouse: su.mouse);
    for (var c = 3; c > 0; c--) {
      countdown = c;
      notifyListeners();
      await Future<void>.delayed(const Duration(seconds: 1));
    }
    final okV = await filming, okA = await listening, okS = await hearing;
    countdown = 0;
    if (!okS) {
      _sys = null;
      _message(tr('screen.system_failed'));
    }
    if (!okV) {
      await _mic?.stop();
      await _sys?.stop();
      if (usesOverlay) {
        PenOverlay.instance.removeListener(_onOverlay);
        PenOverlay.instance.border(null);
        await PenOverlay.instance.stop();
      }
      await CameraBubble.instance.end();
      await _restore();
      notifyListeners();
      _message(tr('screen.failed_start'));
      return false;
    }
    if (!okA) _message(tr('rec.mic_failed'));
    _go(dir, 0);
    if (usesOverlay && _apart) PenOverlay.instance.report(true);
    recording = true;
    notifyListeners();
    _poll = Timer.periodic(const Duration(milliseconds: 16), (_) => _tick());
    DiagLog.log('screen', 'recording ${su.mode.name} ${area.width.round()}x${area.height.round()} @${su.fps}');
    return true;
  }

  Future<bool> _startVoice() async {
    final f = _voiceFile = File('${_dir!.path}${Platform.pathSeparator}voice_${_voice.length}.wav');
    return _mic!.start(setup!.mic!, f);
  }

  Future<bool> _startSystem() {
    final f = _sysFile = File('${_dir!.path}${Platform.pathSeparator}system_${_sysParts.length}.wav');
    return _sys!.start(f);
  }

  Future<void> _stopSystem() async {
    final sys = _sys;
    if (sys == null || !sys.running) return;
    await sys.stop();
    _sysParts.add((file: _sysFile!, headMs: _sysHead, lengthMs: clock.elapsedMilliseconds - _sysStart));
  }

  /// The clock goes on; what was filmed / heard before now is cut.
  void _go(Directory dir, int partIndex) {
    final head = _cap.recordedMs;
    _parts.add(_Part(File('${dir.path}${Platform.pathSeparator}part_$partIndex.mkv'), clock.elapsedMilliseconds, head));
    if (_mic?.running ?? false) {
      final first = _mic!.firstSound ?? DateTime.now();
      _voiceHead = math.max(0, DateTime.now().difference(first).inMilliseconds);
      _voiceStart = clock.elapsedMilliseconds;
    }
    if (_sys?.running ?? false) {
      final first = _sys!.firstSound ?? DateTime.now();
      _sysHead = math.max(0, DateTime.now().difference(first).inMilliseconds);
      _sysStart = clock.elapsedMilliseconds;
    }
    clock.start();
  }

  /// The red part of the pen's toolbar told how things are.
  String _told = '';
  void _tellBar() {
    if (!_floating) return;
    final o = PenOverlay.instance;
    final String what;
    if (countdown > 0) {
      what = 'count $countdown';
    } else if (armed) {
      what = 'ready';
    } else if (recording) {
      what = 'on $paused ${elapsedMs ~/ 1000}';
    } else {
      what = 'off';
    }
    if (what == _told) return;
    _told = what;
    if (countdown > 0) {
      o.barRec('count', a: countdown);
    } else if (armed) {
      o.barRec('ready');
    } else if (recording) {
      o.barRec('on', a: elapsedMs, paused: paused);
    } else {
      o.barRec('off');
    }
  }

  void _placeBar() {
    if (_floating) return;
    final scr = setup!.screen;
    final k = scr.scale;
    final tools = usesOverlay && pen;
    // With the pen's tools: wide enough for every button, else two rows.
    final w = tools ? math.min(1480 * k, scr.rect.width - 40 * k) : 860 * k;
    final h = ((tools ? 140 * (w < 1480 * k ? 1.75 : 1) : 64) + BarTips.line) * k;
    WinScreen.place(BarPlace.rect(Rect.fromLTWH(scr.rect.center.dx - w / 2, scr.rect.top + 12 * k, w, h)), onTop: true, activate: false);
  }

  void _message(String text) {
    final ctx = AppNav.instance.navigatorKey.currentContext;
    if (ctx != null) ScaffoldMessenger.maybeOf(ctx)?.showSnackBar(SnackBar(content: Text(text)));
  }

  int _sample = 0;

  void _tick() {
    if (!recording || paused) return;
    final t = clock.elapsedMilliseconds;
    // Clicks (not on LocalRoll's own bar, not while drawing).
    final l = WinScreen.down(0x01), r = WinScreen.down(0x02);
    if (!pen && ((l && !_left) || (r && !_right))) {
      final at = WinScreen.cursor();
      final own = _floating ? PenOverlay.instance.barRect : WinScreen.ownRect();
      // No pointer in the video: no click rings either.
      if ((own == null || !own.contains(at)) && setup!.mouse) _clicks.add(_Click(t, at, r && !_right));
    }
    _left = l;
    _right = r;
    if (++_sample % 6 == 0) {
      final su = setup!;
      if (su.mode == ScreenMode.window && su.window != null) {
        final rect = WinScreen.windowRect(su.window!.handle);
        if (rect != null && (_windowAt.isEmpty || _windowAt.last.$2 != rect)) _windowAt.add((t, rect));
        // The frame follows the window (and goes while it is minimised).
        if (usesOverlay && rect != _framed) {
          _framed = rect;
          PenOverlay.instance.border(rect);
        }
      }
      // The window in use (LocalRoll's own bar / pen screen does not count).
      final fg = WinScreen.foreground();
      final own = _floating ? 0 : _own;
      // Recording one window: its marks only (as the pen helper does).
      if (fg != 0 && fg != own && !pen && fg != _page && su.mode != ScreenMode.window) {
        _page = fg;
        _front.add((t, fg));
      }
    }
    // Fading marks go from the screen too.
    if (_sample % 6 == 0 && _fades.values.any((f) => f)) {
      for (final ed in _pages.values) {
        final gone = [
          for (final i in ed.inks)
            if (_fades[i.id] == true && t > (ed.sessionStart[i.id] ?? t) + (ed.sessionTimes[i.id]?.last ?? 0) + 3000) i,
        ];
        if (gone.isNotEmpty) {
          ed.inks.removeWhere(gone.contains);
          ed.touched();
        }
      }
    }
  }

  // ------------------------------------------------- the pen's marks

  void _onReport(String line) {
    final sp = line.indexOf(' ');
    final kind = sp < 0 ? line : line.substring(0, sp);
    final rest = sp < 0 ? '' : line.substring(sp + 1);
    final t = clock.elapsedMilliseconds;
    switch (kind) {
      case 'capture':
        if (rest != 'ok') {
          _apart = false;
          DiagLog.log('screen', 'pen marks are filmed (capture $rest)');
        }
      case 'gone':
        if (!_apart) return;
        final key = _inkKey.remove(rest);
        if (key != null) _inks[key]?.removedT ??= t;
      case 'board':
        if (!_apart) return;
        final v = [for (final x in rest.split(' ')) int.tryParse(x) ?? 0];
        if (v.length >= 5) _boards.add((t, v[0], Rect.fromLTRB(v[1].toDouble(), v[2].toDouble(), v[3].toDouble(), v[4].toDouble())));
      case 'mark':
        if (!_apart || !recording) return;
        try {
          _onMark(jsonDecode(rest) as Map<String, dynamic>, t);
        } catch (e) {
          DiagLog.log('screen', 'pen mark not read: $e');
        }
    }
  }

  /// A mark appeared or changed. While it is being drawn its points grow
  /// (kept with their times, so it is drawn again as it was); changed
  /// later (moved, turned, recoloured): the old one goes, the new one
  /// shows from now.
  void _onMark(Map<String, dynamic> j, int t) {
    final oid = '${j['id']}';
    final key = _inkKey[oid];
    final old = key == null ? null : _inks[key];
    final last = _changedAt[oid] ?? t;
    _changedAt[oid] = t;
    if (old != null && old.removedT == null) {
      final ink = _overlayInk(j, key!);
      if (ink == null) return;
      final n = ink.points.length;
      // Being drawn: updates keep coming (a pause of half a second ends it).
      if (_drawingKeys.contains(key) && t - last < 450) {
        final times = List.of(old.times);
        if (ink.tool == InkTool.pen || ink.tool == InkTool.marker) {
          while (times.length < n) {
            times.add(t - old.startT);
          }
          if (times.length > n) times.removeRange(n, times.length);
        } else {
          times
            ..clear()
            ..addAll(n <= 1 ? const [0] : [0, for (var i = 1; i < n; i++) t - old.startT]);
        }
        _inks[key] = NarrationInk(file: 0, ink: ink, startT: old.startT, times: times);
        return;
      }
      _drawingKeys.remove(key);
      if (t - old.startT < 300 && old.times.length <= 1) {
        // Moved just now as well: the same new version.
        _inks[key] = NarrationInk(file: 0, ink: ink, startT: old.startT, times: [0]);
        return;
      }
      old.removedT = t;
    }
    final k = 'o${oid}_${_inkSeq++}';
    final ink = _overlayInk(j, k);
    if (ink == null) return;
    _inkKey[oid] = k;
    _fades[k] = j['fade'] == 1;
    _inkPage[k] = 0;
    // New: points so far all at once; a mark brought back / moved: whole.
    final n = ink.points.length;
    final fresh = old == null;
    _inks[k] = NarrationInk(file: 0, ink: ink, startT: t, times: fresh && n > 1 ? List.filled(n, 0) : [0]);
    if (fresh) _drawingKeys.add(k);
  }

  /// A reported mark (screen pixels) as a mark on the recorded screen
  /// (parts of its width / height).
  InkMark? _overlayInk(Map<String, dynamic> j, String id) {
    final scr = setup!.screen.rect;
    final w = math.max(1.0, scr.width), h = math.max(1.0, scr.height);
    final tool = InkTool.values.where((x) => x.name == j['t']).firstOrNull;
    if (tool == null) return null;
    final p = (j['p'] as List? ?? const []).map((v) => (v as num).toDouble()).toList();
    final pts = [for (var i = 0; i + 1 < p.length; i += 2) Offset((p[i] - scr.left) / w, (p[i + 1] - scr.top) / h)];
    if (pts.isEmpty) return null;
    final lw = (j['w'] as num? ?? 6).toDouble(), sz = (j['s'] as num? ?? 36).toDouble();
    StampShape? shape;
    var color = (j['c'] as num? ?? 0xFFFF3B30).toInt();
    if (tool == InkTool.stamp) {
      final no = (j['pic'] as num? ?? 0).toInt();
      final sent = PenOverlay.instance.stampsSent;
      if (no < 1 || no > sent.length) return null;
      shape = sent[no - 1].$1;
      color = sent[no - 1].$2;
    }
    return InkMark(
      id: id,
      tool: tool,
      color: color,
      // The pen's highlighter is 4× its width (at 38 %); marks draw it 3×.
      width: (tool == InkTool.marker ? lw * 4 / 3 : lw) / h,
      // A number's circle is 0.9 of its size there.
      size: (tool == InkTool.number ? sz * 0.9 : sz) / h,
      points: pts,
      text: j['text'] as String?,
      number: (j['n'] as num?)?.toInt(),
      dx: (j['dx'] as num? ?? 0).toDouble() / w,
      dy: (j['dy'] as num? ?? 0).toDouble() / h,
      scale: (j['k'] as num? ?? 1).toDouble(),
      rotation: (j['r'] as num? ?? 0).toDouble() * math.pi / 180,
      shape: shape,
      color2: tool == InkTool.candle ? (j['c2'] as num?)?.toInt() : null,
      fill: (j['f'] as num?)?.toInt() ?? 0,
      bubble: (j['b'] as num?)?.toInt() ?? 0,
      note: j['note'] as String?,
      // Recordings show a number's words only when kept showing (or all).
      noteShown: j['ns'] == 1,
      textColor: (j['tc'] as num?)?.toInt(),
    );
  }

  Timer? _snapTimer;

  /// A page changed: kept for the video a moment later (not at every
  /// point of a line, so drawing stays smooth).
  void _snapSoon() {
    if (_snapTimer?.isActive ?? false) return;
    _snapTimer = Timer(const Duration(milliseconds: 60), () {
      if (recording) _snapInks(clock.elapsedMilliseconds);
    });
  }

  /// The marks of every page as they are now (kept for the video): when
  /// each was drawn, and when it was rubbed out.
  void _snapInks(int t) {
    final now = <String, InkMark>{};
    for (final e in _pages.entries) {
      final ed = e.value;
      for (final i in [...ed.inks, ?ed.drawing]) {
        final st = ed.sessionStart[i.id];
        if (st == null) continue;
        now[i.id] = i;
        _inkPage[i.id] = e.key;
        _fades.putIfAbsent(i.id, () => fade);
        _inks[i.id] = NarrationInk(file: 0, ink: i.copy(), startT: st, times: List.of(ed.sessionTimes[i.id] ?? const [0]), removedT: null);
      }
    }
    for (final id in _lastIds) {
      if (!now.containsKey(id)) _inks[id]?.removedT ??= t;
    }
    // Back again (undo): shown again from now.
    for (final id in now.keys) {
      final old = _inks[id];
      if (old != null && old.removedT != null && !_lastIds.contains(id)) {
        _inks[id] = NarrationInk(file: 0, ink: old.ink, startT: math.max(old.startT, t), times: const [0], removedT: null);
      }
    }
    _lastIds = now.keys.toSet();
  }

  Future<void> togglePause() async {
    if (!recording) return;
    final exe = _s?.ffmpeg.ffmpeg;
    final enc = await _s?.converter.encoders.best();
    if (!paused) {
      clock.stop();
      paused = true;
      notifyListeners();
      await _cap.stop();
      _parts.last.lengthMs = clock.elapsedMilliseconds - _parts.last.startT;
      if (_mic?.running ?? false) {
        await _mic!.stop();
        _voice.add((file: _voiceFile!, headMs: _voiceHead, lengthMs: clock.elapsedMilliseconds - _voiceStart));
      }
      await _stopSystem();
    } else {
      if (exe == null || enc == null) return;
      final idx = _parts.length;
      final ok = await _cap.start(exe, area, setup!.fps, enc, File('${_dir!.path}${Platform.pathSeparator}part_$idx.mkv'), mouse: setup!.mouse);
      if (!ok) {
        _message(tr('screen.failed_start'));
        return;
      }
      if (_mic != null) await _startVoice();
      if (_sys != null && !await _startSystem()) _message(tr('screen.system_failed'));
      paused = false;
      _go(_dir!, idx);
      notifyListeners();
    }
  }

  /// Pen on: a still of the screen under it, the window over the whole
  /// screen, drawing; off: back to the bar.
  Future<void> togglePen() async {
    if (!recording) return;
    if (usesOverlay) {
      final o = PenOverlay.instance;
      o.setDraw(!o.draw);
      pen = o.draw;
      _placeBar();
      notifyListeners();
      return;
    }
    final s = _s!;
    if (!pen) {
      final exe = s.ffmpeg.ffmpeg;
      if (exe == null) return;
      final scr = setup!.screen;
      final shot = File('${_dir!.path}${Platform.pathSeparator}pen_${DateTime.now().millisecondsSinceEpoch}.png');
      final k = await _Gdi.scale(exe);
      await Process.run(exe, ['-hide_banner', '-loglevel', 'error', '-y', ..._Gdi.input(scr.rect, k, fps: 0, mouse: false), '-frames:v', '1', shot.path],
          environment: _Gdi.env);
      penPicture = shot.existsSync() ? shot : null;
      // The page of the window in use (a new one the first time).
      editor = _pages.putIfAbsent(_page, () {
        final ed = InkEditor(video: false, clock: () => 0, sessionClock: () => clock.elapsedMilliseconds);
        ed.addListener(_snapSoon);
        return ed;
      });
      pen = true;
      WinScreen.place(scr.rect, onTop: true);
    } else {
      _snapInks(clock.elapsedMilliseconds);
      pen = false;
      _placeBar();
    }
    notifyListeners();
  }

  void setFade(bool on) {
    fade = on;
    notifyListeners();
  }

  /// Stop: back to the normal window, then save / send / throw away.
  Future<void> stop() async {
    if (countdown > 0) return;
    if (armed) return cancel();
    if (!recording) return;
    _poll?.cancel();
    _snapInks(clock.elapsedMilliseconds);
    if (!paused) {
      clock.stop();
      await _cap.stop();
      _parts.last.lengthMs = clock.elapsedMilliseconds - _parts.last.startT;
      if (_mic?.running ?? false) {
        await _mic!.stop();
        _voice.add((file: _voiceFile!, headMs: _voiceHead, lengthMs: clock.elapsedMilliseconds - _voiceStart));
      }
      await _stopSystem();
    }
    recording = false;
    paused = false;
    pen = false;
    if (usesOverlay) {
      final o = PenOverlay.instance;
      o.report(false);
      o.onReport = null;
      o.removeListener(_onOverlay);
      o.lockPage(0);
      o.border(null);
      await o.stop();
    }
    final length = clock.elapsedMilliseconds;
    await CameraBubble.instance.end();
    await _restore();
    notifyListeners();
    DiagLog.log('screen', 'recorded ${length ~/ 1000} s');
    await _afterwards(length);
  }

  /// Ready but not started: back, nothing kept.
  Future<void> cancel() async {
    if (!armed) return;
    armed = false;
    if (usesOverlay) {
      final o = PenOverlay.instance;
      o.removeListener(_onOverlay);
      o.lockPage(0);
      o.border(null);
      await o.stop();
    }
    await CameraBubble.instance.end();
    await _restore();
    await _cleanup();
    notifyListeners();
  }

  Future<void> _restore() async {
    if (_floating) {
      _floating = false;
      removeListener(_tellBar);
      PenSession.instance.detachRecordingBar();
      return;
    }
    WinScreen.excludeFromCapture(false);
    final r = _savedWindow;
    if (r != null) WinScreen.place(r, onTop: false);
    await windowManager.setMinimumSize(const Size(960, 620));
    // A normal window again (resizable).
    await windowManager.setResizable(true);
    AppNav.instance.fullscreen.value = false;
    final nav = AppNav.instance.navigatorKey.currentState;
    nav?.popUntil((route) => route.settings.name != 'screen-record');
    try {
      await windowManager.focus();
    } catch (_) {}
  }

  Future<void> _afterwards(int length) async {
    final s = _s!;
    final dir = _dir!;
    final ctx = AppNav.instance.navigatorKey.currentContext;
    if (ctx == null) return;
    final exe = s.ffmpeg.ffmpeg!;
    final voice = File('${dir.path}${Platform.pathSeparator}voice.wav');
    if (_voice.isNotEmpty) await joinVoice(exe, _voice, voice);
    final system = File('${dir.path}${Platform.pathSeparator}system.wav');
    if (_sysParts.isNotEmpty) await joinVoice(exe, _sysParts, system);
    // Kept first: then it can be edited before it is made, and made again.
    final id = DateTime.now().millisecondsSinceEpoch.toRadixString(36);
    final name = _defaultName();
    await _keepSession(id, length, name, voice: voice.existsSync() ? voice : null, system: system.existsSync() ? system : null);
    if (_dir == null) {
      final c = AppNav.instance.navigatorKey.currentContext;
      if (c != null && c.mounted) await afterScreenSession(c, s, id, defaultName: name);
      return;
    }
    while (true) {
      final c = AppNav.instance.navigatorKey.currentContext;
      if (c == null || !c.mounted) return;
      final r = await recordedDialog(c, length, OriginalSound.none, screen: true,
          defaultName: _defaultName());
      if (r == null) return;
      final c2 = AppNav.instance.navigatorKey.currentContext;
      if (c2 == null || !c2.mounted) return;
      if (r.choice == RecordedChoice.discard) {
        final ok = await confirmDiscard(c2, drew: false);
        if (ok == null) continue;
        await _cleanup();
        _message(tr('rec.discarded'));
        return;
      }
      await _make(c2, length, voice.existsSync() ? voice : null,
          system: system.existsSync() ? system : null, send: r.choice == RecordedChoice.saveSend, name: r.name, source: _source);
      return;
    }
  }

  Future<void> _cleanup() async {
    try {
      await _dir?.delete(recursive: true);
    } catch (_) {}
  }

  /// Made: the raw material is kept (not thrown away), so the video can be
  /// made again and changed later.
  Future<void> _keepSession(String id, int length, String name, {File? voice, File? system}) async {
    final s = _s, dir = _dir, su = setup;
    if (s == null || dir == null || su == null) return;
    final sep = Platform.pathSeparator;
    final to = screenSessionFolder(s.settings.dataDir, id);
    try {
      // Only what making it needs: the parts and the joined sounds.
      for (final e in dir.listSync()) {
        final n = e.path.split(sep).last;
        if (n.startsWith('voice_') || n.startsWith('system_') || n.startsWith('pen_')) {
          try {
            e.deleteSync(recursive: true);
          } catch (_) {}
        }
      }
      await to.parent.create(recursive: true);
      try {
        await dir.rename(to.path);
      } catch (_) {
        // Another drive: copied, then removed.
        await to.create(recursive: true);
        for (final e in dir.listSync()) {
          if (e is File) await e.copy('${to.path}$sep${e.path.split(sep).last}');
        }
        await dir.delete(recursive: true);
      }
      final scr = su.screen;
      List<double> r4(Rect r) => [r.left, r.top, r.right, r.bottom];
      final json = {
        'version': 1,
        'mode': su.mode.name,
        'screen': {'index': scr.index, 'rect': r4(scr.rect), 'scale': scr.scale, 'primary': scr.primary},
        'area': r4(area),
        'fps': su.fps,
        'micVol': su.micVol,
        'sysVol': su.sysVol,
        'duck': su.duck,
        'length': length,
        'name': name,
        'source': _source,
        'marksApart': _apart,
        'parts': [
          for (final p in _parts) {'f': p.file.path.split(sep).last, 's': p.startT, 'h': p.headMs, 'l': p.lengthMs},
        ],
        'voice': ?(voice == null ? null : voice.path.split(sep).last),
        'system': ?(system == null ? null : system.path.split(sep).last),
        'clicks': [for (final c in _clicks) [c.t, c.at.dx, c.at.dy, if (c.right) 1 else 0]],
        'windowAt': [for (final (t, r) in _windowAt) [t, ...r4(r)]],
        'inks': [for (final i in _inks.values) i.toJson()],
        'fades': _fades,
        'pageOf': _inkPage,
        'front': [for (final (t, w) in _front) [t, w]],
        'firstPage': _firstPage,
        'boards': [for (final (t, m, r) in _boards) [t, m, ...r4(r)]],
      };
      await File('${to.path}${sep}session.json').writeAsString(jsonEncode(json));
      _dir = null;
      DiagLog.log('screen', 'raw material kept ($id)');
    } catch (e) {
      DiagLog.log('screen', 'raw material not kept: $e');
      await _cleanup();
    }
  }

  /// "Window recording_Sideloadly_20261031-1146", "Screen recording_…",
  /// "Area recording_…".
  String _defaultName() {
    final mode = setup?.mode ?? ScreenMode.screen;
    return switch (mode) {
      ScreenMode.window => recName('', tr('recs.name_win'), DateTime.now(), extra: _source),
      ScreenMode.area => recName('', tr('recs.name_area'), DateTime.now()),
      ScreenMode.screen => recName('', tr('recs.name_full'), DateTime.now()),
    };
  }

  /// What is recorded, for the bar ("Recording: Sideloadly").
  String get recordingWhat => _source;

  /// What was recorded: the program, "Whole screen" or "Area".
  String get _source {
    final su = setup;
    if (su == null) return tr('recs.whole_screen');
    return switch (su.mode) {
      ScreenMode.window => () {
          final w = su.window;
          var p = w == null ? '' : sanitizeFileName(WinScreen.programName(w.handle));
          if (p.isEmpty && w != null) p = sanitizeFileName(programOf(w.title));
          return p.isEmpty ? tr('recs.window') : p;
        }(),
      ScreenMode.area => tr('recs.area'),
      ScreenMode.screen => tr('recs.whole_screen'),
    };
  }

  Future<void> _make(BuildContext context, int length, File? voice,
      {File? system, required bool send, required String name, String source = ''}) async {
    final s = _s!;
    final maker = _ScreenComposer(s);
    // Taken now: a new recording may start while this one waits its turn.
    final su = setup!;
    final parts = [..._parts], clicks = [..._clicks], inks = _inks.values.toList();
    final boards = _apart ? [..._boards] : const <(int, int, Rect)>[];
    final windowAt = su.mode == ScreenMode.window ? [..._windowAt] : const <(int, Rect)>[];
    final fades = Map.of(_fades), pageOf = Map.of(_inkPage), front = [..._front], firstPage = _firstPage, at = area;
    final sessionId = DateTime.now().millisecondsSinceEpoch.toRadixString(36);
    // In the background: the app stays usable meanwhile.
    final f = await BgTasks.instance.run<File?>(
      title: '${tr('screen.making')} · $name',
      heavy: true,
      ok: (r) => r != null,
      open: () => AppNav.instance.selectTab(AppNav.screen),
      job: (t) {
        t.onCancel = maker.cancel;
        return maker.make(
      boards: boards,
      sessionId: sessionId,
      parts: parts,
      length: length,
      area: at,
      screen: su.screen,
      windowAt: windowAt,
      clicks: clicks,
      inks: inks,
      fades: fades,
      pageOf: pageOf,
      front: front,
      firstPage: firstPage,
      voice: voice,
      system: system,
      micVol: su.micVol,
      sysVol: su.sysVol,
      duck: su.duck,
      name: name,
      source: source,
      fps: su.fps,
      onProgress: t.setProgress,
    );
      },
    );
    if (f != null) {
      await _keepSession(sessionId, length, name, voice: voice, system: system);
    } else {
      await _cleanup();
    }
    final c = AppNav.instance.navigatorKey.currentContext;
    if (c == null || !c.mounted) return;
    final messenger = ScaffoldMessenger.of(c);
    if (f == null) {
      messenger.showSnackBar(SnackBar(content: Text(tr('rec.failed'))));
      return;
    }
    Future<void> sendIt() async {
      final lib = s.library;
      final root = '${lib.rootPath}${Platform.pathSeparator}';
      final item = f.path.toLowerCase().startsWith(root.toLowerCase())
          ? lib.findByRel(f.path.substring(root.length).replaceAll(Platform.pathSeparator, '/'))
          : null;
      final name = f.path.split(Platform.pathSeparator).last;
      final file = item != null ? SendFile.fromLibrary(lib, item) : SendFile.plain(f, name);
      final cc = AppNav.instance.navigatorKey.currentContext;
      if (file != null && cc != null && cc.mounted) await sendToPc(cc, s, [file], name);
    }

    if (send) {
      await sendIt();
      return;
    }
    showSavedBar(c, s, f);
  }
}

/// One stretch of the finished video: from one part, one framing.
class _Piece {
  _Piece(this.part, this.startT, this.endT, this.crop);

  final _Part part;
  final int startT;
  int endT;

  /// Inside the filmed area (pixels).
  final Rect crop;
}

/// Makes the finished video: the filmed parts (between pauses), framed on
/// the window if a window was recorded (following it), with the pen marks
/// and click circles drawn on, and the voice.
class _ScreenComposer {
  _ScreenComposer(this.s);

  final AppServices s;
  Process? _proc;
  bool _cancelled = false;

  void cancel() {
    _cancelled = true;
    _proc?.kill();
  }

  static String _secs(int ms) => (ms / 1000).toStringAsFixed(3);
  static int _even(double v) => math.max(2, (v / 2).floor() * 2);

  Future<bool> _run(String exe, List<String> args, {Future<void> Function(IOSink)? feed}) async {
    if (_cancelled) return false;
    final p = _proc = await ChildProcs.start(exe, args);
    final err = StringBuffer();
    p.stderr.transform(const Utf8Decoder(allowMalformed: true)).listen(err.write);
    unawaited(p.stdout.drain<void>());
    if (feed != null) {
      try {
        await feed(p.stdin);
      } catch (e) {
        DiagLog.log('screen', 'marks not handed over: $e');
      }
      try {
        await p.stdin.close();
      } catch (_) {}
    }
    final code = await p.exitCode;
    _proc = null;
    if (code != 0 && !_cancelled) DiagLog.log('screen', 'ffmpeg failed: ${err.toString().trim().split('\n').last}');
    return code == 0;
  }

  Future<File?> make({
    required List<_Part> parts,
    required int length,
    required Rect area,
    required ScreenInfo screen,
    required List<(int, Rect)> windowAt,
    required List<_Click> clicks,
    required List<NarrationInk> inks,
    required Map<String, bool> fades,
    required Map<String, int> pageOf,
    required List<(int, int)> front,
    required int firstPage,
    required File? voice,
    File? system,
    double micVol = 1,
    double sysVol = 1,
    bool duck = true,
    required String name,
    String source = '',
    required int fps,
    required void Function(double) onProgress,
    List<(int, int, Rect)> boards = const [],
    String? sessionId,
  }) async {
    final exe = s.ffmpeg.ffmpeg;
    final enc = await s.converter.encoders.best();
    if (exe == null || enc == null || parts.isEmpty) return null;
    final full = Rect.fromLTWH(0, 0, ((area.width.round() ~/ 2) * 2).toDouble(), ((area.height.round() ~/ 2) * 2).toDouble());
    Rect cropAt(int t) {
      if (windowAt.isEmpty) return full;
      var r = windowAt.first.$2;
      for (final (wt, wr) in windowAt) {
        if (wt > t) break;
        r = wr;
      }
      final c = r.translate(-area.left, -area.top).intersect(full);
      return c.isEmpty || c.width < 16 || c.height < 16 ? full : c;
    }

    // Pieces: each part, cut again wherever the window moved.
    final pieces = <_Piece>[];
    for (final p in parts) {
      if (p.lengthMs <= 0) continue;
      final end = p.startT + p.lengthMs;
      var cur = _Piece(p, p.startT, end, cropAt(p.startT));
      pieces.add(cur);
      for (final (wt, _) in windowAt) {
        if (wt <= cur.startT || wt >= end) continue;
        final c = cropAt(wt);
        if (c == cur.crop) continue;
        if (wt - cur.startT < 150) continue;
        cur.endT = wt;
        cur = _Piece(p, wt, end, c);
        pieces.add(cur);
      }
    }
    if (pieces.isEmpty) return null;
    final first = pieces.first.crop;
    final k = math.min(1.0, 3840 / math.max(first.width, first.height));
    final w = _even(first.width * k), h = _even(first.height * k);
    final ko = math.min(1.0, 1920 / math.max(w, h));
    final ow = _even(w * ko), oh = _even(h * ko);
    const ofps = 30;
    final dir = await Directory.systemTemp.createTemp('lr_screen_out');
    final sep = Platform.pathSeparator;
    try {
      final total = pieces.fold<int>(0, (a, p) => a + (p.endT - p.startT));
      var done = 0;
      final outs = <String>[];
      for (var i = 0; i < pieces.length && !_cancelled; i++) {
        final p = pieces[i];
        final len = p.endT - p.startT;
        final still = p.part.still;
        final local = still ? p.part.headMs : p.part.headMs + (p.startT - p.part.startT);
        final c = p.crop;
        final out = '${dir.path}${sep}p$i.mp4';
        final frames = (len / 1000 * ofps).ceil() + 1;
        final args = [
          '-hide_banner', '-loglevel', 'error', '-y',
          '-ss', _secs(local), '-t', still ? '0.2' : _secs(len + 200), '-i', p.part.file.path,
          '-f', 'rawvideo', '-pix_fmt', 'rgba', '-s', '${ow}x$oh', '-framerate', '$ofps', '-i', 'pipe:0',
          '-filter_complex',
          '[0:v]crop=${_even(c.width)}:${_even(c.height)}:${c.left.round()}:${c.top.round()},'
              'scale=$w:$h:force_original_aspect_ratio=decrease,pad=$w:$h:(ow-iw)/2:(oh-ih)/2,setsar=1,'
              '${still ? 'trim=end_frame=1,setpts=PTS-STARTPTS,tpad=stop_mode=clone:stop_duration=${_secs(len + 200)},' : ''}'
              'fps=$fps,setpts=PTS-STARTPTS[base];'
              '[1:v]scale=$w:$h,format=rgba[ov];[base][ov]overlay=0:0:eof_action=repeat,format=nv12[v]',
          '-map', '[v]',
          ...H264Encoders.args(enc, high: true, width: w, height: h, fps: fps.toDouble()),
          '-g', '$fps', '-an', '-t', _secs(len),
          out,
        ];
        final start = done;
        final ok = await _run(exe, args, feed: (stdin) async {
          final size = Size(ow.toDouble(), oh.toDouble());
          for (var f = 0; f < frames && !_cancelled; f++) {
            final t = p.startT + (f * 1000 / ofps).round();
            final rec = ui.PictureRecorder();
            _paint(Canvas(rec), size, t, area, screen, c, clicks, inks, fades, _pageAt(t, front, firstPage), pageOf, boards);
            final img = await rec.endRecording().toImage(ow, oh);
            final bytes = await img.toByteData(format: ui.ImageByteFormat.rawStraightRgba);
            img.dispose();
            if (bytes == null) break;
            stdin.add(bytes.buffer.asUint8List());
            await stdin.flush();
            if (f % 15 == 0) onProgress(((start + f * 1000 / ofps) / total * 0.92).clamp(0.0, 0.92));
          }
        });
        if (!ok) return null;
        outs.add(out);
        done += len;
      }
      if (_cancelled) return null;
      final list = File('${dir.path}${sep}list.txt');
      await list.writeAsString([for (final o in outs) "file '${o.replaceAll("'", "'\\''")}'"].join('\n'));
      final joined = '${dir.path}${sep}joined.mp4';
      if (!await _run(exe, ['-hide_banner', '-loglevel', 'error', '-y', '-f', 'concat', '-safe', '0', '-i', list.path, '-c', 'copy', joined])) return null;
      onProgress(0.96);
      final folder = Snapshots.folder(s, screen: true);
      await Directory(folder).create(recursive: true);
      final out = LibraryIndex.uniquePath(folder, sanitizeFileName('$name.mp4'));
      // The voice and the PC's sound, each at its volume; the PC's lowered
      // while speaking.
      final v = voice != null ? 1 : null;
      final y = system != null ? (v == null ? 1 : 2) : null;
      String? graph;
      if (v != null && y != null) {
        graph = '[$v:a]$mixFormat,volume=${micVol.toStringAsFixed(2)},asplit=2[m][k];'
            '[$y:a]$mixFormat,volume=${sysVol.toStringAsFixed(2)}[q];'
            '${duck ? '${duckFilter('q', 'k', 'd')};[d]' : '[q]'}[m]amix=inputs=2:duration=longest:normalize=0[a]';
      } else if (v != null || y != null) {
        graph = '[${v ?? y}:a]$mixFormat,volume=${(v != null ? micVol : sysVol).toStringAsFixed(2)}[a]';
      }
      final ok = await _run(exe, [
        '-hide_banner', '-loglevel', 'error', '-y',
        '-i', joined,
        if (voice != null) ...['-i', voice.path],
        if (system != null) ...['-i', system.path],
        if (graph != null) ...['-filter_complex', graph],
        '-map', '0:v', if (graph != null) ...['-map', '[a]'],
        '-c:v', 'copy', if (graph != null) ...['-c:a', 'aac', '-b:a', '160k', '-shortest'],
        '-movflags', '+faststart',
        out,
      ]);
      if (!ok || !File(out).existsSync()) return null;
      onProgress(1);
      return Snapshots.done(s, File(out), video: true, kind: RecKind.screen, source: source, lengthMs: length, narrationId: sessionId);
    } catch (e) {
      DiagLog.log('screen', 'not made: $e');
      return null;
    } finally {
      try {
        await dir.delete(recursive: true);
      } catch (_) {}
    }
  }

  /// Whose page shows at [t]: the window in use then.
  static int _pageAt(int t, List<(int, int)> front, int first) {
    var p = first;
    for (final (ft, w) in front) {
      if (ft > t) break;
      p = w;
    }
    return p;
  }

  /// Pen marks (of [page]) and click circles at [t], on the finished frame.
  void _paint(Canvas c, Size out, int t, Rect area, ScreenInfo screen, Rect crop, List<_Click> clicks, List<NarrationInk> inks, Map<String, bool> fades,
      int page, Map<String, int> pageOf, [List<(int, int, Rect)> boards = const []]) {
    final fit = math.min(out.width / crop.width, out.height / crop.height);
    final padX = (out.width - crop.width * fit) / 2, padY = (out.height - crop.height * fit) / 2;
    c.save();
    c.clipRect(Offset.zero & out);
    c.translate(padX, padY);
    c.scale(fit);
    // From screen pixels to the filmed area's pixels, minus the framing.
    c.translate(-area.left - crop.left, -area.top - crop.top);
    // The white / black board under the marks.
    (int, int, Rect)? board;
    for (final b in boards) {
      if (b.$1 > t) break;
      board = b;
    }
    if (board != null && board.$2 != 0) {
      c.drawRect(board.$3, Paint()..color = board.$2 == 1 ? const Color(0xFFFAFAF7) : const Color(0xFF1E2A24));
    }
    // Pen marks (drawn over the whole screen they were made on).
    c.save();
    c.translate(screen.rect.left, screen.rect.top);
    final scr = screen.rect.size;
    for (final i in inks) {
      if (t < i.startT) continue;
      final p = pageOf[i.ink.id] ?? 0;
      if (p != 0 && p != page) continue;
      final drawn = i.times.isEmpty ? 0 : i.times.last;
      var until = i.removedT;
      double alpha = 1;
      if (fades[i.ink.id] == true) {
        final end = i.startT + drawn + 3000;
        until = until == null ? end : math.min(until, end);
        if (t > end - 500) alpha = ((end - t) / 500).clamp(0.0, 1.0);
      }
      if (until != null && t >= until) continue;
      final m = i.ink.copy()
        ..times = i.times
        ..live = true;
      if (alpha < 1) c.saveLayer(null, Paint()..color = Color.fromRGBO(0, 0, 0, alpha));
      InkGeometry.paint(c, scr, m, upto: t - i.startT);
      if (alpha < 1) c.restore();
    }
    c.restore();
    // Click circles: a ring that grows and fades in half a second.
    for (final k in clicks) {
      final d = t - k.t;
      if (d < 0 || d > 500) continue;
      final f = d / 500;
      final r = (10 + 26 * f) / fit;
      final color = k.right ? const Color(0xFF6FB3F0) : const Color(0xFFFFB547);
      c.drawCircle(k.at, r, Paint()..color = color.withValues(alpha: 0.25 * (1 - f)));
      c.drawCircle(
        k.at,
        r,
        Paint()
          ..color = color.withValues(alpha: 0.9 * (1 - f))
          ..style = PaintingStyle.stroke
          ..strokeWidth = 3 / fit,
      );
    }
    c.restore();
  }
}

// ------------------------------------------------------------------ UI

/// Choose what to record: a whole screen, a window, or an area.
/// [initial]: start with this kind chosen (else the last one).
Future<ScreenSetup?> showScreenSetup(BuildContext context, AppServices s, {ScreenMode? initial}) async {
  final screens = WinScreen.screens();
  if (screens.isEmpty) return null;
  final windows = WinScreen.windows();
  final m = s.player;
  var mode = initial ?? ScreenMode.values.firstWhere((x) => x.name == m.screenMode, orElse: () => ScreenMode.screen);
  if (mode == ScreenMode.window && windows.isEmpty) mode = ScreenMode.screen;
  var screen = screens[m.screenIndex.clamp(0, screens.length - 1)];
  WindowInfo? window = windows.isEmpty ? null : windows.first;
  var fps = m.screenFps;
  var withMic = m.screenMic;
  var withSystem = m.screenSystem && LoopbackRecorder.available;
  var micVol = m.screenMicVol, sysVol = m.screenSysVol;
  var duck = m.screenDuck;
  var mouse = m.screenMouse;
  final mic = MicRecorder(s.ffmpeg.ffmpeg);
  var micName = m.mic;
  // While choosing, LocalRoll stays over the window brought forward.
  await windowManager.setAlwaysOnTop(true);
  // Another window chosen: LocalRoll steps back for a moment so that one
  // shows in front with an orange frame, then LocalRoll comes back.
  var shown = 0;
  var open = true;
  Future<void> showChosen(WindowInfo x) async {
    final n = ++shown;
    await windowManager.setAlwaysOnTop(false);
    WinScreen.bringToFront(x.handle);
    final r = WinScreen.windowRect(x.handle);
    if (r != null) ScreenPick.flash(r);
    await Future<void>.delayed(const Duration(milliseconds: 1500));
    if (!open || n != shown) return;
    await windowManager.setAlwaysOnTop(true);
    await windowManager.focus();
  }
  final choice = await showLrDialog<bool>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, set) => AlertDialog(
        content: SizedBox(
          width: 480,
          child: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              // Chosen on the card already: just what it is.
              if (initial != null)
                Text(tr('screen.rec_title', {'what': tr('screen.mode_${mode.name}')}),
                    style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700))
              else
              SegmentedButton<ScreenMode>(
                showSelectedIcon: false,
                segments: [
                  ButtonSegment(value: ScreenMode.screen, icon: const Icon(Icons.desktop_windows_rounded), label: Text(tr('screen.mode_screen'))),
                  ButtonSegment(value: ScreenMode.window, icon: const Icon(Icons.web_asset_rounded), label: Text(tr('screen.mode_window')), enabled: windows.isNotEmpty),
                  ButtonSegment(value: ScreenMode.area, icon: const Icon(Icons.crop_rounded), label: Text(tr('screen.mode_area'))),
                ],
                selected: {mode},
                onSelectionChanged: (v) => set(() => mode = v.first),
              ),
              const SizedBox(height: 14),
              if (screens.length > 1) ...[
                Text(tr('screen.which_screen'), style: const TextStyle(color: LrColors.muted)),
                const SizedBox(height: 6),
                Wrap(spacing: 8, children: [
                  for (final x in screens)
                    ChoiceChip(
                      selected: x.index == screen.index,
                      onSelected: (_) => set(() => screen = x),
                      label: Text('${tr('screen.screen_n', {'n': x.index + 1})}${x.primary ? ' · ${tr('screen.primary')}' : ''}  '
                          '${x.rect.width.round()}×${x.rect.height.round()}'),
                    ),
                ]),
                const SizedBox(height: 12),
              ],
              if (mode == ScreenMode.window) ...[
                FilledButton.tonalIcon(
                  onPressed: () async {
                    final w = await _pickWindow(ctx, s, screen);
                    if (w == null) return;
                    set(() {
                      if (!windows.any((x) => x.handle == w.handle)) windows.insert(0, w);
                      window = w;
                    });
                  },
                  icon: const Icon(Icons.ads_click_rounded, size: 18),
                  label: Text(tr('screen.pick_window')),
                ),
                const SizedBox(height: 10),
                Text(tr('screen.which_window'), style: const TextStyle(color: LrColors.muted)),
                const SizedBox(height: 6),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 220),
                  child: ListView(shrinkWrap: true, children: [
                    for (final x in windows)
                      RadioListTile<int>(
                        dense: true,
                        value: x.handle,
                        // ignore: deprecated_member_use
                        groupValue: window?.handle,
                        // ignore: deprecated_member_use
                        onChanged: (_) {
                          set(() => window = x);
                          unawaited(showChosen(x));
                        },
                        title: Text(x.title, maxLines: 1, overflow: TextOverflow.ellipsis),
                        subtitle: Text('${x.rect.width.round()}×${x.rect.height.round()}'),
                        contentPadding: EdgeInsets.zero,
                      ),
                  ]),
                ),
                Text(tr('screen.window_tip'), style: const TextStyle(color: LrColors.muted, fontSize: 12.5)),
                const SizedBox(height: 12),
              ],
              if (mode == ScreenMode.area) ...[
                Text(tr('screen.area_tip'), style: const TextStyle(color: LrColors.muted, fontSize: 12.5)),
                const SizedBox(height: 12),
              ],
              CheckboxListTile(
                value: withMic,
                onChanged: (v) => set(() => withMic = v ?? true),
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                title: Text(tr('screen.with_mic')),
                subtitle: Text(micName ?? tr('screen.mic_choose')),
                secondary: TextButton(
                  onPressed: () async {
                    final n = await pickMicrophone(ctx, mic, current: micName);
                    if (n != null) set(() => micName = n);
                  },
                  child: Text(tr('screen.mic_change')),
                ),
              ),
              if (withMic) _volume(tr('screen.mic_volume'), micVol, (v) => set(() => micVol = v)),
              CheckboxListTile(
                value: withSystem,
                onChanged: LoopbackRecorder.available ? (v) => set(() => withSystem = v ?? true) : null,
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                title: Text(tr('screen.with_system')),
                subtitle: Text(tr(LoopbackRecorder.available ? 'screen.with_system_tip' : 'screen.system_missing')),
              ),
              if (withSystem) _volume(tr('screen.system_volume'), sysVol, (v) => set(() => sysVol = v)),
              if (withSystem && withMic)
                CheckboxListTile(
                  value: duck,
                  onChanged: (v) => set(() => duck = v ?? true),
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  title: Text(tr('screen.duck')),
                  subtitle: Text(tr('screen.duck_tip')),
                ),
              CameraOptions(memory: m),
              CheckboxListTile(
                value: mouse,
                onChanged: (v) => set(() => mouse = v ?? true),
                contentPadding: EdgeInsets.zero,
                controlAffinity: ListTileControlAffinity.leading,
                title: Text(tr('screen.mouse')),
                subtitle: Text(tr('screen.mouse_tip')),
              ),
              Row(children: [
                Text(tr('screen.fps'), style: const TextStyle(color: LrColors.muted)),
                const SizedBox(width: 12),
                SegmentedButton<int>(
                  showSelectedIcon: false,
                  segments: const [ButtonSegment(value: 30, label: Text('30')), ButtonSegment(value: 60, label: Text('60'))],
                  selected: {fps},
                  onSelectionChanged: (v) => set(() => fps = v.first),
                ),
              ]),
              const SizedBox(height: 10),
              Text(tr('screen.keys_tip'), style: const TextStyle(color: LrColors.muted, fontSize: 12.5, height: 1.5)),
            ]),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('common.cancel'))),
          FilledButton.icon(
            onPressed: () => Navigator.pop(ctx, true),
            icon: const Icon(Icons.fiber_manual_record_rounded, size: 18),
            label: Text(tr(mode == ScreenMode.area ? 'screen.pick_area' : 'screen.prepare')),
          ),
        ],
      ),
    ),
  );
  open = false;
  await windowManager.setAlwaysOnTop(false);
  if (choice != true || !context.mounted) return null;
  if (withMic && micName == null) {
    micName = await pickMicrophone(context, mic);
    if (micName == null) withMic = false;
  }
  if (micName != null) m.setMic(micName);
  m.setScreen(mode: mode.name, index: screen.index, fps: fps, mic: withMic);
  m.setScreenSound(system: withSystem, micVol: micVol, sysVol: sysVol, duck: duck);
  m.setScreenMouse(mouse);
  if (mode == ScreenMode.window && window != null) {
    // Where it is now; the screen it is on.
    final now = WinScreen.windowRect(window!.handle);
    if (now != null) window = WindowInfo(handle: window!.handle, title: window!.title, rect: now);
    final c = window!.rect.center;
    screen = screens.firstWhere((x) => x.rect.contains(c), orElse: () => screen);
  }
  Rect? area;
  if (mode == ScreenMode.area) {
    if (!context.mounted) return null;
    area = await _pickArea(context, s, screen);
    if (area == null) return null;
  }
  return ScreenSetup(
    mode: mode,
    screen: screen,
    window: mode == ScreenMode.window ? window : null,
    area: area,
    fps: fps,
    mic: withMic ? micName : null,
    system: withSystem,
    micVol: micVol,
    sysVol: sysVol,
    duck: duck,
    mouse: mouse,
  );
}

/// "Voice volume ——o—— 100 %".
Widget _volume(String label, double v, ValueChanged<double> on) => Padding(
      padding: const EdgeInsets.only(left: 40, bottom: 4),
      child: Row(children: [
        SizedBox(width: 110, child: Text(label, style: const TextStyle(color: LrColors.muted, fontSize: 12.5))),
        Expanded(child: Slider(value: v, max: 2, divisions: 20, label: '${(v * 100).round()} %', onChanged: on)),
        SizedBox(width: 48, child: Text('${(v * 100).round()} %', style: const TextStyle(fontSize: 12.5))),
      ]),
    );

/// Point at a window on a still of [screen] (it lights up), click to take it.
Future<WindowInfo?> _pickWindow(BuildContext context, AppServices s, ScreenInfo screen) async {
  final exe = s.ffmpeg.ffmpeg;
  if (exe == null) return null;
  final saved = WinScreen.ownPlaceRect();
  final list = [for (final w in WinScreen.windows()) if (w.rect.overlaps(screen.rect)) w];
  final shot = await _Gdi.still(exe, screen);
  if (shot == null) return null;
  AppNav.instance.fullscreen.value = true;
  await windowManager.setMinimumSize(const Size(200, 40));
  WinScreen.place(screen.rect, onTop: true);
  if (!context.mounted) return null;
  final picked = await Navigator.of(context).push<WindowInfo>(MaterialPageRoute(builder: (_) => _WindowPicker(shot: shot, screen: screen, windows: list)));
  AppNav.instance.fullscreen.value = false;
  if (saved != null) WinScreen.place(saved, onTop: false);
  await windowManager.setMinimumSize(const Size(960, 620));
  try {
    await shot.delete();
  } catch (_) {}
  return picked;
}

class _WindowPicker extends StatefulWidget {
  const _WindowPicker({required this.shot, required this.screen, required this.windows});

  final File shot;
  final ScreenInfo screen;
  final List<WindowInfo> windows;

  @override
  State<_WindowPicker> createState() => _WindowPickerState();
}

class _WindowPickerState extends State<_WindowPicker> {
  WindowInfo? _over;

  WindowInfo? _at(Offset local, Size size) {
    final r = widget.screen.rect;
    final p = Offset(r.left + local.dx / size.width * r.width, r.top + local.dy / size.height * r.height);
    return WinScreen.windowAt(widget.windows, p);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        backgroundColor: Colors.black,
        body: LayoutBuilder(builder: (context, c) {
          final size = Size(c.maxWidth, c.maxHeight);
          final r = widget.screen.rect;
          Rect? box;
          final o = _over;
          if (o != null) {
            box = Rect.fromLTRB(
              (o.rect.left - r.left) / r.width * size.width,
              (o.rect.top - r.top) / r.height * size.height,
              (o.rect.right - r.left) / r.width * size.width,
              (o.rect.bottom - r.top) / r.height * size.height,
            ).intersect(Offset.zero & size);
          }
          return Focus(
            autofocus: true,
            onKeyEvent: (_, e) {
              if (e is KeyDownEvent && e.logicalKey == LogicalKeyboardKey.escape) {
                Navigator.pop(context);
                return KeyEventResult.handled;
              }
              return KeyEventResult.ignored;
            },
            child: MouseRegion(
              cursor: SystemMouseCursors.click,
              onHover: (e) {
                final w = _at(e.localPosition, size);
                if (w?.handle != _over?.handle) setState(() => _over = w);
              },
              child: GestureDetector(
                onTapUp: (d) {
                  final w = _at(d.localPosition, size);
                  if (w != null) Navigator.pop(context, w);
                },
                child: Stack(fit: StackFit.expand, children: [
                  Image.file(widget.shot, fit: BoxFit.fill),
                  CustomPaint(painter: _AreaPainter(box)),
                  Positioned(
                    top: 24,
                    left: 0,
                    right: 0,
                    child: Center(
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                        decoration: BoxDecoration(color: const Color(0xE6202020), borderRadius: BorderRadius.circular(10)),
                        child: Text(o == null ? tr('screen.pick_window_tip') : o.title, style: const TextStyle(color: Colors.white)),
                      ),
                    ),
                  ),
                ]),
              ),
            ),
          );
        }),
      );
}

/// Drag a box on a still of the screen (LocalRoll covers that screen for it).
/// "Snip": the screen under the mouse is frozen, a box is dragged over the
/// part wanted, that part comes back as a PNG (Keepnear itself left out).
/// [live] (started inside Keepnear): Keepnear first shrinks to a small bar
/// on top; switch to any window (Alt+Tab, a click), then "Snip" (or the
/// snip key). Otherwise the screen as it is now.
Future<File?> snipScreen(BuildContext context, AppServices s, {bool live = false}) async {
  final exe = s.ffmpeg.ffmpeg;
  final screens = WinScreen.screens();
  if (exe == null || screens.isEmpty) return null;
  final c = WinScreen.cursor();
  var screen = screens.firstWhere((x) => x.rect.contains(c), orElse: () => screens.first);
  final saved = WinScreen.ownPlaceRect();
  if (live) {
    final target = await _snipBar(context, screen);
    if (target == null || !context.mounted) {
      await _snipBack(saved);
      return null;
    }
    // The screen of the window chosen (else the one with the mouse).
    final r = target == 0 ? null : WinScreen.windowRect(target);
    final at = r?.center ?? WinScreen.cursor();
    screen = screens.firstWhere((x) => x.rect.contains(at), orElse: () => screen);
    await windowManager.hide();
    await Future<void>.delayed(const Duration(milliseconds: 250));
  }
  final shot = await _Gdi.still(exe, screen);
  if (shot == null || !context.mounted) {
    if (live) await _snipBack(saved);
    return null;
  }
  AppNav.instance.fullscreen.value = true;
  await windowManager.setMinimumSize(const Size(200, 40));
  // From the global key, Keepnear may be hidden or minimized.
  if (!await windowManager.isVisible() || await windowManager.isMinimized()) {
    await windowManager.restore();
    await windowManager.show();
  }
  WinScreen.place(screen.rect, onTop: true);
  await windowManager.focus();
  if (!context.mounted) return null;
  final picked = await Navigator.of(context).push<Rect>(MaterialPageRoute(builder: (_) => _AreaPicker(shot: shot)));
  AppNav.instance.fullscreen.value = false;
  if (saved != null) WinScreen.place(saved, onTop: false);
  await windowManager.setMinimumSize(const Size(960, 620));
  if (picked == null) {
    try {
      await shot.delete();
    } catch (_) {}
    return null;
  }
  final out = File('${Directory.systemTemp.path}${Platform.pathSeparator}lr_snip_${DateTime.now().microsecondsSinceEpoch}.png');
  final crop = 'crop=iw*${picked.width.toStringAsFixed(5)}:ih*${picked.height.toStringAsFixed(5)}:'
      'iw*${picked.left.toStringAsFixed(5)}:ih*${picked.top.toStringAsFixed(5)}';
  await Process.run(exe, ['-hide_banner', '-loglevel', 'error', '-y', '-i', shot.path, '-vf', crop, out.path]);
  try {
    await shot.delete();
  } catch (_) {}
  return out.existsSync() ? out : null;
}

Future<void> _snipBack(Rect? saved) async {
  AppNav.instance.fullscreen.value = false;
  if (saved != null) WinScreen.place(saved, onTop: false);
  await windowManager.setMinimumSize(const Size(960, 620));
  if (!await windowManager.isVisible()) await windowManager.show();
}

/// Keepnear as a small bar at the top of [screen]; the window in use when
/// "Snip" is pressed (0: none known), or null: cancelled.
Future<int?> _snipBar(BuildContext context, ScreenInfo screen) async {
  AppNav.instance.fullscreen.value = true;
  await windowManager.setMinimumSize(const Size(200, 40));
  final k = screen.scale;
  final w = 640 * k, h = 64 * k;
  WinScreen.place(Rect.fromLTWH(screen.rect.center.dx - w / 2, screen.rect.top + 10 * k, w, h), onTop: true, activate: false);
  if (!context.mounted) return null;
  return Navigator.of(context).push<int>(PageRouteBuilder(
    opaque: true,
    pageBuilder: (_, _, _) => const _SnipBar(),
    transitionDuration: Duration.zero,
  ));
}

/// The snip key while the bar is up: snip now. False: no bar.
bool snipBarGo() {
  final b = _SnipBarState._active;
  if (b == null) return false;
  b._go();
  return true;
}

class _SnipBar extends StatefulWidget {
  const _SnipBar();

  @override
  State<_SnipBar> createState() => _SnipBarState();
}

class _SnipBarState extends State<_SnipBar> {
  static _SnipBarState? _active;
  Timer? _watch;
  int _last = 0;
  final int _own = WinScreen.ownWindow();
  String _name = '';

  @override
  void initState() {
    super.initState();
    _active = this;
    // The window in use, as the person switches (not Keepnear's own).
    _watch = Timer.periodic(const Duration(milliseconds: 250), (_) {
      final fg = WinScreen.foreground();
      if (fg == 0 || fg == _own || fg == _last) return;
      _last = fg;
      final n = WinScreen.programName(fg);
      if (mounted && n != _name) setState(() => _name = n);
    });
  }

  @override
  void dispose() {
    _watch?.cancel();
    if (_active == this) _active = null;
    super.dispose();
  }

  void _go() {
    if (!mounted) return;
    _active = null;
    Navigator.of(context).pop(_last);
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        backgroundColor: const Color(0xFF1C2433),
        body: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14),
          child: Row(children: [
            const Icon(Icons.crop_free_rounded, color: Colors.white, size: 26),
            const SizedBox(width: 12),
            Expanded(
              child: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(tr('snip.bar_title'),
                    maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600, fontSize: 14)),
                const SizedBox(height: 2),
                Text(_name.isEmpty ? tr('snip.bar_hint') : tr('snip.bar_now', {'name': _name}),
                    maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(color: Colors.white70, fontSize: 12)),
              ]),
            ),
            const SizedBox(width: 10),
            FilledButton.icon(onPressed: _go, icon: const Icon(Icons.content_cut_rounded, size: 18), label: Text(tr('snip.bar_go'))),
            const SizedBox(width: 6),
            TextButton(
              style: TextButton.styleFrom(foregroundColor: Colors.white70),
              onPressed: () => Navigator.of(context).pop(),
              child: Text(tr('common.cancel')),
            ),
          ]),
        ),
      );
}

Future<Rect?> _pickArea(BuildContext context, AppServices s, ScreenInfo screen) async {
  final exe = s.ffmpeg.ffmpeg;
  if (exe == null) return null;
  // First: point at a part of the screen (Esc: drag a box instead).
  if (ScreenPick.available) {
    await windowManager.hide();
    final got = await ScreenPick.run(tr('screen.point_tip'));
    await windowManager.show();
    if (!got.back) {
      final r = got.rect;
      if (r == null) return null;
      // On the screen chosen; never tiny.
      var a = screen.rect.overlaps(r) ? r.intersect(screen.rect) : r;
      if (a.width < 64 || a.height < 64) {
        a = Rect.fromCenter(center: a.center, width: math.max(64, a.width), height: math.max(64, a.height));
      }
      return a;
    }
    if (!context.mounted) return null;
  }
  final saved = WinScreen.ownPlaceRect();
  final shot = await _Gdi.still(exe, screen);
  if (shot == null) return null;
  AppNav.instance.fullscreen.value = true;
  await windowManager.setMinimumSize(const Size(200, 40));
  WinScreen.place(screen.rect, onTop: true);
  if (!context.mounted) return null;
  final picked = await Navigator.of(context).push<Rect>(MaterialPageRoute(builder: (_) => _AreaPicker(shot: shot)));
  AppNav.instance.fullscreen.value = false;
  if (saved != null) WinScreen.place(saved, onTop: false);
  await windowManager.setMinimumSize(const Size(960, 620));
  try {
    await shot.delete();
  } catch (_) {}
  if (picked == null) return null;
  // From 0–1 of the screen to its pixels (even sizes).
  final r = Rect.fromLTWH(
    screen.rect.left + picked.left * screen.rect.width,
    screen.rect.top + picked.top * screen.rect.height,
    picked.width * screen.rect.width,
    picked.height * screen.rect.height,
  );
  return r.width < 64 || r.height < 64 ? null : r;
}

class _AreaPicker extends StatefulWidget {
  const _AreaPicker({required this.shot});

  final File shot;

  @override
  State<_AreaPicker> createState() => _AreaPickerState();
}

class _AreaPickerState extends State<_AreaPicker> {
  Offset? _a, _b;

  @override
  Widget build(BuildContext context) => Scaffold(
        backgroundColor: Colors.black,
        body: LayoutBuilder(builder: (context, c) {
          final size = Size(c.maxWidth, c.maxHeight);
          final r = _a == null || _b == null ? null : Rect.fromPoints(_a!, _b!);
          return Focus(
            autofocus: true,
            onKeyEvent: (_, e) {
              if (e is KeyDownEvent && e.logicalKey.keyLabel == 'Escape') {
                Navigator.pop(context);
                return KeyEventResult.handled;
              }
              return KeyEventResult.ignored;
            },
            child: GestureDetector(
              onPanStart: (d) => setState(() {
                _a = d.localPosition;
                _b = d.localPosition;
              }),
              onPanUpdate: (d) => setState(() => _b = d.localPosition),
              onPanEnd: (_) {
                if (r == null || r.width < 20 || r.height < 20) return;
                Navigator.pop(context, Rect.fromLTWH(r.left / size.width, r.top / size.height, r.width / size.width, r.height / size.height));
              },
              child: MouseRegion(
                cursor: SystemMouseCursors.precise,
                child: Stack(fit: StackFit.expand, children: [
                  if (widget.shot.existsSync()) Image.file(widget.shot, fit: BoxFit.fill),
                  CustomPaint(painter: _AreaPainter(r)),
                  Positioned(
                    top: 24,
                    left: 0,
                    right: 0,
                    child: Center(
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                        decoration: BoxDecoration(color: const Color(0xE6202020), borderRadius: BorderRadius.circular(10)),
                        child: Text(tr('screen.drag_area'), style: const TextStyle(color: Colors.white)),
                      ),
                    ),
                  ),
                ]),
              ),
            ),
          );
        }),
      );
}

class _AreaPainter extends CustomPainter {
  _AreaPainter(this.r);

  final Rect? r;

  @override
  void paint(Canvas canvas, Size size) {
    final dim = Paint()..color = const Color(0x88000000);
    final box = r;
    if (box == null) {
      canvas.drawRect(Offset.zero & size, dim);
      return;
    }
    canvas.drawPath(Path.combine(PathOperation.difference, Path()..addRect(Offset.zero & size), Path()..addRect(box)), dim);
    canvas.drawRect(
      box,
      Paint()
        ..color = LrColors.safelight
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2,
    );
    final tp = TextPainter(
      text: TextSpan(text: '${box.width.round()} × ${box.height.round()}', style: const TextStyle(color: Colors.white, fontSize: 13)),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(canvas, box.bottomRight + const Offset(-80, 6));
  }

  @override
  bool shouldRepaint(_AreaPainter old) => old.r != r;
}

/// LocalRoll while recording the screen: just the bar (never in the video),
/// or — with the pen — the whole screen to draw on.
class ScreenRecordPage extends StatelessWidget {
  const ScreenRecordPage({super.key});

  @override
  Widget build(BuildContext context) {
    final r = ScreenRecorder.instance;
    return PopScope(
      canPop: false,
      child: ListenableBuilder(
        listenable: r,
        builder: (context, _) {
          final bar = _Bar(r: r);
          if (r.usesOverlay) {
            // The pen draws on the real screen; here only its tools.
            return Scaffold(
              backgroundColor: LrColors.ink,
              body: Center(
                child: BarTips(
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                    bar,
                    if (r.pen) ...[const SizedBox(height: 6), const Material(color: Colors.transparent, child: PenToolbar())],
                  ]),
                ),
              ),
            );
          }
          if (!r.pen || r.editor == null) {
            return Scaffold(backgroundColor: LrColors.ink, body: Center(child: BarTips(child: bar)));
          }
          final ed = r.editor!;
          return Scaffold(
            backgroundColor: Colors.black,
            body: Stack(fit: StackFit.expand, children: [
              if (r.penPicture != null) Image.file(r.penPicture!, fit: BoxFit.fill, gaplessPlayback: true),
              InkLayer(notes: const [], video: false, editor: ed),
              Positioned(
                top: 8,
                left: 0,
                right: 0,
                child: Center(
                  child: InkToolbar(
                    editor: ed,
                    onDone: () => unawaited(r.togglePen()),
                    doneLabel: tr('screen.pen_off'),
                    extra: [
                      FilterChip(
                        selected: r.fade,
                        onSelected: r.setFade,
                        label: Text(tr('screen.fade')),
                        tooltip: tr('screen.fade_tip'),
                      ),
                      const SizedBox(width: 6),
                    ],
                  ),
                ),
              ),
              Positioned(bottom: 16, left: 0, right: 0, child: Center(child: bar)),
            ]),
          );
        },
      ),
    );
  }
}

class _Bar extends StatelessWidget {
  const _Bar({required this.r});

  final ScreenRecorder r;

  @override
  Widget build(BuildContext context) {
    if (r.countdown > 0) {
      return Text(tr('screen.starting_in', {'n': r.countdown}), style: const TextStyle(color: Colors.white, fontSize: 18, fontWeight: FontWeight.w600));
    }
    if (r.armed) {
      return Material(
        color: Colors.transparent,
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          const BarGrip(),
          ReadyBar(
            what: r.recordingWhat,
            onStart: () => unawaited(r.go()),
            onCancel: () => unawaited(r.cancel()),
            extra: [if (r.memory != null) CameraButton(memory: r.memory!, menu: false)],
          ),
        ]),
      );
    }
    return Material(
      color: Colors.transparent,
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        // Without the pen the bar is the window: moved by its grip.
        if (!r.pen) const BarGrip(),
        RecordingBar(
          what: r.recordingWhat,
          elapsed: () => r.elapsedMs,
          paused: r.paused,
          level: r.level,
          systemLevel: r.systemLevel,
          onPause: () => unawaited(r.togglePause()),
          onStop: () => unawaited(r.stop()),
        ),
        const SizedBox(width: 6),
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: IconButton.filledTonal(
            tooltip: tr(r.pen ? 'screen.pen_off' : 'screen.pen_on'),
            isSelected: r.pen,
            onPressed: () => unawaited(r.togglePen()),
            icon: const Icon(Icons.brush_rounded),
          ),
        ),
        if (r.memory != null) Padding(padding: const EdgeInsets.only(top: 8), child: CameraButton(memory: r.memory!, menu: false)),
      ]),
    );
  }
}

/// A screen recording's kept material, read back (see `_keepSession`).
class ScreenSession {
  ScreenSession._(this.id, this.dir, this.json);

  final String id;
  final Directory dir;
  final Map<String, dynamic> json;

  static Future<ScreenSession?> load(Directory dataDir, String id) async {
    final dir = screenSessionFolder(dataDir, id);
    final f = File('${dir.path}${Platform.pathSeparator}session.json');
    try {
      final j = jsonDecode(await f.readAsString());
      return j is Map<String, dynamic> ? ScreenSession._(id, dir, j) : null;
    } catch (_) {
      return null;
    }
  }

  static bool exists(Directory dataDir, String id) =>
      File('${screenSessionFolder(dataDir, id).path}${Platform.pathSeparator}session.json').existsSync();

  File _file(String name) => File('${dir.path}${Platform.pathSeparator}$name');
  static Rect _rect(Object? v) {
    final l = [for (final x in (v as List? ?? const [0, 0, 0, 0])) (x as num).toDouble()];
    return Rect.fromLTRB(l[0], l[1], l[2], l[3]);
  }

  String get name => json['name'] as String? ?? '';
  int get length => (json['length'] as num?)?.toInt() ?? 0;
  List<NarrationInk> get inks => [for (final i in (json['inks'] as List? ?? const [])) NarrationInk.fromJson(i as Map<String, dynamic>)];

  /// Makes the video again (a new file beside the others).
  /// [onCancel] gets what stops it.
  Future<File?> make(AppServices s, {required String name, required void Function(double) onProgress, void Function(VoidCallback cancel)? onCancel}) {
    final sc = json['screen'] as Map<String, dynamic>? ?? const {};
    final screen = ScreenInfo(
      index: (sc['index'] as num?)?.toInt() ?? 0,
      rect: _rect(sc['rect']),
      primary: sc['primary'] == true,
      scale: (sc['scale'] as num?)?.toDouble() ?? 1,
    );
    final parts = [
      for (final p in (json['parts'] as List? ?? const []))
        _Part(_file(p['f'] as String), (p['s'] as num).toInt(), (p['h'] as num).toInt(), still: p['still'] == 1)..lengthMs = (p['l'] as num).toInt(),
    ];
    final voice = json['voice'] is String ? _file(json['voice'] as String) : null;
    final system = json['system'] is String ? _file(json['system'] as String) : null;
    final m = _ScreenComposer(s);
    onCancel?.call(m.cancel);
    return m.make(
      parts: parts,
      length: length,
      area: _rect(json['area']),
      screen: screen,
      windowAt: [for (final w in (json['windowAt'] as List? ?? const [])) ((w[0] as num).toInt(), _rect((w as List).sublist(1)))],
      clicks: [
        for (final c in (json['clicks'] as List? ?? const []))
          _Click((c[0] as num).toInt(), Offset((c[1] as num).toDouble(), (c[2] as num).toDouble()), c[3] == 1),
      ],
      inks: inks,
      fades: {for (final e in (json['fades'] as Map? ?? const {}).entries) e.key as String: e.value == true},
      pageOf: {for (final e in (json['pageOf'] as Map? ?? const {}).entries) e.key as String: (e.value as num).toInt()},
      front: [for (final f in (json['front'] as List? ?? const [])) ((f[0] as num).toInt(), (f[1] as num).toInt())],
      firstPage: (json['firstPage'] as num?)?.toInt() ?? 0,
      boards: [for (final b in (json['boards'] as List? ?? const [])) ((b[0] as num).toInt(), (b[1] as num).toInt(), _rect((b as List).sublist(2)))],
      voice: voice != null && voice.existsSync() ? voice : null,
      system: system != null && system.existsSync() ? system : null,
      micVol: (json['micVol'] as num?)?.toDouble() ?? 1,
      sysVol: (json['sysVol'] as num?)?.toDouble() ?? 1,
      duck: json['duck'] != false,
      name: name,
      source: json['source'] as String? ?? '',
      fps: (json['fps'] as num?)?.toInt() ?? 30,
      sessionId: id,
      onProgress: onProgress,
    );
  }
}

/// After a screen recording (or "make again" / "edit" in My recordings):
/// asked what to do — edit first, save, save and send, throw away — and
/// done from the kept material.
Future<void> afterScreenSession(BuildContext context, AppServices s, String id,
    {bool again = false, String? defaultName, bool editFirst = false}) async {
  var edit = editFirst;
  while (true) {
    final c = AppNav.instance.navigatorKey.currentContext ?? (context.mounted ? context : null);
    if (c == null || !c.mounted) return;
    final session = await ScreenSession.load(s.settings.dataDir, id);
    if (!c.mounted) return;
    if (session == null) {
      ScaffoldMessenger.of(c).showSnackBar(SnackBar(content: Text(tr('recs.raw_gone'))));
      return;
    }
    if (edit) {
      edit = false;
      await editScreenRecording(c, s, session);
      continue;
    }
    final made = s.recordings.items.where((x) => x.kind == RecKind.screen && x.narrationId == id).lastOrNull;
    final r = await recordedDialog(c, session.length, OriginalSound.none,
        screen: true,
        again: again,
        editable: true,
        replaceable: made != null,
        defaultName: made != null ? '${stemOf(made.name)}${tr('nedit.suffix')}' : (defaultName ?? session.name));
    if (r == null) return;
    final c2 = AppNav.instance.navigatorKey.currentContext;
    if (c2 == null || !c2.mounted) return;
    if (r.choice == RecordedChoice.edit) {
      edit = true;
      again = made != null || again;
      continue;
    }
    if (r.choice == RecordedChoice.discard) {
      final ok = await confirmDiscard(c2, drew: false);
      if (ok == null) continue;
      try {
        await session.dir.delete(recursive: true);
      } catch (_) {}
      if (c2.mounted) ScaffoldMessenger.of(c2).showSnackBar(SnackBar(content: Text(tr('rec.discarded'))));
      return;
    }
    // In the background: the app stays usable meanwhile.
    var f = await BgTasks.instance.run<File?>(
      title: '${tr('screen.making')} · ${r.name}',
      heavy: true,
      ok: (x) => x != null,
      open: () => AppNav.instance.selectTab(AppNav.screen),
      job: (t) => session.make(s, name: r.name, onProgress: t.setProgress, onCancel: (x) => t.onCancel = x),
    );
    final c3 = AppNav.instance.navigatorKey.currentContext;
    if (c3 == null || !c3.mounted) return;
    final messenger = ScaffoldMessenger.of(c3);
    if (f == null) {
      messenger.showSnackBar(SnackBar(content: Text(tr('rec.failed'))));
      return;
    }
    // In place of the one made before: that one goes, this takes its name.
    if (r.replace && made != null && made.path != f.path) {
      final recs = s.recordings;
      final oldName = stemOf(made.name);
      recs.forget([made]);
      try {
        await File(made.path).delete();
      } catch (e) {
        DiagLog.log('screen', 'old recording not deleted: $e');
      }
      final now = recs.byPath(f.path);
      if (now != null && await recs.rename(now, oldName)) f = File(now.path);
    }
    if (r.choice == RecordedChoice.saveSend) {
      final lib = s.library;
      final root = '${lib.rootPath}${Platform.pathSeparator}';
      final item = f.path.toLowerCase().startsWith(root.toLowerCase())
          ? lib.findByRel(f.path.substring(root.length).replaceAll(Platform.pathSeparator, '/'))
          : null;
      final name = f.path.split(Platform.pathSeparator).last;
      final file = item != null ? SendFile.fromLibrary(lib, item) : SendFile.plain(f, name);
      if (file != null && c3.mounted) await sendToPc(c3, s, [file], name);
      return;
    }
    if (c3.mounted) showSavedBar(c3, s, f);
    return;
  }
}
