// apps/mobile/lib/ui/tools_page.dart
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:image_picker/image_picker.dart';
import 'package:localroll_core/localroll_core.dart';
import 'package:localroll_ink/localroll_ink.dart';
import 'package:path_provider/path_provider.dart';
import 'package:photo_manager/photo_manager.dart';
import 'package:share_plus/share_plus.dart';
import 'package:video_player/video_player.dart';

import '../l10n/l10n.dart';
import '../services/clip_maker.dart';
import '../services/desktop_client.dart';
import '../services/discovery.dart';
import '../services/file_sender.dart';
import '../services/media_saver.dart';
import '../services/mobile_settings.dart';
import '../services/my_library.dart';
import '../services/pdf_writer.dart';
import '../services/scan_pdf.dart';
import 'arrange_pages.dart';
import 'cleanup_page.dart' show formatSize;
import 'open_file.dart';
import 'pdf_work_page.dart';
import 'send_flow.dart' show PickPhotosPage;
import 'send_files_page.dart';

// The everyday tools on the phone: photos, videos, PDFs; Office → PDF goes
// through the PC. Originals are never changed.

/// A photo (HEIC too) as an upright JPEG, by the phone's own decoder.
Future<Uint8List?> phoneJpeg(String path, {int maxSide = 0, int quality = 92}) async {
  try {
    return await const MethodChannel('localroll/files')
        .invokeMethod<Uint8List>('toJpeg', {'path': path, 'maxSide': maxSide, 'quality': quality});
  } catch (e) {
    DiagLog.log('tools', 'jpeg failed: $e');
    return null;
  }
}

enum PhoneTool {
  heicJpg(Icons.image_rounded, Color(0xFF2F6BFF)),
  compressVideo(Icons.movie_filter_rounded, Color(0xFFE8740C)),
  photosPdf(Icons.picture_as_pdf_rounded, Color(0xFF16A36A)),
  pdfTools(Icons.draw_rounded, Color(0xFF7B4DEB)),
  editImage(Icons.badge_rounded, Color(0xFFD64545)),
  compressPhoto(Icons.photo_size_select_small_rounded, Color(0xFF1F5FD6)),
  officePdf(Icons.slideshow_rounded, Color(0xFFD9541E)),
  // Photos or a video made smaller (one tile; it asks which).
  compress(Icons.compress_rounded, Color(0xFF1F5FD6)),
  // Photos into a PDF, or a PDF there is (one tile; it asks which).
  pdf(Icons.picture_as_pdf_rounded, Color(0xFFD64545));

  /// On Home (beta.200, fewer since beta.239, a tile like "Send" since
  /// beta.242): the rest are offered where they fit — on an open file, in a
  /// selection's "More" — or the phone does them itself.
  static const List<PhoneTool> onHome = [pdf, compress, editImage];

  const PhoneTool(this.icon, this.color);

  final IconData icon;
  final Color color;

  String get title => tr('ptool.$name');
  String get sub => tr('ptool.${name}_sub');
}

/// [given]: files chosen already (a selection anywhere in the app); null:
/// the tool asks for them.
Future<void> openPhoneTool(BuildContext context, MobileSettings settings, DesktopDiscovery discovery, PhoneTool t, {List<String>? given}) async {
  DiagLog.log('tools', '${t.name}${given == null ? '' : ' (${given.length} chosen)'}');
  List<XFile> chosen() => [for (final p in given!) XFile(p, name: p.split('/').last)];
  try {
    switch (t) {
      case PhoneTool.heicJpg:
      case PhoneTool.compressPhoto:
        final small = t == PhoneTool.compressPhoto;
        final picked = await _photos(context, given);
        if (picked == null || picked.isEmpty || !context.mounted) return;
        var before = 0;
        for (final (p, _) in picked) {
          before += await File(p).length();
        }
        if (!context.mounted) return;
        (int, int)? how = (0, 92);
        if (small) how = await _askSize(context, picked.length, before);
        if (how == null || !context.mounted) return;
        final (side, quality) = how;
        var no = 0;
        final outs = await _busy(context, () async {
          final dir = await _outDir();
          final made = <File>[];
          before = 0;
          for (final (path, name) in picked) {
            final j = await phoneJpeg(path, maxSide: side, quality: quality);
            final was = await File(path).length();
            // Small as it is: nothing to gain.
            if (j == null || (small && j.length >= was)) {
              if (j != null) no++;
              continue;
            }
            final f = File('${dir.path}/${_stem(name)}${small ? '-small' : ''}.jpg');
            await f.writeAsBytes(j);
            await _toAlbum(f);
            made.add(f);
            before += was;
          }
          return made;
        });
        if (!context.mounted || outs == null) return;
        if (outs.isEmpty && no > 0) return _toast(context, tr('ptool.already_small'));
        await showPhoneResult(context, settings, discovery, outs, note: tr('ptool.in_album'), before: small ? before : 0);
      case PhoneTool.photosPdf:
        final picked = given ?? [for (final x in await ImagePicker().pickMultiImage(requestFullMetadata: false)) x.path];
        if (picked.isEmpty || !context.mounted) return;
        await _photosPdf(context, settings, discovery, picked);
      case PhoneTool.pdf:
        final photos = await showModalBottomSheet<bool>(
          context: context,
          showDragHandle: true,
          builder: (c) => SafeArea(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              ListTile(leading: const Icon(Icons.photo_library_rounded), title: Text(tr('pdfw.from_photos')), subtitle: Text(tr('pdfw.from_photos_sub')), onTap: () => Navigator.pop(c, true)),
              ListTile(leading: const Icon(Icons.picture_as_pdf_rounded), title: Text(tr('pdfw.open')), subtitle: Text(tr('pdfw.open_sub')), onTap: () => Navigator.pop(c, false)),
            ]),
          ),
        );
        if (photos == null || !context.mounted) return;
        await openPhoneTool(context, settings, discovery, photos ? PhoneTool.photosPdf : PhoneTool.pdfTools);
      case PhoneTool.editImage:
        final x = given != null ? chosen().firstOrNull : await ImagePicker().pickImage(source: ImageSource.gallery, requestFullMetadata: false);
        if (x == null || !context.mounted) return;
        final bytes = await phoneJpeg(x.path, maxSide: 4096);
        if (bytes == null || !context.mounted) return;
        await Navigator.of(context).push(MaterialPageRoute(builder: (_) => _PhotoEditPage(settings: settings, discovery: discovery, bytes: bytes, name: x.name)));
      case PhoneTool.compressVideo:
        final v = given != null ? chosen().firstOrNull : await ImagePicker().pickVideo(source: ImageSource.gallery);
        if (v == null || !context.mounted) return;
        await Navigator.of(context).push(MaterialPageRoute(
          builder: (_) => _VideoToolPage(settings: settings, discovery: discovery, path: v.path, name: v.name),
        ));
      case PhoneTool.pdfTools:
        final paths = given ??
            [
              for (final f in (await FilePicker.platform.pickFiles(type: FileType.custom, allowedExtensions: const ['pdf'], allowMultiple: true))?.files ??
                  const <PlatformFile>[])
                if (f.path != null) f.path!,
            ];
        if (paths.isEmpty || !context.mounted) return;
        await openPdfTools(context, settings, discovery, paths);
      case PhoneTool.compress:
        // Photos or a video: asked, then that tool.
        final video = await showModalBottomSheet<bool>(
          context: context,
          showDragHandle: true,
          builder: (c) => SafeArea(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              ListTile(leading: const Icon(Icons.photo_rounded), title: Text(tr('ptool.compressPhoto')), subtitle: Text(tr('ptool.compressPhoto_sub')), onTap: () => Navigator.pop(c, false)),
              ListTile(leading: const Icon(Icons.movie_rounded), title: Text(tr('ptool.compressVideo')), subtitle: Text(tr('ptool.compressVideo_sub')), onTap: () => Navigator.pop(c, true)),
            ]),
          ),
        );
        if (video == null || !context.mounted) return;
        await openPhoneTool(context, settings, discovery, video ? PhoneTool.compressVideo : PhoneTool.compressPhoto);
      case PhoneTool.officePdf:
        await _officePdf(context, settings, discovery, given: given?.firstOrNull);
    }
  } catch (e) {
    DiagLog.error('tools', e);
    if (context.mounted) _toast(context, tr('ptool.failed'));
  }
}

/// Photos as (file, name): [given], or picked here from the album as they
/// are (the system's picker hands over iPhone photos converted: their real
/// size would not be known). Without full access: the system's picker.
Future<List<(String, String)>?> _photos(BuildContext context, List<String>? given) async {
  if (given != null) return [for (final p in given) (p, p.split('/').last)];
  if (await PhotoManager.getPermissionState(requestOption: const PermissionRequestOption()) == PermissionState.authorized) {
    if (!context.mounted) return null;
    final got = await Navigator.of(context).push<List<AssetEntity>>(MaterialPageRoute(builder: (_) => PickPhotosPage(title: tr('pdfw.pick_photos'), photosOnly: true)));
    if (got == null || !context.mounted) return null;
    return _busy(context, () async => [
          for (final a in got)
            if (await a.originFile case final f?) (f.path, await a.titleAsync),
        ]);
  }
  return [for (final x in await ImagePicker().pickMultiImage(requestFullMetadata: false)) (x.path, x.name)];
}

/// How small: (longest side, quality); null: not now.
Future<(int, int)?> _askSize(BuildContext context, int count, int bytes) => showModalBottomSheet<(int, int)>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (c) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Padding(padding: const EdgeInsets.symmetric(horizontal: 20), child: Text(tr('psize.title'), style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w800))),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 4, 20, 6),
            child: Text(tr('psize.now', {'count': count, 'size': formatSize(bytes)}), style: const TextStyle(color: Color(0xFF6B7A99))),
          ),
          for (final (k, side, q) in const [('clear', 3000, 85), ('mid', 2048, 80), ('small', 1280, 72)])
            ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 20),
              title: Text(tr('psize.$k'), style: const TextStyle(fontWeight: FontWeight.w600)),
              subtitle: Text(tr('psize.${k}_sub')),
              trailing: const Icon(Icons.chevron_right_rounded),
              onTap: () => Navigator.pop(c, (side, q)),
            ),
          const SizedBox(height: 8),
        ]),
      ),
    );

/// Not saved yet: true save, false drop, null stay.
Future<bool?> askUnsaved(BuildContext context) => showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(tr('pdfw.leave_title')),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          FilledButton(onPressed: () => Navigator.pop(c, true), child: Text(tr('ptool.save'))),
          const SizedBox(height: 6),
          TextButton(onPressed: () => Navigator.pop(c, false), child: Text(tr('pdfw.leave_nosave'), style: const TextStyle(color: Color(0xFFD14343)))),
          TextButton(onPressed: () => Navigator.pop(c), child: Text(tr('pdfw.leave_stay'))),
        ]),
      ),
    );

/// For other pages: a moment's work, a folder for what is being made.
Future<T?> busyWork<T>(BuildContext context, Future<T> Function() job) => _busy<T>(context, job);
Future<Directory> toolDir() => _outDir();

void _toast(BuildContext context, String text) => ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(text)));

String _stem(String name) {
  final dot = name.lastIndexOf('.');
  return dot > 0 ? name.substring(0, dot) : name;
}

String _stamp() {
  final n = DateTime.now();
  String two(int v) => v.toString().padLeft(2, '0');
  return '${n.year}-${two(n.month)}-${two(n.day)} ${two(n.hour)}${two(n.minute)}';
}

Future<Directory> _outDir() async {
  final d = Directory('${(await getTemporaryDirectory()).path}/lr_tools_${DateTime.now().microsecondsSinceEpoch}');
  await d.create(recursive: true);
  return d;
}

Future<void> _toAlbum(File f) async {
  await PhotoManager.editor.saveImageWithPath(f.path, title: f.uri.pathSegments.last, relativePath: Platform.isAndroid ? 'Pictures/Keepnear' : null);
}

/// Into "My files" (for other pages).
Future<File> keepInMyFiles(MobileSettings settings, File f) => _toMyFiles(settings, f);

/// Into "My files" (Keepnear's folder › Documents › this phone).
Future<File> _toMyFiles(MobileSettings settings, File f) async {
  final me = Sender(settings.deviceId, tr('mylib.this_phone'));
  final dir = await MediaSaver.folderFor(MyKind.document, me);
  final target = await MediaSaver.freeFile(dir, FileSender.nameOfPath(f.path));
  await f.copy(target.path);
  await MyLibrary.instance.addFile(target.path, MyKind.document, fromId: me.id, fromName: me.name);
  return target;
}

/// Text that arrived, kept as a .txt in "My files".
Future<bool> keepText(MobileSettings settings, String text) async {
  try {
    final f = File('${(await _outDir()).path}/${tr('incoming.text_file')} ${_stamp()}.txt');
    await f.writeAsString(text);
    await _toMyFiles(settings, f);
    return true;
  } catch (e) {
    DiagLog.error('tools', e);
    return false;
  }
}

/// A moment's work with a turning circle (the screen can't be used meanwhile).
Future<T?> _busy<T>(BuildContext context, Future<T> Function() job) async {
  // This dialog's own route: closed by itself when done, not whatever
  // opened over it meanwhile (e.g. "receive these files?").
  Route<dynamic>? own;
  var done = false;
  void close() {
    final r = own;
    if (r == null || !r.isActive) return;
    final nav = r.navigator;
    if (nav == null) return;
    if (r.isCurrent) {
      nav.pop();
    } else {
      nav.removeRoute(r);
    }
  }

  unawaited(showDialog<void>(
    context: context,
    barrierDismissible: false,
    builder: (c) {
      if (own == null) {
        own = ModalRoute.of(c);
        if (done) WidgetsBinding.instance.addPostFrameCallback((_) => close());
      }
      return PopScope(
      canPop: false,
      child: AlertDialog(
        content: Row(children: [
          const SizedBox(width: 24, height: 24, child: CircularProgressIndicator(strokeWidth: 3)),
          const SizedBox(width: 16),
          Flexible(child: Text(tr('ptool.working'))),
        ]),
      ),
    );
    },
  ));
  try {
    return await job();
  } finally {
    done = true;
    close();
  }
}

/// Done: where it went; share it, send it to a computer / phone, open it.
Future<void> showPhoneResult(BuildContext context, MobileSettings settings, DesktopDiscovery discovery, List<File> outs, {String? note, int before = 0}) {
  if (outs.isEmpty) {
    _toast(context, tr('ptool.failed'));
    return Future.value();
  }
  return showModalBottomSheet<void>(
    context: context,
    showDragHandle: true,
    builder: (c) => SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            const Icon(Icons.check_circle_rounded, color: Color(0xFF12A35F), size: 28),
            const SizedBox(width: 10),
            Expanded(child: Text(tr('ptool.done', {'count': outs.length}), style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w800))),
          ]),
          if (note != null) Padding(padding: const EdgeInsets.only(top: 4), child: Text(note, style: const TextStyle(color: Color(0xFF6B7A99)))),
          if (before > 0)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(
                tr('ptool.before_after', {'a': formatSize(before), 'b': formatSize(outs.fold<int>(0, (n, o) => n + o.lengthSync()))}),
                style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: Color(0xFF12A35F)),
              ),
            ),
          const SizedBox(height: 8),
          for (final o in outs.take(5))
            Text('· ${o.uri.pathSegments.last}  (${formatSize(o.lengthSync())})', maxLines: 1, overflow: TextOverflow.ellipsis),
          const SizedBox(height: 14),
          Row(children: [
            if (outs.length == 1)
              Expanded(
                child: OutlinedButton.icon(
                  onPressed: () => unawaited(openDocument(c, outs.first.path)),
                  icon: const Icon(Icons.open_in_new_rounded),
                  label: Text(tr('ptool.open')),
                ),
              ),
            if (outs.length == 1) const SizedBox(width: 8),
            Expanded(
              child: OutlinedButton.icon(
                onPressed: () async {
                  final box = c.findRenderObject() as RenderBox?;
                  await SharePlus.instance.share(ShareParams(
                    files: [for (final o in outs) XFile(o.path)],
                    sharePositionOrigin: box == null ? null : box.localToGlobal(Offset.zero) & box.size,
                  ));
                },
                icon: const Icon(Icons.ios_share_rounded),
                label: Text(tr('ptool.share')),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: FilledButton.icon(
                onPressed: () async {
                  Navigator.pop(c);
                  final sender = await pickFileTarget(context, settings, discovery, outs);
                  if (sender == null || !context.mounted) return;
                  await Navigator.of(context).push(MaterialPageRoute(builder: (_) => SendFilesPage(sender: sender)));
                },
                icon: const Icon(Icons.send_rounded),
                label: Text(tr('ptool.send')),
              ),
            ),
          ]),
        ]),
      ),
    ),
  );
}

// ------------------------------------------------------------- Office → PDF

Future<void> _officePdf(BuildContext context, MobileSettings settings, DesktopDiscovery discovery, {String? given}) async {
  final d = settings.current;
  if (d == null) {
    _toast(context, tr('ptool.office_no_pc'));
    return;
  }
  final r = given != null
      ? null
      : await FilePicker.platform.pickFiles(
          type: FileType.custom,
          allowedExtensions: const ['doc', 'docx', 'rtf', 'xls', 'xlsx', 'csv', 'ppt', 'pptx'],
        );
  final path = given ?? r?.files.single.path;
  if (path == null || !context.mounted) return;
  final name = given != null ? given.split('/').last : r!.files.single.name;
  String? why;
  final out = await _busy(context, () async {
    try {
      final c = await connectToDesktop(settings, d, discovered: discovery.found);
      try {
        final bytes = await c.officeToPdf(File(path), name);
        final dir = await _outDir();
        final f = File('${dir.path}/${_stem(name)}.pdf');
        await f.writeAsBytes(bytes);
        return _toMyFiles(settings, f);
      } finally {
        c.close();
      }
    } on LrHttpException catch (e) {
      why = e.status == 409 ? tr('ptool.office_no_office', {'name': d.name}) : tr(e.body['why'] == 'old_macros' ? 'ptool.old_macros' : 'ptool.office_failed');
      return null;
    } catch (e) {
      why = tr('ptool.office_pc_off', {'name': d.name});
      return null;
    }
  });
  if (!context.mounted) return;
  if (out == null) {
    _toast(context, why ?? tr('ptool.failed'));
    return;
  }
  await showPhoneResult(context, settings, discovery, [out], note: tr('ptool.in_myfiles'));
}

// ------------------------------------------------------------- photo edit

class _PhotoEditPage extends StatefulWidget {
  const _PhotoEditPage({required this.settings, required this.discovery, required this.bytes, required this.name});

  final MobileSettings settings;
  final DesktopDiscovery discovery;
  final Uint8List bytes;
  final String name;

  @override
  State<_PhotoEditPage> createState() => _PhotoEditPageState();
}

class _PhotoEditPageState extends State<_PhotoEditPage> {
  final PhotoEdit _edit = PhotoEdit();

  /// As it was when last saved.
  String? _kept;

  Future<bool> _save(Uint8List jpeg) async {
    final f = File('${(await _outDir()).path}/${tr('ptool.edited_name')} ${_stamp()}.jpg');
    await f.writeAsBytes(jpeg);
    await _toAlbum(f);
    _kept = _edit.state;
    if (mounted) await showPhoneResult(context, widget.settings, widget.discovery, [f], note: tr('ptool.in_album'));
    return true;
  }

  Future<void> _leave() async {
    final nav = Navigator.of(context);
    if (_edit.changed && _edit.state != _kept) {
      final what = await askUnsaved(context);
      if (what == null || !mounted) return;
      if (what) {
        final jpeg = await _busy(context, () => renderPhotoEdit(widget.bytes, _edit));
        if (jpeg == null) {
          if (mounted) _toast(context, tr('ptool.failed'));
          return;
        }
        await _save(jpeg);
      }
    }
    if (mounted) nav.pop();
  }

  @override
  Widget build(BuildContext context) => PopScope(
        canPop: false,
        onPopInvokedWithResult: (did, _) {
          if (!did) unawaited(_leave());
        },
        child: Scaffold(
          backgroundColor: const Color(0xFF141B26),
          appBar: AppBar(title: Text(PhoneTool.editImage.title)),
          body: SafeArea(
            child: PhotoEditor(
              bytes: widget.bytes,
              plain: true,
              edit: _edit,
              texts: (k) => tr('pe.$k'),
              onSave: (jpeg, _) => _save(jpeg),
            ),
          ),
        ),
      );
}

// ------------------------------------------------------------- video

class _VideoToolPage extends StatefulWidget {
  const _VideoToolPage({required this.settings, required this.discovery, required this.path, required this.name});

  final MobileSettings settings;
  final DesktopDiscovery discovery;
  final String path;
  final String name;

  @override
  State<_VideoToolPage> createState() => _VideoToolPageState();
}

class _VideoToolPageState extends State<_VideoToolPage> {
  late final VideoPlayerController _v = VideoPlayerController.file(File(widget.path));
  RangeValues _keep = const RangeValues(0, 1);
  int _side = 1280;

  @override
  void initState() {
    super.initState();
    _v.initialize().then((_) {
      if (!mounted) return;
      setState(() => _keep = RangeValues(0, _v.value.duration.inMilliseconds.toDouble().clamp(1.0, double.infinity)));
    });
    _v.addListener(() {
      if (!mounted) return;
      if (_v.value.isPlaying && _v.value.position.inMilliseconds >= _keep.end) unawaited(_v.pause());
      setState(() {});
    });
  }

  @override
  void dispose() {
    unawaited(_v.dispose());
    super.dispose();
  }

  Future<void> _make() async {
    await _v.pause();
    if (!mounted) return;
    final size = _v.value.size;
    final out = await _busy(context, () async {
      final clip = await ClipMaker.make(
        input: widget.path,
        width: size.width.round(),
        height: size.height.round(),
        fromMs: _keep.start.round(),
        toMs: _keep.end.round(),
        notes: const [],
        maxSide: _side,
      );
      final dir = await _outDir();
      final f = await clip.copy('${dir.path}/${_stem(widget.name)}${_side > 0 ? '-small' : '-cut'}.mp4');
      await ClipMaker.saveToAlbum(f, f.uri.pathSegments.last);
      return f;
    });
    if (out == null) return;
    final was = await File(widget.path).length();
    if (mounted) await showPhoneResult(context, widget.settings, widget.discovery, [out], note: tr('ptool.in_album'), before: _side > 0 ? was : 0);
  }

  static String _clock(num ms) {
    final d = Duration(milliseconds: ms.round());
    return '${d.inMinutes.toString().padLeft(2, '0')}:${(d.inSeconds % 60).toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final ready = _v.value.isInitialized;
    final len = _v.value.duration.inMilliseconds.toDouble();
    return Scaffold(
      backgroundColor: const Color(0xFF141B26),
      appBar: AppBar(title: Text(PhoneTool.compressVideo.title)),
      body: SafeArea(
        child: Column(children: [
          Expanded(
            child: Center(
              child: ready ? AspectRatio(aspectRatio: _v.value.aspectRatio, child: VideoPlayer(_v)) : const CircularProgressIndicator(),
            ),
          ),
          if (ready && len > 0) ...[
            RangeSlider(
              values: _keep,
              min: 0,
              max: len,
              onChanged: (r) {
                final moved = r.start != _keep.start ? r.start : r.end;
                setState(() => _keep = r);
                unawaited(_v.seekTo(Duration(milliseconds: moved.round())));
              },
            ),
            Row(children: [
              IconButton(
                color: Colors.white,
                onPressed: () async {
                  if (_v.value.isPlaying) {
                    await _v.pause();
                  } else {
                    final p = _v.value.position.inMilliseconds;
                    if (p < _keep.start || p >= _keep.end - 100) await _v.seekTo(Duration(milliseconds: _keep.start.round()));
                    await _v.play();
                  }
                },
                icon: Icon(_v.value.isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded),
              ),
              Expanded(
                child: Text(tr('ptool.keep', {'from': _clock(_keep.start), 'to': _clock(_keep.end)}),
                    style: const TextStyle(color: Colors.white70)),
              ),
            ]),
          ],
          Container(
            color: const Color(0xFF1D2633),
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Wrap(spacing: 6, children: [
                for (final (side, label) in [(0, tr('ptool.v_original')), (1920, tr('ptool.v_1080')), (1280, tr('ptool.v_720'))])
                  ChoiceChip(selected: _side == side, onSelected: (_) => setState(() => _side = side), label: Text(label)),
              ]),
              const SizedBox(height: 8),
              FilledButton.icon(onPressed: ready ? _make : null, icon: const Icon(Icons.check_rounded), label: Text(tr('ptool.make_video'))),
            ]),
          ),
        ]),
      ),
    );
  }
}

// ------------------------------------------------------------- PDF

/// The PDF page, opened on [files] (several: joined).
Future<void> openPdfTools(BuildContext context, MobileSettings settings, DesktopDiscovery discovery, List<String> files) =>
    Navigator.of(context).push(MaterialPageRoute(builder: (_) => PdfWorkPage(settings: settings, discovery: discovery, files: files)));

/// Photos put in order, then one PDF, shown at once (beta.242).
Future<void> _photosPdf(BuildContext context, MobileSettings settings, DesktopDiscovery discovery, List<String> first) async {
  ArrangeItem item(String path) => ArrangeItem(data: path, look: () => phoneJpeg(path, maxSide: 420, quality: 80));
  final pages = await Navigator.of(context).push<List<ArrangeItem>>(MaterialPageRoute(
    builder: (_) => ArrangePagesPage(
      items: [for (final p in first) item(p)],
      addLabel: tr('pdfw.add_photos'),
      doneLabel: tr('pdfw.make'),
      onAdd: () async => [for (final x in await ImagePicker().pickMultiImage(requestFullMetadata: false)) item(x.path)],
    ),
  ));
  if (pages == null || pages.isEmpty || !context.mounted) return;
  var left = 0;
  final out = await _busy<File?>(context, () async {
    final dir = await _outDir();
    final files = <String>[];
    for (final p in pages) {
      final j = await phoneJpeg(p.data as String, maxSide: ScanPdf.maxSide);
      if (j == null) {
        left++;
        continue;
      }
      final f = File('${dir.path}/p${files.length}.jpg');
      await f.writeAsBytes(await turnedPicture(j, p.turns));
      files.add(f.path);
    }
    if (files.isEmpty) return null;
    return _toMyFiles(settings, await ScanPdf.build(files, File('${dir.path}/${tr('ptool.photos_pdf_name')} ${_stamp()}.pdf')));
  });
  if (!context.mounted) return;
  if (out == null || left > 0) _toast(context, tr(out == null ? 'ptool.failed' : 'pdfw.left_out', {'n': left}));
  if (out != null) await openPdfTools(context, settings, discovery, [out.path]);
}

// ------------------------------------------------------------- PDF form

/// Filling in a PDF's own form: each box, check box and choice as a list
/// (by page); saved as a new PDF in "My files" that is still a form.
/// The filled PDF, or null.
Future<File?> openPdfForm(BuildContext context, MobileSettings settings, DesktopDiscovery discovery, String path, List<PdfFormField> fields) =>
    Navigator.of(context).push<File>(MaterialPageRoute(builder: (_) => _PdfFormPage(settings: settings, discovery: discovery, path: path, fields: fields)));

class _PdfFormPage extends StatefulWidget {
  const _PdfFormPage({required this.settings, required this.discovery, required this.path, required this.fields});

  final MobileSettings settings;
  final DesktopDiscovery discovery;
  final String path;
  final List<PdfFormField> fields;

  @override
  State<_PdfFormPage> createState() => _PdfFormPageState();
}

class _PdfFormPageState extends State<_PdfFormPage> {
  final Map<PdfFormField, Object> _values = {};
  final Map<PdfFormField, TextEditingController> _ctl = {};

  @override
  void dispose() {
    for (final c in _ctl.values) {
      c.dispose();
    }
    super.dispose();
  }

  bool _on(PdfFormField f) {
    final v = _values[f];
    if (v is bool) return v;
    if (f.kind == 'radio' && widget.fields.any((o) => o.kind == 'radio' && o.name == f.name && o != f && _values[o] == true)) return false;
    return f.checked;
  }

  void _set(PdfFormField f, Object v) => setState(() {
        if (f.kind == 'radio' && v == true) {
          _values.removeWhere((o, _) => o.kind == 'radio' && o.name == f.name && o != f);
        }
        _values[f] = v;
      });

  Future<void> _save() async {
    final out = await _busy(context, () async {
      final dir = await _outDir();
      final name = '${_stem(widget.path.split('/').last)}-${tr('ptool.form_filled')}.pdf';
      final f = File('${dir.path}/$name');
      if (!await PdfForms.fill(widget.path, Map.of(_values), f.path) || !await f.exists()) return null;
      return _toMyFiles(widget.settings, f);
    });
    if (!mounted) return;
    if (out == null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('ptool.form_failed'))));
      return;
    }
    _toast(context, tr('pdfw.saved_copy', {'name': _stem(out.path.split('/').last)}));
    Navigator.of(context).pop(out);
  }

  Future<void> _leave() async {
    final nav = Navigator.of(context);
    if (_values.isNotEmpty) {
      final what = await askUnsaved(context);
      if (what == null || !mounted) return;
      if (what) return _save();
    }
    nav.pop();
  }

  Widget _field(PdfFormField f) {
    switch (f.kind) {
      case 'check':
        return CheckboxListTile(value: _on(f), onChanged: (v) => _set(f, v ?? false), title: Text(f.shown));
      case 'radio':
        return ListTile(
          leading: Icon(_on(f) ? Icons.radio_button_checked_rounded : Icons.radio_button_unchecked_rounded, color: const Color(0xFF2F6BFF)),
          title: Text(f.shown),
          onTap: () => _set(f, true),
        );
      case 'choice':
        final v = _values[f];
        final sel = v is int ? v : f.selected;
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
          child: InputDecorator(
            decoration: InputDecoration(labelText: f.shown, border: const OutlineInputBorder(), isDense: true),
            child: DropdownButtonHideUnderline(
              child: DropdownButton<int>(
                value: sel >= 0 && sel < f.options.length ? sel : null,
                isExpanded: true,
                isDense: true,
                items: [for (var i = 0; i < f.options.length; i++) DropdownMenuItem(value: i, child: Text(f.options[i], overflow: TextOverflow.ellipsis))],
                onChanged: (i) {
                  if (i != null) _set(f, i);
                },
              ),
            ),
          ),
        );
      default:
        final c = _ctl[f] ??= TextEditingController(text: f.value);
        return Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
          child: TextField(
            controller: c,
            minLines: 1,
            maxLines: f.multiline ? 5 : 1,
            decoration: InputDecoration(labelText: f.shown, border: const OutlineInputBorder()),
            onChanged: (t) => t == f.value ? setState(() => _values.remove(f)) : _set(f, t),
          ),
        );
    }
  }

  @override
  Widget build(BuildContext context) {
    final pages = <int>{for (final f in widget.fields) f.page}.toList()..sort();
    return PopScope(
      canPop: _values.isEmpty,
      onPopInvokedWithResult: (did, _) {
        if (!did) unawaited(_leave());
      },
      child: Scaffold(
      appBar: AppBar(title: Text(tr('ptool.form'))),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 10),
          child: FilledButton(
            style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(50), textStyle: const TextStyle(fontSize: 17, fontWeight: FontWeight.w700)),
            onPressed: _values.isEmpty ? null : _save,
            child: Text(tr('ptool.save')),
          ),
        ),
      ),
      body: ListView(padding: const EdgeInsets.only(bottom: 24), children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
          child: Text(tr('ptool.form_hint'), style: const TextStyle(color: Color(0xFF6B7A99), fontSize: 12.5)),
        ),
        for (final p in pages) ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 16, 4),
            child: Text(tr('ptool.page_n', {'n': p + 1}), style: const TextStyle(fontWeight: FontWeight.w700)),
          ),
          for (final f in widget.fields)
            if (f.page == p) _field(f),
        ],
      ]),
    ),
    );
  }
}
