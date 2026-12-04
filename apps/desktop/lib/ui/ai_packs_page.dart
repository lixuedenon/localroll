// apps/desktop/lib/ui/ai_packs_page.dart
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:localroll_core/localroll_core.dart';

import '../app_services.dart';
import '../l10n/l10n.dart';
import '../services/clipboard_files.dart';
import '../services/file_actions.dart' show moveToRecycleBin;
import '../services/network.dart' show revealInExplorer;
import '../services/win_dialogs.dart';
import 'file_details.dart';
import 'files_view.dart' show openReceivedFile;
import 'format.dart';
import 'library_tools.dart' show aiPackBase;
import 'lr_dialog.dart';
import 'send_paths.dart';
import 'theme.dart';

/// The record's tool name for an AI package.
const String aiPackTool = 'aipack';

/// One line on the page: a package (its folder and the .zip of the same
/// name, together), or any other file / folder put there.
class AiPackEntry {
  AiPackEntry({required this.path, required this.dir, this.zip, required this.size, required this.when, this.count = 0});

  /// The folder (a package, or another folder), or the file.
  final String path;
  final bool dir;

  /// The .zip beside a folder of the same name: the two are one package.
  final String? zip;
  final int size;
  final DateTime when;

  /// Files inside (folders).
  final int count;

  String get name => path.split(Platform.pathSeparator).last;

  /// What goes to the clipboard, a device or the details: the .zip when
  /// there is one.
  String get main => zip ?? path;

  /// Everything that is this line (for delete / rename).
  List<String> get all => [path, ?zip];

  bool get isPack => dir && zip != null;
}

/// What is in [folder]: folders with their .zip as one line, newest first.
Future<List<AiPackEntry>> listAiPacks(String folder) async {
  final d = Directory(folder);
  if (!d.existsSync()) return const [];
  final ents = <FileSystemEntity>[];
  try {
    ents.addAll(d.listSync(followLinks: false));
  } catch (_) {
    return const [];
  }
  final sep = Platform.pathSeparator;
  final dirs = {for (final e in ents) if (e is Directory) e.path.toLowerCase()};
  final out = <AiPackEntry>[];
  for (final e in ents) {
    final name = e.path.split(sep).last;
    if (name.startsWith('.') || name.startsWith(r'~$')) continue;
    try {
      if (e is Directory) {
        final zip = File('${e.path}.zip');
        var n = 0, bytes = 0;
        try {
          for (final f in e.listSync(recursive: true, followLinks: false)) {
            if (f is File) {
              n++;
              bytes += f.lengthSync();
            }
          }
        } catch (_) {}
        final st = e.statSync();
        out.add(AiPackEntry(
          path: e.path,
          dir: true,
          zip: zip.existsSync() ? zip.path : null,
          size: zip.existsSync() ? zip.lengthSync() : bytes,
          when: st.modified,
          count: n,
        ));
      } else if (e is File) {
        // The .zip of a folder beside it is on the folder's line.
        final low = e.path.toLowerCase();
        if (low.endsWith('.zip') && dirs.contains(low.substring(0, low.length - 4))) continue;
        final st = e.statSync();
        out.add(AiPackEntry(path: e.path, dir: false, size: st.size, when: st.modified));
      }
    } catch (_) {}
  }
  out.sort((a, b) => b.when.compareTo(a.when));
  return out;
}

/// The package was made: a box that stays (copy it for an AI's web page,
/// show it, done) — and it goes into the tools' history.
Future<void> showAiPackDone(BuildContext context, AppServices s, String made, int count) async {
  unawaited(s.tools.note(made, aiPackTool));
  if (!context.mounted) return;
  var size = 0;
  try {
    size = File(made).lengthSync();
  } catch (_) {}
  await showLrDialog<void>(
    context: context,
    builder: (c) => AlertDialog(
      icon: const Icon(Icons.check_circle_outline_rounded, size: 32, color: Color(0xFF2E9E6B)),
      title: Text(tr('aipack.done_title')),
      content: SizedBox(
        width: 480,
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(made.split(Platform.pathSeparator).last, style: const TextStyle(fontWeight: FontWeight.w600)),
          const SizedBox(height: 4),
          Text(tr('aipack.done_info', {'count': count, 'size': formatBytes(size)}), style: const TextStyle(fontSize: 12, color: LrColors.muted)),
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            decoration: BoxDecoration(color: const Color(0xFFEAF1FF), borderRadius: BorderRadius.circular(8)),
            child: Text(tr('aipack.paste_hint'), style: const TextStyle(fontSize: 13, color: Color(0xFF2F4F8F))),
          ),
        ]),
      ),
      actions: [
        TextButton.icon(
          onPressed: () async {
            final ok = await copyToClipboard(s, [made]);
            if (!c.mounted) return;
            ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(tr(ok ? 'aipack.copied' : 'aipack.copy_failed'))));
            if (ok) Navigator.pop(c);
          },
          icon: const Icon(Icons.copy_rounded, size: 18),
          label: Text(tr('aipack.copy')),
        ),
        TextButton.icon(
          onPressed: () => unawaited(revealInExplorer(made)),
          icon: const Icon(Icons.folder_open_rounded, size: 18),
          label: Text(tr('common.show_in_folder')),
        ),
        FilledButton(onPressed: () => Navigator.pop(c), child: Text(tr('common.done'))),
      ],
    ),
  );
}

/// Copies [path] (a package's .zip) for pasting into an AI's web page.
Future<void> copyAiPack(BuildContext context, AppServices s, String path) async {
  final ok = await copyToClipboard(s, [path]);
  if (!context.mounted) return;
  ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(tr(ok ? 'aipack.copied' : 'aipack.copy_failed'))));
}

/// Into the Windows Recycle Bin (these are copies outside the library:
/// "Recently deleted" is the library's), after a question.
Future<bool> deleteAiPacks(BuildContext context, AppServices s, List<AiPackEntry> list) async {
  if (list.isEmpty) return false;
  final ok = await showLrDialog<bool>(
    context: context,
    builder: (c) => AlertDialog(
      icon: const Icon(Icons.delete_outline_rounded, size: 30),
      title: Text(list.length == 1 ? list.first.name : tr('aipack.delete_n', {'count': list.length})),
      content: SizedBox(width: 440, child: Text(tr('aipack.delete_body'))),
      actions: [
        TextButton(onPressed: () => Navigator.pop(c, false), child: Text(tr('common.cancel'))),
        FilledButton(onPressed: () => Navigator.pop(c, true), child: Text(tr('aipack.delete'))),
      ],
    ),
  );
  if (ok != true) return false;
  final paths = [for (final e in list) ...e.all];
  final gone = await moveToRecycleBin(paths);
  DiagLog.log('tools', 'AI packages to the Recycle Bin: ${gone.length} of ${paths.length}');
  if (gone.length < paths.length && context.mounted) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(tr('aipack.delete_failed'))));
  }
  return gone.isNotEmpty;
}

/// Library → the robot with nothing chosen: what is in the AI packages
/// folder, the latest on top; open, copy, show, send, rename, details,
/// delete — like files in the library.
class AiPacksPage extends StatefulWidget {
  const AiPacksPage({super.key, required this.services, this.folder});

  final AppServices services;

  /// A folder inside the packages folder (a package opened); null: the
  /// packages folder itself.
  final String? folder;

  @override
  State<AiPacksPage> createState() => _AiPacksPageState();
}

class _AiPacksPageState extends State<AiPacksPage> {
  AppServices get s => widget.services;
  List<AiPackEntry> _list = const [];
  bool _loading = true;
  final Set<String> _selected = {};
  StreamSubscription<FileSystemEvent>? _watch;
  Timer? _again;
  late String _base = widget.folder ?? aiPackBase(s);

  bool get _top => widget.folder == null;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    unawaited(_watch?.cancel());
    _again?.cancel();
    super.dispose();
  }

  Future<void> _load() async {
    final got = await listAiPacks(_base);
    if (!mounted) return;
    setState(() {
      _list = got;
      _loading = false;
      _selected.removeWhere((p) => !got.any((e) => e.path == p));
    });
    if (_watch == null && Directory(_base).existsSync()) {
      try {
        _watch = Directory(_base).watch().listen((_) {
          _again?.cancel();
          _again = Timer(const Duration(milliseconds: 800), () => unawaited(_load()));
        });
      } catch (_) {}
    }
  }

  Future<void> _changeFolder() async {
    final p = await WinDialogs.pickFolder(title: tr('aipack.where'));
    if (p == null || !mounted) return;
    s.settings.aiPackFolder = p;
    unawaited(s.settings.update((x) => x.aiPackFolder = p));
    await _watch?.cancel();
    _watch = null;
    setState(() {
      _base = p;
      _loading = true;
    });
    await _load();
  }

  // --- actions ---

  Future<void> _open(AiPackEntry e) async {
    if (e.dir) {
      await Navigator.of(context).push(MaterialPageRoute(builder: (_) => AiPacksPage(services: s, folder: e.path)));
      if (mounted) await _load();
    } else {
      await openReceivedFile(context, s, e.path);
    }
  }

  Future<void> _send(List<AiPackEntry> list) async {
    if (list.isEmpty) return;
    final ids = await pickDevices(context, s, count: list.length, first: list.first.name);
    if (ids == null || ids.isEmpty || !mounted) return;
    await sendPathsTo(context, s, ids, [for (final e in list) e.main]);
  }

  Future<void> _rename(AiPackEntry e) async {
    final box = TextEditingController(text: e.dir ? e.name : _stem(e.name));
    final ext = e.dir ? '' : _ext(e.name);
    final typed = await showLrDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(tr('aipack.rename')),
        content: SizedBox(
          width: 420,
          child: TextField(
            controller: box,
            autofocus: true,
            decoration: InputDecoration(isDense: true, suffixText: ext),
            onSubmitted: (v) => Navigator.pop(c, v),
          ),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c), child: Text(tr('common.cancel'))),
          FilledButton(onPressed: () => Navigator.pop(c, box.text), child: Text(tr('common.ok'))),
        ],
      ),
    );
    box.dispose();
    final name = typed?.trim() ?? '';
    if (name.isEmpty || !mounted) return;
    if (name.contains(RegExp(r'[\\/:*?"<>|]')) || name.startsWith('.') || name.endsWith('.')) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('aipack.bad_name'))));
      return;
    }
    final sep = Platform.pathSeparator;
    final parent = Directory(e.path).parent.path;
    final to = '$parent$sep$name$ext';
    if (to.toLowerCase() != e.path.toLowerCase() && FileSystemEntity.typeSync(to) != FileSystemEntityType.notFound) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('aipack.name_taken'))));
      return;
    }
    try {
      if (e.dir) {
        await Directory(e.path).rename(to);
        final z = e.zip;
        if (z != null) {
          await File(z).rename('$to.zip');
          await s.tools.retarget(z, '$to.zip');
        }
        await s.tools.retarget(e.path, to);
      } else {
        await File(e.path).rename(to);
        await s.tools.retarget(e.path, to);
      }
    } catch (err) {
      DiagLog.log('tools', 'AI package not renamed: $err');
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('aipack.rename_failed'))));
    }
    await _load();
  }

  static String _ext(String n) {
    final d = n.lastIndexOf('.');
    return d > 0 ? n.substring(d) : '';
  }

  static String _stem(String n) {
    final d = n.lastIndexOf('.');
    return d > 0 ? n.substring(0, d) : n;
  }

  Future<void> _delete(List<AiPackEntry> list) async {
    if (await deleteAiPacks(context, s, list)) {
      setState(_selected.clear);
      await _load();
    }
  }

  Future<void> _menu(AiPackEntry e, Offset at) async {
    final v = await showMenu<String>(
      context: context,
      position: RelativeRect.fromLTRB(at.dx, at.dy, at.dx + 1, at.dy + 1),
      items: [
        PopupMenuItem(value: 'open', child: _item(Icons.open_in_new_rounded, tr('common.open'))),
        PopupMenuItem(value: 'copy', child: _item(Icons.copy_rounded, tr('aipack.copy_for_ai'))),
        PopupMenuItem(value: 'show', child: _item(Icons.folder_open_rounded, tr('common.show_in_folder'))),
        PopupMenuItem(value: 'send', child: _item(Icons.send_rounded, tr('aipack.send'))),
        PopupMenuItem(value: 'rename', child: _item(Icons.edit_outlined, tr('aipack.rename'))),
        PopupMenuItem(value: 'details', child: _item(Icons.info_outline_rounded, tr('details.title'))),
        const PopupMenuDivider(),
        PopupMenuItem(value: 'delete', child: _item(Icons.delete_outline_rounded, tr('aipack.delete'), color: const Color(0xFFD14343))),
      ],
    );
    if (!mounted || v == null) return;
    switch (v) {
      case 'open':
        await _open(e);
      case 'copy':
        await copyAiPack(context, s, e.main);
      case 'show':
        await revealInExplorer(e.main);
      case 'send':
        await _send([e]);
      case 'rename':
        await _rename(e);
      case 'details':
        await showFileDetails(context, s, e.main);
      case 'delete':
        await _delete([e]);
    }
  }

  static Widget _item(IconData i, String t, {Color? color}) => Row(children: [
        Icon(i, size: 18, color: color),
        const SizedBox(width: 10),
        Text(t, style: TextStyle(color: color)),
      ]);

  static String _when(DateTime t) {
    final now = DateTime.now();
    String two(int n) => n.toString().padLeft(2, '0');
    final hm = '${two(t.hour)}:${two(t.minute)}';
    if (t.year == now.year && t.month == now.month && t.day == now.day) return '${tr('aipack.today')} $hm';
    final y = now.subtract(const Duration(days: 1));
    if (t.year == y.year && t.month == y.month && t.day == y.day) return '${tr('aipack.yesterday')} $hm';
    return t.year == now.year ? '${t.month}-${t.day} $hm' : '${t.year}-${t.month}-${t.day}';
  }

  static IconData _icon(AiPackEntry e) {
    if (e.dir) return e.isPack ? Icons.smart_toy_outlined : Icons.folder_outlined;
    final n = e.name.toLowerCase();
    if (n.endsWith('.zip')) return Icons.folder_zip_outlined;
    if (n.endsWith('.pdf')) return Icons.picture_as_pdf_outlined;
    if (n.endsWith('.md') || n.endsWith('.txt')) return Icons.article_outlined;
    return switch (MediaKind.fromName(n)) {
      MediaKind.image => Icons.image_outlined,
      MediaKind.video => Icons.movie_outlined,
      _ => Icons.insert_drive_file_outlined,
    };
  }

  // --- the page ---

  Widget _recent() {
    final packs = _list.where((e) => e.isPack).take(3).toList();
    if (packs.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 4, 20, 10),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(tr('aipack.recent'), style: const TextStyle(fontSize: 12, color: LrColors.muted)),
        const SizedBox(height: 6),
        Row(children: [
          for (final e in packs)
            Expanded(
              child: Container(
                margin: const EdgeInsets.only(right: 10),
                padding: const EdgeInsets.fromLTRB(12, 8, 6, 6),
                decoration: BoxDecoration(color: const Color(0xFFEAF1FF), borderRadius: BorderRadius.circular(10)),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('${_when(e.when)} · ${tr('aipack.n_files', {'count': e.count})}',
                      style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13, color: Color(0xFF2F4F8F))),
                  Text(e.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 11, color: LrColors.muted)),
                  Row(children: [
                    TextButton.icon(
                      onPressed: () => unawaited(copyAiPack(context, s, e.main)),
                      icon: const Icon(Icons.copy_rounded, size: 16),
                      label: Text(tr('aipack.copy')),
                    ),
                    TextButton.icon(
                      onPressed: () => unawaited(revealInExplorer(e.main)),
                      icon: const Icon(Icons.folder_open_rounded, size: 16),
                      label: Text(tr('aipack.show')),
                    ),
                  ]),
                ]),
              ),
            ),
          for (var i = packs.length; i < 3; i++) const Expanded(child: SizedBox()),
        ]),
      ]),
    );
  }

  Widget _row(AiPackEntry e) {
    final on = _selected.contains(e.path);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onSecondaryTapDown: (d) => unawaited(_menu(e, d.globalPosition)),
      onDoubleTap: () => unawaited(_open(e)),
      onTap: () => setState(() => on ? _selected.remove(e.path) : _selected.add(e.path)),
      child: Container(
        color: on ? const Color(0xFFE3ECFF) : null,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
        child: Row(children: [
          Checkbox(value: on, onChanged: (v) => setState(() => v == true ? _selected.add(e.path) : _selected.remove(e.path))),
          Icon(_icon(e), size: 24, color: e.isPack ? const Color(0xFF2F6BFF) : const Color(0xFF5A6B8C)),
          const SizedBox(width: 10),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(e.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 14)),
              Text(
                [
                  _when(e.when),
                  if (e.dir) tr('aipack.n_files', {'count': e.count}),
                  formatBytes(e.size),
                  if (e.isPack) tr('aipack.with_zip'),
                ].join(' · '),
                style: const TextStyle(fontSize: 11, color: LrColors.muted),
              ),
            ]),
          ),
          IconButton(
            tooltip: tr('aipack.copy_for_ai'),
            onPressed: () => unawaited(copyAiPack(context, s, e.main)),
            icon: const Icon(Icons.copy_rounded, size: 18),
          ),
          IconButton(
            tooltip: tr('common.show_in_folder'),
            onPressed: () => unawaited(revealInExplorer(e.main)),
            icon: const Icon(Icons.folder_open_rounded, size: 18),
          ),
          Builder(
            builder: (b) => IconButton(
              tooltip: tr('aipack.more'),
              onPressed: () {
                final box = b.findRenderObject() as RenderBox?;
                final at = box == null ? Offset.zero : box.localToGlobal(box.size.center(Offset.zero));
                unawaited(_menu(e, at));
              },
              icon: const Icon(Icons.more_horiz_rounded, size: 18),
            ),
          ),
        ]),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final chosen = [for (final e in _list) if (_selected.contains(e.path)) e];
    final title = _top ? tr('aipack.page_title') : _base.split(Platform.pathSeparator).last;
    return Scaffold(
      appBar: AppBar(
        automaticallyImplyLeading: false,
        leading: IconButton(
          tooltip: tr('app.back'),
          onPressed: () => Navigator.of(context).maybePop(),
          icon: const Icon(Icons.arrow_back_rounded),
        ),
        title: Row(children: [
          if (_top) const Padding(padding: EdgeInsets.only(right: 8), child: Icon(Icons.smart_toy_outlined, color: Color(0xFF2F6BFF))),
          Flexible(child: Text(chosen.isEmpty ? title : tr('aipack.selected', {'count': chosen.length}), overflow: TextOverflow.ellipsis)),
          const SizedBox(width: 10),
          if (chosen.isEmpty)
            Flexible(child: Text(_base, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12, color: LrColors.muted))),
        ]),
        actions: [
          if (chosen.isNotEmpty) ...[
            TextButton.icon(
              onPressed: () => unawaited(_copyMany(chosen)),
              icon: const Icon(Icons.copy_rounded),
              label: Text(tr('aipack.copy')),
            ),
            TextButton.icon(onPressed: () => unawaited(_send(chosen)), icon: const Icon(Icons.send_rounded), label: Text(tr('aipack.send'))),
            TextButton.icon(
              onPressed: () => unawaited(_delete(chosen)),
              icon: const Icon(Icons.delete_outline_rounded),
              label: Text(tr('aipack.delete')),
            ),
            IconButton(tooltip: tr('common.cancel'), onPressed: () => setState(_selected.clear), icon: const Icon(Icons.close_rounded)),
          ] else ...[
            if (_top)
              TextButton.icon(onPressed: _changeFolder, icon: const Icon(Icons.drive_folder_upload_outlined), label: Text(tr('aipack.change'))),
            TextButton.icon(
              onPressed: () {
                try {
                  Directory(_base).createSync(recursive: true);
                } catch (_) {}
                unawaited(Process.run('explorer.exe', [_base]));
              },
              icon: const Icon(Icons.open_in_new_rounded),
              label: Text(tr('aipack.in_explorer')),
            ),
          ],
          const SizedBox(width: 8),
        ],
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              if (_top) _recent(),
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 4),
                child: Row(children: [
                  Expanded(
                    child: Text(_top ? tr('aipack.all_hint') : tr('aipack.inside_hint'),
                        style: const TextStyle(fontSize: 12, color: LrColors.muted)),
                  ),
                  if (_list.isNotEmpty)
                    TextButton(
                      onPressed: () => setState(() => chosen.length == _list.length ? _selected.clear() : _selected.addAll(_list.map((e) => e.path))),
                      child: Text(chosen.length == _list.length ? tr('pcfiles.select_none') : tr('pcfiles.select_all')),
                    ),
                ]),
              ),
              const Divider(height: 1),
              Expanded(
                child: _list.isEmpty
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(30),
                          child: Text(tr('aipack.empty'), textAlign: TextAlign.center, style: const TextStyle(color: LrColors.muted)),
                        ),
                      )
                    : ListView.builder(itemCount: _list.length, itemBuilder: (_, i) => _row(_list[i])),
              ),
            ]),
    );
  }

  Future<void> _copyMany(List<AiPackEntry> list) async {
    final ok = await copyToClipboard(s, [for (final e in list) e.main]);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr(ok ? 'aipack.copied' : 'aipack.copy_failed'))));
  }
}
