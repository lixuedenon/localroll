// apps/mobile/lib/ui/meet_phone.dart
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:localroll_core/localroll_core.dart';

import '../l10n/l10n.dart';
import '../services/discovery.dart';
import '../services/mobile_settings.dart';
import '../services/phone_server.dart' show MeetAsk;
import 'theme.dart';

/// Before anything goes to a phone nearby (beta.251): is it really that
/// phone, and not someone on this Wi-Fi under its name? Known when a paired
/// PC vouches for it or its symbols were compared before; else both screens
/// show three symbols, once. True: go on.
Future<bool> meetPhone(BuildContext context, MobileSettings settings, NearbyPhone phone) async {
  if (phone.fingerprint != null) return true;
  final messenger = ScaffoldMessenger.maybeOf(context);
  void say(String text) => messenger?.showSnackBar(SnackBar(content: Text(text), duration: const Duration(seconds: 6)));

  final there = await phoneShows(phone);
  if (there == null) {
    say(tr('send.phone_gone', {'name': phone.name}));
    return false;
  }
  final had = settings.phonePin(phone.id);
  if (had == there.fingerprint) return true;

  final c = LrClient(host: there.host, port: phone.port, deviceId: settings.deviceId, secure: true, pin: there.fingerprint);
  try {
    final nonce = PairingNonce.make();
    final m = await c.meet(settings.deviceInfo, PairingNonce.seal(nonce));
    if (!PairingNonce.good(m.nonce)) throw const FormatException('nonce');
    await c.meetOpen(m.id, nonce);
    final emoji = pairingEmoji(m.id, fingerprint: there.fingerprint, asking: nonce, asked: m.nonce!);
    if (!context.mounted) return false;
    final same = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (c) => AlertDialog(
        title: Text(tr('meet.title', {'name': phone.name})),
        content: _Symbols(emoji: emoji, note: tr(had == null ? 'meet.once' : 'meet.changed', {'name': phone.name}), warn: had != null),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: Text(tr('meet.differ'))),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: Text(tr('meet.same'))),
        ],
      ),
    );
    final both = await c.meetDone(m.id, same: same == true);
    if (same != true) return false;
    if (!both) {
      say(tr('meet.refused', {'name': phone.name}));
      return false;
    }
    await settings.setPhonePin(phone.id, there.fingerprint);
    return true;
  } on LrHttpError catch (e) {
    say(tr(switch (e.status) { 404 => 'meet.old', 429 => 'meet.busy', _ => 'meet.refused' }, {'name': phone.name}));
    return false;
  } catch (_) {
    say(tr('send.phone_gone', {'name': phone.name}));
    return false;
  } finally {
    c.close();
  }
}

/// On the phone that is sent to: the same symbols, until the other side
/// has compared them. True: "they differ" pressed here.
Future<bool> showMeeting(BuildContext context, MeetAsk m) async =>
    await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (c) => AlertDialog(
        title: Text(tr('meet.asked', {'name': m.from.name})),
        content: _Symbols(emoji: m.emoji, note: tr('meet.asked_note')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, true), child: Text(tr('meet.differ'))),
          FilledButton(onPressed: () => Navigator.pop(c, false), child: Text(tr('meet.same_here'))),
        ],
      ),
    ) ??
    false;

class _Symbols extends StatelessWidget {
  const _Symbols({required this.emoji, required this.note, this.warn = false});

  final List<String> emoji;
  final String note;
  final bool warn;

  @override
  Widget build(BuildContext context) => Column(mainAxisSize: MainAxisSize.min, children: [
        FittedBox(child: Text(emoji.join('   '), style: const TextStyle(fontSize: 44))),
        const SizedBox(height: 14),
        Text(note, textAlign: TextAlign.center, style: TextStyle(color: warn ? LrColors.danger : LrColors.muted, fontSize: 13.5)),
      ]);
}
