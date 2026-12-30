// apps/mobile/lib/ui/my_item_actions.dart
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:share_plus/share_plus.dart';

import '../l10n/l10n.dart';
import '../services/clip_maker.dart' show ClipEnv;
import '../services/my_library.dart';
import 'select_actions.dart';
import 'send_flow.dart' show sendFilesChoosing;

// What can be done with things in "Received files", the same whether they
// were chosen in the list or are open (beta.248).

void _say(ScaffoldMessengerState? m, String text, {SnackBarAction? action}) => m
  ?..hideCurrentSnackBar()
  ..showSnackBar(SnackBar(content: Text(text), action: action, duration: Duration(seconds: action == null ? 4 : 8)));

/// The files of [items] (a photo of the album is copied out first).
Future<List<File>> filesOfMine(List<MyItem> items) async {
  final out = <File>[];
  for (final i in items) {
    final f = await MyLibrary.instance.fileOf(i);
    if (f != null && await f.exists()) out.add(f);
  }
  return out;
}

/// "Send to…": the names of those that got it; null: not sent.
Future<List<String>?> sendMine(BuildContext context, List<MyItem> items) async {
  final s = ClipEnv.settings, d = ClipEnv.discovery;
  if (s == null || d == null) return null;
  final m = ScaffoldMessenger.maybeOf(context);
  final files = await filesOfMine(items);
  if (files.isEmpty) {
    _say(m, tr('mylib.cannot_open'));
    return null;
  }
  if (!context.mounted) return null;
  return sendFilesChoosing(context, s, d, files);
}

Future<void> shareMine(BuildContext context, List<MyItem> items) async {
  final m = ScaffoldMessenger.maybeOf(context);
  final box = context.findRenderObject() as RenderBox?;
  final at = box == null ? null : box.localToGlobal(Offset.zero) & box.size;
  final files = await filesOfMine(items);
  if (files.isEmpty) return _say(m, tr('mylib.cannot_open'));
  await SharePlus.instance.share(ShareParams(files: [for (final f in files) XFile(f.path)], sharePositionOrigin: at));
}

/// Deletes [items]: files into "Recently deleted" (asked first, "Undo"
/// after); photos and videos of the album by the system, which asks itself
/// and keeps them in its own "Recently Deleted". True: something is gone.
Future<bool> deleteMine(BuildContext context, List<MyItem> items) async {
  if (items.isEmpty) return false;
  // Outlives the page (the open one closes after this).
  final m = ScaffoldMessenger.maybeOf(context);
  final files = [for (final i in items) if (!i.isAsset) i];
  if (files.isNotEmpty) {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(tr('mylib.delete_title', {'count': items.length})),
        content: Text(tr('mylib.delete_body')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: Text(tr('common.cancel'))),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: Text(tr('mylib.delete'))),
        ],
      ),
    );
    if (ok != true) return false;
  }
  final lib = MyLibrary.instance;
  final n = await lib.delete(items);
  if (n == 0) return false;
  final back = [for (final i in files) if (i.deletedMs != null) i];
  _say(
    m,
    tr('mylib.deleted', {'count': n}),
    action: back.isEmpty
        ? null
        : SnackBarAction(
            label: tr('ink.undo'),
            onPressed: () async {
              var all = true;
              for (final i in back) {
                all = await lib.restore(i) && all;
              }
              _say(m, tr(all ? 'mylib.restored' : 'mylib.cannot_open'));
            },
          ),
  );
  return true;
}

/// A new name for the file [i]. True: renamed.
Future<bool> renameMine(BuildContext context, MyItem i) async {
  final m = ScaffoldMessenger.maybeOf(context);
  final dot = i.name.lastIndexOf('.');
  var text = dot > 0 ? i.name.substring(0, dot) : i.name;
  final name = await showDialog<String>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(tr('mylib.rename')),
      content: TextFormField(
        initialValue: text,
        autofocus: true,
        onChanged: (v) => text = v,
        onFieldSubmitted: (v) => Navigator.pop(ctx, v),
      ),
      actions: [
        TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('common.cancel'))),
        FilledButton(onPressed: () => Navigator.pop(ctx, text), child: Text(tr('common.ok'))),
      ],
    ),
  );
  if (name == null || name.trim().isEmpty) return false;
  final ok = await MyLibrary.instance.rename(i, name);
  if (!ok) _say(m, tr('mylib.rename_failed'));
  return ok;
}

/// "More": the phone's tools for [items]; a new name for a single file
/// ([renamed]: told when it has one).
Future<void> moreMine(BuildContext context, List<MyItem> items, {VoidCallback? renamed}) async {
  final s = ClipEnv.settings, d = ClipEnv.discovery;
  await showMoreSheet(context, items.length == 1 ? items.first.name : tr('sel.chosen', {'count': items.length}), [
    if (s != null && d != null)
      ...phoneToolSections(context, s, d, [for (final i in items) i.name], () async => [for (final f in await filesOfMine(items)) f.path]),
    (tr('sel.this_file'), [
      if (items.length == 1 && !items.first.isAsset)
        MoreItem(Icons.drive_file_rename_outline_rounded, tr('mylib.rename'), () async {
          if (await renameMine(context, items.first)) renamed?.call();
        }),
    ]),
  ]);
}

/// Under an open thing of "Received files": the same bar as under a
/// selection. Deleted or renamed: the page closes (back to the list).
class MyItemBar extends StatelessWidget {
  const MyItemBar({super.key, required this.item, this.dark = false});

  final MyItem item;
  final bool dark;

  @override
  Widget build(BuildContext context) {
    final nav = Navigator.of(context);
    return SelectionBar(
      dark: dark,
      sendLabel: tr('send.to_dots'),
      onSend: () => unawaited(sendMine(context, [item])),
      onShare: () => unawaited(shareMine(context, [item])),
      onDelete: () async {
        if (await deleteMine(context, [item]) && context.mounted) nav.pop();
      },
      onMore: () => unawaited(moreMine(context, [item], renamed: () {
        if (context.mounted) nav.pop();
      })),
    );
  }
}
