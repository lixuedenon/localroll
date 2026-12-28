// apps/desktop/lib/ui/slow_note.dart
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../app_services.dart';
import '../l10n/l10n.dart';
import '../services/peers.dart';
import '../services/receive_hub.dart';
import '../services/way_check.dart';
import 'light_look.dart';

/// "Now: IMG_2031.MOV · 82%" of a transfer coming in.
String? nowComing(InJob i) {
  final going = [for (final t in i.coming) if (t.going) t]..sort((a, b) => b.updated.compareTo(a.updated));
  if (going.isEmpty) return null;
  final t = going.first;
  return tr('in.now', {'name': t.fileName, 'pct': ((t.fraction ?? 0) * 100).floor()});
}

/// Under a slow transfer: which PC it is, by name, and what helps
/// (beta.234; found by itself, see WayCheck).
class SlowNote extends StatelessWidget {
  const SlowNote({super.key, required this.services, required this.job, this.dark = false});

  final AppServices services;
  final SendJob job;
  final bool dark;

  @override
  Widget build(BuildContext context) {
    final j = job, at = j.slowWhere;
    final amber = dark ? const Color(0xFFFFC65C) : LightLook.amberText;
    final me = services.settings.deviceName, other = j.peer.name;
    final here = j.slowHere ?? 0, there = j.slowThere ?? 0;
    final slowOne = at == SlowAt.there ? other : me;
    final text = switch (at) {
      SlowAt.here => tr('slow.one', {'name': me, 'ms': here, 'other': other, 'oms': there}),
      SlowAt.there => tr('slow.one', {'name': other, 'ms': there, 'other': me, 'oms': here}),
      SlowAt.both => tr('slow.both', {'ms': here, 'oms': there}),
      SlowAt.disk => tr('slow.disk', {'name': other}),
      null => tr('slow.looking'),
    };
    final tip = (at == SlowAt.here || at == SlowAt.there) && j.slowWifi ? tr('slow.tip', {'name': slowOne}) : null;
    Widget button(String label, VoidCallback? onTap) => Padding(
          padding: const EdgeInsets.only(right: 14, top: 4),
          child: InkWell(
            onTap: onTap,
            child: Text(label, style: TextStyle(fontSize: 12, fontWeight: FontWeight.w700, color: dark ? const Color(0xFF7DB8FF) : LightLook.blue)),
          ),
        );
    return Padding(
      padding: const EdgeInsets.only(top: 4),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(text, style: TextStyle(fontSize: 12, color: amber)),
        if (tip != null) Text(tip, style: TextStyle(fontSize: 11.5, color: dark ? const Color(0xFF8EA4BA) : LightLook.muted)),
        if (at != null)
          Wrap(children: [
            // (Only this PC's own settings can be opened from here.)
            if (at == SlowAt.here && j.slowWifi)
              button(tr('slow.wifi'), () => unawaited(Process.run('explorer.exe', ['ms-settings:network-wifi']))),
            button(tr(j.looking ? 'slow.looking' : 'slow.again'), j.looking ? null : () => services.sender.lookAgainWhy(j)),
          ]),
      ]),
    );
  }
}
