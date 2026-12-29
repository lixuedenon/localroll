// apps/desktop/lib/ui/phone_snap_ui.dart
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../app_services.dart';
import '../l10n/l10n.dart';
import '../server/transfer_server.dart' show SnapWait;
import 'light_dialog.dart';
import 'light_look.dart';
import 'lr_dialog.dart';

/// "Take it with the phone" inside Keepnear (the PDF editor): which phone,
/// waiting for it, the photo. Null: called off.
Future<Uint8List?> takeWithPhone(BuildContext context, AppServices s, {String use = 'pdf'}) =>
    showLrDialog<Uint8List>(context: context, builder: (_) => _Take(s: s, use: use));

class _Take extends StatefulWidget {
  const _Take({required this.s, required this.use});

  final AppServices s;
  final String use;

  @override
  State<_Take> createState() => _TakeState();
}

class _TakeState extends State<_Take> {
  SnapWait? _wait;
  String? _name, _why;
  bool _open = false;

  @override
  void initState() {
    super.initState();
    // Only one there: asked at once.
    final p = widget.s.phoneSnap.phones;
    if (p.length == 1) unawaited(_ask(p.first.$1, p.first.$2));
  }

  @override
  void dispose() {
    final w = _wait;
    if (w != null) widget.s.server.dropSnap(w);
    super.dispose();
  }

  Future<void> _ask(String id, String name) async {
    setState(() {
      _name = name;
      _why = null;
      _open = false;
    });
    final (photo, why) = await widget.s.phoneSnap.ask(
      id,
      use: widget.use,
      onWait: (w) => _wait = w,
      onOpen: () {
        if (mounted) setState(() => _open = true);
      },
    );
    _wait = null;
    if (!mounted) return;
    if (photo != null) return Navigator.of(context).pop(photo);
    setState(() {
      _name = null;
      _why = tr(why ?? 'snap.not_taken', {'name': name});
    });
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: widget.s.server,
        builder: (context, _) {
          final phones = widget.s.phoneSnap.phones;
          final name = _name;
          return LightDialog(
            icon: Icons.photo_camera_outlined,
            title: tr('snap.title'),
            subtitle: name == null && phones.isNotEmpty ? tr('snap.which') : null,
            actions: [TextButton(onPressed: () => Navigator.of(context).pop(), child: Text(tr('common.cancel')))],
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              if (_why != null && name == null)
                Padding(padding: const EdgeInsets.only(bottom: 10), child: Text(_why!, style: const TextStyle(color: Color(0xFFD14343)))),
              if (name != null)
                Row(children: [
                  const SizedBox(width: 22, height: 22, child: CircularProgressIndicator(strokeWidth: 2.5)),
                  const SizedBox(width: 14),
                  Expanded(child: Text(tr(_open ? 'snap.taking' : 'snap.asked', {'name': name}))),
                ])
              else if (phones.isEmpty)
                Text(tr('snap.none'), style: const TextStyle(color: LightLook.muted, height: 1.5))
              else
                for (final (id, n) in phones)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 8),
                    child: OutlinedButton.icon(
                      onPressed: () => unawaited(_ask(id, n)),
                      icon: const Icon(Icons.smartphone_rounded, size: 18),
                      label: Align(alignment: AlignmentDirectional.centerStart, child: Text(n)),
                    ),
                  ),
            ]),
          );
        },
      );
}
