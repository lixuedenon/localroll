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
import '../services/pdf_layers.dart';
import '../services/pdf_pages.dart';
import '../services/pdf_writer.dart';
import '../services/scan_pdf.dart';
import 'arrange_pages.dart';
import 'ink_editor_page.dart';
import 'my_item_actions.dart';
import 'pick_frame.dart';
import 'send_flow.dart' show sendFilesChoosing;
import 'theme.dart';
import 'tools_page.dart' show askUnsaved, busyWork, keepInMyFiles, openPdfForm, toolDir;

/// What is drawn on [p], on a page of [size].
void paintWork(Canvas c, Size size, WorkPage p) {
  for (final n in p.notes) {
    for (final m in n.inks) {
      InkGeometry.paint(c, size, m);
    }
  }
  for (final l in p.laid) {
    l.paint(c, size);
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

  /// The drawn mark picked on the page shown (its id).
  String? _mark;
  InkMark? _markFrom;

  /// The grip's corner while it is dragged; where the finger came down.
  int? _grip;
  Offset _down = Offset.zero;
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
          // Saved here before: what was drawn and signed, still one by one.
          ...await PdfLayers.open(f) ?? [for (var i = 0, n = await PdfPages.count(f); i < n; i++) WorkPage(f, i)],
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

  /// The file shown, as one of "Received files" (null: it is not, e.g. one
  /// of the PC's, or joined pages not saved yet).
  MyItem? _mine;

  Future<void> _deleteFile(MyItem mine) async {
    final nav = Navigator.of(context);
    if (await deleteMine(context, [mine]) && mounted) nav.pop();
  }

  Future<void> _readForm() async {
    if (_joined) return;
    final mine = await MyLibrary.instance.at(_file);
    if (mounted) setState(() => _mine = mine);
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
      _unpick();
      _tick++;
      _now = _now.clamp(0, _pages.length - 1);
    });
  }

  /// The page shown is written as turned, so that a signature or a drawing
  /// goes on it the way it is seen. What is on it turns with it.
  Future<void> _level(WorkPage p) async {
    final n = p.turns % 4;
    if (n == 0) return;
    final l = await _look(p);
    if (l == null || !mounted) return;
    final path = await busyWork<String?>(context, () async {
      final out = '${(await toolDir()).path}/turned.pdf';
      return await PdfWriter.write([PdfOutPage(p.path, p.index, turn: n)], out) ? out : null;
    });
    if (path == null) return;
    var a = l.aspect;
    for (var i = 0; i < n; i++) {
      p.turnLayers(a);
      a = 1 / a;
    }
    p
      ..path = path
      ..index = 0
      ..turns = 0;
  }

  // ------------------------------------------------------------ on the page

  void _unpick() {
    _sel = null;
    _mark = null;
  }

  /// Lays things on the page shown (one step back takes them all); the
  /// first is picked, ready to be moved.
  Future<void> _lay(List<Laid> Function(double aspect) make) async {
    _push();
    final p = _pages[_now];
    await _level(p);
    final l = await _look(p);
    if (!mounted || l == null) return;
    setState(() {
      final first = p.laid.length;
      p.laid = [...p.laid, ...make(l.aspect)];
      _unpick();
      _sel = first;
      _tick++;
    });
  }

  /// A date's letters: this part of the page's width, however it is written.
  /// Easy to see on a phone; made smaller by hand if need be (beta.245).
  static double _dateW(Signature s, double aspect) => (0.048 * s.width / s.height / math.max(aspect, 1)).clamp(0.08, 0.6);

  Future<Laid> _date(DateTime day, double aspect, Offset at) async {
    final look = await SignKept.look();
    final hand = await SignKept.hand();
    final s = await DateLook.picture(day, look, hand: hand);
    return Laid(s, at, _dateW(s, aspect), day: day, look: look, hand: hand);
  }

  Future<void> _dateOnly() async {
    final d = await _date(DateTime.now(), 1, const Offset(0.7, 0.8));
    if (mounted) await _lay((a) => [Laid(d.sig, d.at, _dateW(d.sig, a), day: d.day, look: d.look, hand: d.hand)]);
  }

  Future<void> _sign() async {
    var last = await SignKept.load();
    var dated = await SignKept.withDate();
    if (!mounted) return;
    const ink = TextStyle(color: Color(0xFF0C1E45), fontWeight: FontWeight.w600);
    // true: this one; false: a new one.
    final use = await showModalBottomSheet<bool>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      backgroundColor: Colors.white,
      builder: (c) => StatefulBuilder(
        builder: (c, redo) => SafeArea(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            if (last != null)
              ListTile(
                title: Text(tr('pdfw.last_sign'), style: ink),
                subtitle: Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Align(alignment: AlignmentDirectional.centerStart, child: Image.memory(last!.png, height: 56, fit: BoxFit.contain)),
                ),
                trailing: IconButton(
                  tooltip: tr('pdfw.forget_sign'),
                  icon: const Icon(Icons.delete_outline_rounded, color: Color(0xFFC62828)),
                  onPressed: () async {
                    await SignKept.forget();
                    if (c.mounted) redo(() => last = null);
                  },
                ),
                onTap: () => Navigator.pop(c, true),
              ),
            ListTile(
              leading: const Icon(Icons.draw_rounded, color: LrColors.safelight),
              title: Text(tr(last == null ? 'pdfw.first_sign' : 'pdfw.new_sign'), style: ink),
              onTap: () => Navigator.pop(c, false),
            ),
            SwitchListTile(
              secondary: const Icon(Icons.calendar_today_rounded, color: LrColors.safelight),
              title: Text(tr('pdfw.with_date'), style: ink),
              value: dated,
              onChanged: (v) {
                redo(() => dated = v);
                unawaited(SignKept.setWithDate(v));
              },
            ),
            const SizedBox(height: 8),
          ]),
        ),
      ),
    );
    if (use == null || !mounted) return;
    var s = use ? last : null;
    if (s == null) {
      s = await showSignaturePad(context, (k) => tr('sig.$k'));
      if (s == null) return;
      await SignKept.save(s);
    }
    final day = dated ? await _date(DateTime.now(), 1, const Offset(0.76, 0.82)) : null;
    if (!mounted) return;
    final sig = s;
    await _lay((a) => [
          Laid(sig, day == null ? const Offset(0.62, 0.8) : const Offset(0.32, 0.8), _fit(0.38, sig, a)),
          if (day != null) Laid(day.sig, day.at, _dateW(day.sig, a), day: day.day, look: day.look, hand: day.hand),
        ]);
  }

  /// [w], less for a tall picture: not higher than most of the page.
  static double _fit(double w, Signature s, double aspect) => math.min(w, 0.7 / (s.height / s.width * aspect));

  /// The date picked, written another way or another day.
  Future<void> _redate(WorkPage p, int i, {DateTime? day, int? look, bool? hand}) async {
    final l = p.laid[i];
    final d = day ?? l.day!, k = look ?? l.look, h = hand ?? l.hand;
    if (d == l.day && k == l.look && h == l.hand) return;
    final s = await DateLook.picture(d, k, hand: h);
    if (look != null) unawaited(SignKept.setLook(look));
    if (hand != null) unawaited(SignKept.setHand(hand));
    if (!mounted || i >= p.laid.length || p.laid[i] != l) return;
    setState(() {
      _push();
      p.laid[i] = l.withPicture(s, day: d, look: k, hand: h);
    });
  }

  Future<void> _otherDay(WorkPage p, int i) async {
    final d = await showDatePicker(context: context, initialDate: p.laid[i].day!, firstDate: DateTime(1950), lastDate: DateTime(2100));
    if (d != null && mounted) await _redate(p, i, day: d);
  }

  /// The date picked, by hand (for this once; not kept).
  Future<void> _dateByHand(WorkPage p, int i) async {
    final l = p.laid[i];
    final s = await showSignaturePad(context, (k) => tr(k == 'title' ? 'pdfw.date_hand' : k == 'hint' ? 'pdfw.date_hint' : k == 'ok' ? 'pdfw.ok' : 'sig.$k'));
    if (s == null || !mounted || i >= p.laid.length || p.laid[i] != l) return;
    setState(() {
      _push();
      p.laid[i] = l.withPicture(s, k: 1.7);
    });
  }

  /// The drawn mark [id] changed to [to] (null: gone).
  void _swap(WorkPage p, String id, InkMark? to) {
    p.notes = [
      for (final n in p.notes)
        if (!n.inks.any((m) => m.id == id))
          n
        else
          Note.fromJson(n.toJson())
            ..inks = [
              for (final m in n.inks)
                if (m.id != id) m else ?to,
            ],
    ];
    _tick++;
  }

  static InkMark? _markOf(WorkPage p, String? id) {
    if (id == null) return null;
    for (final n in p.notes) {
      for (final m in n.inks) {
        if (m.id == id) return m;
      }
    }
    return null;
  }

  Future<void> _picture() async {
    final x = await ImagePicker().pickImage(source: ImageSource.gallery, maxWidth: 2000, maxHeight: 2000);
    if (x == null || !mounted) return;
    final codec = await ui.instantiateImageCodec(await x.readAsBytes());
    final im = (await codec.getNextFrame()).image;
    final png = await im.toByteData(format: ui.ImageByteFormat.png);
    if (png == null || !mounted) return;
    final s = Signature(im, png.buffer.asUint8List());
    await _lay((a) => [Laid(s, const Offset(0.5, 0.45), _fit(0.6, s, a))]);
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
      final level = before[_now].path != p.path;
      final old = [for (final n in p.notes) for (final m in n.inks) m];
      final all = [for (final n in out) for (final m in n.inks) m];
      final same = all.length > old.length && [for (var i = 0; i < old.length; i++) jsonEncode(all[i].toJson()) == jsonEncode(old[i].toJson())].every((x) => x);
      if (same && out.isNotEmpty && out.last.inks.length == all.length - old.length) {
        // Only added to: taken back stroke by stroke.
        final base = p.notes, added = out.last;
        for (var k = 0; k < added.inks.length; k++) {
          if (k > 0 || !level) _push();
          p.notes = [...base, Note.fromJson(added.toJson())..inks = added.inks.sublist(0, k + 1)];
        }
      } else if (!level) {
        _push();
      }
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
  ///
  /// What is on them is also kept apart, to be changed later.
  Future<File?> _write(List<WorkPage> pages) async {
    final out = await _writeOnly(pages);
    if (out != null) await PdfLayers.keep(out, pages);
    return out;
  }

  Future<File?> _writeOnly(List<WorkPage> pages) async {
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
      done = await busyWork<File?>(context, () => PdfLayers.saving(() async {
        final made = await _write(_pages);
        if (made == null || await made.length() == 0) return null;
        if (!wasOurs) return _kept(made, '$_name ${tr(_joined ? 'pdfw.joined_name' : 'pdfw.changed_name')}.pdf');
        // Beside it first, then in its place: never half a file.
        final part = await made.copy('$_file.part');
        await part.rename(_file);
        PdfPages.forget(_file);
        await MyLibrary.instance.fileChanged(_file);
        return File(_file);
      }));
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
      _unpick();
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
      out = await busyWork<File?>(context, () => PdfLayers.saving(() async {
        final made = await _write([_pages[_now]]);
        return made == null ? null : _kept(made, '$_name ${tr('ptool.page_n', {'n': n})}.pdf');
      }));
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

  bool get _picked => _sel != null || _mark != null;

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

              InkMark? markAt(Offset o) {
                for (final n in p.notes.reversed) {
                  for (final m in n.inks.reversed) {
                    if (InkGeometry.hits(m, size, o, slop: 14)) return m;
                  }
                }
                return null;
              }

              final r = sel == null ? null : p.laid[sel].rect(l.aspect);
              final mark = shown ? _markOf(p, _mark) : null;
              final picked = sel != null || mark != null;
              // The picked thing's frame, a little outside it.
              List<Offset>? frame() {
                if (mark != null) return InkGeometry.corners(mark, size);
                if (r == null) return null;
                final b = Rect.fromLTRB(r.left * size.width, r.top * size.height, r.right * size.width, r.bottom * size.height).inflate(4);
                return [b.topLeft, b.topRight, b.bottomRight, b.bottomLeft];
              }

              return Listener(
                onPointerDown: (e) {
                  if (_grip == null) _down = e.localPosition;
                },
                child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTapUp: shown && p.touched
                    ? (d) => setState(() {
                          final c = frame();
                          if (c != null && PickFrame.at(c, size, d.localPosition) != null) return;
                          _sel = at(d.localPosition);
                          _mark = _sel == null ? markAt(d.localPosition)?.id : null;
                        })
                    : null,
                onScaleStart: !picked
                    ? null
                    : (d) {
                        _push();
                        _from = sel == null ? null : p.laid[sel];
                        _markFrom = mark;
                        _start = d.localFocalPoint;
                        _grip = d.pointerCount > 1 ? null : PickFrame.at(frame()!, size, _down);
                      },
                onScaleUpdate: !picked
                    ? null
                    : (d) {
                        final f = _from, g = _markFrom;
                        final c = frame();
                        if (_grip != null && c != null) {
                          final (k, turn) = gripPull((c[0] + c[2]) / 2, _down, d.localFocalPoint);
                          setState(() {
                            if (g != null) {
                              _swap(
                                  p,
                                  g.id,
                                  g.copy()
                                    ..scale = (g.scale * k).clamp(0.1, 20.0)
                                    ..rotation = Candles.noTurn(g) ? g.rotation : nearlyStraight(g.rotation + turn));
                            } else if (f != null && sel != null) {
                              p.laid[sel] = f.moved(w: (f.w * k).clamp(0.04, 1.2));
                              _tick++;
                            }
                          });
                          return;
                        }
                        final by = part(d.localFocalPoint - _start);
                        if (g != null) {
                          setState(() => _swap(
                              p,
                              g.id,
                              g.copy()
                                ..dx = g.dx + by.dx
                                ..dy = g.dy + by.dy
                                ..scale = (g.scale * d.scale).clamp(0.1, 20.0)));
                          return;
                        }
                        if (f == null || sel == null) return;
                        setState(() {
                          p.laid[sel] = f.moved(at: Offset((f.at.dx + by.dx).clamp(0.0, 1.0), (f.at.dy + by.dy).clamp(0.0, 1.0)), w: (f.w * d.scale).clamp(0.04, 1.2));
                          _tick++;
                        });
                      },
                onScaleEnd: !picked ? null : (_) => setState(() => _grip = null),
                child: Stack(fit: StackFit.expand, children: [
                  ColoredBox(color: Colors.white, child: Image.memory(l.bytes, fit: BoxFit.fill, gaplessPlayback: true)),
                  CustomPaint(painter: _WorkPainter(p, _tick)),
                  if (picked) IgnorePointer(child: CustomPaint(painter: PickFrame(frame, grip: () => _grip))),
                ]),
              ));
            }),
          );
          return InteractiveViewer(
            maxScale: 6,
            panEnabled: !(shown && _picked),
            scaleEnabled: !(shown && _picked),
            child: Center(child: Padding(padding: const EdgeInsets.all(8), child: RotatedBox(quarterTurns: p.turns, child: sheet))),
          );
        },
      );

  Widget _act(IconData icon, String label, void Function(BuildContext c)? run, {Color color = Colors.white}) => Expanded(
        child: Builder(
          builder: (c) => InkWell(
            onTap: run == null ? null : () => run(c),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                Icon(icon, color: color),
                const SizedBox(height: 3),
                Text(label, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12.5, fontWeight: FontWeight.w600, color: color)),
              ]),
            ),
          ),
        ),
      );

  Widget _bar() {
    final sel = _sel, p = _pages[_now];
    final hint = Padding(padding: const EdgeInsets.fromLTRB(16, 10, 16, 4), child: Text(tr('pdfw.move_hint'), style: const TextStyle(color: Colors.white70, fontSize: 13)));
    final ok = _act(Icons.check_rounded, tr('pdfw.ok'), (_) => setState(_unpick), color: const Color(0xFF8FB4FF));
    const red = Color(0xFFFF8A80);
    final mark = _markOf(p, _mark);
    if (mark != null) {
      return Column(mainAxisSize: MainAxisSize.min, children: [
        Padding(padding: const EdgeInsets.fromLTRB(16, 10, 16, 4), child: Text(tr('ink.hint_picked'), textAlign: TextAlign.center, style: const TextStyle(color: Colors.white70, fontSize: 13))),
        Row(children: [
          _act(
            Icons.delete_outline_rounded,
            tr('pdfw.del_mark'),
            (_) => setState(() {
              _push();
              _swap(p, mark.id, null);
              _unpick();
            }),
            color: red,
          ),
          ok,
        ]),
      ]);
    }
    if (sel != null && sel < p.laid.length && p.laid[sel].day != null) {
      final l = p.laid[sel];
      return Column(mainAxisSize: MainAxisSize.min, children: [
        hint,
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Row(children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 4),
              child: FilterChip(
                label: Text(tr('pdfw.hand_font')),
                selected: l.hand,
                onSelected: (v) => unawaited(_redate(p, sel, hand: v)),
              ),
            ),
            for (var k = 0; k < DateLook.count; k++)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: ChoiceChip(
                  label: Text(DateLook.text(l.day!, k)),
                  selected: k == l.look,
                  onSelected: (_) => unawaited(_redate(p, sel, look: k)),
                ),
              ),
          ]),
        ),
        Row(children: [
          _act(Icons.calendar_month_rounded, tr('pdfw.other_day'), (_) => unawaited(_otherDay(p, sel))),
          _act(Icons.draw_rounded, tr('pdfw.date_hand'), (_) => unawaited(_dateByHand(p, sel))),
          _act(
            Icons.delete_outline_rounded,
            tr('ink.delete'),
            (_) => setState(() {
              _push();
              p.laid.removeAt(sel);
              _unpick();
            }),
            color: red,
          ),
          ok,
        ]),
      ]);
    }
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
              _unpick();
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
                p.laid[sel] = l.moved(w: v);
                _tick++;
              }),
            ),
          ),
          Padding(
            padding: const EdgeInsetsDirectional.only(end: 12),
            child: FilledButton(onPressed: () => setState(_unpick), child: Text(tr('pdfw.ok'))),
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
        _act(Icons.send_rounded, tr('send.to_dots'), (_) => unawaited(_send())),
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
                    item(Icons.calendar_today_rounded, tr('pdfw.date_today'), () => unawaited(_dateOnly())),
                    item(Icons.rotate_right_rounded, tr('pdfw.turn'), _turn),
                    item(Icons.grid_view_rounded, tr('pdfw.order'), () => unawaited(_order())),
                    if (n > 1) item(Icons.call_split_rounded, tr('ptool.page_alone'), () => unawaited(_alone())),
                    if (n > 1) item(Icons.delete_outline_rounded, tr('ptool.delete_page'), _remove),
                    // Last and apart: the whole file, not the page.
                    if (_mine case final mine?) ...[
                      const PopupMenuDivider(),
                      item(Icons.delete_forever_rounded, tr('pdfw.del_file'), () => unawaited(_deleteFile(mine))),
                    ],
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
                    physics: !_picked ? null : const NeverScrollableScrollPhysics(),
                    itemCount: n,
                    onPageChanged: (i) => setState(() {
                      _now = i;
                      _unpick();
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
