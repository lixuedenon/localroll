// apps/mobile/lib/services/pending_sends.dart
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:localroll_core/localroll_core.dart' show DiagLog;
import 'package:photo_manager/photo_manager.dart';

import 'background_transfer.dart';
import 'discovery.dart';
import 'mobile_settings.dart';
import 'outside.dart';
import 'send_turns.dart';
import 'uploader.dart';

/// These could go to [pc] now, but over mobile data: asked on Home
/// (beta.251). [bytes] null: not known.
class PendingAsk {
  const PendingAsk(this.pc, this.count, this.bytes);

  final PairedDesktop pc;
  final int count;
  final int? bytes;
}

/// Photos / videos sent to a PC that was not on (beta.200): kept as a list
/// per PC ([MobileSettings.pendingFor]) and sent by themselves, quietly,
/// once that PC can be reached. Over mobile data only as chosen in Settings
/// ("ask me first": [asks]). Failed: again after [pause], not at every
/// change of the device list. [onSent]: told how many went where.
class PendingSends extends ChangeNotifier {
  PendingSends(this.settings, this.discovery, {this.onSent, Future<bool> Function()? onCellular, Future<AssetEntity?> Function(String id)? assetOf})
      : _onCellular = onCellular ?? Outside.onCellular,
        _assetOf = assetOf ?? AssetEntity.fromId;

  final MobileSettings settings;
  final DesktopDiscovery discovery;
  final void Function(String pcName, int count)? onSent;
  final Future<bool> Function() _onCellular;
  final Future<AssetEntity?> Function(String id) _assetOf;

  static const Duration pause = Duration(minutes: 5);

  /// To be asked now, per PC.
  final Map<String, PendingAsk> asks = {};

  final Set<String> _busy = {};
  final Map<String, DateTime> _notBefore = {};

  /// Said on this stretch of mobile data: "send" / "wait for Wi-Fi".
  final Set<String> _yes = {}, _no = {};
  Timer? _again;
  bool _over = false;

  void start() {
    discovery.addListener(check);
    unawaited(check());
  }

  void stop() {
    _over = true;
    _again?.cancel();
    discovery.removeListener(check);
  }

  /// "Send over mobile data".
  void sendNow(String pcId) {
    _yes.add(pcId);
    _no.remove(pcId);
    _notBefore.remove(pcId);
    _ask(pcId, null);
    unawaited(check());
  }

  /// "Wait for Wi-Fi".
  void later(String pcId) {
    _no.add(pcId);
    _ask(pcId, null);
  }

  void _ask(String pcId, PendingAsk? a) {
    if (_over) return;
    if (a == null) {
      if (asks.remove(pcId) != null) notifyListeners();
    } else {
      final had = asks[pcId];
      asks[pcId] = a;
      if (had?.count != a.count) notifyListeners();
    }
  }

  Future<void> check() async {
    final cell = await _onCellular();
    if (_over) return;
    if (!cell) {
      _yes.clear();
      _no.clear();
    }
    for (final pc in [...settings.desktops]) {
      final ids = settings.pendingFor(pc.id);
      if (ids.isEmpty || !discovery.isOnline(pc.id)) {
        _ask(pc.id, null);
        continue;
      }
      final wait = _notBefore[pc.id];
      if (_busy.contains(pc.id) || (wait != null && DateTime.now().isBefore(wait))) continue;
      final far = cell && !Outside.instance.home(pc.id);
      // Asked already, or told to wait: nothing to look up again.
      if (far && settings.cellPolicy == CellPolicy.ask && !_yes.contains(pc.id) && (_no.contains(pc.id) || asks[pc.id]?.count == ids.length)) continue;
      _busy.add(pc.id);
      unawaited(_send(pc, ids, cell: far).whenComplete(() => _busy.remove(pc.id)));
    }
  }

  void _pause(String pcId) {
    _notBefore[pcId] = DateTime.now().add(pause);
    _again?.cancel();
    if (!_over) _again = Timer(pause + const Duration(seconds: 1), () => unawaited(check()));
  }

  Future<void> _send(PairedDesktop pc, List<String> ids, {required bool cell}) async {
    try {
      final all = <AssetEntity>[];
      for (final id in ids) {
        final a = await _assetOf(id);
        if (a != null) all.add(a);
      }
      // Gone from the phone meanwhile: off the list too.
      final missing = [for (final id in ids) if (!all.any((a) => a.id == id)) id];
      if (missing.isNotEmpty) await settings.clearPending(pc.id, missing);
      if (all.isEmpty) return;

      final yes = _yes.contains(pc.id);
      final assets = !cell || yes || settings.cellPolicy == CellPolicy.all
          ? all
          : settings.cellPolicy == CellPolicy.photos
              ? [for (final a in all) if (a.type == AssetType.image) a]
              : <AssetEntity>[];
      final held = [for (final a in all) if (!assets.contains(a)) a];
      if (held.isEmpty || _no.contains(pc.id)) {
        _ask(pc.id, null);
      } else {
        final sizes = await BackgroundTransfer.originalSizes([for (final a in held) a.id]);
        _ask(pc.id, PendingAsk(pc, held.length, sizes.length < held.length ? null : sizes.values.fold<int>(0, (n, v) => n + v)));
      }
      if (assets.isEmpty) return;

      final client = await connectToDesktop(settings, pc, discovered: discovery.found);
      final up = Uploader(
        client: client,
        settings: settings,
        desktop: pc,
        assets: assets,
        byItself: true,
        reconnect: () => findAgain(settings, discovery,
            pc: pc, dataOk: yes, onlyPhotos: assets.every((a) => a.type == AssetType.image)),
      );
      try {
        await SendTurns.instance.oneByOne(up.run);
      } finally {
        up.client.close();
      }
      await settings.clearPending(pc.id, [
        for (final i in up.items)
          if (i.state == UploadState.done || i.state == UploadState.skipped) i.asset.id,
      ]);
      DiagLog.log('send', 'waiting items to ${pc.name}: ${up.doneCount} sent, ${up.failedCount} failed');
      if (up.doneCount > 0) onSent?.call(pc.name, up.doneCount);
      if (up.processedCount < up.items.length || up.failedCount > 0) _pause(pc.id);
    } catch (e) {
      DiagLog.log('send', 'waiting items to ${pc.name} not sent yet: $e');
      _pause(pc.id);
    }
  }
}
