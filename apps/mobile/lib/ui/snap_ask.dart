// apps/mobile/lib/ui/snap_ask.dart
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:localroll_core/localroll_core.dart';

import '../l10n/l10n.dart';
import '../services/desktop_client.dart';
import '../services/discovery.dart';
import '../services/mobile_settings.dart';
import '../services/scanner.dart';
import 'theme.dart';
import 'tools_page.dart' show phoneJpeg;

/// A PC asks for a photo (beta.240, "take it with the phone"): nothing
/// happens before the person here says so, every time. One at a time.
class SnapAsk {
  SnapAsk(this.settings, this.discovery);

  final MobileSettings settings;
  final DesktopDiscovery discovery;

  String? _now;
  NavigatorState? _open;

  /// The PC gave up (or got it from another phone).
  void over(String id) {
    if (_now != id) return;
    _now = null;
    final n = _open;
    _open = null;
    n?.pop();
  }

  Future<void> _tell(PairedDesktop pc, String id, {List<int>? jpeg, bool open = false}) async {
    // The photo must get there: a moment without Wi-Fi is waited out.
    for (var i = 0; ; i++) {
      DesktopClient? c;
      try {
        c = await connectToDesktop(settings, pc, discovered: discovery.found);
        await c.snapped(id, jpeg: jpeg, open: open);
        return;
      } on LrHttpException {
        rethrow;
      } catch (_) {
        if (jpeg == null || i >= 3) rethrow;
        await Future<void>.delayed(const Duration(seconds: 2));
      } finally {
        c?.close();
      }
    }
  }

  Future<void> ask(BuildContext context, PairedDesktop pc, String id, String use, String? app) async {
    if (_now != null) {
      unawaited(_tell(pc, id).then((_) {}, onError: (Object _) {})); // busy with another one
      return;
    }
    _now = id;
    final m = ScaffoldMessenger.maybeOf(context);
    unawaited(HapticFeedback.heavyImpact());
    final how = await showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (c) {
        _open = Navigator.of(c);
        return AlertDialog(
          icon: const Icon(Icons.photo_camera_rounded, size: 36, color: LrColors.safelight),
          title: Text(tr('snapask.title', {'pc': pc.name})),
          content: Text(use == 'pdf' ? tr('snapask.pdf') : app == null || app.isEmpty ? tr('snapask.app') : tr('snapask.into', {'prog': app})),
          actionsOverflowButtonSpacing: 6,
          actions: [
            Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              FilledButton.icon(onPressed: () => Navigator.pop(c, 'photo'), icon: const Icon(Icons.photo_camera_outlined), label: Text(tr('snapask.photo'))),
              const SizedBox(height: 8),
              OutlinedButton.icon(onPressed: () => Navigator.pop(c, 'scan'), icon: const Icon(Icons.document_scanner_outlined), label: Text(tr('send.kind_scan'))),
              const SizedBox(height: 4),
              TextButton(onPressed: () => Navigator.pop(c, 'no'), child: Text(tr('snapask.no'))),
            ]),
          ],
        );
      },
    );
    _open = null;
    if (_now != id) return; // the PC gave up
    try {
      String? path;
      if (how == 'photo' || how == 'scan') {
        unawaited(_tell(pc, id, open: true).then((_) {}, onError: (Object _) {}));
        if (how == 'photo') {
          path = await Scanner.photo();
        } else if (context.mounted) {
          path = (await Scanner.pages(context, most: 1))?.firstOrNull;
        }
      }
      final jpeg = path == null ? null : await phoneJpeg(path, maxSide: 3000, quality: 90);
      DiagLog.log('snap', '${pc.name} asked for a photo: ${jpeg == null ? 'none' : '${jpeg.length} bytes'}');
      if (jpeg != null) m?.showSnackBar(SnackBar(content: Text(tr('snapask.sending', {'pc': pc.name})), duration: const Duration(seconds: 30)));
      await _tell(pc, id, jpeg: jpeg);
      m?.removeCurrentSnackBar();
      if (jpeg != null) m?.showSnackBar(SnackBar(content: Text(tr('snapask.sent', {'pc': pc.name}))));
    } catch (e) {
      DiagLog.log('snap', 'answer to ${pc.name}: $e');
      m?.removeCurrentSnackBar();
      m?.showSnackBar(SnackBar(content: Text(tr(e is LrHttpException ? 'snapask.over' : 'cb.failed', {'pc': pc.name}))));
    } finally {
      if (_now == id) _now = null;
    }
  }
}
