// apps/mobile/lib/ui/pdf_work_page.dart
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:localroll_core/localroll_core.dart';
import 'package:localroll_ink/localroll_ink.dart';
import 'package:share_plus/share_plus.dart';

import '../l10n/l10n.dart';
import '../services/discovery.dart';
import '../services/media_saver.dart';
import '../services/mobile_settings.dart';
import '../services/my_library.dart';
import '../services/pdf_pages.dart';
import '../services/pdf_writer.dart';
import '../services/scan_pdf.dart';
import 'arrange_pages.dart';
import 'ink_editor_page.dart';
import 'send_flow.dart' show sendFilesChoosing;
import 'theme.dart';
import 'tools_page.dart' show askUnsaved, busyWork, keepInMyFiles, openPdfForm, toolDir;

/// A signature or picture laid on a page: its middle and its width, as
/// parts (0–1) of the page.
class Laid {
  const Laid(this.sig, this.at, this.w);

  final Signature sig;
  final Offset at;
  final double w;

  /// [aspect]: the page's width / height.
  Rect rect(double aspect) => Rect.fromCenter(center: at, width: w, height: w * sig.height / sig.width * aspect);
}

/// A page of the PDF being worked on.
class WorkPage {
  WorkPage(this.path, this.index, {this.turns = 0, List<Laid>? laid, List<Note>? notes})
      : laid = laid ?? [],
        notes = notes ?? [];

  String path;
  int index;

  /// Quarter turns clockwise, on top of how the file shows it.
  int turns;
  List<Laid> laid;
  List<Note> notes;

  bool get touched => laid.isNotEmpty || notes.any((n) => n.inks.isNotEmpty);

  /// Notes and [Laid] are replaced, never changed: sharing them is enough.
  WorkPage copy() => WorkPage(path, index, turns: turns, laid: List.of(laid), notes: List.of(notes));
}

/// What is drawn on [p], on a page of [size].
void paintWork(Canvas c, Size size, WorkPage p) {
  for (final n in p.notes) {
    for (final m in n.inks) {
      InkGeometry.paint(c, size, m);
    }
  }
  for (final l in p.laid) {
    final r = l.rect(size.width / size.height);
    c.drawImageRect(
      l.sig.image,
      Rect.fromLTWH(0, 0, l.sig.width.toDouble(), l.sig.height.toDouble()),
      Rect.fromLTWH(r.left * size.width, r.top * size.height, r.width * size.width, r.height * size.height),
      Paint()..filterQuality = FilterQuality.high,
    );
  }
}

class _WorkPainter extends CustomPainter {
  _WorkPainter(this.page, this.look);

  final WorkPage page;

  /// Changes whenever something on the page does.
  final Object look;

  @override
  void paint(Canvas canvas, Size size) => paintWork(canvas, size, page);

  @override
  bool shouldRepaint(_WorkPainter old) => old.look != look || old.page != page;
}

class _Look {
  _Look(this.bytes, this.aspect);
  final Uint8List bytes;
  final double aspect;
}

/// Reads a PDF and works on it in the same place (beta.242): sign, draw and
/// add pictures right on the page shown; turn, take out, reorder and join
/// pages; then one big "Save". A PDF made on this phone is saved into
/// itself, anyone else's as a copy beside it.
class PdfWorkPage extends StatefulWidget {
  const PdfWorkPage({super.key, required this.settings, required this.discovery, required this.files, this.title});

  final MobileSettings settings;
  final DesktopDiscovery discovery;

  /// One PDF; several: joined into a new one.
  final List<String> files;
  final String? title;

  /// The last signature written (until Keepnear is closed; never on disk).
  static Signature? lastSignature;

  @override
  State<PdfWorkPage> createState() => _PdfWorkPageState();
}

class _PdfWorkPageState extends State<PdfWorkPage> {
  late String _file = widget.files.first;
  late String _name = _shownName();
  List<WorkPage> _pages = [];
  bool _loading = true, _ours = false, _saved = false;

  /// Joined from several files: not a file of its own yet.
  late bool _joined = widget.files.length > 1;

  final List<List<WorkPage>> _undo = [];
  int _tick = 0;
  int _now = 0;
  final PageController _pc = PageController();
  final Map<String, Future<_Look?>> _looks = {};
  List<PdfFormField> _fields = const [];

  /// The laid thing being placed on the page shown (its place in the list).
  int? _sel;
  Laid? _from;
  Offset _start = Offset.zero;

  bool get _changed => _undo.isNotEmpty || _joined;

  String _shownName() {
    final n = widget.title ?? widget.files.first.split('/').last;
    return n.toLowerCase().endsWith('.pdf') ? n.substring(0, n.length - 4) : n;
  }

  @override
  void initState() {
    super.initState();
    unawaited(_open());
  }

  @override
  void dispose() {
    _pc.dispose();
    super.dispose();
  }

  Future<List<WorkPage>> _pagesOf(List<String> files) async => [
        for (final f in files)
          for (var i = 0, n = await PdfPages.count(f); i < n; i++) WorkPage(f, i),
      ];

  Future<void> _open() async {
    final pages = await _pagesOf(widget.files);
    var ours = false;
    try {
      final mine = await MediaSaver.folderFor(MyKind.document, Sender(widget.settings.deviceId, tr('mylib.this_phone')));
      ours = !_joined && _file.startsWith('${mine.path}/');
    } catch (_) {}
    if (!mounted) return;
    setState(() {
      _pages = pages;
      _ours = ours;
      _loading = false;
    });
    await _readForm();
  }

  Future<void> _readForm() async {
    if (_joined) return;
    final f = await PdfForms.fields(_file);
    if (mounted) setState(() => _fields = f);
  }

  Future<_Look?> _look(WorkPage p) => _looks.putIfAbsent('${p.path}|${p.index}', () async {
        final mq = MediaQuery.of(context);
        final b = await PdfPages.render(p.path, p.index, (mq.size.width * mq.devicePixelRatio * 1.5).round());
        if (b == null) return null;
        final i = await decodeImageFromList(b);
        final a = i.width / i.height;
        i.dispose();
        return _Look(b, a);
      });

  void _push() {
    _undo.add([for (final p in _pages) p.copy()]);
    if (_undo.length > 60) _undo.removeAt(1);
    _tick++;
  }

  void _doUndo() {
    if (_undo.isEmpty) return;
    setState(() {
      _pages = _undo.removeLast();
      _sel = null;
      _tick++;
      _now = _now.clamp(0, _pages.length - 1);
    });
  }

  /// The page shown is written as turned, so that a signature or a drawing
  /// goes on it the way it is seen.
  Future<void> _level(WorkPage p) async {
    if (p.turns % 4 == 0) return;
    final path = await busyWork<String?>(context, () async {
      final dir = await toolDir();
      final out = '${dir.path}/turned.pdf';
      final ok = await PdfWriter.write([PdfOutPage(p.path, p.index, turn: p.turns, stamp: await _stamp(p, dir.path, 0))], out);
      return ok ? out : null;
    });
    if (path == null) return;
    p
      ..path = path
      ..index = 0
      ..turns = 0
      ..laid = []
      ..notes = [];
  }

  // ------------------------------------------------------------ on the page

  Future<void> _lay(Signature s, {required bool picture}) async {
    _push();
    final p = _pages[_now];
    await _level(p);
    final l = await _look(p);
    if (!mounted || l == null) return;
    var w = picture ? 0.6 : 0.38;
    // A tall picture: not higher than most of the page.
    w = math.min(w, 0.7 / (s.height / s.width * l.aspect));
    setState(() {
      p.laid.add(Laid(s, picture ? const Offset(0.5, 0.45) : const Offset(0.62, 0.8), w));
      _sel = p.laid.length - 1;
      _tick++;
    });
  }

  Future<void> _sign() async {
    var s = PdfWorkPage.lastSignature;
    if (s != null) {
      final last = s;
      final again = await showModalBottomSheet<bool>(
        context: context,
        showDragHandle: true,
        backgroundColor: Colors.white,
        builder: (c) => SafeArea(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            ListTile(
              title: Text(tr('pdfw.last_sign'), style: const TextStyle(color: Color(0xFF0C1E45), fontWeight: FontWeight.w600)),
              subtitle: Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Align(alignment: AlignmentDirectional.centerStart, child: Image.memory(last.png, height: 56, fit: BoxFit.contain)),
              ),
              onTap: () => Navigator.pop(c, false),
            ),
            ListTile(
              leading: const Icon(Icons.draw_rounded, color: LrColors.safelight),
              title: Text(tr('pdfw.new_sign'), style: const TextStyle(color: Color(0xFF0C1E45), fontWeight: FontWeight.w600)),
              onTap: () => Navigator.pop(c, true),
            ),
          ]),
        ),
      );
      if (again == null || !mounted) return;
      if (again) s = null;
    }
    s ??= await showSignaturePad(context, (k) => tr('sig.$k'));
    if (s == null || !mounted) return;
    PdfWorkPage.lastSignature = s;
    await _lay(s, picture: false);
  }

  Future<void> _picture() async {
    final x = await ImagePicker().pickImage(source: ImageSource.gallery, maxWidth: 2000, maxHeight: 2000);
    if (x == null || !mounted) return;
    final codec = await ui.instantiateImageCodec(await x.readAsBytes());
    final im = (await codec.getNextFrame()).image;
    final png = await im.toByteData(format: ui.ImageByteFormat.png);
    if (png == null || !mounted) return;
    await _lay(Signature(im, png.buffer.asUint8List()), picture: true);
  }

  Future<void> _draw() async {
    final before = [for (final p in _pages) p.copy()];
    final p = _pages[_now];
    if (p.turns % 4 != 0) {
      _push();
      await _level(p);
    }
    final l = await _look(p);
    if (l == null || !mounted) return;
    final out = await Navigator.of(context).push<List<Note>>(MaterialPageRoute(
      fullscreenDialog: true,
      builder: (_) => InkEditorPage(
        notes: [for (final n in p.notes) Note.fromJson(n.toJson())],
        aspect: l.aspect,
        background: Stack(fit: StackFit.expand, children: [
          ColoredBox(color: Colors.white, child: Image.memory(l.bytes, fit: BoxFit.fill)),
          CustomPaint(painter: _WorkPainter(WorkPage(p.path, p.index, laid: p.laid), 0)),
        ]),
      ),
    ));
    if (!mounted) return;
    setState(() {
      if (out == null) {
        // Nothing drawn: also not turned for good.
        if (_undo.isNotEmpty && before[_now].path != p.path) _doUndo();
        return;
      }
      String of(List<Note> l) => jsonEncode([for (final n in l) if (n.inks.isNotEmpty) n.toJson()['inks'] ?? n.toJson()]);
      if (of(out) == of(p.notes)) return; // looked only
      if (before[_now].path == p.path) _push();
      p.notes = out;
      _tick++;
    });
  }

  void _turn() => setState(() {
        _push();
        final p = _pages[_now];
        p.turns = (p.turns + 1) % 4;
      });

  void _remove() => setState(() {
        _push();
        _pages.removeAt(_now);
        _now = math.min(_now, _pages.length - 1);
      });

  ArrangeItem _arrange(WorkPage p) => ArrangeItem(data: p, turns: p.turns, look: () => _drawn(p, 420));

  Future<void> _order() async {
    final got = await Navigator.of(context).push<List<ArrangeItem>>(MaterialPageRoute(
      builder: (_) => ArrangePagesPage(
        items: [for (final p in _pages) _arrange(p)],
        addLabel: tr('pdfw.add_pdf'),
        doneLabel: tr('pdfw.ok'),
        onAdd: () async {
          final r = await FilePicker.platform.pickFiles(type: FileType.custom, allowedExtensions: const ['pdf'], allowMultiple: true);
          final paths = [for (final f in r?.files ?? const <PlatformFile>[]) if (f.path != null) f.path!];
          return [for (final p in await _pagesOf(paths)) _arrange(p)];
        },
      ),
    ));
    if (got == null || got.isEmpty || !mounted) return;
    final same = got.length == _pages.length && [for (var i = 0; i < got.length; i++) got[i].data == _pages[i] && got[i].turns == _pages[i].turns].every((x) => x);
    if (same) return;
    setState(() {
      _push();
      _pages = [for (final a in got) (a.data as WorkPage).copy()..turns = a.turns];
      _now = _now.clamp(0, _pages.length - 1);
    });
    if (_pc.hasClients) _pc.jumpToPage(_now);
  }

  // ------------------------------------------------------------ writing

  /// Page [p] with what is on it, as a picture [width] wide (not turned).
  Future<Uint8List?> _drawn(WorkPage p, int width) async {
    final b = await PdfPages.render(p.path, p.index, width);
    if (b == null || !p.touched) return b;
    final base = (await (await ui.instantiateImageCodec(b)).getNextFrame()).image;
    final rec = ui.PictureRecorder();
    final c = Canvas(rec)..drawImage(base, Offset.zero, Paint());
    paintWork(c, Size(base.width.toDouble(), base.height.toDouble()), p);
    final im = await rec.endRecording().toImage(base.width, base.height);
    final d = await im.toByteData(format: ui.ImageByteFormat.png);
    base.dispose();
    im.dispose();
    return d?.buffer.asUint8List();
  }

  /// Only what is on [p], see-through, covering the page (null: nothing).
  Future<PdfStampFile?> _stamp(WorkPage p, String dir, int k) async {
    if (!p.touched) return null;
    final l = await _look(p);
    if (l == null) return null;
    const w = 1600;
    final h = (w / l.aspect).round().clamp(1, 6000);
    final rec = ui.PictureRecorder();
    paintWork(Canvas(rec), Size(w.toDouble(), h.toDouble()), p);
    final img = await rec.endRecording().toImage(w, h);
    try {
      final png = await img.toByteData(format: ui.ImageByteFormat.png);
      if (png == null) return null;
      final bgra = await Signature(img, Uint8List(0)).bgra();
      if (bgra == null) return null;
      final pf = File('$dir/s$k.png'), bf = File('$dir/s$k.bgra');
      await pf.writeAsBytes(png.buffer.asUint8List());
      await bf.writeAsBytes(bgra);
      return PdfStampFile(png: pf.path, bgra: bf.path, width: w, height: h);
    } finally {
      img.dispose();
    }
  }

  /// [pages] as a new PDF: kept as they are (text stays text); as pictures
  /// only if that can't be done.
  Future<File?> _write(List<WorkPage> pages) async {
    final dir = await toolDir();
    final out = File('${dir.path}/out.pdf');
    final ok = await PdfWriter.write([
      for (var k = 0; k < pages.length; k++) PdfOutPage(pages[k].path, pages[k].index, turn: pages[k].turns, stamp: await _stamp(pages[k], dir.path, k)),
    ], out.path);
    if (ok && await out.exists()) return out;
    DiagLog.log('pdf', 'kept-as-is writing failed: pages saved as pictures');
    final files = <String>[];
    for (var k = 0; k < pages.length; k++) {
      final b = await _drawn(pages[k], 1654);
      if (b == null) return null; // never leave a page out silently
      final f = File('${dir.path}/$k.png');
      await f.writeAsBytes(await turnedPicture(b, pages[k].turns));
      files.add(f.path);
    }
    return ScanPdf.build(files, out);
  }

  Future<File?> _kept(File made, String name) async {
    final named = await made.copy('${made.parent.path}/$name');
    return keepInMyFiles(widget.settings, named);
  }

  Future<bool> _save() async {
    final wasOurs = _ours && !_joined;
    File? done;
    try {
      done = await busyWork<File?>(context, () async {
        final made = await _write(_pages);
        if (made == null || await made.length() == 0) return null;
        if (!wasOurs) return _kept(made, '$_name ${tr(_joined ? 'pdfw.joined_name' : 'pdfw.changed_name')}.pdf');
        // Beside it first, then in its place: never half a file.
        final part = await made.copy('$_file.part');
        await part.rename(_file);
        PdfPages.forget(_file);
        await MyLibrary.instance.fileChanged(_file);
        return File(_file);
      });
    } catch (e) {
      DiagLog.error('pdf', e);
    }
    if (!mounted) return false;
    if (done == null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('ptool.failed'))));
      return false;
    }
    final f = done;
    final pages = await _pagesOf([f.path]);
    if (!mounted) return true;
    setState(() {
      _file = f.path;
      _name = f.path.split('/').last.replaceAll(RegExp(r'\.pdf$', caseSensitive: false), '');
      _pages = pages;
      _undo.clear();
      _looks.clear();
      _sel = null;
      _joined = false;
      _ours = true;
      _saved = true;
      _tick++;
      _now = _now.clamp(0, math.max(0, _pages.length - 1));
    });
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(wasOurs ? tr('pdfw.saved') : tr('pdfw.saved_copy', {'name': _name}))));
    unawaited(_readForm());
    return true;
  }

  Future<void> _alone() async {
    final n = _now + 1;
    File? out;
    try {
      out = await busyWork<File?>(context, () async {
        final made = await _write([_pages[_now]]);
        return made == null ? null : _kept(made, '$_name ${tr('ptool.page_n', {'n': n})}.pdf');
      });
    } catch (e) {
      DiagLog.error('pdf', e);
    }
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(out == null ? tr('ptool.failed') : tr('pdfw.saved_copy', {'name': out.path.split('/').last}))));
  }

  Future<void> _form() async {
    if (_changed && !await _save()) return;
    if (!mounted) return;
    final f = await openPdfForm(context, widget.settings, widget.discovery, _file, _fields);
    if (f == null || !mounted) return;
    // Goes on with the filled one.
    await Navigator.of(context).pushReplacement(MaterialPageRoute(builder: (_) => PdfWorkPage(settings: widget.settings, discovery: widget.discovery, files: [f.path])));
  }

  /// The file under the name shown (one looked at on the PC is kept under
  /// another name here).
  Future<File> _named() async {
    final f = File(_file);
    final want = '${_name.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_')}.pdf';
    if (_file.split('/').last == want) return f;
    return f.copy('${(await toolDir()).path}/$want');
  }

  Future<void> _send() async {
    if (_changed && !await _save()) return;
    final f = await _named();
    if (mounted) await sendFilesChoosing(context, widget.settings, widget.discovery, [f]);
  }

  Future<void> _share(BuildContext c) async {
    final box = c.findRenderObject() as RenderBox?;
    final at = box == null ? null : box.localToGlobal(Offset.zero) & box.size;
    if (_changed && !await _save()) return;
    final f = await _named();
    await SharePlus.instance.share(ShareParams(files: [XFile(f.path)], sharePositionOrigin: at));
  }

  Future<void> _leave() async {
    final nav = Navigator.of(context);
    if (_changed) {
      final what = await askUnsaved(context);
      if (what == null || !mounted) return;
      if (what && !await _save()) return;
    }
    if (mounted) nav.pop();
  }

  // ------------------------------------------------------------ build

  Widget _page(WorkPage p, bool shown) => FutureBuilder<_Look?>(
        future: _look(p),
        builder: (context, s) {
          if (s.connectionState != ConnectionState.done) return const Center(child: CircularProgressIndicator());
          final l = s.data;
          if (l == null) return Center(child: Text(tr('mylib.cannot_open'), style: const TextStyle(color: DarkColors.muted)));
          final sel = shown && _sel != null && _sel! < p.laid.length ? _sel : null;
          final sheet = AspectRatio(
            aspectRatio: l.aspect,
            child: LayoutBuilder(builder: (context, box) {
              final size = box.biggest;
              Offset part(Offset o) => Offset(o.dx / size.width, o.dy / size.height);
              int? at(Offset o) {
                for (var i = p.laid.length - 1; i >= 0; i--) {
                  if (p.laid[i].rect(l.aspect).inflate(0.02).contains(part(o))) return i;
                }
                return null;
              }

              final r = sel == null ? null : p.laid[sel].rect(l.aspect);
              return GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTapUp: shown && (p.laid.isNotEmpty || sel != null) ? (d) => setState(() => _sel = at(d.localPosition)) : null,
                onScaleStart: sel == null
                    ? null
                    : (d) {
                        _push();
                        _from = p.laid[sel];
                        _start = d.localFocalPoint;
                      },
                onScaleUpdate: sel == null
                    ? null
                    : (d) {
                        final f = _from;
                        if (f == null) return;
                        final by = part(d.localFocalPoint - _start);
                        setState(() {
                          p.laid[sel] = Laid(f.sig, Offset((f.at.dx + by.dx).clamp(0.0, 1.0), (f.at.dy + by.dy).clamp(0.0, 1.0)), (f.w * d.scale).clamp(0.06, 1.2));
                          _tick++;
                        });
                      },
                child: Stack(fit: StackFit.expand, children: [
                  ColoredBox(color: Colors.white, child: Image.memory(l.bytes, fit: BoxFit.fill, gaplessPlayback: true)),
                  CustomPaint(painter: _WorkPainter(p, _tick)),
                  if (r != null)
                    Positioned(
                      left: r.left * size.width - 4,
                      top: r.top * size.height - 4,
                      width: r.width * size.width + 8,
                      height: r.height * size.height + 8,
                      child: IgnorePointer(
                        child: DecoratedBox(decoration: BoxDecoration(border: Border.all(color: const Color(0xFF2F6BFF), width: 2), borderRadius: BorderRadius.circular(4))),
                      ),
                    ),
                ]),
              );
            }),
          );
          return InteractiveViewer(
            maxScale: 6,
            panEnabled: sel == null,
            scaleEnabled: sel == null,
            child: Center(child: Padding(padding: const EdgeInsets.all(8), child: RotatedBox(quarterTurns: p.turns, child: sheet))),
          );
        },
      );

  Widget _act(IconData icon, String label, void Function(BuildContext c)? run) => Expanded(
        child: Builder(
          builder: (c) => InkWell(
            onTap: run == null ? null : () => run(c),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                Icon(icon, color: Colors.white),
                const SizedBox(height: 3),
                Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: Colors.white)),
              ]),
            ),
          ),
        ),
      );

  Widget _bar() {
    final sel = _sel, p = _pages[_now];
    if (sel != null && sel < p.laid.length) {
      final l = p.laid[sel];
      return Column(mainAxisSize: MainAxisSize.min, children: [
        Padding(padding: const EdgeInsets.fromLTRB(16, 10, 16, 0), child: Text(tr('pdfw.move_hint'), style: const TextStyle(color: Colors.white70, fontSize: 13))),
        Row(children: [
          IconButton(
            tooltip: tr('ink.delete'),
            onPressed: () => setState(() {
              _push();
              p.laid.removeAt(sel);
              _sel = null;
            }),
            icon: const Icon(Icons.delete_outline_rounded, color: Color(0xFFFF8A80)),
          ),
          Expanded(
            child: Slider(
              value: l.w.clamp(0.06, 1.2),
              min: 0.06,
              max: 1.2,
              onChangeStart: (_) => _push(),
              onChanged: (v) => setState(() {
                p.laid[sel] = Laid(l.sig, l.at, v);
                _tick++;
              }),
            ),
          ),
          Padding(
            padding: const EdgeInsetsDirectional.only(end: 12),
            child: FilledButton(onPressed: () => setState(() => _sel = null), child: Text(tr('pdfw.ok'))),
          ),
        ]),
      ]);
    }
    return Column(mainAxisSize: MainAxisSize.min, children: [
      if (_changed)
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
          child: FilledButton.icon(
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xFF2F6BFF),
              foregroundColor: Colors.white,
              minimumSize: const Size.fromHeight(50),
              textStyle: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700),
            ),
            onPressed: () => unawaited(_save()),
            icon: const Icon(Icons.check_rounded),
            label: Text(tr('ptool.save')),
          ),
        ),
      Row(children: [
        _act(Icons.draw_rounded, tr('ptool.sign'), (_) => unawaited(_sign())),
        _act(Icons.edit_rounded, tr('pdfw.draw'), (_) => unawaited(_draw())),
        _act(Icons.send_rounded, tr('sel.send'), (_) => unawaited(_send())),
        _act(Icons.ios_share_rounded, tr('sel.share'), (c) => unawaited(_share(c))),
      ]),
    ]);
  }

  @override
  Widget build(BuildContext context) => PopScope(
        canPop: !_changed,
        onPopInvokedWithResult: (did, _) {
          if (!did) unawaited(_leave());
        },
        // Full screen: the dark look (pages show best on it).
        child: Theme(data: buildLrTheme(), child: Builder(builder: _build)),
      );

  Widget _build(BuildContext context) {
    final state = _changed ? tr('pdfw.unsaved') : (_saved || _ours ? tr('pdfw.saved') : null);
    final n = _pages.length;
    PopupMenuItem<VoidCallback> item(IconData i, String t, VoidCallback run) =>
        PopupMenuItem(value: run, child: Row(children: [Icon(i, size: 22), const SizedBox(width: 12), Flexible(child: Text(t))]));
    return Scaffold(
      backgroundColor: DarkColors.ink,
      appBar: AppBar(
        leading: IconButton(tooltip: MaterialLocalizations.of(context).backButtonTooltip, icon: const Icon(Icons.arrow_back_rounded), onPressed: () => unawaited(_leave())),
        titleSpacing: 0,
        title: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(_name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 16)),
          if (state != null && n > 0)
            Text(state, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: _changed ? const Color(0xFFFFC46B) : const Color(0xFF7FE0A8))),
        ]),
        actions: n == 0
            ? null
            : [
                if (_undo.isNotEmpty) IconButton(tooltip: tr('ink.undo'), onPressed: _doUndo, icon: const Icon(Icons.undo_rounded)),
                if (_fields.isNotEmpty) IconButton(tooltip: tr('ptool.form'), onPressed: () => unawaited(_form()), icon: const Icon(Icons.fact_check_outlined)),
                PopupMenuButton<VoidCallback>(
                  onSelected: (run) => run(),
                  itemBuilder: (_) => [
                    item(Icons.image_outlined, tr('ptool.add_picture'), () => unawaited(_picture())),
                    item(Icons.rotate_right_rounded, tr('pdfw.turn'), _turn),
                    item(Icons.grid_view_rounded, tr('pdfw.order'), () => unawaited(_order())),
                    if (n > 1) item(Icons.call_split_rounded, tr('ptool.page_alone'), () => unawaited(_alone())),
                    if (n > 1) item(Icons.delete_outline_rounded, tr('ptool.delete_page'), _remove),
                  ],
                ),
              ],
      ),
      bottomNavigationBar: n == 0 ? null : Material(color: DarkColors.surface, elevation: 8, child: SafeArea(top: false, child: _bar())),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : n == 0
              ? Center(child: Text(tr('mylib.cannot_open'), style: const TextStyle(color: DarkColors.muted)))
              : Stack(children: [
                  PageView.builder(
                    controller: _pc,
                    physics: _sel == null ? null : const NeverScrollableScrollPhysics(),
                    itemCount: n,
                    onPageChanged: (i) => setState(() {
                      _now = i;
                      _sel = null;
                    }),
                    itemBuilder: (context, i) => _page(_pages[i], i == _now),
                  ),
                  if (n > 1)
                    Positioned(
                      left: 0,
                      right: 0,
                      bottom: 12,
                      child: IgnorePointer(
                        child: Center(
                          child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
                            decoration: BoxDecoration(color: Colors.black54, borderRadius: BorderRadius.circular(14)),
                            child: Text('${_now + 1} / $n', style: const TextStyle(color: Colors.white, fontSize: 13)),
                          ),
                        ),
                      ),
                    ),
                ]),
    );
  }
}

/// A picture turned [turns] × 90° clockwise (PNG; as it is when 0).
Future<Uint8List> turnedPicture(Uint8List bytes, int turns) async {
  final t = turns % 4;
  if (t == 0) return bytes;
  final base = (await (await ui.instantiateImageCodec(bytes)).getNextFrame()).image;
  final w = base.width, h = base.height;
  final ow = t.isOdd ? h : w, oh = t.isOdd ? w : h;
  final rec = ui.PictureRecorder();
  Canvas(rec)
    ..translate(ow / 2, oh / 2)
    ..rotate(t * math.pi / 2)
    ..translate(-w / 2, -h / 2)
    ..drawImage(base, Offset.zero, Paint()..filterQuality = FilterQuality.high);
  final im = await rec.endRecording().toImage(ow, oh);
  final d = await im.toByteData(format: ui.ImageByteFormat.png);
  base.dispose();
  im.dispose();
  return d!.buffer.asUint8List();
}
