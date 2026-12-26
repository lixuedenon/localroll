// apps/desktop/lib/ui/files_view.dart
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:localroll_core/localroll_core.dart';

import '../app_services.dart';
import '../l10n/l10n.dart';
import '../services/file_actions.dart';
import '../services/library_index.dart';
import '../services/network.dart';
import '../services/open_with.dart';
import '../services/office_engines.dart';
import 'first_page_view.dart';
import 'format.dart';
import 'theme.dart';
import 'office_view.dart';
import 'pdf_thumb.dart';
import 'pdf_viewer_page.dart';
import 'player/player_entry.dart';
import 'player/player_page.dart';
import 'text_window.dart';
import 'tools/tools.dart' show runBusy;
import 'trash_actions.dart';
import 'lr_dialog.dart';
import 'copy_in_ui.dart';

/// Library tabs "Documents" / "Other": the files other PCs sent that are not
/// photos or videos, straight from their folders (newest first).
class FilesView extends StatefulWidget {
  const FilesView({super.key, required this.services, required this.document});

  final AppServices services;

  /// true: the Documents folder; false: Other files.
  final bool document;

  @override
  State<FilesView> createState() => _FilesViewState();
}

class _Entry {
  _Entry(this.entity, this.modified, this.size, this.children);

  final FileSystemEntity entity;
  final DateTime modified;
  final int size;

  /// For folders: how many files inside (all levels).
  final int children;

  bool get isDir => entity is Directory;
  String get name => entity.path.split(Platform.pathSeparator).last;
}

class _FilesViewState extends State<FilesView> {
  String? _dir;
  List<_Entry>? _entries;
  int _seen = -1;

  @override
  void initState() {
    super.initState();
    widget.services.hub.addListener(_onHub);
    _load();
  }

  @override
  void didUpdateWidget(FilesView old) {
    super.didUpdateWidget(old);
    if (old.document != widget.document) _load();
  }

  @override
  void dispose() {
    widget.services.hub.removeListener(_onHub);
    super.dispose();
  }

  /// New files arrived: show them.
  void _onHub() {
    final n = widget.services.hub.savedFiles.length;
    if (n != _seen) {
      _seen = n;
      _load();
    }
  }

  Future<void> _load() async {
    final dir = await widget.services.server.folderPath(document: widget.document);
    final out = <_Entry>[];
    try {
      await for (final e in Directory(dir).list(followLinks: false)) {
        final name = e.path.split(Platform.pathSeparator).last;
        if (name.startsWith('.') || name.toLowerCase() == 'desktop.ini') continue;
        final st = await e.stat();
        var size = st.size;
        var children = 0;
        if (e is Directory) {
          size = 0;
          try {
            await for (final f in e.list(recursive: true, followLinks: false)) {
              if (f is File) {
                children++;
                size += await f.length();
              }
            }
          } catch (_) {}
        }
        out.add(_Entry(e, st.modified, size, children));
      }
    } catch (_) {}
    out.sort((a, b) => b.modified.compareTo(a.modified));
    // Documents: the tools' results folder is listed first (PDFs made by
    // the tools are kept there).
    final tools = widget.document ? widget.services.server.files.toolsDir?.call() : null;
    if (tools != null) {
      try {
        final d = Directory(tools);
        if (await d.exists()) {
          var size = 0, children = 0;
          await for (final f in d.list(recursive: true, followLinks: false)) {
            if (f is File) {
              children++;
              size += await f.length();
            }
          }
          out.insert(0, _Entry(d, (await d.stat()).modified, size, children));
        }
      } catch (_) {}
    }
    if (!mounted) return;
    setState(() {
      _dir = dir;
      _entries = out;
    });
  }

  IconData _icon(_Entry e) {
    if (e.isDir) return Icons.folder_rounded;
    final ext = extensionOf(e.name);
    if (ext == 'pdf') return Icons.picture_as_pdf_rounded;
    if (googleShortcutKinds.containsKey(ext)) return Icons.cloud_outlined;
    if (const {'doc', 'docx', 'odt', 'rtf', 'pages', 'wps'}.contains(ext)) return Icons.description_rounded;
    if (const {'xls', 'xlsx', 'ods', 'csv', 'numbers', 'et'}.contains(ext)) return Icons.table_chart_rounded;
    if (const {'ppt', 'pptx', 'odp', 'key', 'dps'}.contains(ext)) return Icons.slideshow_rounded;
    if (const {'txt', 'md'}.contains(ext)) return Icons.notes_rounded;
    if (const {'zip', 'rar', '7z', 'tar', 'gz', 'bz2', 'xz'}.contains(ext)) return Icons.folder_zip_rounded;
    if (const {'mp3', 'm4a', 'wav', 'flac', 'aac', 'ogg'}.contains(ext)) return Icons.audio_file_rounded;
    if (const {'exe', 'msi', 'apk', 'ipa'}.contains(ext)) return Icons.apps_rounded;
    return Icons.insert_drive_file_rounded;
  }

  Future<void> _delete(_Entry e) async {
    // A file: into "Recently deleted" (30 days, with Undo).
    if (!e.isDir) {
      final n = await deleteToTrash(context, widget.services, files: [e.entity.path]);
      if (n > 0) await _load();
      return;
    }
    final ok = await showLrDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(tr('files.delete_title', {'name': e.name})),
        content: Text(tr('files.delete_body')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: Text(tr('common.cancel'))),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: Text(tr('lib.delete'))),
        ],
      ),
    );
    if (ok != true) return;
    await moveToRecycleBin([e.entity.path]);
    await _load();
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final list = _entries;
    final dir = _dir;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
        child: Row(children: [
          Expanded(
            child: Text(dir ?? '', overflow: TextOverflow.ellipsis, style: theme.textTheme.bodySmall?.copyWith(color: LrColors.muted)),
          ),
          TextButton.icon(
            onPressed: dir == null ? null : () => Process.run('explorer.exe', [dir]),
            icon: const Icon(Icons.folder_open_rounded, size: 18),
            label: Text(tr('library.open_folder')),
          ),
          IconButton(tooltip: tr('receive.refresh'), onPressed: _load, icon: const Icon(Icons.refresh_rounded)),
        ]),
      ),
      Expanded(
        child: list == null
            ? const Center(child: CircularProgressIndicator())
            : list.isEmpty
                ? Center(
                    child: Text(tr(widget.document ? 'files.empty_docs' : 'files.empty_other'),
                        textAlign: TextAlign.center, style: const TextStyle(color: LrColors.muted)),
                  )
                : ListView.separated(
                    padding: const EdgeInsets.fromLTRB(8, 0, 8, 24),
                    itemCount: list.length,
                    separatorBuilder: (_, _) => const Divider(height: 1),
                    itemBuilder: (context, i) {
                      final e = list[i];
                      return ListTile(
                        leading: FileThumb(
                          path: e.entity.path,
                          size: e.size,
                          modified: e.modified,
                          services: widget.services,
                          box: 48,
                          icon: SizedBox(
                            width: 48,
                            child: Icon(_icon(e), color: e.isDir ? LrColors.safelight : LrColors.muted, size: 30),
                          ),
                          isDir: e.isDir,
                        ),
                        title: Text(e.name, overflow: TextOverflow.ellipsis),
                        subtitle: Text([
                          formatDate(e.modified),
                          formatBytes(e.size),
                          if (e.isDir) tr('files.items', {'count': e.children}),
                        ].join(' · ')),
                        // A PDF opens in LocalRoll's reader, a text file in its text
                        // window; anything else with the program Windows uses for it.
                        onTap: () => e.isDir
                            ? Process.run('explorer.exe', [e.entity.path])
                            : openReceivedFile(context, widget.services, e.entity.path),
                        trailing: Row(mainAxisSize: MainAxisSize.min, children: [
                          if (!e.isDir && OfficeViewPage.canShow(e.name))
                            IconButton(
                              tooltip: tr('office.preview'),
                              icon: const Icon(Icons.visibility_outlined),
                              onPressed: () => previewOffice(context, e.entity.path, services: widget.services),
                            ),
                          if (!e.isDir)
                            IconButton(
                              tooltip: tr('files.rename'),
                              icon: const Icon(Icons.drive_file_rename_outline_rounded),
                              onPressed: () async {
                                if (await renameReceivedFile(context, widget.services, e.entity.path) != null) await _load();
                              },
                            ),
                          IconButton(
                            tooltip: tr('common.show_in_folder'),
                            icon: const Icon(Icons.drive_folder_upload_rounded),
                            onPressed: () => revealInExplorer(e.entity.path),
                          ),
                          IconButton(
                            tooltip: tr('lib.delete'),
                            icon: const Icon(Icons.delete_outline_rounded),
                            onPressed: () => _delete(e),
                          ),
                        ]),
                      );
                    },
                  ),
      ),
    ]);
  }
}

/// Opens a received file the way LocalRoll does everywhere: a PDF in its
/// reader, a text file in its text window, Word / Excel / PowerPoint with
/// the PC's own program (or LocalRoll's simple look inside), a Google
/// shortcut as a link; anything else with the program Windows uses for it.
/// Asks for a new name for the received file at [path] and renames it
/// (who sent it and "only me" stay). Returns the new path, or null.
Future<String?> renameReceivedFile(BuildContext context, AppServices services, String path) async {
  final sep = Platform.pathSeparator;
  final old = path.split(sep).last;
  final dot = old.lastIndexOf('.');
  final ctrl = TextEditingController(text: old)
    ..selection = TextSelection(baseOffset: 0, extentOffset: dot > 0 ? dot : old.length);
  String? error;
  final messenger = ScaffoldMessenger.of(context);
  final name = await showLrDialog<String>(
    context: context,
    builder: (c) => StatefulBuilder(
      builder: (c, set) => AlertDialog(
        title: Text(tr('files.rename')),
        content: SizedBox(
          width: 420,
          child: TextField(
            controller: ctrl,
            autofocus: true,
            decoration: InputDecoration(errorText: error),
            onSubmitted: (v) => Navigator.pop(c, v),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c), child: Text(tr('common.cancel'))),
          FilledButton(onPressed: () => Navigator.pop(c, ctrl.text), child: Text(tr('files.rename'))),
        ],
      ),
    ),
  );
  ctrl.dispose();
  if (name == null || name.trim() == old) return null;
  // Keep the kind: "scan" for "scan.pdf" stays a PDF.
  var want = name.trim();
  final oldExt = dot > 0 ? old.substring(dot) : '';
  if (oldExt.isNotEmpty && !want.contains('.')) want = '$want$oldExt';
  try {
    final to = await services.server.files.rename(path, want);
    return to;
  } on ArgumentError {
    messenger.showSnackBar(SnackBar(content: Text(tr('files.rename_bad'))));
  } on StateError {
    messenger.showSnackBar(SnackBar(content: Text(tr('files.rename_taken'))));
  } catch (e) {
    DiagLog.log('files', 'rename failed: $e');
    messenger.showSnackBar(SnackBar(content: Text(tr('files.rename_failed'))));
  }
  return null;
}

/// Files handed over by Explorer ("Open with Keepnear"): photos and videos
/// in the player (together), each PDF / Word / Excel / PowerPoint / text
/// file in Keepnear's own viewer — never passed on to another program.
Future<void> openFromOutside(BuildContext context, AppServices services, List<String> paths) async {
  final media = [for (final p in paths) if (PlayerEntry.playable(p)) p];
  final rest = [for (final p in paths) if (!PlayerEntry.playable(p)) p];
  final nav = Navigator.of(context);
  // Not in the library: "Copy to the library" offered (nothing copied
  // unless asked).
  offerCopyIn(context, services, paths);
  for (final p in rest.take(8)) {
    if (!context.mounted) return;
    final name = p.split(Platform.pathSeparator).last;
    if (isPdfPath(p)) {
      unawaited(nav.push(MaterialPageRoute(builder: (_) => PdfViewerPage(path: p, services: services))));
    } else if (OpenWith.legacyExtensions.contains(extensionOf(name))) {
      await _openLegacy(context, services, p);
    } else if (OfficeViewPage.canShow(name)) {
      previewOffice(context, p, services: services);
    } else if (isPlainTextPath(p)) {
      await showTextFile(context, services, p);
    } else {
      DiagLog.log('ui', 'opened from Explorer, not shown: $name');
    }
  }
  if (media.isNotEmpty && context.mounted) await openInPlayer(context, services, media);
}

/// An older Office / WPS file: made a PDF by the Office, WPS or
/// LibreOffice on this PC (kept a while, to open again at once), then shown.
Future<void> _openLegacy(BuildContext context, AppServices services, String path) async {
  final name = path.split(Platform.pathSeparator).last;
  final have = await OfficeEngines.installed();
  if (!context.mounted) return;
  if (have.isEmpty) {
    await showLrDialog<void>(
      context: context,
      builder: (c) => AlertDialog(
        icon: const Icon(Icons.info_outline_rounded, size: 30),
        title: Text(name, overflow: TextOverflow.ellipsis),
        content: SizedBox(width: 440, child: Text(tr('files.old_need_office'))),
        actions: [FilledButton(onPressed: () => Navigator.pop(c), child: Text(tr('common.ok')))],
      ),
    );
    return;
  }
  final dir = Directory('${Directory.systemTemp.path}${Platform.pathSeparator}keepnear_view');
  final dot = name.lastIndexOf('.');
  final out = '${dir.path}${Platform.pathSeparator}${dot > 0 ? name.substring(0, dot) : name}.pdf';
  String? err;
  try {
    await dir.create(recursive: true);
    final made = File(out);
    final fresh = made.existsSync() && made.lastModifiedSync().isAfter(File(path).lastModifiedSync());
    if (!fresh) {
      if (!context.mounted) return;
      err = await runBusy<String?>(context, tr('files.old_opening', {'name': name}), () => OfficeEngines.run('pdf', path, out));
    }
  } catch (e) {
    err = '$e';
  }
  if (!context.mounted) return;
  if (err != null || !File(out).existsSync()) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(tr('tool.failed', {'why': err ?? '?'}))));
    return;
  }
  unawaited(Navigator.of(context).push(MaterialPageRoute(builder: (_) => PdfViewerPage(path: out, services: services))));
}

Future<void> openReceivedFile(BuildContext context, AppServices services, String path) async {
  final name = path.split(Platform.pathSeparator).last;
  var size = 0;
  try {
    size = await File(path).length();
  } catch (_) {}
  if (!context.mounted) return;
  // A program: from anyone, it runs with this person's rights (beta.225).
  if (isProgram(name)) {
    if (await _reallyRun(context, services, path)) await Process.run('explorer.exe', [path]);
    return;
  }
  if (!context.mounted) return;
  if (PlayerEntry.playable(name)) {
    await openInPlayer(context, services, [path]);
  } else if (isPdfPath(path)) {
    await Navigator.of(context).push(MaterialPageRoute(builder: (_) => PdfViewerPage(path: path, services: services)));
  } else if (googleShortcutKinds.containsKey(extensionOf(name))) {
    await _openGoogle(context, path, size);
  } else if (OfficeViewPage.isTable(name)) {
    // CSV / TSV: Keepnear's own table view (beta.201); "Open with" on it
    // hands it to Excel when wanted.
    previewOffice(context, path, services: services);
  } else if (OfficeViewPage.canShow(name)) {
    if (await hasProgramFor(extensionOf(name))) {
      await Process.run('explorer.exe', [path]);
    } else if (context.mounted) {
      previewOffice(context, path, services: services);
    }
  } else if (isPlainTextPath(path) && size <= 4 * 1024 * 1024) {
    await showTextFile(context, services, path);
  } else {
    await Process.run('explorer.exe', [path]);
  }
}

/// LocalRoll's simple look inside a Word / Excel / PowerPoint file.
void previewOffice(BuildContext context, String path, {AppServices? services}) {
  Navigator.of(context).push(MaterialPageRoute(
    builder: (pageCtx) => OfficeViewPage(
      path: path,
      name: path.split(Platform.pathSeparator).last,
      actions: [
        TextButton.icon(
          onPressed: () => Process.run('explorer.exe', [path]),
          icon: const Icon(Icons.open_in_new_rounded, size: 18),
          label: Text(tr('office.open_with')),
        ),
        if (services != null)
          IconButton(
            tooltip: tr('lib.delete'),
            onPressed: () async {
              if (await deleteOneFile(pageCtx, services, path) && pageCtx.mounted) Navigator.of(pageCtx).maybePop();
            },
            icon: const Icon(Icons.delete_outline_rounded, color: LrColors.danger),
          ),
        const SizedBox(width: 8),
      ],
    ),
  ));
}

/// A Google Docs / Sheets / Slides shortcut: the document is online.
Future<void> _openGoogle(BuildContext context, String path, int size) async {
  String? url;
  try {
    if (size <= 64 * 1024) url = googleShortcutUrl(await File(path).readAsString(), extensionOf(path));
  } catch (_) {}
  if (!context.mounted) return;
  final link = url;
  await showLrDialog<void>(
    context: context,
    builder: (c) => AlertDialog(
      icon: const Icon(Icons.cloud_outlined, size: 36, color: LrColors.safelight),
      title: Text(tr('open.google_title')),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 460),
        child: Text(link == null ? tr('open.google_no_link') : tr('open.google_body')),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(c), child: Text(tr('common.close'))),
        if (link != null)
          FilledButton.icon(
            onPressed: () {
              Navigator.pop(c);
              Process.start('explorer.exe', [link]);
            },
            icon: const Icon(Icons.open_in_browser_rounded),
            label: Text(tr('open.google_open')),
          ),
      ],
    ),
  );
}

/// A file's first page / picture: PDFs their first page; Word, Excel,
/// PowerPoint, text and CSV drawn from their content; photos and videos
/// (sent inside folders) from ffmpeg like the library's own. [icon] while
/// it is made, and for anything else. [box]: a square of that size; null
/// = fills its parent.
class FileThumb extends StatelessWidget {
  const FileThumb({
    super.key,
    required this.path,
    required this.size,
    required this.modified,
    required this.services,
    required this.icon,
    this.isDir = false,
    this.box,
  });

  final String path;
  final int size;
  final DateTime modified;
  final AppServices services;
  final Widget icon;
  final bool isDir;
  final double? box;

  /// A picture [File] (PDFs, photos, videos) or a [FirstPage] (documents),
  /// per file version. A file that just arrived can be busy for a moment
  /// (a virus scanner reading it): tried again, and a failure is not
  /// remembered for good.
  static final SoftCache<Object> _cache = SoftCache(max: 600);

  Future<Object?> _load() => _cache.get('$path|$size|${modified.millisecondsSinceEpoch}', () => retryWhileNull(_make));

  Future<Object?> _make() async {
    final name = path.split(Platform.pathSeparator).last;
    final kind = MediaKind.fromName(name);
    if (kind == MediaKind.image || kind == MediaKind.video) {
      final lib = services.library;
      final root = '${lib.rootPath}${Platform.pathSeparator}';
      if (!services.ffmpeg.available) return null;
      if (!path.toLowerCase().startsWith(root.toLowerCase())) {
        // Elsewhere on this PC (opened in the player).
        return services.ffmpeg.thumbnailFile(path,
            size: size, modifiedMs: modified.millisecondsSinceEpoch, video: kind == MediaKind.video);
      }
      final rel = path.substring(root.length).replaceAll(Platform.pathSeparator, '/');
      // Not in the library list; described just enough for ffmpeg's cache.
      return services.ffmpeg.thumbnail(MediaItem(
        relPath: rel,
        name: name,
        size: size,
        kind: kind,
        captureMs: modified.millisecondsSinceEpoch,
        receivedMs: 0,
      ));
    }
    return FirstPages.of(path);
  }

  @override
  Widget build(BuildContext context) {
    if (isDir) return icon;
    if (isPdfPath(path)) return _PdfTile(path: path, cacheDir: services.library.cacheDir, icon: icon, box: box);
    return FutureBuilder<Object?>(
      future: _load(),
      builder: (context, s) {
        final d = s.data;
        final Widget pic;
        if (d is File) {
          pic = Container(
            color: Colors.white,
            child: Image.file(d,
                fit: BoxFit.cover,
                alignment: Alignment.topCenter,
                cacheWidth: box == null ? 360 : (box! * 2).round(),
                gaplessPlayback: true,
                errorBuilder: (_, _, _) => icon),
          );
        } else if (d is FirstPage) {
          pic = FirstPageView(page: d);
        } else {
          return icon;
        }
        final framed = ClipRRect(
          borderRadius: BorderRadius.circular(4),
          child: DecoratedBox(
            position: DecorationPosition.foreground,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(4),
              border: Border.all(color: LrColors.muted.withValues(alpha: 0.3)),
            ),
            child: pic,
          ),
        );
        return box == null ? framed : SizedBox(width: box, height: box, child: framed);
      },
    );
  }
}

/// A PDF's first page: asks for it, and keeps looking (every few seconds,
/// then every minute) until the picture is there — nothing in between can
/// leave it waiting for good.
class _PdfTile extends StatefulWidget {
  const _PdfTile({required this.path, required this.cacheDir, required this.icon, required this.box});

  final String path;
  final String cacheDir;
  final Widget icon;
  final double? box;

  @override
  State<_PdfTile> createState() => _PdfTileState();
}

class _PdfTileState extends State<_PdfTile> {
  File? _pic;
  Timer? _timer;
  int _tries = 0;
  bool _asking = false;

  @override
  void initState() {
    super.initState();
    PdfThumbs.made.addListener(_madeOne);
    unawaited(_look());
  }

  /// A picture was just made (maybe this one): look now.
  void _madeOne() {
    if (_pic != null || !mounted) return;
    _timer?.cancel();
    unawaited(_look());
  }

  @override
  void didUpdateWidget(_PdfTile old) {
    super.didUpdateWidget(old);
    if (old.path != widget.path) {
      _timer?.cancel();
      _pic = null;
      _tries = 0;
      unawaited(_look());
    }
  }

  @override
  void dispose() {
    PdfThumbs.made.removeListener(_madeOne);
    _timer?.cancel();
    super.dispose();
  }

  Future<void> _look() async {
    if (_asking) return;
    _asking = true;
    File? f;
    try {
      f = await PdfThumbs.of(widget.path, widget.cacheDir).timeout(const Duration(seconds: 8), onTimeout: () {
        if (_tries == 0) DiagLog.log('ui', 'pdf tile: no answer in 8 s, asking again');
        return null;
      });
    } catch (e) {
      DiagLog.log('ui', 'pdf tile: $e');
    } finally {
      _asking = false;
    }
    if (!mounted) return;
    if (f != null) {
      if (_tries > 0) DiagLog.log('ui', 'pdf tile: picture shown after ${_tries + 1} tries');
      setState(() => _pic = f);
      return;
    }
    _tries++;
    if (_tries == 1) setState(() {});
    // Every 2 s for about two minutes (a file just arriving), then every 30 s.
    _timer = Timer(_tries < 60 ? const Duration(seconds: 2) : const Duration(seconds: 30), () => unawaited(_look()));
  }

  @override
  Widget build(BuildContext context) {
    final pic = _pic;
    if (pic == null) {
      return _Waiting(icon: widget.icon, box: widget.box, text: tr(_tries >= 60 ? 'files.pdf_thumb_later' : 'files.pdf_thumb_making'));
    }
    final framed = ClipRRect(
      borderRadius: BorderRadius.circular(4),
      child: DecoratedBox(
        position: DecorationPosition.foreground,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(4),
          border: Border.all(color: LrColors.muted.withValues(alpha: 0.3)),
        ),
        child: Container(
          color: Colors.white,
          child: Image.file(
            pic,
            fit: BoxFit.cover,
            alignment: Alignment.topCenter,
            cacheWidth: widget.box == null ? 360 : (widget.box! * 2).round(),
            gaplessPlayback: true,
            errorBuilder: (_, e, _) {
              DiagLog.log('ui', 'pdf tile: picture unreadable: $e');
              return widget.icon;
            },
          ),
        ),
      ),
    );
    final b = widget.box;
    return b == null ? framed : SizedBox(width: b, height: b, child: framed);
  }
}

/// The file's icon while its picture is made, with a short word on it
/// (rest the mouse on it: the whole sentence).
class _Waiting extends StatelessWidget {
  const _Waiting({required this.icon, required this.box, required this.text});

  final Widget icon;
  final double? box;
  final String text;

  @override
  Widget build(BuildContext context) {
    final big = box == null || box! >= 90;
    final body = Tooltip(
      message: text,
      child: Stack(fit: StackFit.expand, children: [
        icon,
        if (big)
          Positioned(
            left: 4,
            right: 4,
            top: 6,
            child: Text(
              text,
              maxLines: 2,
              textAlign: TextAlign.center,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontSize: 10.5, height: 1.2, color: LrColors.muted),
            ),
          ),
      ]),
    );
    return box == null ? body : SizedBox(width: box, height: box, child: body);
  }
}

/// Files Windows runs (or that change its settings / hold programs) when
/// they are opened.
bool isProgram(String name) => const {
      'exe', 'msi', 'msp', 'msix', 'msixbundle', 'appx', 'appxbundle', 'appinstaller', 'bat', 'cmd', 'com', 'scr', 'pif', 'cpl', 'msc',
      'ps1', 'psm1', 'vbs', 'vbe', 'js', 'jse', 'wsf', 'wsh', 'hta', 'jar', 'reg', 'inf', 'lnk', 'url', 'chm', 'gadget', 'iso', 'img', 'vhd', 'vhdx',
    }.contains(extensionOf(name).toLowerCase());

Future<bool> _reallyRun(BuildContext context, AppServices services, String path) async {
  final from = (await services.server.files.ownerOf(path))?.deviceName;
  if (!context.mounted) return false;
  final go = await showLrDialog<bool>(
    context: context,
    builder: (c) => AlertDialog(
      icon: const Icon(Icons.warning_amber_rounded, size: 30, color: LrColors.safelight),
      title: Text(tr('prog.title')),
      content: SizedBox(
        width: 440,
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(path.split(Platform.pathSeparator).last, style: const TextStyle(fontWeight: FontWeight.w700)),
          const SizedBox(height: 8),
          Text([if (from != null && from.isNotEmpty) tr('prog.from', {'name': from}), tr('prog.body')].join('\n')),
        ]),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(c, true), child: Text(tr('prog.open'))),
        FilledButton(autofocus: true, onPressed: () => Navigator.pop(c, false), child: Text(tr('prog.no'))),
      ],
    ),
  );
  return go == true;
}
