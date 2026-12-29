// apps/mobile/lib/ui/scan_kinds.dart
import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../services/discovery.dart';
import '../services/mobile_settings.dart';
import 'document_scan_page.dart';
import 'scan_card_page.dart';
import 'scan_text_page.dart';
import 'snap_page.dart';
import 'theme.dart';

/// What the camera is used for (beta.240).
enum ScanKind {
  paper(Icons.description_outlined),
  text(Icons.text_fields_rounded),
  card(Icons.badge_outlined),
  snap(Icons.photo_camera_outlined);

  const ScanKind(this.icon);
  final IconData icon;
}

/// "Scan": what?, then that page.
Future<void> openScan(BuildContext context, MobileSettings settings, DesktopDiscovery discovery) async {
  final nav = Navigator.of(context);
  final k = await showModalBottomSheet<ScanKind>(
    context: context,
    showDragHandle: true,
    isScrollControlled: true,
    builder: (c) => SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(8, 0, 8, 12),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Padding(padding: const EdgeInsets.fromLTRB(16, 0, 16, 6), child: Text(tr('scank.title'), style: Theme.of(c).textTheme.titleLarge)),
          for (final k in ScanKind.values)
            ListTile(
              leading: Icon(k.icon, color: LrColors.safelight, size: 28),
              title: Text(tr('scank.${k.name}'), style: const TextStyle(fontWeight: FontWeight.w600)),
              subtitle: Text(tr('scank.${k.name}_sub')),
              onTap: () => Navigator.pop(c, k),
            ),
        ]),
      ),
    ),
  );
  if (k == null) return;
  await nav.push(MaterialPageRoute(
    builder: (_) => switch (k) {
      ScanKind.paper => DocumentScanPage(settings: settings, discovery: discovery),
      ScanKind.text => ScanTextPage(settings: settings, discovery: discovery),
      ScanKind.card => ScanCardPage(settings: settings, discovery: discovery),
      ScanKind.snap => SnapPage(settings: settings, discovery: discovery),
    },
  ));
}
