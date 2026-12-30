// apps/mobile/lib/ui/select_actions.dart
import 'package:flutter/material.dart';
import 'package:localroll_core/localroll_core.dart' show extensionOf;

import '../l10n/l10n.dart';
import '../services/discovery.dart';
import '../services/mobile_settings.dart';
import 'theme.dart' show DarkColors;
import 'tools_page.dart' show PhoneTool, openPhoneTool;

// One way to act on what is chosen, wherever it was chosen (Photos, Files,
// the PC's album): a bar — 发送 · 分享 · 删除 · ⋯ 更多 — and the "更多"
// sheet, which lists what can be done for the kinds chosen.

enum PickKind { photo, video, pdf, office, other }

PickKind pickKindOf(String name) {
  final e = extensionOf(name);
  const photo = {'jpg', 'jpeg', 'png', 'heic', 'heif', 'webp', 'gif', 'bmp', 'dng', 'tif', 'tiff'};
  const video = {'mov', 'mp4', 'm4v', '3gp', 'avi', 'mkv', 'webm'};
  const office = {'doc', 'docx', 'rtf', 'xls', 'xlsx', 'csv', 'ppt', 'pptx'};
  if (photo.contains(e)) return PickKind.photo;
  if (video.contains(e)) return PickKind.video;
  if (e == 'pdf') return PickKind.pdf;
  if (office.contains(e)) return PickKind.office;
  return PickKind.other;
}

/// One thing in the "更多" sheet.
class MoreItem {
  const MoreItem(this.icon, this.label, this.onTap);
  final IconData icon;
  final String label;
  final Future<void> Function() onTap;
}

/// One button of [ActionBar]; [run] null: greyed out.
class BarAct {
  const BarAct(this.icon, this.label, this.run, {this.main = false});
  final IconData icon;
  final String label;
  final VoidCallback? run;
  final bool main;
}

/// The bar at the bottom wherever something is chosen or open. [header]:
/// "已选 N 个", with 取消选择 beside it. [dark]: on full-screen pictures.
class ActionBar extends StatelessWidget {
  const ActionBar({super.key, required this.acts, this.header, this.onClear, this.note, this.busy = false, this.dark = false});

  final List<BarAct> acts;
  final String? header;
  final VoidCallback? onClear;
  final String? note;
  final bool busy;
  final bool dark;

  @override
  Widget build(BuildContext context) {
    final fg = dark ? const Color(0xFFE6EFEC) : const Color(0xFF3C4A63);
    final main = dark ? const Color(0xFF7FB0FF) : const Color(0xFF2F6BFF);
    final off = dark ? Colors.white24 : Colors.black26;
    Widget b(BarAct a) {
      final c = a.run == null || busy ? off : (a.main ? main : fg);
      return Expanded(
        child: InkWell(
          borderRadius: BorderRadius.circular(12),
          onTap: busy ? null : a.run,
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Icon(a.icon, color: c),
              const SizedBox(height: 3),
              Text(a.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 12, fontWeight: a.main ? FontWeight.w700 : FontWeight.w500, color: c)),
            ]),
          ),
        ),
      );
    }

    return Material(
      color: dark ? DarkColors.surface : Colors.white,
      elevation: 8,
      child: SafeArea(
        top: false,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          if (header != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 4, 0),
              child: Row(children: [
                Expanded(child: Text(header!, style: TextStyle(fontWeight: FontWeight.w700, color: dark ? fg : null))),
                if (onClear != null) TextButton(onPressed: onClear, child: Text(tr('home.clear_selection'))),
              ]),
            ),
          if (note != null)
            Container(
              width: double.infinity,
              color: const Color(0xFFFFF4E0),
              padding: const EdgeInsets.fromLTRB(14, 8, 14, 8),
              child: Text(note!, style: const TextStyle(fontSize: 12, color: Color(0xFF8A5A00), height: 1.35)),
            ),
          Padding(padding: const EdgeInsets.fromLTRB(6, 6, 6, 4), child: Row(children: [for (final a in acts) b(a)])),
        ]),
      ),
    );
  }
}

/// [ActionBar] with the usual four: send, share, delete, more. [note]: a
/// line above it (what the buttons do here, e.g. for the PC's files).
class SelectionBar extends StatelessWidget {
  const SelectionBar({
    super.key,
    required this.sendLabel,
    required this.onSend,
    required this.onShare,
    required this.onDelete,
    required this.onMore,
    this.deleteLabel,
    this.note,
    this.busy = false,
    this.header,
    this.onClear,
    this.dark = false,
  });

  final bool dark;
  final String? header;
  final VoidCallback? onClear;
  final String sendLabel;
  final String? deleteLabel;
  final VoidCallback? onSend, onShare, onDelete, onMore;
  final String? note;
  final bool busy;

  @override
  Widget build(BuildContext context) => ActionBar(
        header: header,
        onClear: onClear,
        note: note,
        busy: busy,
        dark: dark,
        acts: [
          BarAct(Icons.send_rounded, sendLabel, onSend, main: true),
          BarAct(Icons.ios_share_rounded, tr('sel.share'), onShare),
          BarAct(Icons.delete_outline_rounded, deleteLabel ?? tr('sel.delete'), onDelete),
          BarAct(Icons.more_horiz_rounded, tr('sel.more'), onMore),
        ],
      );
}

/// The "更多" sheet: [sections] of things to do (empty sections left out).
Future<void> showMoreSheet(BuildContext context, String title, List<(String, List<MoreItem>)> sections) async {
  final shown = [for (final s in sections) if (s.$2.isNotEmpty) s];
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (c) => SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.of(c).size.height * 0.75),
        child: ListView(shrinkWrap: true, padding: const EdgeInsets.fromLTRB(8, 0, 8, 12), children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
            child: Text(title, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w800)),
          ),
          if (shown.isEmpty)
            Padding(padding: const EdgeInsets.all(16), child: Text(tr('sel.nothing'), style: const TextStyle(color: Color(0xFF6B7A99)))),
          for (final (label, items) in shown) ...[
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 2),
              child: Text(label, style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w700, color: Color(0xFF6B7A99))),
            ),
            for (final it in items)
              ListTile(
                leading: Icon(it.icon),
                title: Text(it.label),
                onTap: () {
                  Navigator.pop(c);
                  it.onTap();
                },
              ),
          ],
        ]),
      ),
    ),
  );
}

/// The phone's own tools for files on the phone, by what is chosen.
/// [paths] gives the files (a photo in the album is copied out first).
List<(String, List<MoreItem>)> phoneToolSections(
  BuildContext context,
  MobileSettings settings,
  DesktopDiscovery discovery,
  List<String> names,
  Future<List<String>> Function() paths,
) {
  final kinds = [for (final n in names) pickKindOf(n)];
  int count(PickKind k) => kinds.where((x) => x == k).length;
  MoreItem tool(PhoneTool t, PickKind k, {String? label}) => MoreItem(t.icon, label ?? t.title, () async {
        final all = await paths();
        final mine = [for (final p in all) if (pickKindOf(p.split('/').last) == k) p];
        if (mine.isEmpty || !context.mounted) return;
        await openPhoneTool(context, settings, discovery, t, given: mine);
      });
  final photos = count(PickKind.photo), videos = count(PickKind.video), pdfs = count(PickKind.pdf), offices = count(PickKind.office);
  final heic = names.any((n) => const {'heic', 'heif'}.contains(extensionOf(n)));
  return [
    (tr('sel.photos', {'count': photos}), [
      if (photos > 0 && heic) tool(PhoneTool.heicJpg, PickKind.photo),
      if (photos > 0) tool(PhoneTool.compressPhoto, PickKind.photo),
      if (photos == 1) tool(PhoneTool.editImage, PickKind.photo),
      if (photos > 0) tool(PhoneTool.photosPdf, PickKind.photo),
    ]),
    (tr('sel.videos', {'count': videos}), [
      if (videos == 1) tool(PhoneTool.compressVideo, PickKind.video),
    ]),
    (tr('sel.pdfs', {'count': pdfs}), [
      if (pdfs > 0) tool(PhoneTool.pdfTools, PickKind.pdf),
    ]),
    (tr('sel.office', {'count': offices}), [
      if (offices == 1) tool(PhoneTool.officePdf, PickKind.office),
    ]),
  ];
}
