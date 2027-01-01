// apps/mobile/lib/ui/incoming.dart
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:localroll_core/localroll_core.dart';

import '../l10n/l10n.dart';
import '../services/media_saver.dart';
import '../services/phone_server.dart';
import 'breathing.dart';
import 'cleanup_page.dart' show formatSize;
import 'open_file.dart';
import 'theme.dart';

/// Ready-made reasons for declining (keys in the language files).
const List<String> declineReasonKeys = [
  'reason.later',
  'reason.no_space',
  'reason.too_big',
  'reason.wrong_person',
  'reason.have_it',
];

/// Longest reason one can type.
const int maxReasonLength = 100;

/// "X wants to send you N items": Accept / Decline / Decline with a reason.
Future<IncomingReply> askIncoming(BuildContext context, IncomingAsk ask) async {
  final pc = isDesktopPlatform(ask.from.platform);
  // A few buzzes to be noticed (the icon keeps flashing until answered).
  unawaited(Future(() async {
    for (var i = 0; i < 3; i++) {
      await HapticFeedback.heavyImpact();
      await Future<void>.delayed(const Duration(milliseconds: 350));
    }
  }));
  final reply = await showDialog<IncomingReply>(
    context: context,
    barrierDismissible: false,
    builder: (c) => AlertDialog(
      icon: _Flashing(child: Icon(pc ? Icons.computer_rounded : Icons.smartphone_rounded, size: 36, color: onlineGlow)),
      title: Text(tr(ask.pack ? 'np.incoming' : ask.text ? 'incoming.text' : 'incoming.title', {'name': ask.from.name})),
      content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (ask.pack) Text(tr('np.incoming_body', {'n': ask.count - 1})) else if (!ask.text) Text(tr('incoming.body', {'count': ask.count})),
        if (ask.dataBytes case final n?) ...[
          const SizedBox(height: 12),
          Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Icon(Icons.signal_cellular_alt_rounded, size: 20, color: LrColors.safelight),
            const SizedBox(width: 8),
            Expanded(child: Text(tr('incoming.data', {'size': formatSize(n)}))),
          ]),
        ],
        // Names and ids can be copied by anyone on the Wi‑Fi: say so unless
        // it is a PC paired with this phone that proved it.
        if (!ask.verified) ...[
          const SizedBox(height: 12),
          Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Icon(Icons.gpp_maybe_outlined, size: 20, color: LrColors.safelight),
            const SizedBox(width: 8),
            Expanded(child: Text(tr('incoming.unverified'), style: Theme.of(c).textTheme.bodySmall)),
          ]),
        ],
      ]),
      actionsOverflowDirection: VerticalDirection.up,
      actionsOverflowButtonSpacing: 4,
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(c, const IncomingReply(accept: false)),
          child: Text(tr('incoming.decline')),
        ),
        TextButton(
          onPressed: () async {
            final reason = await askDeclineReason(c);
            if (reason != null && c.mounted) Navigator.pop(c, IncomingReply(accept: false, reason: reason));
          },
          child: Text(tr('incoming.decline_reason')),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(c, const IncomingReply(accept: true)),
          child: Text(tr('incoming.accept')),
        ),
      ],
    ),
  );
  return reply ?? const IncomingReply(accept: false);
}

/// Pick a ready-made reason or write one. Null when cancelled.
Future<String?> askDeclineReason(BuildContext context) {
  final ctrl = TextEditingController();
  return showModalBottomSheet<String>(
    context: context,
    isScrollControlled: true,
    builder: (c) => Padding(
      padding: EdgeInsets.fromLTRB(16, 16, 16, 16 + MediaQuery.of(c).viewInsets.bottom),
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text(tr('reason.title'), style: Theme.of(c).textTheme.titleMedium),
        const SizedBox(height: 12),
        Wrap(spacing: 8, runSpacing: 8, children: [
          for (final k in declineReasonKeys)
            ActionChip(label: Text(tr(k)), onPressed: () => Navigator.pop(c, tr(k))),
        ]),
        const SizedBox(height: 16),
        TextField(
          controller: ctrl,
          maxLength: maxReasonLength,
          maxLines: 2,
          minLines: 1,
          decoration: InputDecoration(hintText: tr('reason.own'), border: const OutlineInputBorder()),
        ),
        const SizedBox(height: 8),
        FilledButton(
          onPressed: () {
            final t = ctrl.text.trim();
            if (t.isNotEmpty) Navigator.pop(c, t);
          },
          child: Text(tr('reason.send')),
        ),
      ]),
    ),
  );
}

/// "Received N items from X" — where to find them.
Future<void> showReceived(BuildContext context, Receiving r, {VoidCallback? onOpen}) => showDialog<void>(
      context: context,
      builder: (c) => AlertDialog(
        icon: const Icon(Icons.check_circle_rounded, color: LrColors.verified, size: 44),
        title: Text(tr('received.title', {'count': r.done, 'name': r.from.name})),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (r.moved) Text(tr('np.in_their_albums')) else if (r.toAlbum > 0) Text(tr('received.album', {'count': r.toAlbum, 'album': MediaSaver.albumFor(Sender(r.from.id, r.from.name))})),
          if (r.toAlbum == 1 && r.takenMs > 0) ...[
            const SizedBox(height: 6),
            Text(tr('received.taken_on', {'day': MaterialLocalizations.of(c).formatMediumDate(DateTime.fromMillisecondsSinceEpoch(r.takenMs))}),
                style: const TextStyle(color: LrColors.muted, fontSize: 13)),
          ] else if (r.toAlbum > 1) ...[
            const SizedBox(height: 6),
            Text(tr('received.by_day'), style: const TextStyle(color: LrColors.muted, fontSize: 13)),
          ],
          if (r.toFiles > 0) ...[
            const SizedBox(height: 6),
            Text(tr(Theme.of(c).platform == TargetPlatform.iOS ? 'received.files_ios' : 'received.files_android',
                {'count': r.toFiles, 'folder': MediaSaver.folderName})),
          ],
        ]),
        actions: [
          if (r.toAlbum > 0)
            TextButton(
              onPressed: () {
                Navigator.pop(c);
                unawaited(FileOpener.openGallery());
              },
              child: Text(tr('received.open_photos')),
            ),
          if (onOpen != null)
            TextButton(
              onPressed: () {
                Navigator.pop(c);
                onOpen();
              },
              child: Text(tr('received.look')),
            ),
          FilledButton(onPressed: () => Navigator.pop(c), child: Text(tr('common.ok'))),
        ],
      ),
    );

/// Web addresses in [text] (https only: others are not opened from here).
List<String> linksIn(String text) => {
      for (final m in RegExp(r'https://[^\s<>"\u3000-\u303F\uFF00-\uFFEF\u4E00-\u9FFF]+', caseSensitive: false).allMatches(text))
        m.group(0)!.replaceFirst(RegExp(r"[.,;:!?)\]}']+$"), ''),
    }.take(3).toList();

/// Text that arrived (beta.239): read, copy, keep as a file, open a web
/// address in it. Never put into the clipboard by itself.
Future<void> showIncomingText(BuildContext context, IncomingText t, {required Future<bool> Function(String text) onKeep}) => showDialog<void>(
      context: context,
      builder: (c) {
        void say(String s) => ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(s)));
        return AlertDialog(
          title: Text(tr('incoming.text_from', {'name': t.from.name})),
          content: SizedBox(
            width: double.maxFinite,
            child: SingleChildScrollView(
              child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(color: LrColors.raised, borderRadius: BorderRadius.circular(10)),
                  // A very long one: its beginning (Copy takes all of it).
                  child: SelectableText(t.text.length > 20000 ? '${t.text.substring(0, 20000)}…' : t.text, style: const TextStyle(fontSize: 15, height: 1.45)),
                ),
                for (final l in linksIn(t.text)) ...[
                  const SizedBox(height: 10),
                  Text(l, maxLines: 3, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12.5, color: LrColors.muted)),
                  Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: TextButton.icon(
                      onPressed: () => unawaited(FileOpener.openUrl(l)),
                      icon: const Icon(Icons.open_in_browser_rounded),
                      label: Text(tr('incoming.open_link')),
                    ),
                  ),
                ],
              ]),
            ),
          ),
          actionsOverflowDirection: VerticalDirection.up,
          actions: [
            TextButton(onPressed: () => Navigator.pop(c), child: Text(tr('incoming.close'))),
            TextButton(
              onPressed: () async {
                Navigator.pop(c);
                say(tr(await onKeep(t.text) ? 'ptool.in_myfiles' : 'ptool.failed'));
              },
              child: Text(tr('incoming.keep')),
            ),
            FilledButton(
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: t.text));
                if (c.mounted) Navigator.pop(c);
                say(tr('open.copied'));
              },
              child: Text(tr('ptool.copy')),
            ),
          ],
        );
      },
    );

/// On the home screen while something arrives.
class ReceivingBanner extends StatelessWidget {
  const ReceivingBanner({super.key, required this.server});

  final PhoneServer server;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: server,
      builder: (context, _) {
        final r = server.receiving;
        if (r == null) return const SizedBox.shrink();
        final frac = r.size > 0 ? (r.bytes / r.size).clamp(0.0, 1.0) : null;
        return Padding(
          padding: const EdgeInsets.only(top: 10),
          child: Breathing(
            online: true,
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Row(children: [
                  const Icon(Icons.download_rounded, color: onlineGlow, size: 20),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(tr('received.receiving', {'name': r.from.name, 'done': r.done, 'total': r.total}),
                        style: const TextStyle(fontWeight: FontWeight.w600)),
                  ),
                ]),
                if (r.file != null) ...[
                  const SizedBox(height: 6),
                  Text(r.file!, maxLines: 1, overflow: TextOverflow.ellipsis, style: Theme.of(context).textTheme.bodySmall),
                  const SizedBox(height: 6),
                  LinearProgressIndicator(value: frac, minHeight: 4, borderRadius: BorderRadius.circular(2)),
                ],
              ]),
            ),
          ),
        );
      },
    );
  }
}

/// Flashes until it goes away (the dialog is answered).
class _Flashing extends StatefulWidget {
  const _Flashing({required this.child});

  final Widget child;

  @override
  State<_Flashing> createState() => _FlashingState();
}

class _FlashingState extends State<_Flashing> with SingleTickerProviderStateMixin {
  late final AnimationController _c = AnimationController(vsync: this, duration: const Duration(milliseconds: 600))..repeat(reverse: true);

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FadeTransition(
        opacity: Tween<double>(begin: 0.25, end: 1).animate(_c),
        child: ScaleTransition(scale: Tween<double>(begin: 0.9, end: 1.12).animate(_c), child: widget.child),
      );
}
