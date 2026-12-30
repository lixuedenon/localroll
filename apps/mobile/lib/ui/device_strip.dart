// apps/mobile/lib/ui/device_strip.dart
import 'dart:async';

import 'package:flutter/material.dart';

import '../l10n/l10n.dart';
import '../services/clipboard_sync.dart';
import '../services/outside.dart';
import '../services/discovery.dart';
import '../services/mobile_settings.dart';
import 'breathing.dart';
import 'device_badge.dart';
import 'theme.dart';

/// One device as Home shows it: a paired PC, or a phone nearby.
class StripDevice {
  const StripDevice({required this.id, required this.name, required this.online, this.pc, this.phone, this.isPc = true});

  final String id;
  final String name;
  final bool online;
  final PairedDesktop? pc;
  final NearbyPhone? phone;
  final bool isPc;

  /// Not seen here, but its address from outside is known (beta.208): it
  /// can be tried (sending, browsing) — the reason is said if it fails.
  bool get outside => !online && (pc?.outsideKnown ?? false);

  /// Something can be done with it now (or at least tried).
  bool get usable => online || outside;
}

/// Everything Home lists: our PCs (the backup PC first), then phones nearby.
List<StripDevice> stripDevices(MobileSettings settings, DesktopDiscovery discovery) {
  final cur = settings.current;
  final pcs = [
    ?cur,
    for (final d in settings.desktops)
      if (d.id != cur?.id) d,
  ];
  return [
    for (final d in pcs) StripDevice(id: d.id, name: d.name, online: discovery.isOnline(d.id), pc: d),
    for (final p in discovery.phones) StripDevice(id: p.id, name: p.name, online: true, phone: p, isPc: false),
  ];
}

/// Home's device row: one small chip each (online ones glow), "+" to add.
class DeviceStrip extends StatelessWidget {
  const DeviceStrip({
    super.key,
    required this.settings,
    required this.discovery,
    required this.onTap,
    required this.onAdd,
    this.big = false,
    this.light = false,
  });

  /// On the light home page: frosted white chips.
  final bool light;

  final MobileSettings settings;
  final DesktopDiscovery discovery;
  final void Function(StripDevice d) onTap;
  final VoidCallback onAdd;

  /// Simple mode: larger chips.
  final bool big;

  @override
  Widget build(BuildContext context) {
    final list = stripDevices(settings, discovery);
    final cur = settings.current?.id;
    final h = big ? 64.0 : 52.0;
    return SizedBox(
      height: h,
      child: ListView(
        scrollDirection: Axis.horizontal,
        clipBehavior: Clip.none,
        children: [
          // Add a device: orange and labelled while there is none (and in
          // simple mode); else a small + after them (beta.242).
          if (big || list.isEmpty)
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: Center(
              child: Material(
                color: Colors.transparent,
                child: Ink(
                  height: h - 4,
                  decoration: ShapeDecoration(
                    shape: const StadiumBorder(),
                    gradient: const LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [Color(0xFFFFC94A), Color(0xFFF7A91A)]),
                    shadows: [
                      BoxShadow(color: const Color(0xFFFFC94A).withValues(alpha: 0.45), spreadRadius: 3),
                      const BoxShadow(color: Color(0x40000000), blurRadius: 10, offset: Offset(0, 4)),
                    ],
                  ),
                  child: InkWell(
                    customBorder: const StadiumBorder(),
                    onTap: onAdd,
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(10, 0, 16, 0),
                      child: Row(mainAxisSize: MainAxisSize.min, children: [
                        Icon(Icons.add_circle_rounded, size: big ? 30 : 26, color: const Color(0xFF2A1A00)),
                        const SizedBox(width: 6),
                        Text(tr('home.add_device'),
                            style: TextStyle(fontWeight: FontWeight.w800, fontSize: big ? 16 : 14, color: const Color(0xFF2A1A00))),
                      ]),
                    ),
                  ),
                ),
              ),
            ),
          ),
          for (final d in list)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: Material(
                color: light ? Colors.white.withValues(alpha: 0.22) : LrColors.surface,
                shape: StadiumBorder(
                  side: light
                      ? BorderSide(color: Colors.white.withValues(alpha: 0.55), width: 1.2)
                      : BorderSide(color: d.online ? onlineGlow : LrColors.line, width: d.online ? 1.5 : 1),
                ),
                child: InkWell(
                  customBorder: const StadiumBorder(),
                  onTap: () => onTap(d),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(6, 6, 14, 6),
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      _avatar(d, h - 14),
                      const SizedBox(width: 8),
                      Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text(d.name, style: TextStyle(fontWeight: FontWeight.w700, fontSize: big ? 16 : 14, color: light ? Colors.white : null)),
                        Text(
                          (d.id == cur
                                  ? '● ${tr('home.backup_pc')}'
                                  : d.online
                                      ? '● ${tr(d.isPc ? 'home.kind_pc' : 'home.kind_phone')}'
                                      : tr(d.outside ? 'out.can_reach' : 'home.pc_offline')) +
                              // Reached through the internet (beta.206).
                              (d.online && Outside.instance.away(d.id) ? ' · ${tr('out.away')}' : ''),
                          style: TextStyle(
                              fontSize: big ? 13 : 11,
                              color: light ? (d.online ? const Color(0xFF8CF5B5) : Colors.white70) : (d.online ? onlineGlow : LrColors.muted)),
                        ),
                      ]),
                    ]),
                  ),
                ),
              ),
            ),
          if (!big && list.isNotEmpty)
            Center(
              child: Tooltip(
                message: tr('home.add_device'),
                child: Material(
                  color: light ? Colors.white.withValues(alpha: 0.22) : LrColors.surface,
                  shape: CircleBorder(side: BorderSide(color: light ? Colors.white.withValues(alpha: 0.55) : LrColors.line, width: 1.2)),
                  child: InkWell(
                    customBorder: const CircleBorder(),
                    onTap: onAdd,
                    child: SizedBox(width: h - 6, height: h - 6, child: Icon(Icons.add_rounded, color: light ? Colors.white : LrColors.safelight, size: 26)),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  static Widget _avatar(StripDevice d, double size) {
    final pc = d.pc;
    if (pc != null) {
      return DeviceBadge(
        icon: pc.icon,
        color: pc.color,
        image: pc.avatarUrl == null ? null : NetworkImage(pc.avatarUrl!),
        size: size,
      );
    }
    return CircleAvatar(
      radius: size / 2,
      backgroundColor: LrColors.raised,
      child: Icon(d.isPc ? Icons.computer_rounded : Icons.smartphone_rounded, color: LrColors.muted, size: size * 0.55),
    );
  }
}

/// What can be done with a device (from its card).
enum DeviceAction { sendPhotos, sendFiles, sendClip, takeClip, browse, makeBackup, settings }

/// Tapped a device: its card with what can be done with it.
Future<DeviceAction?> showDeviceSheet(BuildContext context, StripDevice d, {required bool isBackupPc}) =>
    showModalBottomSheet<DeviceAction>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (c) {
        Widget item(DeviceAction a, IconData icon, String title, String sub, {bool enabled = true}) => ListTile(
              enabled: enabled,
              leading: Icon(icon, color: enabled ? LrColors.safelight : LrColors.muted),
              title: Text(title, style: const TextStyle(fontWeight: FontWeight.w600)),
              subtitle: Text(sub),
              trailing: const Icon(Icons.chevron_right_rounded),
              onTap: () => Navigator.pop(c, a),
            );
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(8, 0, 8, 12),
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              ListTile(
                leading: DeviceStrip._avatar(d, 52),
                title: Text(d.name, style: Theme.of(c).textTheme.titleLarge),
                subtitle: Text(
                  [
                    tr(d.isPc ? 'home.kind_pc' : 'home.kind_phone'),
                    tr(d.online ? 'home.pc_online' : d.outside ? 'out.can_reach' : 'home.pc_offline'),
                    if (d.online && Outside.instance.away(d.id)) tr('out.away'),
                    if (isBackupPc) tr('home.backup_pc'),
                  ].join(' · '),
                  style: TextStyle(color: d.online ? onlineGlow : LrColors.muted),
                ),
              ),
              // On mobile data with a PC reachable from outside: say so.
              if (d.outside)
                FutureBuilder<bool>(
                  future: Outside.onCellular(),
                  builder: (_, snap) => snap.data == true
                      ? Container(
                          width: double.infinity,
                          margin: const EdgeInsets.fromLTRB(12, 0, 12, 6),
                          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                          decoration: BoxDecoration(
                            color: LrColors.safelight.withValues(alpha: 0.12),
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Text(tr('out.cell_note'), style: const TextStyle(color: LrColors.safelight, fontSize: 13)),
                        )
                      : const SizedBox.shrink(),
                ),
              const Divider(),
              item(DeviceAction.sendPhotos, Icons.photo_library_rounded, tr('dev.send_photos'), tr('dev.send_photos_sub'), enabled: d.usable),
              item(DeviceAction.sendFiles, Icons.insert_drive_file_rounded, tr('dev.send_files'), tr('dev.send_files_sub'), enabled: d.usable),
              item(DeviceAction.sendClip, Icons.content_paste_go_rounded, tr('dev.send_clip'), tr('dev.send_clip_sub'), enabled: d.usable),
              if (d.pc != null) ...[
                item(DeviceAction.takeClip, Icons.content_paste_rounded, tr('dev.take_clip'), tr('dev.take_clip_sub'), enabled: d.usable),
                item(DeviceAction.browse, Icons.photo_rounded, tr('dev.browse'), tr('dev.browse_sub'), enabled: d.usable),
                if (!isBackupPc) item(DeviceAction.makeBackup, Icons.backup_rounded, tr('dev.make_backup'), tr('dev.make_backup_sub')),
                item(DeviceAction.settings, Icons.settings_rounded, tr('dev.settings'), tr('dev.settings_sub')),
              ],
            ]),
          ),
        );
      },
    );

/// What to send (the first step of "Send").
enum SendKind { photos, files, clipboard, scan }

/// What "Send" ended with: what, to whom ([PairedDesktop]s, [NearbyPhone]s)
/// and, for the clipboard, what is copied.
typedef SendChoice = ({SendKind kind, List<Object> targets, ClipContent? clip});

/// "Send": what, then to whom — several can be ticked (beta.238).
/// Scanning needs no target here (the scan page asks after scanning).
/// [start] / [to]: chosen already (from a device's card).
Future<SendChoice?> showSendSheet(BuildContext context, MobileSettings settings, DesktopDiscovery discovery,
        {SendKind start = SendKind.photos, String? to}) =>
    showModalBottomSheet<SendChoice>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (_) => _SendSheet(settings: settings, discovery: discovery, start: start, to: to),
    );

class _SendSheet extends StatefulWidget {
  const _SendSheet({required this.settings, required this.discovery, required this.start, this.to});

  final MobileSettings settings;
  final DesktopDiscovery discovery;
  final SendKind start;
  final String? to;

  @override
  State<_SendSheet> createState() => _SendSheetState();
}

class _SendSheetState extends State<_SendSheet> {
  late SendKind _kind = widget.start;
  final Set<String> _to = {};
  ClipContent? _clip;
  bool _reading = false;

  @override
  void initState() {
    super.initState();
    final all = stripDevices(widget.settings, widget.discovery);
    if (widget.to case final to?) {
      _to.add(to);
    } else {
      // Those sent to the last time, if they are there; else the first one.
      final last = widget.settings.lastSendTo;
      _to.addAll([for (final d in all) if (d.usable && last.contains(d.id)) d.id]);
      if (_to.isEmpty) {
        final first = all.where((d) => d.online).firstOrNull ?? all.where((d) => d.usable).firstOrNull;
        if (first != null) _to.add(first.id);
      }
    }
    if (_kind == SendKind.clipboard) unawaited(_read());
  }

  Future<void> _read() async {
    setState(() => _reading = true);
    final c = await ClipboardSync.read();
    if (mounted) {
      setState(() {
        _clip = c;
        _reading = false;
      });
    }
  }

  /// Why [d] can't be chosen for this kind; null: it can.
  String? _not(StripDevice d) {
    if (d.usable) return null;
    // Photos wait for a PC that is off.
    return _kind == SendKind.photos ? null : tr(d.isPc && _kind == SendKind.files ? 'send.off_files' : 'home.pc_offline');
  }

  Widget _kindTile(SendKind k, IconData icon, String label) => Expanded(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 3),
          child: Material(
            color: LrColors.surface,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(14),
              side: BorderSide(color: _kind == k ? LrColors.safelight : LrColors.line, width: _kind == k ? 1.5 : 1),
            ),
            child: InkWell(
              borderRadius: BorderRadius.circular(14),
              onTap: () {
                setState(() => _kind = k);
                // Only now: iOS asks before an app may look.
                if (k == SendKind.clipboard && _clip == null && !_reading) unawaited(_read());
              },
              child: Container(
                constraints: const BoxConstraints(minHeight: 84),
                padding: const EdgeInsets.symmetric(horizontal: 2, vertical: 8),
                child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                  Icon(icon, color: LrColors.safelight),
                  const SizedBox(height: 6),
                  Text(label, textAlign: TextAlign.center, maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 12.5)),
                ]),
              ),
            ),
          ),
        ),
      );

  /// What is copied, as it will go.
  Widget _clipPreview() {
    final c = _clip;
    return Container(
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
      decoration: BoxDecoration(color: LrColors.raised, borderRadius: BorderRadius.circular(12)),
      child: Row(children: [
        Expanded(
          child: _reading || c == null
              ? const Align(
                  alignment: Alignment.centerLeft,
                  child: SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2)),
                )
              : c.text != null
                  ? Text(c.text!.length > 400 ? '${c.text!.substring(0, 400)}…' : c.text!, maxLines: 4, overflow: TextOverflow.ellipsis)
                  : c.picture != null
                      ? Align(
                          alignment: Alignment.centerLeft,
                          child: ClipRRect(borderRadius: BorderRadius.circular(8), child: Image.file(c.picture!, height: 90, cacheHeight: 270, fit: BoxFit.contain)),
                        )
                      : Text(tr('cb.empty'), style: const TextStyle(color: LrColors.muted)),
        ),
        IconButton(
          tooltip: tr('send.clip_again'),
          onPressed: _reading ? null : () => unawaited(_read()),
          icon: const Icon(Icons.refresh_rounded, size: 20),
        ),
      ]),
    );
  }

  Widget _who(StripDevice d) {
    final not = _not(d);
    final on = not == null && _to.contains(d.id);
    return CheckboxListTile(
      value: on,
      onChanged: not != null ? null : (v) => setState(() => v == true ? _to.add(d.id) : _to.remove(d.id)),
      controlAffinity: ListTileControlAffinity.leading,
      contentPadding: const EdgeInsets.symmetric(horizontal: 4),
      dense: true,
      secondary: DeviceStrip._avatar(d, 36),
      title: Text(d.name, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 15)),
      subtitle: Text(
        [
          tr(d.isPc ? 'home.kind_pc' : 'home.kind_phone'),
          not ?? tr(d.online ? 'home.pc_online' : d.outside ? 'out.can_reach' : 'send.off_waits'),
          if (d.id == widget.settings.current?.id) tr('home.backup_pc'),
        ].join(' · '),
        style: TextStyle(fontSize: 12.5, color: not != null || !d.usable ? LrColors.muted : (d.online ? onlineGlow : LrColors.safelight)),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: widget.discovery,
        builder: (context, _) {
          final all = stripDevices(widget.settings, widget.discovery);
          final list = [...all.where((d) => d.online), ...all.where((d) => d.outside), ...all.where((d) => !d.usable)];
          final needsTarget = _kind != SendKind.scan;
          final targets = [for (final d in list) if (_to.contains(d.id) && _not(d) == null) ?(d.pc ?? d.phone)];
          final clip = _kind == SendKind.clipboard;
          final ready = !needsTarget || (targets.isNotEmpty && (!clip || !(_clip?.empty ?? true)));
          return SafeArea(
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: MediaQuery.of(context).size.height * 0.88),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  Flexible(
                    child: SingleChildScrollView(
                      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                        Text(tr('send.sheet_title'), style: Theme.of(context).textTheme.titleLarge),
                        const SizedBox(height: 14),
                        Text(tr('send.step_what'), style: const TextStyle(color: LrColors.muted)),
                        const SizedBox(height: 8),
                        IntrinsicHeight(
                          child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                            _kindTile(SendKind.photos, Icons.photo_library_rounded, tr('send.kind_photos')),
                            _kindTile(SendKind.files, Icons.insert_drive_file_rounded, tr('send.kind_files')),
                            _kindTile(SendKind.clipboard, Icons.content_paste_rounded, tr('send.kind_clip')),
                            _kindTile(SendKind.scan, Icons.document_scanner_rounded, tr('send.kind_scan')),
                          ]),
                        ),
                        if (clip) _clipPreview(),
                        if (needsTarget) ...[
                          const SizedBox(height: 18),
                          Text(tr('send.step_who'), style: const TextStyle(color: LrColors.muted)),
                          const SizedBox(height: 4),
                          if (!all.any((d) => d.usable))
                            Padding(
                              padding: const EdgeInsets.symmetric(vertical: 12),
                              child: Text(tr('send.nobody_online'), style: const TextStyle(color: LrColors.muted)),
                            ),
                          for (final d in list) _who(d),
                        ],
                      ]),
                    ),
                  ),
                  const SizedBox(height: 14),
                  SizedBox(
                    height: 52,
                    child: FilledButton(
                      onPressed: ready ? () => Navigator.pop<SendChoice>(context, (kind: _kind, targets: targets, clip: _clip)) : null,
                      child: Text(
                          switch (_kind) {
                            SendKind.photos => tr('send.next_photos'),
                            SendKind.files => tr('send.next_files'),
                            SendKind.clipboard => tr('send.to_n', {'n': targets.length}),
                            SendKind.scan => tr('send.next_scan'),
                          },
                          style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 16)),
                    ),
                  ),
                ]),
              ),
            ),
          );
        },
      );
}
