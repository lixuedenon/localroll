// apps/mobile/lib/services/scanner.dart
import 'dart:async';
import 'dart:io';

import 'package:cunning_document_scanner/cunning_document_scanner.dart';
import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:localroll_core/localroll_core.dart';

import '../ui/corners_page.dart';

/// Paper → straight pages: the phone's own scanner (VisionKit / Google's);
/// on phones without one (Android without Google services) a photo whose
/// page is found and straightened by Keepnear (beta.240).
abstract final class Scanner {
  /// This phone has no scanner of its own (found out once).
  static bool own = false;

  /// The pages (JPEG files); empty: cancelled. Null: it did not work.
  static Future<List<String>?> pages(BuildContext context, {int most = 100}) async {
    if (!own) {
      try {
        return await CunningDocumentScanner.getPictures(noOfPages: most) ?? const [];
      } catch (e) {
        DiagLog.error('scan', e);
        if (!Platform.isAndroid) return null;
        DiagLog.log('scan', 'no scanner on this phone: our own');
        own = true;
      }
    }
    if (!context.mounted) return const [];
    final nav = Navigator.of(context);
    final p = await photo();
    if (p == null) return const [];
    final page = await nav.push<String>(MaterialPageRoute(fullscreenDialog: true, builder: (_) => CornersPage(path: p)));
    return page == null ? const [] : [page];
  }

  /// One photo with the phone's camera app; null: cancelled.
  static Future<String?> photo() async {
    try {
      return (await ImagePicker().pickImage(source: ImageSource.camera, imageQuality: 92, maxWidth: 3600, maxHeight: 3600, requestFullMetadata: false))?.path;
    } catch (e) {
      DiagLog.error('scan', e);
      return null;
    }
  }
}
