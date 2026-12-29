// apps/mobile/lib/services/read_text.dart
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:localroll_core/localroll_core.dart';

import '../ui/tools_page.dart' show phoneJpeg;
import 'desktop_client.dart';
import 'discovery.dart';
import 'mobile_settings.dart';

/// Why no text could be read (a key of the texts).
class ReadTextFailed implements Exception {
  const ReadTextFailed(this.key, [this.pc]);

  final String key;
  final String? pc;
}

/// The words in a photo (beta.240): iPhones read them themselves (Vision);
/// for Android a paired PC does (Windows' own reader) — never a server.
abstract final class ReadText {
  static Future<String> from(String path, MobileSettings settings, DesktopDiscovery discovery) async {
    if (Platform.isIOS) {
      final t = await const MethodChannel('localroll/files').invokeMethod<String>('ocr', {'path': path});
      return (t ?? '').trim();
    }
    // The backup PC first, then any other that is on.
    final cur = settings.current;
    final pcs = [
      ?cur,
      for (final d in settings.desktops)
        if (d.id != cur?.id) d,
    ]..sort((a, b) => (discovery.isOnline(b.id) ? 1 : 0) - (discovery.isOnline(a.id) ? 1 : 0));
    if (pcs.isEmpty) throw const ReadTextFailed('stext.no_pc');
    final jpeg = await phoneJpeg(path, maxSide: 3000, quality: 90);
    if (jpeg == null) throw const ReadTextFailed('stext.failed');
    ReadTextFailed why = ReadTextFailed('stext.pc_off', pcs.first.name);
    for (final pc in pcs) {
      DesktopClient? c;
      try {
        c = await connectToDesktop(settings, pc, discovered: discovery.found);
        return (await c.readText(jpeg)).trim();
      } on LrHttpException catch (e) {
        DiagLog.log('scan', 'text read by ${pc.name}: ${e.status}');
        why = ReadTextFailed(e.status == 404 ? 'stext.pc_old' : 'stext.pc_cannot', pc.name);
      } catch (e) {
        DiagLog.log('scan', 'text read by ${pc.name}: $e');
      } finally {
        c?.close();
      }
    }
    throw why;
  }
}
