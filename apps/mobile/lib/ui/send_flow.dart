// apps/mobile/lib/ui/send_flow.dart
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:localroll_core/localroll_core.dart' show LrHttpError;
import 'package:photo_manager/photo_manager.dart';

import '../l10n/l10n.dart';
import '../services/clipboard_sync.dart';
import '../services/discovery.dart';
import '../services/file_sender.dart';
import '../services/mobile_settings.dart';
import '../services/outside.dart';
import '../services/owner_key.dart';
import 'breathing.dart' show onlineGlow;
import 'device_badge.dart';
import 'meet_phone.dart';
import 'send_files_page.dart';
import 'theme.dart';
import 'transfer_page.dart';

/// Sending (beta.200), two ways:
/// - who first (Home's "Send", or a device tapped): what → pick (a page of
///   its own, no tabs) → a check ("12 photos to Qinglan", "also to: …") → send;
/// - what first (a selection in Photos / Received files): "Send to…" → who
///   (several can be ticked; the last ones ticked already) → send.
/// Several: one after the other. A PC that is off: photos wait for it and
/// go by themselves; files need it on.
enum SendWhat { photos, files }

String targetId(Object t) => t is PairedDesktop ? t.id : (t as NearbyPhone).id;
String targetNames(List<Object> ts) => ts.map(targetName).join(tr('send.and'));
String targetName(Object t) => t is PairedDesktop ? t.name : (t as NearbyPhone).name;

/// Can be sent to now: on this Wi-Fi, or (beta.208) reachable from outside
/// — tried when sending; the message says why if it can't be reached.
bool _online(DesktopDiscovery d, Object t) =>
    t is NearbyPhone || d.isOnline((t as PairedDesktop).id) || t.outsideKnown;

/// Who things can go to now: this phone's PCs, then phones nearby.
List<Object> sendTargets(MobileSettings s, DesktopDiscovery d) => [...s.desktops, ...d.phones];

/// "Send to…": the PCs and phones, several can be ticked (the last ones
/// sent to: ticked already). [files]: a PC that is off cannot be chosen.
/// [onAdd]: "Connect a new PC…". Null: not sent.
Future<List<Object>?> chooseTargets(BuildContext context, MobileSettings settings, DesktopDiscovery discovery,
        {required String what, required bool files, VoidCallback? onAdd}) =>
    showModalBottomSheet<List<Object>>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => _TargetsSheet(settings: settings, discovery: discovery, what: what, files: files, onAdd: onAdd),
    );

class _TargetsSheet extends StatefulWidget {
  const _TargetsSheet({required this.settings, required this.discovery, required this.what, required this.files, this.onAdd});

  final MobileSettings settings;
  final DesktopDiscovery discovery;
  final String what;
  final bool files;
  final VoidCallback? onAdd;

  @override
  State<_TargetsSheet> createState() => _TargetsSheetState();
}

class _TargetsSheetState extends State<_TargetsSheet> {
  final Set<String> _on = {};

  bool _can(Object t) => !widget.files || _online(widget.discovery, t);

  /// Ticked or unticked by hand: not chosen again by itself.
  bool _touched = false;

  /// Just opened (something shared from another app starts Keepnear): the
  /// PCs are found a moment later, and ticked then.
  void _found() {
    if (_touched || _on.isNotEmpty || !mounted) return;
    setState(_preset);
  }

  void _preset() {
    for (final t in sendTargets(widget.settings, widget.discovery)) {
      if (_can(t) && widget.settings.lastSendTo.contains(targetId(t))) _on.add(targetId(t));
    }
    final cur = widget.settings.current;
    if (_on.isEmpty && cur != null && _can(cur)) _on.add(cur.id);
  }

  @override
  void dispose() {
    widget.discovery.removeListener(_found);
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    // Those of the last time; nothing sent before: the backup PC ticked.
    _preset();
    widget.discovery.addListener(_found);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: widget.discovery,
        builder: (context, _) {
          final all = sendTargets(widget.settings, widget.discovery);
          final last = widget.settings.lastSendTo;
          return SafeArea(
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: MediaQuery.of(context).size.height * 0.8),
              child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                  child: Text(tr('send.to_title', {'what': widget.what}), style: Theme.of(context).textTheme.titleMedium),
                ),
                Flexible(
                  child: ListView(shrinkWrap: true, padding: const EdgeInsets.symmetric(horizontal: 12), children: [
                    for (final t in all) _row(t, last.contains(targetId(t))),
                    if (all.isEmpty)
                      Padding(padding: const EdgeInsets.all(16), child: Text(tr('send.none_yet'), style: const TextStyle(color: LrColors.muted))),
                    if (widget.onAdd != null)
                      ListTile(
                        leading: const Icon(Icons.add_rounded, color: LrColors.safelight),
                        title: Text(tr('send.add_pc'), style: const TextStyle(color: LrColors.safelight)),
                        onTap: () {
                          Navigator.pop(context);
                          widget.onAdd!();
                        },
                      ),
                  ]),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                  child: FilledButton.icon(
                    onPressed: _on.isEmpty ? null : () => Navigator.pop(context, [for (final t in all) if (_on.contains(targetId(t))) t]),
                    icon: const Icon(Icons.send_rounded),
                    label: Text(tr('send.to_n', {'n': _on.length})),
                  ),
                ),
              ]),
            ),
          );
        },
      );

  Widget _row(Object t, bool last) {
    final id = targetId(t);
    final can = _can(t);
    final online = _online(widget.discovery, t);
    final pc = t is PairedDesktop ? t : null;
    return CheckboxListTile(
      value: _on.contains(id),
      onChanged: can
          ? (v) => setState(() {
                _touched = true;
                v == true ? _on.add(id) : _on.remove(id);
              })
          : null,
      controlAffinity: ListTileControlAffinity.leading,
      secondary: pc != null
          ? DeviceBadge(icon: pc.icon, color: pc.color, size: 34)
          : Icon((t as NearbyPhone).platform == 'ios' ? Icons.phone_iphone_rounded : Icons.phone_android_rounded),
      title: Row(children: [
        Flexible(child: Text(targetName(t), overflow: TextOverflow.ellipsis)),
        if (last) ...[
          const SizedBox(width: 6),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
            decoration: BoxDecoration(color: LrColors.safelight.withValues(alpha: 0.12), borderRadius: BorderRadius.circular(8)),
            child: Text(tr('send.last'), style: const TextStyle(fontSize: 11, color: LrColors.safelight)),
          ),
        ],
      ]),
      subtitle: Text(
        pc == null
            ? tr('send.phone_asks')
            : online
                ? tr('home.pc_online')
                : widget.files
                    ? tr('send.off_files')
                    : tr('send.off_waits'),
        style: TextStyle(fontSize: 12.5, color: online ? onlineGlow : LrColors.muted),
      ),
    );
  }
}

/// The check before sending to [targets] (chosen first): how much, and
/// "also to": the others (none ticked). Null: not sent; else all targets.
Future<List<Object>?> confirmSend(BuildContext context, MobileSettings settings, DesktopDiscovery discovery,
        {required List<Object> targets, required String what, String? note, required bool files}) =>
    showModalBottomSheet<List<Object>>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (_) => _ConfirmSheet(settings: settings, discovery: discovery, targets: targets, what: what, note: note, files: files),
    );

class _ConfirmSheet extends StatefulWidget {
  const _ConfirmSheet({required this.settings, required this.discovery, required this.targets, required this.what, this.note, required this.files});

  final MobileSettings settings;
  final DesktopDiscovery discovery;
  final List<Object> targets;
  final String what;
  final String? note;
  final bool files;

  @override
  State<_ConfirmSheet> createState() => _ConfirmSheetState();
}

class _ConfirmSheetState extends State<_ConfirmSheet> {
  final Set<String> _also = {};

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: widget.discovery,
        builder: (context, _) {
          final others = [for (final t in sendTargets(widget.settings, widget.discovery)) if (!widget.targets.any((x) => targetId(x) == targetId(t))) t];
          return SafeArea(
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: MediaQuery.of(context).size.height * 0.8),
              child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 4),
                  child: Text(tr('send.confirm', {'what': widget.what, 'name': targetNames(widget.targets)}),
                      style: Theme.of(context).textTheme.titleMedium),
                ),
                for (final t in widget.targets)
                  if (!_online(widget.discovery, t)) Padding(
                    padding: const EdgeInsets.fromLTRB(20, 2, 20, 0),
                    child: Text('${targetName(t)}: ${widget.files ? tr('send.off_files') : tr('send.off_waits')}', style: const TextStyle(color: LrColors.muted, fontSize: 13)),
                  ),
                if (widget.note != null)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 2, 20, 0),
                    child: Text(widget.note!, style: const TextStyle(color: LrColors.muted, fontSize: 13)),
                  ),
                if (others.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 12, 20, 0),
                    child: Text(tr('send.also'), style: Theme.of(context).textTheme.bodySmall),
                  ),
                Flexible(
                  child: ListView(shrinkWrap: true, padding: const EdgeInsets.symmetric(horizontal: 12), children: [
                    for (final t in others)
                      CheckboxListTile(
                        value: _also.contains(targetId(t)),
                        onChanged: !widget.files || _online(widget.discovery, t)
                            ? (v) => setState(() => v == true ? _also.add(targetId(t)) : _also.remove(targetId(t)))
                            : null,
                        controlAffinity: ListTileControlAffinity.leading,
                        dense: true,
                        title: Text(targetName(t)),
                        subtitle: Text(
                          t is NearbyPhone
                              ? tr('send.phone_asks')
                              : _online(widget.discovery, t)
                                  ? tr('home.pc_online')
                                  : widget.files
                                      ? tr('send.off_files')
                                      : tr('send.off_waits'),
                          style: const TextStyle(fontSize: 12),
                        ),
                      ),
                  ]),
                ),
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                  child: Row(children: [
                    Expanded(child: OutlinedButton(onPressed: () => Navigator.pop(context), child: Text(tr('common.cancel')))),
                    const SizedBox(width: 10),
                    Expanded(
                      flex: 2,
                      child: FilledButton.icon(
                        onPressed: () => Navigator.pop(context, [...widget.targets, for (final t in others) if (_also.contains(targetId(t))) t]),
                        icon: const Icon(Icons.send_rounded),
                        label: Text(_also.length + widget.targets.length == 1 ? tr('send.go') : tr('send.to_n', {'n': _also.length + widget.targets.length})),
                      ),
                    ),
                  ]),
                ),
              ]),
            ),
          );
        },
      );
}

/// "12 photos, 3 videos".
String assetsWhat(List<AssetEntity> assets) {
  final videos = assets.where((a) => a.type == AssetType.video).length;
  final photos = assets.length - videos;
  return [
    if (photos > 0) tr('send.n_photos', {'n': photos}),
    if (videos > 0) tr('send.n_videos', {'n': videos}),
  ].join(tr('send.and'));
}

/// Away from home on mobile data (beta.206): asked first unless Settings
/// says it may go ([onlyPhotos]: nothing but photos). True: go.
Future<bool> okOnMobileData(BuildContext context, MobileSettings settings, Object target, {required String what, required bool onlyPhotos}) async {
  if (target is! PairedDesktop || !Outside.instance.away(target.id) || !await Outside.onCellular()) return true;
  final p = settings.cellPolicy;
  if (p == CellPolicy.all || (p == CellPolicy.photos && onlyPhotos)) return true;
  if (!context.mounted) return false;
  final go = await showDialog<bool>(
    context: context,
    builder: (c) => AlertDialog(
      title: Text(tr('out.data_title')),
      content: Text(tr('out.data_body', {'what': what, 'name': target.name})),
      actions: [
        TextButton(onPressed: () => Navigator.pop(c, false), child: Text(tr('common.cancel'))),
        FilledButton(onPressed: () => Navigator.pop(c, true), child: Text(tr('send.go'))),
      ],
    ),
  );
  return go == true;
}

/// [assets] to [targets], one after the other. A PC that is off: they wait
/// for it (sent by themselves later). True: all sent (or waiting).
Future<bool> sendAssets(BuildContext context, MobileSettings settings, DesktopDiscovery discovery, List<Object> targets, List<AssetEntity> assets) async {
  await settings.setLastSendTo([for (final t in targets) targetId(t)]);
  final now = [for (final t in targets) if (_online(discovery, t)) t];
  final later = [for (final t in targets) if (!_online(discovery, t)) t as PairedDesktop];
  for (final pc in later) {
    await settings.addPending(pc.id, [for (final a in assets) a.id]);
  }
  if (later.isNotEmpty && context.mounted) {
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(tr('send.waiting', {'names': later.map((p) => p.name).join('、')}))));
  }
  var all = true;
  final onlyPhotos = assets.every((a) => a.type == AssetType.image);
  for (var i = 0; i < now.length; i++) {
    if (!context.mounted) return false;
    final t = now[i];
    if (!await okOnMobileData(context, settings, t, what: assetsWhat(assets), onlyPhotos: onlyPhotos)) continue;
    if (!context.mounted) return false;
    final phone = t is NearbyPhone ? t : null;
    if (phone != null && !await meetPhone(context, settings, phone)) {
      all = false;
      continue;
    }
    if (!context.mounted) return false;
    final desktop = t is PairedDesktop ? t : PairedDesktop(id: phone!.id, name: phone.name, hosts: phone.hosts, port: phone.port, token: '');
    final ok = await Navigator.of(context).push<bool>(MaterialPageRoute(
      builder: (_) => TransferPage(
        settings: settings,
        discovery: discovery,
        desktop: desktop,
        assets: assets,
        phone: phone,
        step: now.length > 1 ? tr('send.step', {'i': i + 1, 'n': now.length}) : null,
      ),
    ));
    if (ok != true) {
      all = false;
      break;
    }
  }
  return all;
}

/// [files] to [targets] (each must be on), one after the other. The names
/// of those that got everything.
Future<List<String>> sendFilesTo(BuildContext context, MobileSettings settings, DesktopDiscovery discovery, List<Object> targets, List<File> files) async {
  await settings.setLastSendTo([for (final t in targets) targetId(t)]);
  final done = <String>[];
  for (final t in targets) {
    if (!context.mounted) break;
    if (!_online(discovery, t)) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(tr('send.off_skipped', {'name': targetName(t)}))));
      continue;
    }
    if (!await okOnMobileData(context, settings, t, what: tr('send.n_files', {'n': files.length}), onlyPhotos: false)) continue;
    if (!context.mounted) break;
    if (t is NearbyPhone && !await meetPhone(context, settings, t)) continue;
    if (!context.mounted) break;
    final sender = FileSender(
      settings: settings,
      discovery: discovery,
      files: files,
      desktop: t is PairedDesktop ? t : null,
      phone: t is NearbyPhone ? t : null,
    );
    final ok = await Navigator.of(context).push<bool>(MaterialPageRoute(builder: (_) => SendFilesPage(sender: sender)));
    if (ok == true) done.add(targetName(t));
  }
  return done;
}

/// What first: "Send to…" for [files] (several targets). Null: not sent.
Future<List<String>?> sendFilesChoosing(BuildContext context, MobileSettings settings, DesktopDiscovery discovery, List<File> files) async {
  final ts = await chooseTargets(context, settings, discovery, what: tr('send.n_files', {'n': files.length}), files: true);
  if (ts == null || ts.isEmpty || !context.mounted) return null;
  return sendFilesTo(context, settings, discovery, ts, files);
}

/// Who first: [targets] chosen; then what ([what]), picked on a page of its
/// own, checked ("also to"), sent.
Future<void> sendFrom(BuildContext context, MobileSettings settings, DesktopDiscovery discovery, List<Object> targets, SendWhat what) async {
  if (targets.isEmpty) return;
  if (what == SendWhat.files) {
    final picked = await FilePicker.platform.pickFiles(allowMultiple: true);
    final files = [for (final f in picked?.files ?? const <PlatformFile>[]) if (f.path != null) File(f.path!)];
    if (files.isEmpty || !context.mounted) return;
    final ts = await confirmSend(context, settings, discovery, targets: targets, what: tr('send.n_files', {'n': files.length}), files: true);
    if (ts == null || !context.mounted) return;
    await sendFilesTo(context, settings, discovery, ts, files);
    return;
  }
  final assets = await Navigator.of(context).push<List<AssetEntity>>(MaterialPageRoute(
    fullscreenDialog: true,
    builder: (_) => PickPhotosPage(forName: targetNames(targets)),
  ));
  if (assets == null || assets.isEmpty || !context.mounted) return;
  final notes = <String>[];
  for (final t in targets) {
    if (t is! PairedDesktop) continue;
    final sent = settings.sentTo(t.id);
    final had = assets.where((a) => sent.contains(a.id)).length;
    if (had > 0) notes.add(tr('send.already', {'n': had, 'name': t.name}));
  }
  final ts = await confirmSend(
    context,
    settings,
    discovery,
    targets: targets,
    what: assetsWhat(assets),
    note: notes.isEmpty ? null : notes.join('\n'),
    files: false,
  );
  if (ts == null || !context.mounted) return;
  await sendAssets(context, settings, discovery, ts, assets);
}

/// What is copied on this phone to [targets] (beta.238): text into the PCs'
/// clipboards, ready to paste there; a picture as a file.
Future<void> sendClipboard(BuildContext context, MobileSettings settings, DesktopDiscovery discovery, List<Object> targets, ClipContent clip) async {
  final pic = clip.picture, text = clip.text;
  if (text == null) {
    if (pic != null) await sendFilesTo(context, settings, discovery, targets, [pic]);
    return;
  }
  await sendText(context, settings, discovery, targets, text);
}

/// [text] to [targets]: PCs get it into their clipboard, phones (beta.239)
/// show it with a "Copy" button. Says who got it, and why not.
Future<void> sendText(BuildContext context, MobileSettings settings, DesktopDiscovery discovery, List<Object> targets, String text) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  await settings.setLastSendTo([for (final t in targets) targetId(t)]);
  final strangers = <Object>[];
  for (final t in targets) {
    if (t is! NearbyPhone) continue;
    if (!context.mounted) return;
    if (!await meetPhone(context, settings, t)) strangers.add(t);
  }
  targets = [for (final t in targets) if (!strangers.contains(t)) t];
  if (targets.isEmpty) return;
  // A phone asks its owner first: say that it is waiting for that.
  final asked = [for (final t in targets) if (t is NearbyPhone) t.name];
  if (asked.isNotEmpty) {
    messenger?.showSnackBar(SnackBar(
      duration: const Duration(seconds: 130),
      content: Text(tr('send.text_asking', {'name': asked.join(tr('send.and'))})),
    ));
  }
  final said = await Future.wait([
    for (final t in targets)
      () async {
        final name = targetName(t);
        try {
          if (t is PairedDesktop) {
            await ClipboardSync.send(settings, discovery, t, text);
          } else {
            await ClipboardSync.sendToPhone(settings, t as NearbyPhone, text);
          }
          return (t, null as String?);
        } on LrHttpError catch (e) {
          if (t is NearbyPhone) {
            return (
              t,
              switch (e.code) {
                // An older version there: it only takes files.
                'not_found' => tr('send.text_old', {'name': name}),
                'declined' => tr('send.text_no', {'name': name}),
                _ => tr('cb.failed', {'pc': name}),
              }
            );
          }
          return (t, OwnerKey.text(e, name) ?? tr('cb.failed', {'pc': name}));
        } catch (e) {
          return (t, OwnerKey.text(e, name) ?? tr('cb.failed', {'pc': name}));
        }
      }(),
  ]);
  final pcs = [for (final (t, why) in said) if (why == null && t is PairedDesktop) t.name];
  final phones = [for (final (t, why) in said) if (why == null && t is NearbyPhone) t.name];
  messenger?.removeCurrentSnackBar();
  messenger?.showSnackBar(SnackBar(
    content: Text([
      if (pcs.isNotEmpty) tr('cb.sent', {'pc': pcs.join(tr('send.and'))}),
      if (phones.isNotEmpty) tr('send.text_sent', {'name': phones.join(tr('send.and'))}),
      for (final (_, why) in said) ?why,
    ].join('\n')),
  ));
}

/// Picking photos and videos to send to [forName]: a page of its own (no
/// tabs to wander off to); ✕ asks before dropping what was picked.
class PickPhotosPage extends StatefulWidget {
  const PickPhotosPage({super.key, this.forName = '', this.title, this.photosOnly = false});

  final String forName;

  /// Picked for a tool, not to send: its own title.
  final String? title;
  final bool photosOnly;

  @override
  State<PickPhotosPage> createState() => _PickPhotosPageState();
}

class _PickPhotosPageState extends State<PickPhotosPage> {
  static const _pageSize = 120;
  final List<AssetEntity> _assets = [];
  final List<String> _chosen = [];
  final Map<String, Future<Uint8List?>> _thumbs = {};
  AssetPathEntity? _all;
  int _next = 0;
  bool _more = true, _loading = false;

  @override
  void initState() {
    super.initState();
    unawaited(_open());
  }

  Future<void> _open() async {
    final ps = await PhotoManager.requestPermissionExtend();
    if (!ps.hasAccess) return;
    final paths = await PhotoManager.getAssetPathList(
      type: widget.photosOnly ? RequestType.image : RequestType.common,
      onlyAll: true,
      filterOption: FilterOptionGroup(orders: [const OrderOption(type: OrderOptionType.createDate, asc: false)]),
    );
    if (paths.isEmpty) {
      if (mounted) setState(() => _more = false);
      return;
    }
    _all = paths.first;
    await _load();
  }

  Future<void> _load() async {
    final all = _all;
    if (_loading || !_more || all == null) return;
    _loading = true;
    final page = await all.getAssetListPaged(page: _next, size: _pageSize);
    _next++;
    if (!mounted) return;
    setState(() {
      _assets.addAll(page);
      _more = page.length == _pageSize;
      _loading = false;
    });
  }

  Future<void> _close() async {
    if (_chosen.isNotEmpty && widget.title == null) {
      final drop = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          content: Text(tr('send.drop_ask')),
          actions: [
            TextButton(onPressed: () => Navigator.pop(c, false), child: Text(tr('send.keep_picking'))),
            FilledButton(onPressed: () => Navigator.pop(c, true), child: Text(tr('send.drop'))),
          ],
        ),
      );
      if (drop != true || !mounted) return;
    }
    Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) => PopScope(
        canPop: _chosen.isEmpty || widget.title != null,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) unawaited(_close());
        },
        child: Scaffold(
          appBar: AppBar(
            leading: IconButton(icon: const Icon(Icons.close_rounded), onPressed: () => unawaited(_close())),
            title: Text(widget.title ?? tr('send.pick_for', {'name': widget.forName}), overflow: TextOverflow.ellipsis),
          ),
          body: NotificationListener<ScrollNotification>(
            onNotification: (n) {
              if (n.metrics.pixels > n.metrics.maxScrollExtent - 600) unawaited(_load());
              return false;
            },
            child: GridView.builder(
              padding: const EdgeInsets.all(2),
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(crossAxisCount: 4, mainAxisSpacing: 2, crossAxisSpacing: 2),
              itemCount: _assets.length,
              itemBuilder: (context, i) {
                final a = _assets[i];
                final on = _chosen.contains(a.id);
                return GestureDetector(
                  onTap: () => setState(() => on ? _chosen.remove(a.id) : _chosen.add(a.id)),
                  child: Stack(fit: StackFit.expand, children: [
                    FutureBuilder<Uint8List?>(
                      future: _thumbs.putIfAbsent(a.id, () => a.thumbnailDataWithSize(const ThumbnailSize.square(240), quality: 80)),
                      builder: (_, s) => s.data == null ? const ColoredBox(color: LrColors.raised) : Image.memory(s.data!, fit: BoxFit.cover, gaplessPlayback: true),
                    ),
                    if (a.type == AssetType.video)
                      const Positioned(left: 4, bottom: 4, child: Icon(Icons.play_circle_fill_rounded, color: Colors.white, size: 18)),
                    if (on) Container(color: Colors.black26),
                    Positioned(
                      right: 4,
                      top: 4,
                      child: Icon(on ? Icons.check_circle_rounded : Icons.radio_button_unchecked_rounded, color: on ? LrColors.safelight : Colors.white70, size: 22),
                    ),
                  ]),
                );
              },
            ),
          ),
          bottomNavigationBar: SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 6, 16, 8),
              child: FilledButton(
                onPressed: _chosen.isEmpty
                    ? null
                    : () => Navigator.pop(context, [for (final id in _chosen) _assets.firstWhere((a) => a.id == id)]),
                child: Text(tr('send.next_n', {'n': _chosen.length})),
              ),
            ),
          ),
        ),
      );
}
