// apps/desktop/lib/ui/notices.dart
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:localroll_core/localroll_core.dart';
import 'package:window_manager/window_manager.dart';

import '../app_services.dart';
import '../l10n/l10n.dart';
import '../server/transfer_server.dart';
import '../services/network.dart';
import '../services/peers.dart';
import '../services/receive_hub.dart';
import '../services/converter.dart' show ConvertJob, JobState;
import '../services/settings.dart' show TrustedDevice, ownPc;
import '../services/update_inbox.dart';
import 'app_nav.dart';
import 'device_badge.dart';
import 'files_view.dart' show openReceivedFile;
import 'format.dart';
import 'player/player_entry.dart';
import 'player/player_page.dart' show openInPlayer;
import 'presence_toasts.dart';
import 'reasons.dart';
import 'send_page.dart' show peerErrorText;
import 'theme.dart';
import 'lr_dialog.dart';
import 'net_ui.dart' show turnOutside;
import 'update_card.dart' show installSetup;

/// The dialogs that tell the user something finished or needs an answer:
///  * "X wants to send files" (auto-receive off) — Accept / Decline;
///  * "Received everything from X" once incoming files stop arriving;
///  * "Sent everything to X" when a PC → PC job ends.
class Notices {
  /// The one living now (for notes from elsewhere, e.g. web downloads).
  static Notices? current;

  Notices(this.s) {
    current = this;
    // Who is online: one note per change.
    _presence = s.presenceEvents.listen(_onPresence);
    s.server.incomingAsks.addListener(_onAsks);
    s.server.membershipAsks.addListener(_onMembership);
    s.hub.addListener(_onHub);
    s.sender.addListener(_onSender);
    s.library.addListener(_onLibrary);
    s.converter.onIdle = _onConverted;
    s.net.onArrived = _onOutside;
    s.net.addListener(_onNet);
    Timer(const Duration(seconds: 5), _onNet);
    s.server.onOldPairing = _onOldPairing;
    for (final j in s.sender.jobs) {
      if (j.over) _announced.add(j.id);
    }
  }

  final AppServices s;

  void dispose() {
    _presence?.cancel();
    s.server.incomingAsks.removeListener(_onAsks);
    s.server.membershipAsks.removeListener(_onMembership);
    s.hub.removeListener(_onHub);
    s.sender.removeListener(_onSender);
    s.library.removeListener(_onLibrary);
    _quiet?.cancel();
    _doneTimer?.cancel();
    _doneNote?.remove();
    s.converter.onIdle = null;
    s.net.onArrived = null;
    s.net.removeListener(_onNet);
    _outTimer?.cancel();
    _outNote?.remove();
    s.server.onOldPairing = null;
    _textNote?.remove();
    if (identical(current, this)) current = null;
    _convTimer?.cancel();
    _convNote?.remove();
  }

  /// Someone asks to pair with a version whose symbols are no proof.
  DateTime _oldSaid = DateTime.fromMillisecondsSinceEpoch(0);
  void _onOldPairing(String name) {
    final c = _ctx;
    if (c == null || DateTime.now().difference(_oldSaid) < const Duration(seconds: 10)) return;
    _oldSaid = DateTime.now();
    ScaffoldMessenger.maybeOf(c)?.showSnackBar(SnackBar(
      duration: const Duration(seconds: 12),
      content: Text(tr('pair.old_version', {'name': name.length > 40 ? name.substring(0, 40) : name})),
    ));
  }

  // ------------------------------------------------- texts from guests

  OverlayEntry? _textNote;
  final ValueNotifier<List<ReceivedText>> _guestTexts = ValueNotifier(const []);

  /// A guest's text (beta.250): shown in the corner until it is copied or
  /// closed; the clipboard is not touched before.
  void showGuestText(ReceivedText t) {
    final overlay = AppNav.instance.navigatorKey.currentState?.overlay;
    if (overlay == null) return;
    _guestTexts.value = [..._guestTexts.value.skip(_guestTexts.value.length > 2 ? 1 : 0), t];
    if (_textNote != null) return;
    void close(ReceivedText x) {
      _guestTexts.value = [for (final y in _guestTexts.value) if (!identical(x, y)) y];
      if (_guestTexts.value.isNotEmpty) return;
      _textNote?.remove();
      _textNote = null;
    }

    _textNote = OverlayEntry(
      builder: (c) => Positioned(
        right: 20,
        bottom: 24,
        width: 400,
        child: ValueListenableBuilder(
          valueListenable: _guestTexts,
          builder: (c, list, _) => Column(mainAxisSize: MainAxisSize.min, children: [
            for (final x in list)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Material(
                  color: LrColors.raised,
                  elevation: 8,
                  borderRadius: BorderRadius.circular(14),
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 6, 8),
                    child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Row(children: [
                        const Icon(Icons.chat_bubble_outline_rounded, color: LrColors.safelight, size: 22),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Text(tr('text.guest', {'name': x.from}), maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w700)),
                        ),
                        IconButton(visualDensity: VisualDensity.compact, onPressed: () => close(x), icon: const Icon(Icons.close_rounded, size: 18)),
                      ]),
                      Padding(
                        padding: const EdgeInsets.only(left: 32, right: 10),
                        child: Text(x.text, maxLines: 5, overflow: TextOverflow.ellipsis, style: const TextStyle(height: 1.4)),
                      ),
                      Padding(
                        padding: const EdgeInsets.only(left: 32, top: 4),
                        child: Text(tr('text.guest_note'), style: const TextStyle(fontSize: 12.5, color: LrColors.muted)),
                      ),
                      Row(mainAxisAlignment: MainAxisAlignment.end, children: [
                        FilledButton(
                          onPressed: () {
                            unawaited(Clipboard.setData(ClipboardData(text: x.text)).catchError((Object _) {}));
                            close(x);
                          },
                          child: Text(tr('text.guest_copy')),
                        ),
                        const SizedBox(width: 8),
                      ]),
                    ]),
                  ),
                ),
              ),
          ]),
        ),
      ),
    );
    overlay.insert(_textNote!);
  }

  // ------------------------------------------------------ from outside

  OverlayEntry? _outNote;
  Timer? _outTimer;

  /// A paired device connected from outside (beta.207): said in the
  /// corner — nothing to confirm; "stop this one" if it was not you.
  void _onOutside(TrustedDevice d, String address) {
    final overlay = AppNav.instance.navigatorKey.currentState?.overlay;
    if (overlay == null) return;
    _outTimer?.cancel();
    _outNote?.remove();
    void close() {
      _outTimer?.cancel();
      _outNote?.remove();
      _outNote = null;
    }

    _outNote = OverlayEntry(
      builder: (c) => Positioned(
        right: 20,
        bottom: 24,
        width: 400,
        child: Material(
          color: LrColors.raised,
          elevation: 8,
          borderRadius: BorderRadius.circular(14),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 6, 8),
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                const Icon(Icons.travel_explore_rounded, color: LrColors.verified, size: 22),
                const SizedBox(width: 10),
                Expanded(child: Text(tr('nh.arrived', {'name': d.name}), style: const TextStyle(fontWeight: FontWeight.w700))),
                IconButton(visualDensity: VisualDensity.compact, onPressed: close, icon: const Icon(Icons.close_rounded, size: 18)),
              ]),
              Padding(padding: const EdgeInsets.only(left: 32), child: Text(address, style: const TextStyle(fontSize: 13, color: LrColors.muted))),
              Row(mainAxisAlignment: MainAxisAlignment.end, children: [
                TextButton(
                  onPressed: () {
                    close();
                    unawaited(s.net.stopFromOutside(d));
                  },
                  style: TextButton.styleFrom(foregroundColor: LrColors.danger),
                  child: Text(tr('nh.not_me')),
                ),
                TextButton(onPressed: close, child: Text(tr('common.ok'))),
              ]),
            ]),
          ),
        ),
      ),
    );
    overlay.insert(_outNote!);
    _outTimer = Timer(const Duration(seconds: 30), close);
  }

  bool _closedShown = false;

  /// "Reach it from outside" went off by itself (beta.225): said once, with
  /// the way back.
  void _onNet() {
    final days = s.net.closedByItself;
    if (days == null) {
      _closedShown = false;
      return;
    }
    final overlay = AppNav.instance.navigatorKey.currentState?.overlay;
    if (_closedShown || overlay == null || !identical(current, this)) return;
    _closedShown = true;
    _outTimer?.cancel();
    _outNote?.remove();
    void close() {
      _outTimer?.cancel();
      _outNote?.remove();
      _outNote = null;
    }

    _outNote = OverlayEntry(
      builder: (c) => Positioned(
        right: 20,
        bottom: 24,
        width: 400,
        child: Material(
          color: LrColors.raised,
          elevation: 8,
          borderRadius: BorderRadius.circular(14),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 14, 12, 8),
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                const Icon(Icons.lock_outline_rounded, color: LrColors.verified, size: 22),
                const SizedBox(width: 10),
                Expanded(child: Text(tr('away.closed_title'), style: const TextStyle(fontWeight: FontWeight.w700))),
              ]),
              Padding(
                padding: const EdgeInsets.only(left: 32, top: 4),
                child: Text(tr('away.closed_body', {'n': days}), style: const TextStyle(fontSize: 13, color: LrColors.muted)),
              ),
              Row(mainAxisAlignment: MainAxisAlignment.end, children: [
                TextButton(
                  onPressed: () {
                    s.net.closedSeen();
                    close();
                    unawaited(turnOutside(true, s));
                  },
                  child: Text(tr('away.reopen')),
                ),
                FilledButton(
                  onPressed: () {
                    s.net.closedSeen();
                    close();
                  },
                  child: Text(tr('common.ok')),
                ),
              ]),
            ]),
          ),
        ),
      ),
    );
    overlay.insert(_outNote!);
  }

  // ------------------------------------------------------- conversions done

  OverlayEntry? _convNote;
  Timer? _convTimer;

  /// The conversion queue ran empty (beta.201): a note in the corner —
  /// what was made, play / open it, show it in its folder; failures named.
  void _onConverted(List<ConvertJob> jobs) => showMade(
        [
          for (final j in jobs)
            if (j.state == JobState.done && j.outputPath != null) j.outputPath!,
        ],
        [for (final j in jobs) if (j.state == JobState.failed) j.item.name],
      );

  /// "N made": what was made ([outs]) and what failed ([failed]).
  void showMade(List<String> outs, List<String> failed) {
    if (outs.isEmpty && failed.isEmpty) return;
    final overlay = AppNav.instance.navigatorKey.currentState?.overlay;
    if (overlay == null) return;
    _convTimer?.cancel();
    _convNote?.remove();
    void close() {
      _convTimer?.cancel();
      _convNote?.remove();
      _convNote = null;
    }

    String nameOf(String p) => p.split(Platform.pathSeparator).last;
    final ok = failed.isEmpty;
    final title = ok
        ? tr('conv.done_title', {'count': outs.length})
        : outs.isEmpty
            ? tr('conv.done_failed', {'count': failed.length})
            : tr('conv.done_partly', {'ok': outs.length, 'failed': failed.length});
    final names = outs.take(3).map(nameOf).join('、') + (outs.length > 3 ? ' …' : '');
    final playable = outs.isNotEmpty && outs.every(PlayerEntry.playable);
    final color = ok ? LrColors.verified : LrColors.danger;
    _convNote = OverlayEntry(
      builder: (c) => Positioned(
        right: 20,
        bottom: 24,
        width: 420,
        child: Material(
          color: LrColors.raised,
          elevation: 8,
          borderRadius: BorderRadius.circular(14),
          child: Container(
            padding: const EdgeInsets.fromLTRB(16, 12, 6, 8),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: color.withValues(alpha: 0.7)),
            ),
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Icon(ok ? Icons.check_circle_rounded : Icons.error_outline_rounded, color: color, size: 22),
                const SizedBox(width: 10),
                Expanded(child: Text(title, style: const TextStyle(fontWeight: FontWeight.w700))),
                IconButton(visualDensity: VisualDensity.compact, onPressed: close, icon: const Icon(Icons.close_rounded, size: 18)),
              ]),
              if (names.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(left: 32, bottom: 4),
                  child: Text(names, maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13)),
                ),
              if (failed.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(left: 32, bottom: 4),
                  child: Text(tr('conv.failed', {'names': failed.take(3).join('、')}),
                      maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13, color: LrColors.danger)),
                ),
              Row(mainAxisAlignment: MainAxisAlignment.end, children: [
                if (failed.isNotEmpty)
                  TextButton(
                    onPressed: () {
                      close();
                      AppNav.instance.selectTab(AppNav.convert);
                    },
                    child: Text(tr('conv.done_view')),
                  ),
                if (outs.isNotEmpty)
                  TextButton(
                    onPressed: () {
                      close();
                      revealInExplorer(outs.first);
                    },
                    child: Text(tr('common.show_in_folder')),
                  ),
                if (outs.isNotEmpty)
                  TextButton.icon(
                    onPressed: () {
                      close();
                      final ctx = _ctx;
                      if (ctx == null || !ctx.mounted) return;
                      unawaited(playable ? openInPlayer(ctx, s, outs) : openReceivedFile(ctx, s, outs.first));
                    },
                    icon: Icon(playable ? Icons.play_arrow_rounded : Icons.open_in_new_rounded, size: 18),
                    label: Text(playable ? tr('conv.done_play') : tr('conv.done_open')),
                  ),
              ]),
            ]),
          ),
        ),
      ),
    );
    overlay.insert(_convNote!);
    _convTimer = Timer(Duration(seconds: ok ? 10 : 20), close);
  }

  BuildContext? get _ctx => AppNav.instance.navigatorKey.currentContext;

  // ------------------------------------------------------- online / offline

  StreamSubscription<PresenceEvent>? _presence;

  /// "X is online" / "X went offline" for every paired phone and PC; a
  /// newer note about the same device replaces the older one.
  void _onPresence(PresenceEvent e) {
    final overlay = AppNav.instance.navigatorKey.currentState?.overlay;
    if (overlay == null) return;
    final pc = s.settings.peers.containsKey(e.id) || isDesktopPlatform(s.settings.trusted[e.id]?.platform ?? '');
    PresenceToasts.show(
      overlay,
      key: e.id,
      text: tr(e.online ? 'presence.online' : 'presence.offline', {'name': s.deviceName(e.id)}),
      icon: pc ? Icons.computer_rounded : Icons.phone_iphone_rounded,
      online: e.online,
    );
  }

  Future<void> _toFront() async {
    try {
      if (await windowManager.isMinimized()) await windowManager.restore();
      await windowManager.show();
      await windowManager.focus();
    } catch (_) {}
  }

  // ------------------------------------------------------------ accept?

  final Set<IncomingAsk> _shownAsks = {};

  void _onAsks() {
    for (final a in s.server.incomingAsks.value) {
      if (_shownAsks.add(a)) unawaited(_ask(a));
    }
  }

  Future<void> _ask(IncomingAsk a) async {
    await _toFront();
    final ctx = _ctx;
    if (ctx == null || !ctx.mounted) return;
    _openAsk = a;
    var quiet = false;
    AppNav.instance.needAttention(true);
    final AskAnswer? answer;
    try {
      answer = await showLrDialog<AskAnswer>(
      context: ctx,
      barrierDismissible: false,
      // Closes by itself when the request times out on the server (this
      // dialog only, not whatever is open over it).
      closeWhen: a.answer.future,
      builder: (c) => StatefulBuilder(
        builder: (c, setLocal) => AlertDialog(
          title: Row(children: [
            DeviceBadge(icon: isDesktopPlatform(a.device.platform) ? 'desktop' : 'phone', size: 40),
            const SizedBox(width: 12),
            Expanded(child: Text(tr('incoming.title', {'name': a.device.name}))),
          ]),
          content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
            if (a.bytes > 0) Text(tr('incoming.first', {'count': a.count, 'size': formatBytes(a.bytes)})),
            const SizedBox(height: 8),
            Text(tr('incoming.guest_hint'), style: Theme.of(c).textTheme.bodySmall?.copyWith(color: LrColors.muted)),
            const SizedBox(height: 4),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              dense: true,
              controlAffinity: ListTileControlAffinity.leading,
              value: quiet,
              onChanged: (v) => setLocal(() => quiet = v ?? false),
              title: Text(tr('incoming.quiet')),
            ),
          ]),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c, const AskAnswer(accept: false)),
              child: Text(tr('incoming.decline')),
            ),
            OutlinedButton(
              onPressed: () async {
                final reason = await askDeclineReason(c);
                if (reason != null && c.mounted) Navigator.pop(c, AskAnswer(accept: false, reason: reason));
              },
              child: Text(tr('incoming.decline_reason')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(c, AskAnswer(accept: true, quiet: quiet)),
              child: Text(tr('incoming.accept')),
            ),
          ],
        ),
      ),
    );
    } finally {
      AppNav.instance.needAttention(false);
    }
    if (_openAsk == a) _openAsk = null;
    s.server.answerIncoming(a, answer ?? const AskAnswer(accept: false));
  }

  // ------------------------------------------------------ join the family?

  final Set<MembershipAsk> _shownMember = {};

  void _onMembership() {
    for (final a in s.server.membershipAsks.value) {
      if (_shownMember.add(a)) unawaited(_askMember(a));
    }
  }

  Future<void> _askMember(MembershipAsk a) async {
    await _toFront();
    final ctx = _ctx;
    if (ctx == null || !ctx.mounted) return;
    final yes = await showLrDialog<bool>(
      context: ctx,
      barrierDismissible: false,
      closeWhen: a.answer.future,
      builder: (c) => AlertDialog(
        title: Text(tr('family.join_title', {'name': a.device.name})),
        content: Text(tr('family.join_body')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: Text(tr('pair.deny'))),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: Text(tr('family.join_allow'))),
        ],
      ),
    );
    s.server.answerMembership(a, allow: yes == true);
  }

  IncomingAsk? _openAsk;

  // ----------------------------------------------------- received all

  /// Start of the current burst of incoming files.
  DateTime? _burstStart;
  Timer? _quiet;

  bool get _receiving =>
      s.hub.transfers.any((t) => t.state == TransferState.receiving || t.state == TransferState.verifying);

  /// Installers offered already (this very arrival).
  final Set<String> _offered = {};
  DateTime _offeredAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// A Keepnear installer from one of this person's own PCs is here: asked
  /// at once, whatever else is still coming in (until beta.230 it waited
  /// for that, for ever when a transfer had been cancelled).
  void _lookForSetup() {
    for (final t in s.hub.transfers) {
      final had = t.state == TransferState.alreadyHad;
      if (!(had || t.state == TransferState.saved) || !UpdateInbox.isSetup(t.fileName) || !ownPc(s.settings, t.deviceId)) continue;
      if (!_offered.add('${t.key}|${t.state.name}|${t.updated.millisecondsSinceEpoch}')) continue;
      if (DateTime.now().difference(t.updated) > const Duration(minutes: 1)) continue;
      if (DateTime.now().difference(_offeredAt) < const Duration(seconds: 20)) continue;
      // Sent once more: the one kept from before.
      final path = had ? '${UpdateInbox.dir(s.settings.dataDir).path}${Platform.pathSeparator}${t.fileName}' : t.savedPath;
      if (path == null || !File(path).existsSync()) continue;
      _offeredAt = DateTime.now();
      unawaited(_offerInstall(t, path));
    }
  }

  void _onHub() {
    _lookForSetup();
    if (_receiving) {
      _burstStart ??= DateTime.now().subtract(const Duration(seconds: 1));
      _quiet?.cancel();
      return;
    }
    // Offers that were all "already here" start a burst too (nothing was
    // received, but the sender should not look like it went nowhere).
    if (_burstStart == null) {
      final recent = s.hub.transfers.where((t) => DateTime.now().difference(t.updated) < const Duration(seconds: 10));
      if (recent.isEmpty) return;
      _burstStart = recent.map((t) => t.updated).reduce((a, b) => a.isBefore(b) ? a : b).subtract(const Duration(seconds: 1));
    }
    // Phones send file by file: wait for a quiet moment before saying "done".
    _quiet?.cancel();
    _quiet = Timer(const Duration(seconds: 6), () {
      if (_receiving) return;
      final since = _burstStart!;
      _burstStart = null;
      final batch = s.hub.transfers.where((t) => t.updated.isAfter(since)).toList();
      if (batch.isEmpty) return;
      unawaited(_received(batch));
    });
  }

  /// Every sender in [batch] is in the family group (backups): no dialog to
  /// click away, a note that goes by itself.
  bool _allFamily(Iterable<String> names) => names.every((n) =>
      s.settings.trusted.values.any((t) => t.name == n && t.familyMember));

  /// A Keepnear installer sent from a paired PC: install now? (never by
  /// itself: an .exe from the network always asks.)
  Future<void> _offerInstall(TransferProgress t, String path) async {
    final ctx = AppNav.instance.navigatorKey.currentContext;
    if (ctx == null || !File(path).existsSync()) return;
    DiagLog.log('ui', 'installer from ${t.deviceName}: ${t.fileName} (${t.total} bytes)');
    final go = await showLrDialog<bool>(
      context: ctx,
      builder: (c) => AlertDialog(
        icon: const Icon(Icons.system_update_alt_rounded, size: 30),
        title: Text(tr('update.got_title')),
        content: SizedBox(width: 460, child: Text([
          tr('update.got_body', {'name': t.deviceName, 'size': formatBytes(t.total)}),
          if (_receiving || s.sender.busy) tr('up.others'),
        ].join('\n\n'))),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: Text(tr('update.later'))),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: Text(tr('update.install'))),
        ],
      ),
    );
    if (go != true) return;
    // Deleted at the next start (it is installed then).
    await UpdateInbox.installing(s.settings.dataDir);
    await installSetup(s, path);
  }

  OverlayEntry? _doneNote;
  Timer? _doneTimer;

  Future<void> _received(List<TransferProgress> batch) async {
    final byDevice = <String, List<TransferProgress>>{};
    for (final t in batch) {
      (byDevice[t.deviceName] ??= []).add(t);
    }
    final lines = <String>[];
    var failed = 0;
    var media = 0;
    var had = 0;
    for (final e in byDevice.entries) {
      final ok = e.value.where((t) => t.state == TransferState.saved).toList();
      failed += e.value.where((t) => t.state == TransferState.failed).length;
      had += e.value.where((t) => t.state == TransferState.alreadyHad).length;
      final photos = ok.where((t) => MediaKind.fromName(t.fileName) == MediaKind.image).length;
      final videos = ok.where((t) => MediaKind.fromName(t.fileName) == MediaKind.video).length;
      final other = ok.length - photos - videos;
      media += photos + videos;
      final size = ok.fold<int>(0, (a, t) => a + t.total);
      final parts = [
        if (photos > 0) tr('done.photos', {'count': photos}),
        if (videos > 0) tr('done.videos', {'count': videos}),
        if (other > 0) tr('done.files', {'count': other}),
      ];
      if (parts.isEmpty) continue;
      lines.add(tr('done.from', {'name': e.key, 'what': parts.join(tr('done.sep')), 'size': formatBytes(size)}));
    }
    if (had > 0) lines.add(tr('done.already_had', {'count': had}));
    if (lines.isEmpty && failed == 0) return;
    // A document or other file: offer to show it in its folder.
    final file = batch.lastWhere(
      (t) => t.state == TransferState.saved && t.savedPath != null && MediaKind.fromName(t.fileName) == MediaKind.other,
      orElse: () => batch.first,
    );
    final reveal = file.state == TransferState.saved && file.savedPath != null && MediaKind.fromName(file.fileName) == MediaKind.other
        ? file.savedPath
        : null;
    final title = failed == 0 ? tr('done.received_title') : tr('done.received_partly');

    // Family group (backups): a note in the corner that goes by itself.
    if (failed == 0 && _allFamily(byDevice.keys)) {
      final overlay = AppNav.instance.navigatorKey.currentState?.overlay;
      if (overlay == null) return;
      _doneTimer?.cancel();
      _doneNote?.remove();
      void close() {
        _doneTimer?.cancel();
        _doneNote?.remove();
        _doneNote = null;
      }

      _doneNote = OverlayEntry(
        builder: (c) => Positioned(
          right: 20,
          bottom: 24,
          width: 400,
          child: Material(
            color: LrColors.raised,
            elevation: 8,
            borderRadius: BorderRadius.circular(14),
            child: Container(
              padding: const EdgeInsets.fromLTRB(16, 12, 6, 8),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(14),
                border: Border.all(color: LrColors.verified.withValues(alpha: 0.7)),
              ),
              child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                Row(children: [
                  const Icon(Icons.check_circle_rounded, color: LrColors.verified, size: 22),
                  const SizedBox(width: 10),
                  Expanded(child: Text(title, style: const TextStyle(fontWeight: FontWeight.w700))),
                  IconButton(visualDensity: VisualDensity.compact, onPressed: close, icon: const Icon(Icons.close_rounded, size: 18)),
                ]),
                for (final l in lines)
                  Padding(padding: const EdgeInsets.only(left: 32, bottom: 4), child: Text(l, style: const TextStyle(fontSize: 13))),
                Row(mainAxisAlignment: MainAxisAlignment.end, children: [
                  if (reveal != null)
                    TextButton(
                      onPressed: () {
                        close();
                        revealInExplorer(reveal);
                      },
                      child: Text(tr('common.show_in_folder')),
                    ),
                  if (media > 0)
                    TextButton(
                      onPressed: () {
                        close();
                        AppNav.instance.openLibraryRecent();
                      },
                      child: Text(tr('done.view')),
                    ),
                ]),
              ]),
            ),
          ),
        ),
      );
      overlay.insert(_doneNote!);
      _doneTimer = Timer(const Duration(seconds: 10), close);
      return;
    }

    final ctx = _ctx;
    if (ctx == null || !ctx.mounted) return;
    await showLrDialog<void>(
      context: ctx,
      builder: (c) => AlertDialog(
        icon: Icon(failed == 0 ? Icons.check_circle_rounded : Icons.error_outline_rounded,
            color: failed == 0 ? LrColors.verified : LrColors.danger, size: 48),
        title: Text(title),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          for (final l in lines) Padding(padding: const EdgeInsets.only(bottom: 6), child: Text(l)),
          if (failed > 0) Text(tr('done.failed', {'count': failed}), style: const TextStyle(color: LrColors.danger)),
        ]),
        actions: [
          if (reveal != null)
            TextButton(
              onPressed: () {
                Navigator.pop(c);
                revealInExplorer(reveal);
              },
              child: Text(tr('common.show_in_folder')),
            ),
          if (media > 0)
            TextButton(
              onPressed: () {
                Navigator.pop(c);
                AppNav.instance.openLibraryRecent();
              },
              child: Text(tr('done.view')),
            ),
          FilledButton(onPressed: () => Navigator.pop(c), child: Text(tr('done.ok'))),
        ],
      ),
    );
  }

  // ------------------------------------------------- deleted in Explorer

  int _kept = 0;
  bool _keptShown = false;

  /// Backed-up files deleted outside Keepnear (data still kept): said once
  /// each time more go — put back, or deleted for good.
  void _onLibrary() {
    // Photos / videos and Documents / Other files together.
    final k = s.library.keptAll;
    final more = k > _kept;
    _kept = k;
    if (!more || _keptShown) return;
    final ctx = _ctx;
    if (ctx == null || !ctx.mounted) return;
    _keptShown = true;
    unawaited(showLrDialog<String>(
      context: ctx,
      builder: (c) => AlertDialog(
        icon: const Icon(Icons.shield_outlined, size: 40, color: LrColors.safelight),
        title: Text(tr('lib.vault_title', {'count': k})),
        content: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 460), child: Text(tr('lib.vault_body'))),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, 'later'), child: Text(tr('lib.vault_later'))),
          OutlinedButton(onPressed: () => Navigator.pop(c, 'delete'), child: Text(tr('lib.vault_delete'))),
          FilledButton(onPressed: () => Navigator.pop(c, 'restore'), child: Text(tr('lib.vault_restore'))),
        ],
      ),
    ).then((v) async {
      _keptShown = false;
      if (v == 'restore') await s.library.restoreMissing();
      if (v == 'delete') s.library.confirmMissing();
    }));
  }

  // ---------------------------------------------------------- sent all

  final Set<String> _announced = {};

  void _onSender() {
    for (final j in s.sender.jobs) {
      if (j.over && _announced.add(j.id) && j.state != SendJobState.cancelled) unawaited(_sent(j));
    }
  }

  /// The folder [path] is in, with the file chosen when it is there; the
  /// nearest one above that still exists.
  static Future<void> _folderOf(String path) async {
    if (File(path).existsSync()) return revealInExplorer(path);
    var d = File(path).parent;
    while (!d.existsSync() && d.parent.path != d.path) {
      d = d.parent;
    }
    await revealInExplorer(d.path);
  }

  Future<void> _sent(SendJob j) async {
    final ctx = _ctx;
    if (ctx == null || !ctx.mounted) return;
    final ok = j.state == SendJobState.done;
    await showLrDialog<void>(
      context: ctx,
      builder: (c) => AlertDialog(
        icon: Icon(ok ? Icons.check_circle_rounded : Icons.error_outline_rounded,
            color: ok ? LrColors.verified : LrColors.danger, size: 48),
        title: Text(!ok
            ? tr('done.sent_failed', {'name': j.peer.name})
            : (j.sentFiles == 0 && j.skippedFiles > 0
                ? tr('done.sent_nothing_new', {'name': j.peer.name})
                : tr('done.sent_title', {'name': j.peer.name}))),
        content: ConstrainedBox(constraints: const BoxConstraints(maxWidth: 480), child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(j.title, style: const TextStyle(fontWeight: FontWeight.w600)),
          const SizedBox(height: 6),
          Text(tr('done.sent_body', {'sent': j.sentFiles, 'size': formatBytes(j.arrivedBytes)})),
          if (j.skippedFiles > 0) Text(tr('send.skipped', {'count': j.skippedFiles})),
          if (j.failedFiles > 0 || !ok)
            Text(
              [if (j.failedFiles > 0) tr('done.failed', {'count': j.failedFiles}), if (j.error != null && j.failures.isEmpty) peerErrorText(j.error), if (j.reason?.isNotEmpty ?? false) tr('send.their_reason', {'reason': j.reason!})]
                  .join(' · '),
              style: const TextStyle(color: LrColors.danger),
            ),
          // Which ones, and why each (beta.232).
          if (j.failures.isNotEmpty) ...[
            const SizedBox(height: 10),
            Flexible(
              child: Container(
                constraints: const BoxConstraints(maxHeight: 240),
                decoration: BoxDecoration(color: LrColors.raised, borderRadius: BorderRadius.circular(10)),
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    for (final (i, f) in j.failures.take(100).indexed) ...[
                      if (i > 0) const SizedBox(height: 8),
                      SelectableText(f.file.relPath ?? f.file.name, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
                      Text(f.code == 'file_missing' ? tr('done.why_missing') : peerErrorText(f.code),
                          style: const TextStyle(color: LrColors.muted, fontSize: 12.5)),
                    ],
                    if (j.failures.length > 100) Text('… ${j.failures.length}'),
                  ]),
                ),
              ),
            ),
          ],
        ])),
        actions: [
          if (j.failures.isNotEmpty)
            TextButton(onPressed: () => unawaited(_folderOf(j.failures.first.file.path)), child: Text(tr('done.open_folder'))),
          if (j.failures.isEmpty)
            FilledButton(onPressed: () => Navigator.pop(c), child: Text(tr('done.ok')))
          else ...[
            OutlinedButton(onPressed: () => Navigator.pop(c), child: Text(tr('done.ok'))),
            FilledButton(
              onPressed: () {
                Navigator.pop(c);
                final n = j.failures.length;
                unawaited(s.sender.resendFailed(j, n == 1 ? j.failures.first.file.name : tr('send.n_files', {'count': n})));
              },
              child: Text(tr('done.resend_n', {'count': j.failures.length})),
            ),
          ],
        ],
      ),
    );
  }
}
