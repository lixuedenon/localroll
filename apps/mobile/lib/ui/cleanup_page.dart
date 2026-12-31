// apps/mobile/lib/ui/cleanup_page.dart
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:localroll_core/localroll_core.dart';
import 'package:photo_manager/photo_manager.dart';

import '../l10n/l10n.dart';
import '../services/desktop_client.dart';
import '../services/discovery.dart';
import '../services/mobile_settings.dart';
import '../services/my_library.dart' show removeFromPhone;
import '../services/uploader.dart';
import 'theme.dart';
import 'transfer_page.dart';

enum _Stage { finding, checking, comparing, ready, deleting, done, error }

/// Safe cleanup: only items the PC proves it still holds (same size, same
/// SHA-256 as when received) are offered for deletion. Deleting goes through
/// the system's own confirmation; on iPhone items stay in "Recently Deleted"
/// for 30 days.
class CleanupPage extends StatefulWidget {
  const CleanupPage({super.key, required this.settings, required this.discovery, required this.desktop, this.onDone});

  /// Set when shown as a tab: called instead of closing the page.
  final VoidCallback? onDone;

  final MobileSettings settings;
  final DesktopDiscovery discovery;
  final PairedDesktop desktop;

  @override
  State<CleanupPage> createState() => _CleanupPageState();
}

class _CleanupPageState extends State<CleanupPage> {
  _Stage _stage = _Stage.finding;
  String? _error;
  int _done = 0;
  int _total = 0;

  final List<AssetEntity> _safe = [];
  final Map<String, int> _sizes = {};
  final Set<String> _selected = {};

  /// Sent before, but the PC no longer has them (deleted / changed there).
  /// The phone holds the only copy: offer to back them up again.
  final List<AssetEntity> _lost = [];
  final Map<String, String> _lostReason = {};

  /// Edited here since the PC got them (beta.250): the PC has the old
  /// version only. Not offered for deletion.
  final List<AssetEntity> _edited = [];

  /// Perhaps edited; could not be compared (only in iCloud, or the PC is
  /// too old to say). Shown, never ticked by itself.
  final Set<String> _unsure = {};
  int _freed = 0;

  /// Android 11+: they went to the system's Trash (kept 30 days).
  bool _trashed = false;
  final Map<String, Future<Uint8List?>> _thumbs = {};

  @override
  void initState() {
    super.initState();
    _run();
  }

  Future<void> _run() async {
    setState(() {
      _stage = _Stage.finding;
      _error = null;
      _safe.clear();
      _selected.clear();
      _sizes.clear();
      _lost.clear();
      _lostReason.clear();
      _edited.clear();
      _unsure.clear();
    });
    DesktopClient? client;
    try {
      // 1. Which sent items are still on this phone?
      final sent = widget.settings.sentTo(widget.desktop.id).toList();
      final onPhone = <String, AssetEntity>{};
      for (final id in sent) {
        final a = await AssetEntity.fromId(id);
        if (a != null) onPhone[id] = a;
      }
      if (onPhone.isEmpty) {
        setState(() => _stage = _Stage.ready);
        return;
      }

      // 2. Ask the PC to re-check every one of them.
      setState(() {
        _stage = _Stage.checking;
        _done = 0;
        _total = onPhone.length;
      });
      client = await connectToDesktop(widget.settings, widget.desktop, discovered: widget.discovery.found);
      final ids = onPhone.keys.toList();
      // Live Photos count as safe only if the PC also holds their video.
      const step = LrProtocol.verifyBatch ~/ 2;
      final look = <(AssetEntity, VerifiedAsset, VerifiedAsset?)>[];
      for (var i = 0; i < ids.length; i += step) {
        final batch = ids.sublist(i, (i + step).clamp(0, ids.length));
        final res = await client.verify([
          for (final id in batch) ...[id, if (onPhone[id]!.isLivePhoto) liveCompanionId(id)],
        ]);
        final byId = {for (final v in res.items) v.assetId: v};
        for (final id in batch) {
          final a = onPhone[id]!;
          final photo = byId[id];
          final video = a.isLivePhoto ? byId[liveCompanionId(id)] : null;
          final ok = photo != null && photo.ok && (!a.isLivePhoto || (video != null && video.ok));
          if (ok) {
            _sizes[a.id] = photo.size + (video?.size ?? 0);
            if (_asSent(a, photo, video)) {
              _safe.add(a);
              _selected.add(a.id);
            } else {
              look.add((a, photo, video));
            }
          } else {
            _lost.add(a);
            // Photo fine but its Live video never arrived (sent by an older
            // version): say so, "Back up again" sends just the video.
            _lostReason[a.id] = photo != null && photo.ok ? 'no_live' : (photo?.reason ?? 'missing');
          }
        }
        if (!mounted) return;
        setState(() => _done = (i + batch.length).clamp(0, ids.length));
      }
      // 3. Changed since (or not known): is it still the same photo? The
      // time alone does not say — marking a favourite changes it too.
      if (look.isNotEmpty) {
        setState(() {
          _stage = _Stage.comparing;
          _done = 0;
          _total = look.length;
        });
        for (final (a, photo, video) in look) {
          final same = await _sameAsPc(a, photo, video);
          if (!mounted) return;
          switch (same) {
            case true:
              _safe.add(a);
              _selected.add(a.id);
            case false:
              _edited.add(a);
            case null:
              _safe.add(a);
              _unsure.add(a.id);
          }
          setState(() => _done++);
        }
      }
      _edited.sort((a, b) => b.createDateTime.compareTo(a.createDateTime));
      // Newest first, like the photo library.
      _safe.sort((a, b) => b.createDateTime.compareTo(a.createDateTime));
      _lost.sort((a, b) => b.createDateTime.compareTo(a.createDateTime));
      // They are no longer backed up: remove the ✓ on the home grid.
      if (_lost.isNotEmpty) await widget.settings.unmarkSent(widget.desktop.id, _lost.map((a) => a.id));
      if (mounted) setState(() => _stage = _Stage.ready);
    } catch (e) {
      if (mounted) {
        setState(() {
          _stage = _Stage.error;
          _error = e is LrHttpException ? e.message : e.toString().replaceFirst('Exception: ', '');
        });
      }
    } finally {
      client?.close();
    }
  }

  /// Nothing says that [a] was changed after it went to the PC.
  bool _asSent(AssetEntity a, VerifiedAsset photo, VerifiedAsset? video) {
    final m = widget.settings.markOf(widget.desktop.id, a.id);
    if (m != null) {
      final sha = photo.sha256, live = video?.sha256;
      return m.modified == Uploader.modifiedSeconds(a) &&
          sha != null &&
          SentMark.short(sha) == m.sha &&
          (video == null || (live != null && SentMark.short(live) == m.liveSha));
    }
    // Sent by an older version: changed after the PC had it? (A minute for
    // clocks that differ.)
    final got = photo.receivedMs;
    return got != null && a.modifiedDateTime.millisecondsSinceEpoch < got - 60000;
  }

  /// Compares the contents. Null: cannot be told now.
  Future<bool?> _sameAsPc(AssetEntity a, VerifiedAsset photo, VerifiedAsset? video) async {
    final theirs = photo.sha256;
    if (theirs == null || (video != null && video.sha256 == null)) return null;
    Future<String?> own({required bool live}) async {
      // Only in iCloud: not downloaded just to look.
      if (Platform.isIOS && !await a.isLocallyAvailable(isOrigin: true, withSubtype: live)) return null;
      final f = live ? await a.originFileWithSubtype : await a.originFile;
      if (f == null) return null;
      try {
        return await sha256OfFile(f);
      } finally {
        await Uploader.discardTemporaryCopy(f);
      }
    }

    try {
      final sha = await own(live: false);
      if (sha == null) return null;
      if (sha != theirs.toLowerCase()) return false;
      String? liveSha;
      if (video != null) {
        liveSha = await own(live: true);
        if (liveSha == null) return null;
        if (liveSha != video.sha256!.toLowerCase()) return false;
      }
      await widget.settings.setMark(widget.desktop.id, a.id,
          SentMark(Uploader.modifiedSeconds(a), SentMark.short(sha), liveSha == null ? '' : SentMark.short(liveSha)));
      return true;
    } catch (_) {
      return null;
    }
  }

  int get _selectedBytes => _selected.fold(0, (sum, id) => sum + (_sizes[id] ?? 0));

  Future<void> _delete() async {
    final ids = _selected.toList();
    if (ids.isEmpty) return;
    final bytes = _selectedBytes;
    setState(() => _stage = _Stage.deleting);
    try {
      // The system shows its own confirmation dialog for each call. Very large
      // selections go in batches: Android passes the list through a size-
      // limited system channel (thousands at once can crash), and iOS stays
      // responsive. Cancelling one batch stops the rest.
      final batch = Platform.isAndroid ? 300 : 1000;
      final gone = <String>{};
      for (var i = 0; i < ids.length; i += batch) {
        final part = ids.sublist(i, min(i + batch, ids.length));
        final r = await removeFromPhone(part);
        final deleted = r.ids;
        if (r.trashed) _trashed = true;
        gone.addAll(deleted);
        if (deleted.isEmpty) break;
      }
      if (!mounted) return;
      if (gone.isEmpty) {
        setState(() => _stage = _Stage.ready);
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('cleanup.cancelled'))));
        return;
      }
      setState(() {
        _freed = gone.length == ids.length
            ? bytes
            : gone.fold(0, (sum, id) => sum + (_sizes[id] ?? 0));
        _safe.removeWhere((a) => gone.contains(a.id));
        _selected.removeAll(gone);
        _unsure.removeAll(gone);
        _stage = _Stage.done;
      });
    } catch (e) {
      if (mounted) {
        setState(() {
          _stage = _Stage.error;
          _error = e.toString();
        });
      }
    }
  }

  Future<Uint8List?> _thumb(AssetEntity a) =>
      _thumbs.putIfAbsent(a.id, () => a.thumbnailDataWithSize(const ThumbnailSize.square(200), quality: 75));

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(tr('cleanup.title'))),
      body: switch (_stage) {
        _Stage.finding || _Stage.deleting => const Center(child: CircularProgressIndicator()),
        _Stage.checking || _Stage.comparing => _checking(context),
        _Stage.error => _errorView(context),
        _Stage.done => _doneView(context),
        _Stage.ready => _readyView(context),
      },
    );
  }

  Widget _checking(BuildContext context) => Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              SizedBox(
                width: 220,
                child: LinearProgressIndicator(value: _total == 0 ? null : _done / _total, minHeight: 6),
              ),
              const SizedBox(height: 16),
              Text(tr(_stage == _Stage.comparing ? 'cleanup.comparing' : 'cleanup.checking', {'done': _done, 'total': _total, 'pc': widget.desktop.name}),
                  textAlign: TextAlign.center),
            ],
          ),
        ),
      );

  Widget _errorView(BuildContext context) => Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.link_off_rounded, size: 40, color: LrColors.danger),
              const SizedBox(height: 12),
              Text(_error ?? '', textAlign: TextAlign.center),
              const SizedBox(height: 16),
              FilledButton(onPressed: _run, child: Text(tr('common.retry'))),
            ],
          ),
        ),
      );

  Widget _doneView(BuildContext context) => Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.verified_rounded, size: 56, color: LrColors.verified),
              const SizedBox(height: 16),
              Text(formatSize(_freed), style: Theme.of(context).textTheme.headlineMedium),
              const SizedBox(height: 8),
              Text(tr(Platform.isIOS ? 'cleanup.done_ios' : (_trashed ? 'cleanup.done_trash' : 'cleanup.done')),
                  textAlign: TextAlign.center),
              const SizedBox(height: 24),
              FilledButton(
                onPressed: () => widget.onDone != null ? widget.onDone!() : Navigator.of(context).pop(),
                child: Text(tr('transfer.done')),
              ),
            ],
          ),
        ),
      );

  void _rebackup(List<AssetEntity> what, {bool edited = false}) {
    Navigator.of(context).pushReplacement(MaterialPageRoute(
      builder: (_) => TransferPage(
        settings: widget.settings,
        discovery: widget.discovery,
        desktop: widget.desktop,
        assets: List.of(what),
        edited: edited ? {for (final a in what) a.id} : const {},
      ),
    ));
  }

  /// Reverse signal: these were on the PC once, but not any more.
  Widget _icloudNote(ThemeData theme) => Container(
        margin: const EdgeInsets.fromLTRB(16, 0, 16, 8),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: LrColors.safelight.withValues(alpha: 0.10),
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: LrColors.safelight.withValues(alpha: 0.5)),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Icon(Icons.cloud_outlined, color: LrColors.safelight, size: 22),
            const SizedBox(width: 10),
            Expanded(
              child: Text(tr('cleanup.icloud', {'pc': widget.desktop.name}), style: theme.textTheme.bodySmall),
            ),
          ],
        ),
      );

  Widget _lostCard(BuildContext context) => _againCard(
        context,
        _lost,
        title: tr('cleanup.lost_title', {'count': _lost.length, 'pc': widget.desktop.name}),
        body: tr('cleanup.lost_body'),
        button: tr('cleanup.rebackup', {'count': _lost.length}),
        tag: (a) => tr(switch (_lostReason[a.id]) {
          'changed' => 'cleanup.lost_changed',
          'no_live' => 'cleanup.lost_no_live',
          _ => 'cleanup.lost_missing',
        }),
        onTap: () => _rebackup(_lost),
      );

  Widget _editedCard(BuildContext context) => _againCard(
        context,
        _edited,
        title: tr('cleanup.edited_title', {'count': _edited.length}),
        body: tr('cleanup.edited_body', {'pc': widget.desktop.name}),
        button: tr('cleanup.edited_send', {'count': _edited.length}),
        tag: (_) => tr('cleanup.edited_tag'),
        onTap: () => _rebackup(_edited, edited: true),
      );

  Widget _againCard(BuildContext context, List<AssetEntity> list,
      {required String title, required String body, required String button, required String Function(AssetEntity) tag, required VoidCallback onTap}) {
    final theme = Theme.of(context);
    return Container(
      margin: const EdgeInsets.fromLTRB(16, 8, 16, 4),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: LrColors.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: LrColors.safelight),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            const Icon(Icons.warning_amber_rounded, color: LrColors.safelight),
            const SizedBox(width: 10),
            Expanded(
              child: Text(title,
                  style: theme.textTheme.titleSmall),
            ),
          ]),
          const SizedBox(height: 6),
          Text(body, style: theme.textTheme.bodySmall),
          const SizedBox(height: 10),
          SizedBox(
            height: 64,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: list.length,
              separatorBuilder: (_, _) => const SizedBox(width: 6),
              itemBuilder: (context, i) {
                final a = list[i];
                return Stack(children: [
                  ClipRRect(
                    borderRadius: BorderRadius.circular(6),
                    child: SizedBox(
                      width: 64,
                      height: 64,
                      child: FutureBuilder<Uint8List?>(
                        future: _thumb(a),
                        builder: (context, snap) => snap.data == null
                            ? Container(color: LrColors.raised)
                            : Image.memory(snap.data!, fit: BoxFit.cover, gaplessPlayback: true),
                      ),
                    ),
                  ),
                  Positioned(
                    left: 2,
                    bottom: 2,
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                      decoration: BoxDecoration(color: Colors.black87, borderRadius: BorderRadius.circular(4)),
                      child: Text(
                        tag(a),
                        style: const TextStyle(color: Colors.white, fontSize: 9),
                      ),
                    ),
                  ),
                ]);
              },
            ),
          ),
          const SizedBox(height: 12),
          FilledButton.icon(
            onPressed: onTap,
            icon: const Icon(Icons.cloud_upload_rounded, size: 18),
            label: Text(button),
          ),
        ],
      ),
    );
  }

  Widget _readyView(BuildContext context) {
    final theme = Theme.of(context);
    if (_safe.isEmpty) {
      return ListView(
        children: [
          if (_lost.isNotEmpty) _lostCard(context),
          if (_edited.isNotEmpty) _editedCard(context),
          Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.cleaning_services_outlined, size: 48, color: LrColors.muted),
              const SizedBox(height: 12),
              Text(tr('cleanup.none'), textAlign: TextAlign.center),
            ],
          ),
        ),
        ],
      );
    }
    // The cards scroll away with the photos: on a small phone two of them
    // would leave no room.
    final top = Column(
      children: [
        if (_lost.isNotEmpty) _lostCard(context),
        if (_edited.isNotEmpty) _editedCard(context),
        // Summary: what the PC has proven it holds.
        Container(
          margin: const EdgeInsets.fromLTRB(16, 8, 16, 12),
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: LrColors.surface,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: LrColors.verified.withValues(alpha: 0.5)),
          ),
          child: Row(
            children: [
              const Icon(Icons.verified_user_rounded, color: LrColors.verified, size: 32),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(tr('cleanup.ready', {'count': _safe.length - _unsure.length, 'pc': widget.desktop.name}),
                        style: theme.textTheme.titleSmall),
                    const SizedBox(height: 4),
                    Text(tr('cleanup.how'), style: theme.textTheme.bodySmall),
                  ],
                ),
              ),
            ],
          ),
        ),
        // iCloud Photos syncs deletions: removing a photo here also removes it
        // from iCloud and every device on the same Apple ID. The PC copy is
        // what stays — say so before anyone taps Delete.
        if (Platform.isIOS) _icloudNote(theme),
        if (_unsure.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
            child: Text(tr('cleanup.unsure', {'count': _unsure.length}), style: theme.textTheme.bodySmall),
          ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12),
          child: Row(
            children: [
              TextButton(
                onPressed: () => setState(() => _selected
                  ..clear()
                  ..addAll(_safe.map((a) => a.id).where((id) => !_unsure.contains(id)))),
                child: Text(tr('cleanup.select_all')),
              ),
              TextButton(onPressed: () => setState(_selected.clear), child: Text(tr('cleanup.select_none'))),
            ],
          ),
        ),
      ],
    );
    return Column(
      children: [
        Expanded(
          child: CustomScrollView(slivers: [
            SliverToBoxAdapter(child: top),
            SliverPadding(
              padding: const EdgeInsets.all(2),
              sliver: SliverGrid.builder(
            gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: 4,
              mainAxisSpacing: 2,
              crossAxisSpacing: 2,
            ),
            itemCount: _safe.length,
            itemBuilder: (context, i) {
              final a = _safe[i];
              final sel = _selected.contains(a.id);
              return GestureDetector(
                onTap: () => setState(() => sel ? _selected.remove(a.id) : _selected.add(a.id)),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    FutureBuilder<Uint8List?>(
                      future: _thumb(a),
                      builder: (context, snap) => snap.data == null
                          ? Container(color: LrColors.raised)
                          : Image.memory(snap.data!, fit: BoxFit.cover, gaplessPlayback: true),
                    ),
                    if (!sel) Container(color: Colors.black54),
                    if (_unsure.contains(a.id))
                      Positioned(
                        left: 2,
                        right: 2,
                        bottom: 2,
                        child: Text(tr('cleanup.unsure_tag'),
                            textAlign: TextAlign.center, maxLines: 2, style: const TextStyle(color: Colors.white, fontSize: 10, fontWeight: FontWeight.w600)),
                      ),
                    Positioned(
                      right: 4,
                      top: 4,
                      child: Icon(
                        sel ? Icons.check_circle_rounded : Icons.radio_button_unchecked_rounded,
                        color: sel ? LrColors.verified : Colors.white70,
                        size: 22,
                      ),
                    ),
                  ],
                ),
              );
            },
              ),
            ),
          ]),
        ),
        SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
            child: SizedBox(
              width: double.infinity,
              child: FilledButton.icon(
                style: FilledButton.styleFrom(backgroundColor: LrColors.danger, foregroundColor: Colors.white),
                onPressed: _selected.isEmpty ? null : _delete,
                icon: const Icon(Icons.delete_sweep_rounded),
                label: Text(tr('cleanup.delete', {'count': _selected.length, 'size': formatSize(_selectedBytes)})),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

/// 1.2 GB / 340 MB / 12 KB.
String formatSize(int bytes) {
  const units = ['B', 'KB', 'MB', 'GB', 'TB'];
  var v = bytes.toDouble();
  var u = 0;
  while (v >= 1024 && u < units.length - 1) {
    v /= 1024;
    u++;
  }
  return '${v >= 100 || u == 0 ? v.toStringAsFixed(0) : v.toStringAsFixed(1)} ${units[u]}';
}
