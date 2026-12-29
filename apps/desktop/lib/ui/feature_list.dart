// apps/desktop/lib/ui/feature_list.dart
import 'dart:async';

import 'package:flutter/material.dart';

import '../app_services.dart';
import '../l10n/l10n.dart';
import 'add_device_dialog.dart';
import 'app_nav.dart';
import 'find_pcs.dart';
import 'guest_page.dart';
import 'light_look.dart';
import 'lr_dialog.dart';
import 'trash_page.dart';

/// One thing Keepnear does, and what opens it.
typedef _Feature = ({IconData icon, String key, void Function(BuildContext context, AppServices s) open});

void Function(BuildContext, AppServices) _tab(int i) => (_, _) => AppNav.instance.selectTab(i);

/// By what a person wants to do (beta.235; until then by the names of
/// Keepnear's parts).
final List<(String, List<_Feature>)> _groups = [
  ('send', [
    (icon: Icons.swap_horiz_rounded, key: 'transfer', open: _tab(AppNav.devices)),
    (icon: Icons.public_rounded, key: 'away', open: _tab(AppNav.away)),
    (icon: Icons.group_rounded, key: 'guest', open: (c, s) => unawaited(showGuestTransfer(c, s))),
  ]),
  ('keep', [
    (icon: Icons.backup_rounded, key: 'backup', open: _tab(AppNav.devices)),
    (
      icon: Icons.restore_from_trash_rounded,
      key: 'undelete',
      open: (c, s) => unawaited(Navigator.of(c).push(MaterialPageRoute<void>(builder: (_) => TrashPage(services: s)))),
    ),
    (icon: Icons.manage_search_rounded, key: 'search', open: _tab(AppNav.library)),
  ]),
  ('make', [
    (icon: Icons.play_circle_rounded, key: 'player', open: _tab(AppNav.player)),
    (icon: Icons.videocam_rounded, key: 'screen', open: _tab(AppNav.screen)),
    (icon: Icons.picture_as_pdf_rounded, key: 'pdf', open: _tab(AppNav.convert)),
  ]),
];

/// "What I can do": each one opens that part of Keepnear.
class FeatureList extends StatelessWidget {
  const FeatureList({super.key, required this.services, required this.width, this.onOpen});

  final AppServices services;
  final double width;

  /// Called before going there (a dialog closes itself).
  final VoidCallback? onOpen;

  @override
  Widget build(BuildContext context) {
    final cols = (width / 230).floor().clamp(1, 3);
    final w = ((width - (cols - 1) * 10) / cols).floorToDouble();
    return Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
      for (final (name, list) in _groups) ...[
        Padding(
          padding: EdgeInsets.only(top: name == 'send' ? 0 : 14, bottom: 6),
          child: Text(tr('features.g_$name'), style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w700, color: LightLook.blue)),
        ),
        Wrap(spacing: 10, runSpacing: 10, children: [for (final f in list) SizedBox(width: w, child: _one(f))]),
      ],
    ]);
  }

  Widget _one(_Feature f) => Material(
        color: const Color(0xFFF7FAFF),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12), side: const BorderSide(color: Color(0xFFE3E8F2))),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () {
            onOpen?.call();
            final c = AppNav.instance.navigatorKey.currentContext;
            if (c != null) f.open(c, services);
          },
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Icon(f.icon, size: 22, color: LightLook.blue),
              const SizedBox(width: 10),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(tr('features.${f.key}'), style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w700, color: LightLook.text)),
                  const SizedBox(height: 2),
                  Text(tr('features.${f.key}_tip'), style: const TextStyle(fontSize: 12.5, height: 1.4, color: LightLook.muted)),
                ]),
              ),
            ]),
          ),
        ),
      );
}

/// On Home until the person says they know it.
class FeatureCard extends StatelessWidget {
  const FeatureCard({super.key, required this.services});

  final AppServices services;

  @override
  Widget build(BuildContext context) {
    final st = services.settings;
    return Container(
      padding: const EdgeInsets.fromLTRB(18, 12, 18, 18),
      decoration: LightLook.card(),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Expanded(
            child: Text(tr('features.title'), style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700, color: LightLook.text)),
          ),
          TextButton(
            onPressed: () => st.update((x) => x.showFeatures = false),
            child: Text(tr('features.got_it')),
          ),
        ]),
        const SizedBox(height: 6),
        // Nothing connected yet: that comes first.
        if (st.trusted.isEmpty && st.peers.isEmpty) ...[_first(context), const SizedBox(height: 16)],
        LayoutBuilder(builder: (context, c) => FeatureList(services: services, width: c.maxWidth)),
      ]),
    );
  }

  Widget _first(BuildContext context) => Container(
        width: double.infinity,
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        decoration: BoxDecoration(color: const Color(0xFFE6F1FB), borderRadius: BorderRadius.circular(12)),
        child: Wrap(spacing: 14, runSpacing: 10, crossAxisAlignment: WrapCrossAlignment.center, alignment: WrapAlignment.spaceBetween, children: [
          Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
            Text(tr('features.first'), style: const TextStyle(fontSize: 14.5, fontWeight: FontWeight.w700, color: Color(0xFF0C447C))),
            const SizedBox(height: 2),
            Text(tr('features.first_tip'), style: const TextStyle(fontSize: 12.5, color: Color(0xFF185FA5))),
          ]),
          Wrap(spacing: 10, runSpacing: 8, children: [
            FilledButton.icon(
              onPressed: () => unawaited(showAddDevice(context, services)),
              icon: const Icon(Icons.smartphone_rounded, size: 18),
              label: Text(tr('features.first_phone')),
            ),
            OutlinedButton.icon(
              onPressed: () => unawaited(showFindPcs(context, services)),
              icon: const Icon(Icons.computer_rounded, size: 18),
              label: Text(tr('features.first_pc')),
            ),
          ]),
        ]),
      );
}

/// Settings › "What I can do" (any time).
Future<void> showFeatures(BuildContext context, AppServices s) => showLrDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(tr('features.title')),
        content: SizedBox(
          width: 744,
          child: SingleChildScrollView(child: FeatureList(services: s, width: 744, onOpen: () => Navigator.pop(ctx))),
        ),
        actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: Text(tr('common.close')))],
      ),
    );
