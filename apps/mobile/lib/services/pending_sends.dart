// apps/mobile/lib/services/pending_sends.dart
import 'dart:async';

import 'package:localroll_core/localroll_core.dart' show DiagLog;
import 'package:photo_manager/photo_manager.dart';

import 'discovery.dart';
import 'mobile_settings.dart';
import 'uploader.dart';

/// Photos / videos sent to a PC that was not on (beta.200): kept as a list
/// per PC ([MobileSettings.pendingFor]) and sent by themselves, quietly,
/// once that PC can be reached. [onSent]: told how many went where.
class PendingSends {
  PendingSends(this.settings, this.discovery, {this.onSent});

  final MobileSettings settings;
  final DesktopDiscovery discovery;
  final void Function(String pcName, int count)? onSent;

  final Set<String> _busy = {};

  void start() {
    discovery.addListener(check);
    unawaited(check());
  }

  void stop() => discovery.removeListener(check);

  Future<void> check() async {
    for (final pc in [...settings.desktops]) {
      final ids = settings.pendingFor(pc.id);
      if (ids.isEmpty || _busy.contains(pc.id) || !discovery.isOnline(pc.id)) continue;
      _busy.add(pc.id);
      unawaited(_send(pc, ids).whenComplete(() => _busy.remove(pc.id)));
    }
  }

  Future<void> _send(PairedDesktop pc, List<String> ids) async {
    try {
      final assets = <AssetEntity>[];
      for (final id in ids) {
        final a = await AssetEntity.fromId(id);
        if (a != null) assets.add(a);
      }
      if (assets.isEmpty) {
        await settings.clearPending(pc.id);
        return;
      }
      final client = await connectToDesktop(settings, pc, discovered: discovery.found);
      try {
        final up = Uploader(client: client, settings: settings, desktop: pc, assets: assets);
        await up.run();
        final gone = [
          for (final i in up.items)
            if (i.state == UploadState.done || i.state == UploadState.skipped) i.asset.id,
        ];
        // Gone from the phone meanwhile: off the list too.
        final missing = ids.where((id) => !assets.any((a) => a.id == id));
        await settings.clearPending(pc.id, [...gone, ...missing]);
        DiagLog.log('send', 'waiting items to ${pc.name}: ${up.doneCount} sent, ${up.failedCount} failed');
        if (up.doneCount > 0) onSent?.call(pc.name, up.doneCount);
      } finally {
        client.close();
      }
    } catch (e) {
      DiagLog.log('send', 'waiting items to ${pc.name} not sent yet: $e');
    }
  }
}
