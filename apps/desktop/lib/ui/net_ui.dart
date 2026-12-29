// apps/desktop/lib/ui/net_ui.dart
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:localroll_core/localroll_core.dart';

import '../app_services.dart';
import '../l10n/l10n.dart';
import '../services/net_helper.dart';
import '../services/network.dart' show revealInExplorer;
import '../services/pc_owner.dart';
import '../services/win_dialogs.dart';
import 'app_nav.dart';
import 'lr_dialog.dart';
import 'theme.dart';

/// Settings → 联网功能 (beta.203): the network helper — get it (in the
/// browser), install it from the ZIP, its versions, when it went online,
/// on / off, update, remove.
class NetHelperCard extends StatefulWidget {
  const NetHelperCard({super.key, required this.services});

  final AppServices services;

  @override
  State<NetHelperCard> createState() => _NetHelperCardState();
}

class _NetHelperCardState extends State<NetHelperCard> {
  NetHelper get net => widget.services.net;
  bool _busy = false;
  String? _note;

  @override
  void initState() {
    super.initState();
    if (net.enabled) unawaited(net.refresh());
  }

  Future<void> _install() async {
    final ok = await installNetHelper(context, widget.services);
    if (mounted && ok) setState(() => _note = null);
  }

  Future<void> _update() async {
    setState(() {
      _busy = true;
      _note = null;
    });
    try {
      final changed = await net.checkNow();
      _note = [
        if (changed.isNotEmpty) tr('nh.got_new', {'what': changed.join(' · ')}),
        if (netNotIn(net) case final t?) t else if (changed.isEmpty) tr('nh.all_new'),
      ].join('\n');
    } catch (e) {
      _note = tr('nh.failed', {'why': '$e'});
    }
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _remove() async {
    final yes = await showLrDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        content: Text(tr('nh.remove_ask')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: Text(tr('common.cancel'))),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: Text(tr('nh.remove'))),
        ],
      ),
    );
    if (yes == true) await net.uninstall();
  }

  static String _when(int ms) {
    final t = DateTime.fromMillisecondsSinceEpoch(ms);
    final now = DateTime.now();
    final hm = '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
    return t.year == now.year && t.month == now.month && t.day == now.day ? hm : '${t.month}/${t.day} $hm';
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: net,
        builder: (context, _) {
          final small = Theme.of(context).textTheme.bodySmall;
          if (!net.installed) {
            return Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Row(children: [
                  const Icon(Icons.public_rounded),
                  const SizedBox(width: 12),
                  Text(tr('nh.title'), style: const TextStyle(fontWeight: FontWeight.w600)),
                  const Spacer(),
                  Text(tr('nh.not_installed'), style: small),
                ]),
                const SizedBox(height: 8),
                Text(tr('nh.why'), style: small),
                const SizedBox(height: 10),
                Wrap(spacing: 8, runSpacing: 8, children: [
                  OutlinedButton.icon(onPressed: net.openDownloadPage, icon: const Icon(Icons.open_in_new_rounded, size: 18), label: Text(tr('nh.get'))),
                  OutlinedButton.icon(onPressed: _install, icon: const Icon(Icons.folder_zip_outlined, size: 18), label: Text(tr('nh.install'))),
                ]),
              ]),
            );
          }
          return Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 8, 12),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                const Icon(Icons.public_rounded),
                const SizedBox(width: 12),
                Text('${tr('nh.title')} ${net.version ?? ''}', style: const TextStyle(fontWeight: FontWeight.w600)),
                const Spacer(),
                Text(tr('nh.on'), style: small),
                Switch(value: net.enabled, onChanged: (v) => unawaited(net.setEnabled(v).then((_) => v ? net.refresh() : null))),
              ]),
              Text(
                [
                  if (net.ytdlp != null) 'yt-dlp ${net.ytdlp}',
                  if (net.deno != null) 'Deno ${net.deno}',
                  if (net.ytdlp == null) tr('nh.tools_later'),
                ].join(' · '),
                style: small,
              ),
              if (net.recent.isNotEmpty) ...[
                const SizedBox(height: 8),
                Text(tr('nh.recent'), style: const TextStyle(fontSize: 13)),
                for (final r in net.recent.take(6))
                  Text(
                    '${_when((r['t'] as num?)?.toInt() ?? 0)}  ${tr('nh.k_${r['k']}')} · ${r['s']} · ${r['w']}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: small,
                  ),
              ],
              if (net.lastUpdate case (final v, final at))
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(tr('nh.auto_updated', {'v': v, 'when': _when(at.millisecondsSinceEpoch)}), style: small),
                ),
              if (_note != null) Padding(padding: const EdgeInsets.only(top: 6), child: Text(_note!, style: small)),
              const SizedBox(height: 8),
              Wrap(spacing: 8, runSpacing: 8, children: [
                OutlinedButton(onPressed: _busy || !net.enabled ? null : _update, child: Text(_busy ? tr('nh.updating') : tr('nh.check_now'))),
                OutlinedButton(onPressed: () => unawaited(revealInExplorer(net.exe.path)), child: Text(tr('common.show_in_folder'))),
                TextButton(onPressed: _remove, style: TextButton.styleFrom(foregroundColor: LrColors.danger), child: Text(tr('nh.remove'))),
                // Without a network: a ZIP downloaded elsewhere.
                PopupMenuButton<String>(
                  tooltip: '',
                  icon: const Icon(Icons.more_horiz_rounded),
                  onSelected: (_) => unawaited(_install()),
                  itemBuilder: (_) => [PopupMenuItem(value: 'zip', child: Text(tr('nh.from_file')))],
                ),
              ]),
            ]),
          );
        },
      );
}

/// Picks the downloaded Keepnear-Net.zip and installs it. True: installed.
Future<bool> installNetHelper(BuildContext context, AppServices s) async {
  final got = await WinDialogs.pickFiles(title: tr('nh.install'), multiple: false, typeLabel: 'Keepnear-Net.zip', extensions: const ['zip']);
  if (got.isEmpty) return false;
  final err = await s.net.installZip(got.first);
  if (!context.mounted) return err == null;
  ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(err == null ? tr('nh.installed') : tr('nh.install_bad', {'why': err}))));
  return err == null;
}

/// The new version that is there but not put in yet, and why; or null.
String? netNotIn(NetHelper net) {
  final n = net.notIn;
  if (n == null) return null;
  return n.why == null ? tr('nh.waits_in', {'v': n.version}) : tr('nh.not_in', {'v': n.version, 'why': n.why!.split('\n').first});
}

/// The helper ready to use, or the user told how to get it (first use):
/// what it connects to, then get it / install it. True: ready.
Future<bool> ensureNetHelper(BuildContext context, AppServices s) async {
  final net = s.net;
  if (net.enabled) return true;
  if (net.installed) {
    final on = await showLrDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        content: Text(tr('nh.is_off')),
        actions: [
          TextButton(onPressed: () => Navigator.pop(c, false), child: Text(tr('common.cancel'))),
          FilledButton(onPressed: () => Navigator.pop(c, true), child: Text(tr('nh.turn_on'))),
        ],
      ),
    );
    if (on != true) return false;
    await net.setEnabled(true);
    return true;
  }
  final what = await showLrDialog<String>(
    context: context,
    builder: (c) => AlertDialog(
      title: Text(tr('nh.need_title')),
      content: SizedBox(width: 440, child: Text(tr('nh.need_body'))),
      actions: [
        TextButton(onPressed: () => Navigator.pop(c), child: Text(tr('common.cancel'))),
        OutlinedButton(onPressed: () => Navigator.pop(c, 'get'), child: Text(tr('nh.get'))),
        FilledButton(onPressed: () => Navigator.pop(c, 'install'), child: Text(tr('nh.install'))),
      ],
    ),
  );
  if (!context.mounted) return false;
  if (what == 'get') net.openDownloadPage();
  if (what == 'install') return installNetHelper(context, s);
  return false;
}

/// The words of the video window (keepnear-web.exe), as it calls them.
const List<String> _webWords = [
  'address', 'on', 'off', 'again', 'preparing', 'first', 'notworking', 'looking', 'checking', 'renewed', 'stronger', //
  'cannot', 'report', 'reporthint', 'nonet', 'nodownload', 'cannotopen', 'needwebview', 'pick', 'ok',
];

/// The player's 网上视频: video sites without their ads, in the helper's
/// own window. An older helper is brought up to date first.
Future<void> openWebVideo(BuildContext context, AppServices s) async {
  // (Clicked again while it is being got ready.)
  if (_openingWeb) return;
  _openingWeb = true;
  try {
    await _openWebVideo(context, s);
  } finally {
    _openingWeb = false;
  }
}

bool _openingWeb = false;

Future<void> _openWebVideo(BuildContext context, AppServices s) async {
  if (!await ensureNetHelper(context, s) || !context.mounted) return;
  final net = s.net;
  final say = ScaffoldMessenger.maybeOf(context);
  final at = Localizations.localeOf(context);
  final lang = at.languageCode == 'zh' ? (at.scriptCode == 'Hant' ? 'zh-TW' : 'zh-CN') : (at.languageCode == 'en' ? 'en-US' : at.languageCode);
  if (!net.webExe.existsSync()) {
    say?.showSnackBar(SnackBar(content: Text(tr('web.updating')), duration: const Duration(minutes: 2)));
    String? why;
    try {
      await net.checkNow();
      // Something else asked the helper just then: put in after that.
      for (var i = 0; i < 40 && !net.webExe.existsSync() && net.notIn != null && net.notIn!.why == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
    } catch (e) {
      why = '$e';
    }
    say?.hideCurrentSnackBar();
    if (!net.webExe.existsSync()) {
      DiagLog.log('net', 'web video: no window in helper ${net.version}${why == null ? '' : ' ($why)'}');
      say?.showSnackBar(SnackBar(content: Text(netNotIn(net) ?? tr('web.not_updated'))));
      return;
    }
  }
  try {
    await net.openWeb({
      'title': 'Keepnear · ${tr('web.title')}',
      'lang': lang,
      for (final w in _webWords) w: tr('web.$w'),
    });
  } catch (e) {
    DiagLog.log('net', 'web video: $e');
    say?.showSnackBar(SnackBar(content: Text(tr('nh.failed', {'why': '$e'}))));
  }
}

/// What went wrong: in plain words when it is clear (a sign-in is needed, no
/// video there); else the reason, and when yt-dlp / Deno were already the
/// newest, that it is not a matter of versions.
String netFailText(NetError e) {
  final m = e.message.toLowerCase();
  // This PC's own disk, not the site.
  if (RegExp(r'\[(errno (13|28)|winerror (5|112))\]').hasMatch(m)) return tr('wd.local', {'why': e.message});
  if (m.contains('unsupported url') || m.contains('no video')) return tr('wd.none');
  if (!m.contains('not a bot') && RegExp(r'sign in|log ?in|cookies|private video|members-only').hasMatch(m)) return tr('wd.login');
  return e.latest ? tr('nh.failed_latest', {'why': e.message}) : tr('nh.failed', {'why': e.message});
}

/// This PC's owner confirms (Windows Hello / password) before it is opened
/// to the outside; not confirmed: said, and false.
Future<bool> ownerSaysYes([BuildContext? context]) async {
  if (await PcOwner.confirm(tr('away.ask_owner'))) return true;
  final c = context ?? AppNav.instance.navigatorKey.currentContext;
  if (c != null && c.mounted) ScaffoldMessenger.maybeOf(c)?.showSnackBar(SnackBar(content: Text(tr('away.owner_no'))));
  return false;
}

/// "Reach it from outside" on (the helper there, the owner confirming) or
/// off. [context]: null from a corner note.
Future<void> turnOutside(bool on, AppServices s, [BuildContext? context]) async {
  if (on) {
    final c = context ?? AppNav.instance.navigatorKey.currentContext;
    if (c == null || !c.mounted || !await ensureNetHelper(c, s)) return;
    if (!await ownerSaysYes(c.mounted ? c : null)) return;
  }
  await s.net.setOutside(on);
}
