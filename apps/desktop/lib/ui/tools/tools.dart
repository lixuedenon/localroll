// apps/desktop/lib/ui/tools/tools.dart
import 'dart:async';
import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:localroll_core/localroll_core.dart';
import 'package:window_manager/window_manager.dart';

import '../../app_services.dart';
import '../../l10n/l10n.dart';
import '../../services/converter.dart';
import '../../services/file_tools.dart';
import '../../services/tool_outputs.dart';
import '../../services/network.dart' show revealInExplorer;
import '../../services/win_dialogs.dart';
import '../../services/bg_tasks.dart';
import '../app_nav.dart';
import '../format.dart';
import '../library_picker.dart';
import '../light_dialog.dart';
import '../files_view.dart' show openReceivedFile;
import '../light_look.dart';
import '../screen/screen_record.dart' show snipBarGo, snipScreen;
import '../send_paths.dart';
import '../send_page.dart' show baseNameOf;
import 'convert_page.dart';
import 'doc_pages.dart';
import 'print_page.dart';
import 'image_tool_page.dart';
import 'pdf_tool_page.dart';
import 'qr_tool.dart';
import 'video_tool_page.dart';
import 'web_media_page.dart';
import '../lr_dialog.dart';

/// What a tool takes.
enum ToolInput { photos, videos, pdfs, office, any, none }

/// The everyday tools (Home's grid, the Tools page, right-click menus).
enum Tool {
  convert(Icons.swap_horiz_rounded, Color(0xFFE6F0FF), Color(0xFF2F6BFF), ToolInput.any),
  web(Icons.download_rounded, Color(0xFFE3F7EC), Color(0xFF0E8F5B), ToolInput.videos),
  heicJpg(Icons.image_rounded, Color(0xFFE6F0FF), Color(0xFF2F6BFF), ToolInput.photos),
  compressVideo(Icons.movie_filter_rounded, Color(0xFFFFEEDE), Color(0xFFE8740C), ToolInput.videos),
  photosPdf(Icons.picture_as_pdf_rounded, Color(0xFFE3F7EC), Color(0xFF16A36A), ToolInput.photos),
  pdfTools(Icons.description_rounded, Color(0xFFF2E8FF), Color(0xFF7B4DEB), ToolInput.pdfs),
  cutVideo(Icons.content_cut_rounded, Color(0xFFFFF4D6), Color(0xFFC98A00), ToolInput.videos),
  editImage(Icons.auto_fix_high_rounded, Color(0xFFFFE3E3), Color(0xFFD64545), ToolInput.photos),
  snipText(Icons.document_scanner_rounded, Color(0xFFE6F7F7), Color(0xFF119C9C), ToolInput.none),
  qr(Icons.qr_code_2_rounded, Color(0xFFEEF1F6), Color(0xFF3C4A63), ToolInput.none),
  officePdf(Icons.slideshow_rounded, Color(0xFFFFEEDE), Color(0xFFD9541E), ToolInput.office),
  videoToAudio(Icons.music_note_rounded, Color(0xFFE3F7EC), Color(0xFF0E8F5B), ToolInput.videos),
  compressPhoto(Icons.photo_size_select_small_rounded, Color(0xFFE6F0FF), Color(0xFF1F5FD6), ToolInput.photos);

  const Tool(this.icon, this.bg, this.fg, this.input);

  final IconData icon;
  final Color bg, fg;
  final ToolInput input;

  String get title => tr('tool.$name');
  String get sub => this == snipText && snipKeyLabel.isNotEmpty ? '${tr('tool.${name}_sub')} · $snipKeyLabel' : tr('tool.${name}_sub');

  /// The snip key now in use ("Ctrl+Alt+X"), '' when off.
  static String snipKeyLabel = '';

  /// The file types it takes (without dots), for the file dialog.
  List<String>? get extensions => switch (input) {
        ToolInput.photos => const ['jpg', 'jpeg', 'png', 'heic', 'heif', 'webp', 'bmp', 'gif', 'tif', 'tiff', 'avif'],
        ToolInput.videos => const ['mp4', 'mov', 'm4v', 'mkv', 'avi', 'wmv', 'webm', '3gp', 'mts', 'm2ts', 'flv'],
        ToolInput.pdfs => const ['pdf'],
        ToolInput.office => [...OfficePdf.word, ...OfficePdf.excel, ...OfficePdf.powerpoint],
        ToolInput.any || ToolInput.none => null,
      };

  /// Now part of "Format conversion" (kept for right-click menus).
  bool get inConvert => this == heicJpg || this == videoToAudio || this == officePdf;

  bool takes(String path) {
    if (input == ToolInput.any) return true;
    final e = extensionOf(path);
    final x = extensions;
    return x != null && x.contains(e);
  }

  /// Works on several files at once.
  bool get many => this != Tool.editImage;
}

/// The tools as tiles. [all]: every tool (the Tools page), else the Home
/// set with "All tools" last. Files dropped on a tile go to that tool.
class ToolsGrid extends StatefulWidget {
  const ToolsGrid({super.key, required this.services, this.all = false});

  final AppServices services;
  final bool all;

  @override
  State<ToolsGrid> createState() => _ToolsGridState();
}

class _ToolsGridState extends State<ToolsGrid> {
  Tool? _over;

  @override
  Widget build(BuildContext context) => LayoutBuilder(builder: (context, c) {
        final cols = c.maxWidth > 1100 ? 6 : (c.maxWidth > 820 ? 4 : (c.maxWidth > 560 ? 3 : 2));
        final w = (c.maxWidth - (cols - 1) * 12) / cols;
        final shown = [for (final t in Tool.values) if (!t.inConvert) t];
        final tools = widget.all ? shown : shown.take(11).toList();
        return Wrap(spacing: 12, runSpacing: 12, children: [
          for (final t in tools) SizedBox(width: w, child: _tile(t)),
          if (!widget.all)
            SizedBox(
              width: w,
              child: _card(
                icon: Icons.apps_rounded,
                bg: const Color(0xFFEEF1F6),
                fg: const Color(0xFF3C4A63),
                title: tr('tool.all'),
                sub: tr('tool.all_sub'),
                onTap: () => AppNav.instance.selectTab(AppNav.convert),
              ),
            ),
        ]);
      });

  Widget _tile(Tool t) => DropTarget(
        enable: t.input != ToolInput.none,
        onDragEntered: (_) => setState(() => _over = t),
        onDragExited: (_) => setState(() => _over = null),
        onDragDone: (d) {
          setState(() => _over = null);
          final paths = [for (final f in d.files) f.path];
          if (paths.isNotEmpty) unawaited(openTool(context, widget.services, t, paths: paths));
        },
        child: _card(
          icon: t.icon,
          bg: t.bg,
          fg: t.fg,
          title: t.title,
          sub: t.sub,
          over: _over == t,
          onTap: () => unawaited(openTool(context, widget.services, t)),
        ),
      );

  Widget _card({
    required IconData icon,
    required Color bg,
    required Color fg,
    required String title,
    required String sub,
    required VoidCallback onTap,
    bool over = false,
  }) =>
      Material(
        color: over ? bg : Colors.white,
        borderRadius: BorderRadius.circular(16),
        elevation: 0,
        child: InkWell(
          borderRadius: BorderRadius.circular(16),
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: over ? fg : const Color(0xFFE6EBF3), width: over ? 2 : 1),
              boxShadow: const [BoxShadow(color: Color(0x0F1E3C78), blurRadius: 8, offset: Offset(0, 2))],
            ),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(color: bg, borderRadius: BorderRadius.circular(12)),
                child: Icon(icon, color: fg, size: 22),
              ),
              const SizedBox(height: 10),
              Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 14.5, color: LightLook.text)),
              const SizedBox(height: 2),
              Text(over ? tr('tool.drop') : sub,
                  maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12, color: over ? fg : LightLook.muted)),
            ]),
          ),
        ),
      );
}

/// Opens [tool] on [paths] (none: asks where the files are — the library or
/// a folder on this PC).
Future<void> openTool(BuildContext context, AppServices s, Tool tool, {List<String>? paths}) async {
  s.tools.current = tool.name;
  var files = paths;
  if (tool == Tool.convert) {
    await Navigator.of(context).push(MaterialPageRoute(builder: (_) => ConvertPage(services: s, files: paths ?? const [])));
    return;
  }
  if (tool == Tool.web) {
    await Navigator.of(context).push(MaterialPageRoute(builder: (_) => WebMediaPage(services: s, files: paths ?? const [])));
    return;
  }
  if (tool.input != ToolInput.none) {
    files ??= await _pickInputs(context, s, tool);
    if (files == null || files.isEmpty || !context.mounted) return;
    final ok = [for (final f in files) if (tool.takes(f)) f];
    if (ok.isEmpty) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(tr('tool.wrong_files', {'tool': tool.title}))));
      return;
    }
    files = ok;
  }
  if (!context.mounted) return;
  DiagLog.log('tools', '${tool.name}: ${files?.length ?? 0} files');
  switch (tool) {
    case Tool.heicJpg:
      _queue(context, s, files!, format: ConvertFormat.jpg);
    case Tool.compressPhoto:
      _queue(context, s, files!, preset: ConvertPreset.share);
    case Tool.compressVideo:
      _queue(context, s, files!, preset: ConvertPreset.share);
    case Tool.videoToAudio:
      final f = await showLrDialog<ConvertFormat>(
        context: context,
        builder: (c) => SimpleDialog(title: Text(tool.title), children: [
          SimpleDialogOption(onPressed: () => Navigator.pop(c, ConvertFormat.mp3), child: Text(tr('tool.as_mp3'))),
          SimpleDialogOption(onPressed: () => Navigator.pop(c, ConvertFormat.gif), child: Text(tr('tool.as_gif'))),
        ]),
      );
      if (f != null && context.mounted) _queue(context, s, files!, format: f);
    case Tool.photosPdf:
      await _photosPdf(context, s, files!);
    case Tool.officePdf:
      await _officePdf(context, s, files!);
    case Tool.pdfTools:
      await Navigator.of(context).push(MaterialPageRoute(builder: (_) => PdfToolPage(services: s, files: files!)));
    case Tool.cutVideo:
      await Navigator.of(context).push(MaterialPageRoute(builder: (_) => VideoToolPage(services: s, files: files!)));
    case Tool.editImage:
      await Navigator.of(context).push(MaterialPageRoute(builder: (_) => ImageToolPage(services: s, path: files!.first)));
    case Tool.snipText:
      final shot = await snipScreen(context, s, live: true);
      if (shot != null && context.mounted) await showSnipResult(context, s, shot);
    case Tool.qr:
      await showQrTool(context, s);
    case Tool.convert || Tool.web:
      break;
  }
}

/// More PDFs: from the library (only its PDFs) or a folder on this PC.
Future<List<String>> pickPdfs(BuildContext context, AppServices s) async =>
    await _pickInputs(context, s, Tool.pdfTools) ?? const [];

/// Where the files are: the library, or a folder on this PC.
Future<List<String>?> _pickInputs(BuildContext context, AppServices s, Tool tool) async {
  final pdfs = tool.input == ToolInput.pdfs;
  final media = tool.input == ToolInput.photos || tool.input == ToolInput.videos || pdfs;
  var where = 'folder';
  if (media) {
    final w = await showLrDialog<String>(
      context: context,
      builder: (c) => SimpleDialog(title: Text(tool.title), children: [
        SimpleDialogOption(
          onPressed: () => Navigator.pop(c, 'library'),
          child: ListTile(leading: const Icon(Icons.photo_library_rounded), title: Text(tr('tool.from_library'))),
        ),
        SimpleDialogOption(
          onPressed: () => Navigator.pop(c, 'folder'),
          child: ListTile(leading: const Icon(Icons.folder_open_rounded), title: Text(tr('tool.from_folder'))),
        ),
      ]),
    );
    if (w == null) return null;
    where = w;
  }
  if (where == 'library') {
    if (!context.mounted) return null;
    return pickFromLibrary(context, s, multiple: tool.many, exts: pdfs ? const {'pdf'} : null);
  }
  return WinDialogs.pickFiles(title: tool.title, multiple: tool.many, extensions: tool.extensions);
}

void _queue(BuildContext context, AppServices s, List<String> files, {ConvertFormat? format, ConvertPreset preset = ConvertPreset.compatible}) {
  for (final f in files) {
    s.converter.enqueueFile(f, format, preset: preset);
  }
  AppNav.instance.selectTab(AppNav.convert);
  ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(tr('tool.queued', {'count': files.length}))));
}

/// Something that takes a moment: a background task (its card in the
/// middle; a click elsewhere puts it aside, the app stays usable); then the
/// result. [heavy]: video work, one at a time. [open]: where its result is
/// seen when it finished aside (default: the Tools page, its records).
Future<T?> runBusy<T>(BuildContext context, String what, Future<T> Function() job, {bool heavy = false, VoidCallback? open}) =>
    BgTasks.instance.run<T>(
      title: what,
      heavy: heavy,
      open: open ?? () => AppNav.instance.selectTab(AppNav.convert),
      job: (_) => job(),
      // A job answering false did not work.
      ok: (r) => r is! bool || r,
    );

Future<void> _photosPdf(BuildContext context, AppServices s, List<String> photos) async {
  final out = toolOutPath(s, photos.first, photos.length > 1 ? '-${photos.length}' : '', 'pdf');
  final err = await runBusy(context, tr('tool.making_pdf', {'count': photos.length}), () => photosToPdf(s, photos, out));
  if (!context.mounted) return;
  if (err != null) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(tr('tool.failed', {'why': err}))));
    return;
  }
  await showToolResult(context, s, [out]);
}

Future<void> _officePdf(BuildContext context, AppServices s, List<String> docs) async {
  if (!await OfficePdf.available()) {
    if (!context.mounted) return;
    await showLrDialog<void>(
      context: context,
      builder: (c) => AlertDialog(
        icon: const Icon(Icons.info_outline_rounded, size: 30),
        title: Text(tr('tool.office_missing')),
        content: SizedBox(width: 440, child: Text(tr('tool.office_missing_body'))),
        actions: [FilledButton(onPressed: () => Navigator.pop(c), child: Text(tr('common.ok')))],
      ),
    );
    return;
  }
  if (!context.mounted) return;
  final outs = <String>[];
  final failed = <String>[];
  await runBusy(context, tr('tool.office_working', {'count': docs.length}), () async {
    for (final d in docs) {
      final out = toolOutPath(s, d, '', 'pdf');
      final err = await OfficePdf.convert(d, out);
      if (err == null) {
        outs.add(out);
      } else {
        failed.add(baseNameOf(d));
      }
    }
  });
  if (!context.mounted) {
    // Left meanwhile: the results still go into the library / records.
    await s.tools.saved(outs);
    return;
  }
  if (failed.isNotEmpty) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(tr('tool.office_failed', {'names': failed.join('、')}))));
  }
  if (outs.isNotEmpty) await showToolResult(context, s, outs);
}

/// Done: the new files, and what to do with them — open, show in the
/// folder, send to devices, give to a guest.
/// [again]: made on a tool's own page — a button with this label stays
/// there (to go on), and 完成 leaves it for the home screen. [title]: in
/// place of "Done".
Future<void> showToolResult(BuildContext context, AppServices s, List<String> outs, {String? note, String? again, String? title}) async {
  // Into the library / files list, a copy beside the original if wanted,
  // and into the tools' record.
  await s.tools.saved(outs);
  if (!context.mounted) return;
  // The names can be changed here: everything below uses the paths as they
  // are now.
  final paths = [...outs];
  final where = savedWhere(s, paths.first);
  return showLrDialog<void>(
    context: context,
    builder: (c) => StatefulBuilder(builder: (c, set) {
      final printable = [for (final o in paths) if (DocPages.handles(o)) o];
      return LightDialog(
        icon: Icons.check_circle_rounded,
        title: title ?? tr('tool.done_title'),
        subtitle: '${note ?? tr('tool.done_sub', {'count': paths.length})}\n$where',
        actions: [
          OutlinedButton.icon(
            onPressed: () {
              Navigator.pop(c);
              s.guest.share(paths);
              ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(tr('tool.guest_added'))));
            },
            icon: const Icon(Icons.qr_code_2_rounded, size: 18),
            label: Text(tr('tool.to_guest')),
          ),
          // Print preview of what was made (PDF, photos, Office files).
          if (printable.isNotEmpty)
            OutlinedButton.icon(
              onPressed: () {
                Navigator.pop(c);
                unawaited(openPrint(context, s, printable));
              },
              icon: const Icon(Icons.print_rounded, size: 18),
              label: Text(tr('print.menu')),
            ),
          FilledButton.icon(
            onPressed: () async {
              Navigator.pop(c);
              final ids = await pickDevices(context, s, count: paths.length, first: baseNameOf(paths.first));
              if (ids != null && ids.isNotEmpty && context.mounted) await sendPathsTo(context, s, ids, paths);
            },
            icon: const Icon(Icons.send_rounded, size: 18),
            label: Text(tr('tool.send')),
          ),
          if (again != null) OutlinedButton(onPressed: () => Navigator.pop(c), child: Text(again)),
          FilledButton.tonal(
            onPressed: () {
              Navigator.pop(c);
              if (again != null) {
                // Off the tool's page, to the home screen (unsaved work
                // asks first).
                unawaited(AppNav.instance.toMain().then((_) => AppNav.instance.selectTab(AppNav.home)));
              }
            },
            child: Text(tr('common.done')),
          ),
        ],
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          for (var i = 0; i < paths.length && i < 8; i++)
            LightRow(
              key: ValueKey('out$i'),
              icon: Icons.insert_drive_file_rounded,
              iconBg: const Color(0xFFE6F0FF),
              title: baseNameOf(paths[i]),
              // The name (without its extension) can be changed in place.
              titleWidget: _OutName(
                path: paths[i],
                rename: (name) async {
                  final to = await s.tools.renameOut(paths[i], name);
                  paths[i] = to;
                  if (c.mounted) set(() {});
                  return to;
                },
              ),
              sub: File(paths[i]).existsSync() ? formatBytes(File(paths[i]).lengthSync()) : null,
              trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                IconButton(
                  tooltip: tr('common.open'),
                  onPressed: () => unawaited(openReceivedFile(context, s, paths[i])),
                  icon: const Icon(Icons.open_in_new_rounded, size: 20),
                ),
                IconButton(
                  tooltip: tr('common.show_in_folder'),
                  onPressed: () => unawaited(revealInExplorer(paths[i])),
                  icon: const Icon(Icons.folder_open_rounded, size: 20),
                ),
              ]),
            ),
          if (paths.length > 8) Text('… +${paths.length - 8}', style: const TextStyle(color: LightLook.muted)),
          const SizedBox(height: 6),
          Align(alignment: Alignment.centerLeft, child: ToolSaveChip(services: s)),
        ]),
      );
    }),
  );
}

/// A result's name, changed in place (Enter, or leaving the box): its
/// extension stays; a name taken or not allowed is said under it.
class _OutName extends StatefulWidget {
  const _OutName({required this.path, required this.rename});

  final String path;
  final Future<String> Function(String name) rename;

  @override
  State<_OutName> createState() => _OutNameState();
}

class _OutNameState extends State<_OutName> {
  late final String _ext;
  late final TextEditingController _ctl;
  final FocusNode _focus = FocusNode();
  String? _error;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    final name = baseNameOf(widget.path);
    final dot = name.lastIndexOf('.');
    _ext = dot > 0 ? name.substring(dot) : '';
    _ctl = TextEditingController(text: dot > 0 ? name.substring(0, dot) : name);
    _focus.addListener(() {
      if (!_focus.hasFocus) unawaited(_commit());
    });
  }

  @override
  void dispose() {
    _ctl.dispose();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _commit() async {
    if (_busy) return;
    final name = '${_ctl.text.trim()}$_ext';
    if (name == baseNameOf(widget.path)) {
      if (_error != null) setState(() => _error = null);
      return;
    }
    _busy = true;
    try {
      await widget.rename(name);
      if (mounted) setState(() => _error = null);
    } on StateError {
      if (mounted) setState(() => _error = tr('tool.name_taken'));
    } on ArgumentError {
      if (mounted) setState(() => _error = tr('tool.name_bad'));
    } catch (e) {
      DiagLog.log('tools', 'rename result: $e');
      if (mounted) setState(() => _error = tr('tool.failed', {'why': '$e'}));
    } finally {
      _busy = false;
    }
  }

  @override
  Widget build(BuildContext context) => Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
        Row(children: [
          Expanded(
            child: TextField(
              controller: _ctl,
              focusNode: _focus,
              style: const TextStyle(fontWeight: FontWeight.w700, color: LightLook.text, fontSize: 14.5),
              decoration: InputDecoration(
                isDense: true,
                contentPadding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
                hoverColor: const Color(0x0A2F6BFF),
                border: OutlineInputBorder(borderSide: BorderSide(color: Colors.grey.shade300)),
                enabledBorder: const OutlineInputBorder(borderSide: BorderSide(color: Color(0xFFE3E8F2))),
              ),
              onSubmitted: (_) => unawaited(_commit()),
            ),
          ),
          if (_ext.isNotEmpty) Text(_ext, style: const TextStyle(color: LightLook.muted, fontSize: 13.5)),
        ]),
        if (_error != null) Padding(padding: const EdgeInsets.only(top: 4), child: Text(_error!, style: const TextStyle(color: Color(0xFFE5484D), fontSize: 12))),
      ]);
}

/// "Saved in the library (Keepnear Tools)" / "Saved next to the original".
String savedWhere(AppServices s, String out) {
  final tools = toolsFolderOf(s);
  final inTools = tools != null && out.toLowerCase().startsWith('${tools.toLowerCase()}${Platform.pathSeparator}');
  final r = s.tools.of(out);
  if (inTools) {
    return tr(r?.copy != null ? 'tool.saved_both' : 'tool.saved_library', {'folder': tools.split(Platform.pathSeparator).last});
  }
  return tr('tool.saved_beside');
}

/// Where the tools' results go: the library (default), next to the
/// original, or both. Kept for next time.
class ToolSaveChip extends StatelessWidget {
  const ToolSaveChip({super.key, required this.services, this.dark = false});

  final AppServices services;

  /// On the tools' dark pages.
  final bool dark;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: services.settings,
        builder: (context, _) {
          final now = ToolSaveTo.of(services.settings.toolSaveTo);
          final fg = dark ? Colors.white70 : LightLook.muted;
          return PopupMenuButton<ToolSaveTo>(
            tooltip: tr('tool.save_to_tip'),
            initialValue: now,
            onSelected: (v) => unawaited(services.settings.update((x) => x.toolSaveTo = v.name)),
            itemBuilder: (_) => [
              for (final v in ToolSaveTo.values)
                CheckedPopupMenuItem(value: v, checked: v == now, child: Text(tr('tool.save_${v.name}'))),
            ],
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Icon(Icons.save_alt_rounded, size: 16, color: fg),
                const SizedBox(width: 6),
                Text('${tr('tool.save_to')}${tr('tool.save_${now.name}')}', style: TextStyle(fontSize: 13, color: fg)),
                Icon(Icons.arrow_drop_down_rounded, size: 20, color: fg),
              ]),
            ),
          );
        },
      );
}

/// A snip: the picture, the words read in it (Windows' own reader), copy /
/// save / send.
Future<void> showSnipResult(BuildContext context, AppServices s, File shot) async {
  final text = await runBusy(context, tr('tool.reading'), () async => s.textIndexer.ocr.read(shot.path));
  if (!context.mounted) return;
  final ctl = TextEditingController(text: text ?? '');
  await showLrDialog<void>(
    context: context,
    builder: (c) => LightDialog(
      icon: Icons.document_scanner_rounded,
      title: Tool.snipText.title,
      subtitle: (text ?? '').trim().isEmpty ? tr('tool.no_text') : tr('tool.text_found'),
      width: 760,
      actions: [
        OutlinedButton.icon(
          onPressed: () async {
            final out = await WinDialogs.saveFile(suggestedName: 'Snip ${DateTime.now().millisecondsSinceEpoch}.png', extensions: const ['png']);
            if (out != null) await shot.copy(out);
          },
          icon: const Icon(Icons.save_alt_rounded, size: 18),
          label: Text(tr('tool.save_picture')),
        ),
        OutlinedButton.icon(
          onPressed: () async {
            final ids = await pickDevices(c, s, count: 1, first: 'Snip.png');
            if (ids != null && ids.isNotEmpty && c.mounted) await sendPathsTo(c, s, ids, [shot.path]);
          },
          icon: const Icon(Icons.send_rounded, size: 18),
          label: Text(tr('tool.send_picture')),
        ),
        FilledButton.icon(
          onPressed: () {
            unawaited(Clipboard.setData(ClipboardData(text: ctl.text)));
            Navigator.pop(c);
            ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(tr('xfer.copied'))));
          },
          icon: const Icon(Icons.copy_rounded, size: 18),
          label: Text(tr('tool.copy_text')),
        ),
      ],
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 300, maxHeight: 320),
          child: ClipRRect(borderRadius: BorderRadius.circular(10), child: Image.file(shot, fit: BoxFit.contain)),
        ),
        const SizedBox(width: 14),
        Expanded(
          child: TextField(
            controller: ctl,
            maxLines: 14,
            minLines: 8,
            decoration: const InputDecoration(border: OutlineInputBorder(), filled: true, fillColor: Colors.white),
          ),
        ),
      ]),
    ),
  );
}

bool _snipping = false;

/// The snip key was pressed anywhere in Windows: box part of the screen,
/// read its words; then Keepnear goes back to how it was (hidden,
/// minimized or open).
Future<void> snipFromKey(AppServices s) async {
  // The snip bar is up: the key means "snip now".
  if (snipBarGo()) return;
  if (_snipping) return;
  _snipping = true;
  try {
    final ctx = AppNav.instance.navigatorKey.currentContext;
    if (ctx == null) return;
    final wasVisible = await windowManager.isVisible();
    final wasMinimized = await windowManager.isMinimized();
    s.tools.current = Tool.snipText.name;
    DiagLog.log('tools', 'snip from the global key');
    if (!ctx.mounted) return;
    final shot = await snipScreen(ctx, s);
    if (shot != null && ctx.mounted) {
      await windowManager.focus();
      if (!ctx.mounted) return;
      await showSnipResult(ctx, s, shot);
    }
    if (!wasVisible) {
      await windowManager.hide();
    } else if (wasMinimized) {
      await windowManager.minimize();
    }
  } catch (e) {
    DiagLog.log('tools', 'snip from the key failed: $e');
  } finally {
    _snipping = false;
  }
}
