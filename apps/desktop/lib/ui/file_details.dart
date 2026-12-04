// apps/desktop/lib/ui/file_details.dart
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:localroll_core/localroll_core.dart';

import '../app_services.dart';
import '../l10n/l10n.dart';
import '../services/library_index.dart';
import '../services/network.dart' show revealInExplorer;
import '../services/received_files.dart';
import 'format.dart';
import 'lr_dialog.dart';

/// Right-click → 详细信息: name, kind, size, where; when it was taken (photos,
/// videos), made, last changed and put in the library; which device it
/// came from.
Future<void> showFileDetails(BuildContext context, AppServices s, String path, {MediaItem? media, ReceivedFile? file}) async {
  FileStat? st;
  try {
    st = File(path).statSync();
  } catch (_) {}
  String at(DateTime? t) {
    if (t == null || t.millisecondsSinceEpoch <= 0) return '—';
    String two(int v) => v.toString().padLeft(2, '0');
    return '${t.year}-${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)}:${two(t.second)}';
  }

  final sep = Platform.pathSeparator;
  final name = path.split(sep).last;
  final dot = name.lastIndexOf('.');
  // On Windows "changed" is when the file was made here; a copy keeps the
  // old "modified" time, so the earlier of the two is when it was made.
  final created = st?.changed, modified = st?.modified;
  final made = created == null ? modified : (modified == null || created.isBefore(modified) ? created : modified);
  final inLibrary = media != null && media.receivedMs > 0
      ? DateTime.fromMillisecondsSinceEpoch(media.receivedMs)
      : (file?.owner?.arrivedMs ?? 0) > 0
          ? DateTime.fromMillisecondsSinceEpoch(file!.owner!.arrivedMs)
          : created;
  final from = media?.deviceName ?? file?.owner?.deviceName;
  final rows = <(String, String)>[
    (tr('details.name'), name),
    (tr('details.kind'), dot < 0 ? '—' : name.substring(dot + 1).toUpperCase()),
    (tr('details.size'), st == null ? '—' : formatBytes(st.size)),
    if (media != null && media.captureMs > 0 && media.kind != MediaKind.other) (tr('details.taken'), at(media.captureTime)),
    (tr('details.made'), at(made)),
    (tr('details.modified'), at(modified)),
    (tr('details.in_library'), at(inLibrary)),
    if (from != null && from.isNotEmpty) (tr('details.from'), from),
    (tr('details.where'), File(path).parent.path),
  ];
  if (!context.mounted) return;
  await showLrDialog<void>(
    context: context,
    builder: (c) => AlertDialog(
      title: Text(tr('details.title')),
      content: SizedBox(
        width: 520,
        child: Table(
          columnWidths: const {0: IntrinsicColumnWidth(), 1: FlexColumnWidth()},
          defaultVerticalAlignment: TableCellVerticalAlignment.top,
          children: [
            for (final (k, v) in rows)
              TableRow(children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(0, 5, 16, 5),
                  child: Text(k, style: const TextStyle(color: Color(0xFF6B7A99))),
                ),
                Padding(padding: const EdgeInsets.symmetric(vertical: 5), child: SelectableText(v)),
              ]),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Clipboard.setData(ClipboardData(text: [for (final (k, v) in rows) '$k: $v'].join('\n'))),
          child: Text(tr('details.copy')),
        ),
        TextButton(onPressed: () => revealInExplorer(path), child: Text(tr('common.show_in_folder'))),
        FilledButton.tonal(onPressed: () => Navigator.pop(c), child: Text(tr('common.done'))),
      ],
    ),
  );
}
