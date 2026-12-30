// apps/mobile/lib/ui/ink_editor_page.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:localroll_ink/localroll_ink.dart';

import '../l10n/l10n.dart';
import '../services/clip_maker.dart';
import '../services/file_sender.dart';
import '../services/phone_notes.dart';
import 'pick_frame.dart';
import 'send_files_page.dart';

/// What making a clip of a video needs: its file (fetched when asked) and
/// its picture size and length.
class ClipSource {
  const ClipSource({required this.file, required this.width, required this.height, required this.durationMs});

  final Future<String?> Function() file;
  final int width;
  final int height;
  final int durationMs;
}

/// Opens the drawing page for a paused video at [atMs] and keeps what was
/// drawn. [background]: the picture, filling its box. [clip]: the drawing
/// can be saved / sent as a part of the video.
Future<void> openInkEditor(
  BuildContext context, {
  required String inkKey,
  required double aspect,
  required Widget background,
  int? atMs,
  ClipSource? clip,
}) async {
  final notes = await PhoneNotes.instance.load(inkKey);
  if (!context.mounted) return;
  final out = await Navigator.of(context).push<List<Note>>(MaterialPageRoute(
    fullscreenDialog: true,
    builder: (_) => InkEditorPage(
      notes: [for (final n in notes) Note.fromJson(n.toJson())],
      aspect: aspect,
      background: background,
      atMs: atMs,
      clip: clip,
      onSave: (notes) => PhoneNotes.instance.save(inkKey, notes),
    ),
  ));
  if (out != null) await PhoneNotes.instance.save(inkKey, out);
}

/// The round "draw on it" button over videos.
class InkPenButton extends StatelessWidget {
  const InkPenButton({super.key, required this.onPressed});

  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => Tooltip(
        message: tr('ink.draw'),
        child: Material(
          color: Colors.black54,
          shape: const CircleBorder(),
          child: InkWell(
            customBorder: const CircleBorder(),
            onTap: onPressed,
            child: const Padding(
              padding: EdgeInsets.all(12),
              child: Icon(Icons.draw_rounded, color: Colors.white, size: 24),
            ),
          ),
        ),
      );
}

/// Drawing on a photo or a paused video frame, by touch.
///
/// One finger draws. Pen, marker and eraser stay in the hand; any other tool
/// makes one mark, which is picked then (beta.247): dragged, made larger and
/// turned by its grip (or two fingers). A tap elsewhere only lets go of it. Marks are kept as parts of the picture
/// (0–1), the same as on the PC.
class InkEditorPage extends StatefulWidget {
  const InkEditorPage({
    super.key,
    required this.notes,
    required this.aspect,
    required this.background,
    this.atMs,
    this.clip,
    this.onSave,
  });

  final List<Note> notes;
  final double aspect;
  final Widget background;

  /// A video: the drawing can be saved / sent as a part of it.
  final ClipSource? clip;

  /// Keeps the drawings (before a clip is made from them).
  final Future<void> Function(List<Note> notes)? onSave;

  /// A video: drawn at this moment (null: a photo).
  final int? atMs;

  @override
  State<InkEditorPage> createState() => _InkEditorPageState();
}

/// Colours offered.
const List<int> _colors = [0xFFFF3B30, 0xFFFFCC00, 0xFF34C759, 0xFF0A84FF, 0xFFFFFFFF, 0xFF000000];

/// Line widths (part of the picture's height): thin, medium, thick.
const List<double> _widths = [0.004, 0.008, 0.014];

/// Tools under "More"; null = select. (Pen, eraser and words are in the bar.)
const List<InkTool?> _tools = [
  null,
  InkTool.marker,
  InkTool.arrow,
  InkTool.line,
  InkTool.rect,
  InkTool.ellipse,
  InkTool.check,
  InkTool.cross,
  InkTool.number,
];

IconData _toolIcon(InkTool? t) => switch (t) {
      null => Icons.pan_tool_alt_rounded,
      InkTool.pen => Icons.edit_rounded,
      InkTool.marker => Icons.border_color_rounded,
      InkTool.arrow => Icons.north_east_rounded,
      InkTool.line => Icons.horizontal_rule_rounded,
      InkTool.rect => Icons.crop_square_rounded,
      InkTool.ellipse => Icons.circle_outlined,
      InkTool.text => Icons.text_fields_rounded,
      InkTool.check => Icons.check_rounded,
      InkTool.cross => Icons.close_rounded,
      InkTool.number => Icons.looks_one_rounded,
      _ => Icons.edit_rounded,
    };

/// Tools that go on until another is chosen.
bool _stays(InkTool? t) => t == InkTool.pen || t == InkTool.marker;

/// Tools placed with a tap (not drawn).
bool _tapTool(InkTool? t) => t == InkTool.text || t == InkTool.check || t == InkTool.cross || t == InkTool.number;

class _InkEditorPageState extends State<InkEditorPage> {
  late final List<Note> _notes = widget.notes;
  late final Note _current = Note(
    id: InkMark.newId(),
    name: tr('ink.note_n', {'n': widget.notes.length + 1}),
    inks: [],
    startMs: widget.atMs ?? 0,
  );

  InkTool? _tool = InkTool.pen;

  /// The eraser: what a finger touches goes, a whole mark at a time.
  bool _erase = false;
  Offset _rub = Offset.zero;
  bool _rubbed = false;

  /// The other tools are shown.
  bool _more = false;
  int _color = _colors.first;
  int _width = 1;

  /// Repaints while drawing / moving (no rebuild).
  final ValueNotifier<int> _tick = ValueNotifier(0);
  final Stopwatch _clock = Stopwatch()..start();
  Size _size = Size.zero;

  InkMark? _drawing;
  int _drawStart = 0;

  /// The last stroke and when it ended: a second finger right after it
  /// meant a pinch, not a dot.
  InkMark? _lastStroke;
  int _lastEnd = 0;

  InkMark? _sel;
  Offset _from = Offset.zero;
  double _dx0 = 0, _dy0 = 0, _k0 = 1, _r0 = 0;
  bool _pinch = false;

  /// The grip's corner while it is dragged.
  int? _grip;

  /// Where the finger came down (a drag is reported a little later).
  Offset _down = Offset.zero;

  final List<String> _undo = [];
  final List<String> _redo = [];
  bool _changed = false;

  bool get _video => widget.atMs != null;

  @override
  void dispose() {
    _tick.dispose();
    super.dispose();
  }

  // ------------------------------------------------------------ undo

  String _snap() => jsonEncode({
        'n': [for (final n in _notes) n.toJson()],
        'c': [for (final i in _current.inks) i.toJson()],
      });

  void _restore(String s) {
    final j = jsonDecode(s) as Map<String, dynamic>;
    _notes
      ..clear()
      ..addAll([for (final n in j['n'] as List) Note.fromJson(n as Map<String, dynamic>)]);
    _current.inks = [for (final i in j['c'] as List) InkMark.fromJson(i as Map<String, dynamic>)];
    _sel = null;
  }

  void _push() {
    _undo.add(_snap());
    if (_undo.length > 60) _undo.removeAt(0);
    _redo.clear();
    _changed = true;
  }

  void _doUndo() {
    if (_undo.isEmpty) return;
    setState(() {
      _redo.add(_snap());
      _restore(_undo.removeLast());
    });
  }

  void _doRedo() {
    if (_redo.isEmpty) return;
    setState(() {
      _undo.add(_snap());
      _restore(_redo.removeLast());
    });
  }

  // ------------------------------------------------------------ marks

  /// Marks on the picture now (a video: those showing at this moment).
  Iterable<InkMark> get _visible sync* {
    for (final n in [..._notes, _current]) {
      if (_video && n != _current && !n.shownAt(widget.atMs!)) continue;
      for (final i in n.inks) {
        if (_video && n != _current && !n.inkShownAt(i, widget.atMs!)) continue;
        yield i;
      }
    }
  }

  InkMark? _hitAt(Offset p) {
    final all = _visible.toList();
    for (final i in all.reversed) {
      if (InkGeometry.hits(i, _size, p, slop: 14)) return i;
    }
    return null;
  }

  Offset _rel(Offset p) => Offset(
        (p.dx / math.max(1, _size.width)).clamp(0.0, 1.0),
        (p.dy / math.max(1, _size.height)).clamp(0.0, 1.0),
      );

  InkMark _newMark(InkTool tool, Offset at) => InkMark(
        id: InkMark.newId(),
        tool: tool,
        color: _color,
        width: _widths[_width],
        points: [at],
        atMs: widget.atMs,
        wallMs: _clock.elapsedMilliseconds,
        times: [0],
      );

  void _use(InkTool? t, {bool erase = false}) => setState(() {
        _tool = t;
        _erase = erase;
        if (t != null || erase) _sel = null;
      });

  /// Everything touched from the last place to [p] goes (one step back
  /// brings back all that one wipe took).
  void _wipe(Offset p) {
    final n = math.max(1, ((p - _rub).distance / 6).ceil());
    for (var k = 1; k <= n; k++) {
      final at = Offset.lerp(_rub, p, k / n)!;
      for (var m = _hitAt(at); m != null; m = _hitAt(at)) {
        if (!_rubbed) {
          _push();
          _rubbed = true;
        }
        for (final o in [..._notes, _current]) {
          o.inks.remove(m);
        }
      }
    }
    _rub = p;
    setState(() {});
  }

  void _clearAll() {
    final all = _visible.toList();
    if (all.isEmpty) return;
    _push();
    setState(() {
      for (final n in [..._notes, _current]) {
        n.inks.removeWhere(all.contains);
      }
      _sel = null;
    });
  }

  void _onTap(TapUpDetails d) {
    final p = d.localPosition;
    if (_erase) {
      _rub = p;
      _rubbed = false;
      _wipe(p);
      return;
    }
    if (_tool == null) {
      final was = _sel;
      final mine = was != null && (insideMark(was, _size, p) || PickFrame.at(InkGeometry.corners(was, _size), _size, p) != null);
      setState(() => _sel = _hitAt(p) ?? (mine ? was : null));
      return;
    }
    // One that is there: picked, no second one on top.
    final hit = _stays(_tool) ? null : _hitAt(p);
    if (hit != null) {
      _pick(hit);
      return;
    }
    if (!_tapTool(_tool)) return;
    if (_tool == InkTool.text) {
      unawaited(_addText(p));
      return;
    }
    _push();
    final m = _newMark(_tool!, _rel(p));
    if (_tool == InkTool.number) {
      m.number = 1 + _visible.where((i) => i.tool == InkTool.number).fold<int>(0, (a, i) => math.max(a, i.number ?? 0));
    }
    _current.inks.add(m);
    _pick(m);
  }

  /// [m] is picked and the tool put away: the next one is asked for anew.
  void _pick(InkMark m) => setState(() {
        _sel = m;
        _tool = null;
        _erase = false;
      });

  Future<void> _addText(Offset p) async {
    final ctl = TextEditingController();
    final text = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        content: TextField(
          controller: ctl,
          autofocus: true,
          maxLines: 3,
          minLines: 1,
          decoration: InputDecoration(hintText: tr('ink.type_here')),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('common.cancel'))),
          FilledButton(onPressed: () => Navigator.pop(ctx, ctl.text), child: Text(tr('common.ok'))),
        ],
      ),
    );
    ctl.dispose();
    if (!mounted || text == null || text.trim().isEmpty) return;
    _push();
    final m = _newMark(InkTool.text, _rel(p))..text = text.trim();
    _current.inks.add(m);
    _pick(m);
  }

  void _onStart(ScaleStartDetails d) {
    final p = d.localFocalPoint;
    if (d.pointerCount >= 2) {
      // A second finger just after the first one began a stroke: it was a
      // pinch, the little stroke goes.
      final last = _lastStroke;
      if (last != null && _clock.elapsedMilliseconds - _lastEnd < 400 && last.points.length < 8) {
        _current.inks.remove(last);
        if (_undo.isNotEmpty) _undo.removeLast();
        _lastStroke = null;
      }
      _pinch = true;
      final s = _sel;
      if (s != null) {
        _push();
        _from = p;
        _dx0 = s.dx;
        _dy0 = s.dy;
        _k0 = s.scale;
        _r0 = s.rotation;
      }
      _tick.value++;
      return;
    }
    _pinch = false;
    if (_erase) {
      _rub = p;
      _rubbed = false;
      _wipe(p);
      return;
    }
    if (_tool == null) {
      final was = _sel;
      if (was != null) {
        _grip = PickFrame.at(InkGeometry.corners(was, _size), _size, _down);
        if (_grip != null) {
          _push();
          _k0 = was.scale;
          _r0 = was.rotation;
          return;
        }
      }
      // What is picked can be taken anywhere inside its frame.
      final hit = was != null && insideMark(was, _size, _down) ? was : _hitAt(_down);
      setState(() => _sel = hit);
      if (hit != null) {
        _push();
        _from = _down;
        _dx0 = hit.dx;
        _dy0 = hit.dy;
      }
      return;
    }
    if (_tapTool(_tool)) return;
    _push();
    final at = _rel(_stays(_tool) ? p : _down);
    final m = _newMark(_tool!, at);
    if (_tool != InkTool.pen && _tool != InkTool.marker) {
      m.points = [at, at];
      m.times = [0, 0];
    }
    _drawing = m;
    _drawStart = _clock.elapsedMilliseconds;
    _current.inks.add(m);
    _tick.value++;
  }

  void _onUpdate(ScaleUpdateDetails d) {
    final p = d.localFocalPoint;
    final s = _sel;
    if (_grip != null && s != null) {
      final (k, turn) = gripPull(middleOf(s, _size), _down, p);
      s
        ..scale = (_k0 * k).clamp(0.1, 20.0)
        ..rotation = Candles.noTurn(s) ? s.rotation : nearlyStraight(_r0 + turn);
      _tick.value++;
      return;
    }
    if (_pinch || d.pointerCount >= 2) {
      if (s == null) return;
      s
        ..scale = (_k0 * d.scale).clamp(0.1, 20.0)
        ..rotation = Candles.noTurn(s) ? s.rotation : _r0 + d.rotation
        ..dx = _dx0 + (p.dx - _from.dx) / math.max(1, _size.width)
        ..dy = _dy0 + (p.dy - _from.dy) / math.max(1, _size.height);
      _tick.value++;
      return;
    }
    if (_erase) {
      _wipe(p);
      return;
    }
    if (_tool == null) {
      if (s == null) return;
      s
        ..dx = _dx0 + (p.dx - _from.dx) / math.max(1, _size.width)
        ..dy = _dy0 + (p.dy - _from.dy) / math.max(1, _size.height);
      _tick.value++;
      return;
    }
    final m = _drawing;
    if (m == null) return;
    final at = _rel(p);
    final t = _clock.elapsedMilliseconds - _drawStart;
    if (m.tool == InkTool.pen || m.tool == InkTool.marker) {
      final last = m.points.last;
      if ((Offset((at.dx - last.dx) * _size.width, (at.dy - last.dy) * _size.height)).distance < 1.5) return;
      m.points.add(at);
      m.times.add(t);
    } else {
      m.points = [m.points.first, at];
      m.times = [0, t];
    }
    _tick.value++;
  }

  void _onEnd(ScaleEndDetails d) {
    final m = _drawing;
    _drawing = null;
    if (m != null) {
      // A shape too small to see: a slip, not a mark.
      if (m.tool != InkTool.pen && m.tool != InkTool.marker) {
        final a = m.points.first, b = m.points.last;
        if (Offset((a.dx - b.dx) * _size.width, (a.dy - b.dy) * _size.height).distance < 6) {
          _current.inks.remove(m);
          if (_undo.isNotEmpty) _undo.removeLast();
        } else {
          _pick(m);
        }
      }
      _lastStroke = m;
      _lastEnd = _clock.elapsedMilliseconds;
    }
    _grip = null;
    if (d.pointerCount == 0) _pinch = false;
    setState(() {});
  }

  void _delete() {
    final s = _sel;
    if (s == null) return;
    _push();
    setState(() {
      for (final n in [..._notes, _current]) {
        n.inks.remove(s);
      }
      _sel = null;
    });
  }

  void _pickColor(int c) {
    setState(() => _color = c);
    final s = _sel;
    if (s != null && s.tool != InkTool.stamp) {
      _push();
      setState(() => s.color = c);
    }
  }

  void _pickWidth() {
    setState(() => _width = (_width + 1) % _widths.length);
    final s = _sel;
    if (s != null) {
      _push();
      setState(() => s.width = _widths[_width]);
    }
  }

  List<Note> _result() {
    final now = DateTime.now().millisecondsSinceEpoch;
    return [
      for (final n in _notes)
        if (n.inks.isNotEmpty) n,
      if (_current.inks.isNotEmpty) _current..modifiedMs = now,
    ];
  }

  void _done() => Navigator.of(context).pop(_result());

  /// Saves the drawings, then makes the part of the video around them
  /// (what was drawn now; else what shows at this moment), with the
  /// seconds before / after picked here.
  Future<void> _clip() async {
    final src = widget.clip;
    if (src == null) return;
    final all = _result();
    final mine = _current.inks.isNotEmpty
        ? [_current]
        : [for (final n in all) if (n.shownAt(widget.atMs ?? 0)) n];
    if (mine.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('clip.nothing'))));
      return;
    }
    final (from0, to0) = drawingSpan(mine);
    final (b0, a0) = await ClipAround.load();
    if (!mounted) return;
    final pick = await showModalBottomSheet<(int, int, bool)>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => _ClipSheet(before: b0, after: a0, spanMs: to0 - from0, durationMs: src.durationMs, fromMs: from0, toMs: to0),
    );
    if (pick == null || !mounted) return;
    final (before, after, send) = pick;
    await ClipAround.save(before, after);
    await widget.onSave?.call(all);
    _changed = false;
    final fromMs = math.max(0, from0 - before * 1000);
    final toMs = src.durationMs > 0 ? math.min(src.durationMs, to0 + after * 1000) : to0 + after * 1000;
    if (!mounted) return;
    final progress = showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => AlertDialog(
        content: Row(children: [
          const CircularProgressIndicator(),
          const SizedBox(width: 18),
          Expanded(child: Text(tr('clip.making_ink'))),
        ]),
      ),
    );
    File? made;
    Object? error;
    try {
      final input = await src.file();
      if (input == null) throw StateError('no file');
      made = await ClipMaker.make(
        input: input,
        width: src.width,
        height: src.height,
        fromMs: fromMs,
        toMs: toMs,
        notes: all,
      );
    } catch (e) {
      error = e;
    }
    if (!mounted) return;
    Navigator.of(context).pop();
    await progress;
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    if (made == null) {
      messenger.showSnackBar(SnackBar(content: Text(tr('clip.failed'))));
      debugPrint('clip failed: $error');
      return;
    }
    final title = '${tr('clip.file_name')}_${DateTime.now().millisecondsSinceEpoch ~/ 1000}.mp4';
    if (!send) {
      try {
        await ClipMaker.saveToAlbum(made, title);
        messenger.showSnackBar(SnackBar(content: Text(tr('clip.saved_album'))));
      } catch (e) {
        messenger.showSnackBar(SnackBar(content: Text(tr('clip.failed'))));
        debugPrint('clip save failed: $e');
      }
      return;
    }
    final settings = ClipEnv.settings, discovery = ClipEnv.discovery;
    if (settings == null || discovery == null) return;
    final named = await made.rename('${made.parent.path}/$title');
    if (!mounted) return;
    final FileSender? sender = await pickFileTarget(context, settings, discovery, [named]);
    if (sender == null || !mounted) return;
    await Navigator.of(context).push(MaterialPageRoute(builder: (_) => SendFilesPage(sender: sender)));
  }

  Future<void> _leave() async {
    if (!_changed) {
      Navigator.of(context).pop();
      return;
    }
    final drop = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        content: Text(tr('ink.discard')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx, false), child: Text(tr('ink.keep_editing'))),
          TextButton(onPressed: () => Navigator.pop(ctx, true), child: Text(tr('ink.discard_yes'))),
        ],
      ),
    );
    if (drop == true && mounted) Navigator.of(context).pop();
  }

  // ------------------------------------------------------------ build

  /// A button with its name under it.
  Widget _button(IconData icon, String name, VoidCallback? run, {bool on = false, bool two = false}) {
    final color = run == null ? Colors.white30 : (on ? const Color(0xFF8FB4FF) : Colors.white);
    return InkWell(
      borderRadius: BorderRadius.circular(10),
      onTap: run,
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 7, horizontal: 3),
        decoration: on ? BoxDecoration(color: const Color(0x552F6BFF), borderRadius: BorderRadius.circular(10)) : null,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          Icon(icon, color: color, size: 24),
          const SizedBox(height: 3),
          if (two)
            SizedBox(height: 30, child: Text(name, maxLines: 2, textAlign: TextAlign.center, overflow: TextOverflow.ellipsis, textScaler: TextScaler.noScaling, style: TextStyle(fontSize: 11.5, height: 1.15, fontWeight: FontWeight.w600, color: color)))
          else
            FittedBox(fit: BoxFit.scaleDown, child: Text(name, maxLines: 1, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: color))),
        ]),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return PopScope(
      canPop: !_changed,
      onPopInvokedWithResult: (did, _) {
        if (!did) unawaited(_leave());
      },
      child: Scaffold(
        backgroundColor: Colors.black,
        appBar: AppBar(
          backgroundColor: Colors.black,
          foregroundColor: Colors.white,
          leading: IconButton(icon: const Icon(Icons.close_rounded), onPressed: () => unawaited(_leave())),
          title: Text(tr('ink.title'), style: const TextStyle(fontSize: 16)),
          actions: [
            if (_redo.isNotEmpty) IconButton(tooltip: tr('ink.redo'), onPressed: _doRedo, icon: const Icon(Icons.redo_rounded)),
            if (widget.clip != null)
              IconButton(
                tooltip: tr('clip.title'),
                onPressed: () => unawaited(_clip()),
                icon: const Icon(Icons.movie_creation_outlined),
              ),
            Padding(
              padding: const EdgeInsetsDirectional.only(start: 4, end: 10),
              child: FilledButton(
                style: FilledButton.styleFrom(
                  backgroundColor: const Color(0xFF2F6BFF),
                  foregroundColor: Colors.white,
                  minimumSize: const Size(64, 38),
                  textStyle: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700),
                ),
                onPressed: _done,
                child: Text(tr('ink.done')),
              ),
            ),
          ],
        ),
        body: Column(children: [
          Expanded(
            child: Center(
              child: AspectRatio(
                aspectRatio: widget.aspect,
                child: LayoutBuilder(builder: (context, box) {
                  _size = box.biggest;
                  return Stack(fit: StackFit.expand, children: [
                    widget.background,
                    Listener(
                      onPointerDown: (e) {
                        if (_grip == null) _down = e.localPosition;
                      },
                      child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTapUp: _onTap,
                      onScaleStart: _onStart,
                      onScaleUpdate: _onUpdate,
                      onScaleEnd: _onEnd,
                      child: CustomPaint(
                        painter: InkPainter(
                          notes: [..._notes, _current],
                          video: _video,
                          ms: () => widget.atMs ?? 0,
                          repaint: _tick,
                        ),
                        foregroundPainter: PickFrame(
                          () => _sel == null ? null : InkGeometry.corners(_sel!, _size),
                          grip: () => _grip,
                          repaint: _tick,
                        ),
                      ),
                    ),
                    ),
                  ]);
                }),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
            // Always as high: the picture stays where it is.
            child: SizedBox(
              height: MediaQuery.textScalerOf(context).scale(12) * 2.9,
              child: Text(
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              tr(_erase ? 'ink.hint_erase' : _tool == null ? (_sel == null ? 'ink.hint_select' : 'ink.hint_picked') : 'ink.hint_draw'),
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white60, fontSize: 12),
            )),
          ),
        ]),
        bottomNavigationBar: SafeArea(
          child: Container(
            color: const Color(0xFF151515),
            padding: const EdgeInsets.fromLTRB(4, 6, 4, 6),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              if (_more)
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(children: [
                    for (final t in _tools)
                      SizedBox(
                        width: 78,
                        child: _button(_toolIcon(t), tr('ink.tool_${t?.name ?? 'select'}'), () => _use(t), on: !_erase && _tool == t, two: true),
                      ),
                  ]),
                ),
              Row(children: [
                const SizedBox(width: 8),
                for (final c in _colors)
                  GestureDetector(
                    onTap: () => _pickColor(c),
                    child: Container(
                      width: 28,
                      height: 28,
                      margin: const EdgeInsets.symmetric(horizontal: 4),
                      decoration: BoxDecoration(
                        color: Color(c),
                        shape: BoxShape.circle,
                        border: Border.all(color: _color == c ? theme.colorScheme.primary : Colors.white38, width: _color == c ? 3 : 1),
                      ),
                    ),
                  ),
                const Spacer(),
                IconButton(
                  tooltip: tr('ink.width'),
                  onPressed: _pickWidth,
                  icon: Container(
                    width: 26,
                    height: [3.0, 6.0, 10.0][_width],
                    decoration: BoxDecoration(color: Colors.white, borderRadius: BorderRadius.circular(5)),
                  ),
                ),
                Visibility(
                  visible: _sel != null,
                  maintainSize: true,
                  maintainAnimation: true,
                  maintainState: true,
                  child: IconButton(
                    tooltip: tr('ink.delete'),
                    onPressed: _delete,
                    icon: const Icon(Icons.delete_outline_rounded, color: Color(0xFFFF8A80)),
                  ),
                ),
              ]),
              Row(children: [
                Expanded(child: _button(Icons.undo_rounded, tr('ink.undo'), _undo.isEmpty ? null : _doUndo)),
                Expanded(child: _button(Icons.edit_rounded, tr('ink.tool_pen'), () => _use(InkTool.pen), on: !_erase && _tool == InkTool.pen)),
                Expanded(child: _button(Icons.cleaning_services_rounded, tr('ink.eraser'), () => _use(null, erase: true), on: _erase)),
                Expanded(child: _button(Icons.text_fields_rounded, tr('ink.tool_text'), () => _use(InkTool.text), on: !_erase && _tool == InkTool.text)),
                Expanded(child: _button(_more ? Icons.expand_more_rounded : Icons.more_horiz_rounded, tr('ink.more'), () => setState(() => _more = !_more), on: !_erase && _tool != null && _tools.contains(_tool))),
                Expanded(child: _button(Icons.delete_sweep_outlined, tr('ink.clear'), _visible.isEmpty ? null : _clearAll)),
              ]),
            ]),
          ),
        ),
      ),
    );
  }
}

/// Seconds before / after the drawing (0–30 each), then save or send.
class _ClipSheet extends StatefulWidget {
  const _ClipSheet({
    required this.before,
    required this.after,
    required this.spanMs,
    required this.durationMs,
    required this.fromMs,
    required this.toMs,
  });

  final int before, after, spanMs, durationMs, fromMs, toMs;

  @override
  State<_ClipSheet> createState() => _ClipSheetState();
}

class _ClipSheetState extends State<_ClipSheet> {
  late int _b = widget.before, _a = widget.after;

  String _len() {
    final from = math.max(0, widget.fromMs - _b * 1000);
    var to = widget.toMs + _a * 1000;
    if (widget.durationMs > 0) to = math.min(widget.durationMs, to);
    final s = ((to - from) / 1000).round();
    return '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
  }

  Widget _row(String label, int v, ValueChanged<int> on) => Row(children: [
        SizedBox(width: 64, child: Text(label)),
        Expanded(
          child: Slider(
            value: v.toDouble(),
            max: ClipAround.max.toDouble(),
            divisions: ClipAround.max,
            label: tr('clip.seconds', {'n': v}),
            onChanged: (x) => setState(() => on(x.round())),
          ),
        ),
        SizedBox(width: 48, child: Text(tr('clip.seconds', {'n': v}), textAlign: TextAlign.end)),
      ]);

  @override
  Widget build(BuildContext context) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(tr('clip.title'), style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 4),
            Text(tr('clip.hint'), style: const TextStyle(fontSize: 12.5)),
            const SizedBox(height: 12),
            _row(tr('clip.before'), _b, (v) => _b = v),
            _row(tr('clip.after'), _a, (v) => _a = v),
            Text(tr('clip.length', {'time': _len()})),
            const SizedBox(height: 14),
            Row(children: [
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: () => Navigator.pop(context, (_b, _a, false)),
                  icon: const Icon(Icons.download_rounded),
                  label: Text(tr('clip.save_album')),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: FilledButton.icon(
                  onPressed: () => Navigator.pop(context, (_b, _a, true)),
                  icon: const Icon(Icons.send_rounded),
                  label: Text(tr('clip.send')),
                ),
              ),
            ]),
          ]),
        ),
      );
}
