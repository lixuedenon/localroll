// apps/mobile/lib/services/shared_in.dart
import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:localroll_core/localroll_core.dart' show DiagLog;
import 'package:photo_manager/photo_manager.dart';

/// What another app handed over with the phone's "Share" (beta.239,
/// Android): photos of the phone's library stay what they are; anything
/// else is copied into the app's own temporary folder first.
class SharedIn {
  const SharedIn({this.assets = const [], this.files = const [], this.text});

  final List<AssetEntity> assets;
  final List<File> files;
  final String? text;

  bool get empty => assets.isEmpty && files.isEmpty && text == null;

  static const MethodChannel _ch = MethodChannel('localroll/shared');

  /// Something was shared while Keepnear was open.
  static void listen(void Function() onShared) {
    if (!Platform.isAndroid) return;
    _ch.setMethodCallHandler((c) async {
      if (c.method == 'shared') onShared();
    });
  }

  /// What waits, or null. [onCopying]: files are being copied (big ones
  /// take a moment). Taken once.
  static Future<SharedIn?> take({void Function()? onCopying}) async {
    if (!Platform.isAndroid) return null;
    try {
      final m = await _ch.invokeMethod<Map<Object?, Object?>>('take');
      if (m == null) return null;
      final text = m['text'] as String?;
      // One entry per item: its number in the photo library, or empty.
      final ids = [for (final x in (m['ids'] as List<Object?>? ?? const [])) x as String? ?? ''];
      DiagLog.log('shared', 'from another app: ${ids.length} items (${ids.where((x) => x.isNotEmpty).length} of the library)'
          '${text == null ? '' : ', text of ${text.length}'}');
      if (ids.isEmpty) return text == null || text.trim().isEmpty ? null : SharedIn(text: text);
      if (ids.every((x) => x.isNotEmpty)) {
        final assets = <AssetEntity>[];
        try {
          for (final id in ids) {
            final a = await AssetEntity.fromId(id);
            if (a != null) assets.add(a);
          }
        } catch (_) {} // no access to the library: copied like files
        if (assets.length == ids.length) return SharedIn(assets: assets);
      }
      onCopying?.call();
      final paths = await _ch.invokeMethod<List<Object?>>('copy') ?? const [];
      return SharedIn(files: [for (final p in paths) if (p is String) File(p)]);
    } catch (e) {
      DiagLog.log('shared', 'not taken: $e');
      return const SharedIn();
    }
  }

  /// The copies are not needed any more.
  Future<void> drop() async {
    for (final f in files) {
      try {
        await f.delete();
      } catch (_) {}
    }
  }
}
