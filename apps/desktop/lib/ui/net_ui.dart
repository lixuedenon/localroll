// apps/desktop/lib/ui/net_ui.dart
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:localroll_core/localroll_core.dart';

import '../app_services.dart';
import '../l10n/l10n.dart';
import '../services/bg_tasks.dart';
import '../services/library_index.dart';
import '../services/net_helper.dart';
import '../services/network.dart' show revealInExplorer;
import '../services/tool_outputs.dart';
import '../services/win_dialogs.dart';
import 'light_dialog.dart';
import 'lr_dialog.dart';
import 'notices.dart';
import 'player/player_page.dart' show openInPlayer;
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
      _note = changed.isEmpty ? tr('nh.all_new') : tr('nh.got_new', {'what': changed.join(' · ')});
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

/// 文件转换 → 从网址, and the player's 打开网址 ([forPlayer]: a video,
/// downloaded first, then played; afterwards: keep it or delete it).
Future<void> openFromWeb(BuildContext context, AppServices s, {bool forPlayer = false}) async {
  if (!await ensureNetHelper(context, s)) return;
  if (!context.mounted) return;
  final choice = await showLrDialog<_WebChoice>(
    context: context,
    builder: (_) => _WebDialog(services: s, forPlayer: forPlayer),
  );
  if (choice == null || !context.mounted) return;
  final String dir;
  if (forPlayer) {
    dir = '${s.settings.dataDir.path}${Platform.pathSeparator}net-watch';
  } else {
    dir = toolsFolderOf(s) ?? '${Directory.systemTemp.path}${Platform.pathSeparator}Keepnear';
  }
  Directory(dir).createSync(recursive: true);
  final ffmpeg = s.ffmpeg.ffmpeg ?? '';
  int? callId;
  String? path;
  try {
    path = await BgTasks.instance.run<String>(
      title: tr('nh.task', {'title': choice.title}),
      job: (t) async {
        t.cancellable(() {
          final id = callId;
          if (id != null) unawaited(s.net.cancel(id));
        });
        // No word from the helper for 2 minutes: said on the card (it can
        // still be cancelled).
        Timer? quiet;
        void heard() {
          quiet?.cancel();
          if (t.still) {
            t.still = false;
            t.note = null;
          }
          quiet = Timer(const Duration(minutes: 2), () => t.waitForUser(tr('nh.stuck')));
        }

        heard();
        try {
          final r = await s.net.call(
            'fetch',
            {'url': choice.url, 'what': choice.audio ? 'audio' : 'video', 'fmt': choice.fmt, 'height': choice.height, 'dir': dir, 'ffmpeg': ffmpeg},
            (pct, text) {
              heard();
              t.setProgress(pct / 100);
            },
            (id) => callId = id,
          );
          return '${r['path']}';
        } finally {
          quiet?.cancel();
        }
      },
    );
  } on NetError catch (e) {
    if (!e.cancelled && context.mounted) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(netFailText(e))));
    }
    return;
  } catch (e) {
    DiagLog.log('net', 'fetch: $e');
    return;
  }
  if (path == null) return;
  DiagLog.log('net', 'got ${path.split(Platform.pathSeparator).last}');
  if (!forPlayer) {
    await s.tools.saved([path], tool: 'web');
    Notices.current?.showMade([path], const []);
    return;
  }
  if (!context.mounted) return;
  await openInPlayer(context, s, [path]);
  if (!context.mounted || !File(path).existsSync()) return;
  final keep = await showLrDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (c) => AlertDialog(
      content: Text(tr('nh.keep_ask', {'name': path!.split(Platform.pathSeparator).last})),
      actions: [
        TextButton(onPressed: () => Navigator.pop(c, false), child: Text(tr('nh.delete_it'))),
        FilledButton(onPressed: () => Navigator.pop(c, true), child: Text(tr('nh.keep_it'))),
      ],
    ),
  );
  try {
    if (keep == true) {
      final tools = toolsFolderOf(s);
      if (tools != null) {
        Directory(tools).createSync(recursive: true);
        final to = LibraryIndex.uniquePath(tools, path.split(Platform.pathSeparator).last);
        try {
          await File(path).rename(to);
        } catch (_) {
          await File(path).copy(to); // another drive
          await File(path).delete();
        }
        await s.tools.saved([to], tool: 'web');
      }
    } else {
      await File(path).delete();
    }
  } catch (e) {
    DiagLog.log('net', 'keep / delete: $e');
  }
}

class _WebChoice {
  _WebChoice(this.url, this.title, {required this.audio, required this.fmt, required this.height});
  final String url;
  final String title;
  final bool audio;
  final String fmt;
  final int height;
}

class _WebDialog extends StatefulWidget {
  const _WebDialog({required this.services, required this.forPlayer});

  final AppServices services;
  final bool forPlayer;

  @override
  State<_WebDialog> createState() => _WebDialogState();
}

class _WebDialogState extends State<_WebDialog> {
  final TextEditingController _url = TextEditingController();
  bool _reading = false;
  String? _error;
  String? _readUrl;
  String? _title, _site;
  double _secs = 0;
  List<int> _heights = const [];
  late bool _audio = !widget.forPlayer;
  String _fmt = 'mp3';
  int _height = 1080;
  double _toolPct = -1;

  @override
  void dispose() {
    _url.dispose();
    super.dispose();
  }

  Future<void> _read() async {
    final url = _url.text.trim();
    if (!url.startsWith('http://') && !url.startsWith('https://')) {
      setState(() => _error = tr('nh.bad_url'));
      return;
    }
    setState(() {
      _reading = true;
      _error = null;
      _title = null;
      _toolPct = -1;
    });
    try {
      final r = await widget.services.net.call('probe', {'url': url}, (pct, text) {
        if (mounted && text != '') setState(() => _toolPct = pct);
      });
      _readUrl = url;
      _title = '${r['title']}';
      _site = '${r['site']}';
      _secs = (r['seconds'] as num?)?.toDouble() ?? 0;
      _heights = [for (final h in (r['heights'] as List? ?? const [])) (h as num).toInt()];
      if (_heights.isEmpty) _audio = true;
    } catch (e) {
      _error = e is NetError ? netFailText(e) : tr('nh.failed', {'why': '$e'});
    }
    if (mounted) setState(() => _reading = false);
  }

  String _len(double s) {
    final t = s.round();
    final h = t ~/ 3600, m = (t % 3600) ~/ 60, sec = t % 60;
    return h > 0 ? '$h:${m.toString().padLeft(2, '0')}:${sec.toString().padLeft(2, '0')}' : '$m:${sec.toString().padLeft(2, '0')}';
  }

  Widget _chips<T>(T now, List<(T, String)> all, void Function(T) set) => Wrap(spacing: 6, children: [
        for (final (v, label) in all)
          ChoiceChip(label: Text(label, style: const TextStyle(fontSize: 12.5)), selected: now == v, visualDensity: VisualDensity.compact, onSelected: (_) => setState(() => set(v))),
      ]);

  @override
  Widget build(BuildContext context) {
    final small = Theme.of(context).textTheme.bodySmall;
    final ready = _title != null && _readUrl == _url.text.trim();
    final maxH = _heights.isEmpty ? 0 : _heights.first;
    return LightDialog(
      icon: Icons.link_rounded,
      title: widget.forPlayer ? tr('nh.open_url') : tr('nh.from_url'),
      width: 560,
      actions: [
        TextButton(onPressed: () => Navigator.pop(context), child: Text(tr('common.cancel'))),
        FilledButton.icon(
          onPressed: !ready
              ? null
              : () => Navigator.pop(
                    context,
                    _WebChoice(_readUrl!, _title!, audio: _audio, fmt: _audio ? _fmt : 'mp4', height: _audio ? 0 : _height),
                  ),
          icon: const Icon(Icons.download_rounded, size: 18),
          label: Text(widget.forPlayer ? tr('nh.get_and_play') : tr('nh.start')),
        ),
      ],
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          Expanded(
            child: TextField(
              controller: _url,
              autofocus: true,
              decoration: InputDecoration(hintText: tr('nh.url_hint'), isDense: true),
              onSubmitted: (_) => unawaited(_read()),
              onChanged: (_) => setState(() {}),
            ),
          ),
          const SizedBox(width: 8),
          OutlinedButton(onPressed: _reading ? null : () => unawaited(_read()), child: Text(tr('nh.read'))),
        ]),
        if (_reading)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: Row(children: [
              const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
              const SizedBox(width: 10),
              Expanded(child: Text(_toolPct >= 0 ? tr('nh.getting_tools', {'n': _toolPct.round()}) : tr('nh.reading'), style: small)),
            ]),
          ),
        if (_error != null) Padding(padding: const EdgeInsets.only(top: 10), child: Text(_error!, style: const TextStyle(color: LrColors.danger, fontSize: 13))),
        if (ready) ...[
          const SizedBox(height: 14),
          Row(children: [
            Container(
              width: 96,
              height: 54,
              decoration: BoxDecoration(color: LrColors.raised, borderRadius: BorderRadius.circular(8)),
              child: Icon(_heights.isEmpty ? Icons.music_note_rounded : Icons.play_circle_outline_rounded, color: LrColors.muted),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(_title!, maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600)),
                Text(['$_site', if (_secs > 0) _len(_secs), if (maxH > 0) tr('nh.up_to', {'h': maxH})].join(' · '), style: small),
              ]),
            ),
          ]),
          const SizedBox(height: 14),
          if (!widget.forPlayer) ...[
            _chips<bool>(_audio, [(true, tr('nh.audio_only')), if (_heights.isNotEmpty) (false, tr('nh.video_mp4'))], (v) => _audio = v),
            const SizedBox(height: 8),
          ],
          if (_audio)
            _chips<String>(_fmt, [('mp3', 'MP3'), ('m4a', 'M4A'), ('orig', tr('nh.as_is'))], (v) => _fmt = v)
          else
            _chips<int>(_height, [(0, tr('nh.best')), if (maxH >= 1080) (1080, '1080p'), (720, '720p')], (v) => _height = v),
          if (_audio && _fmt == 'orig') Padding(padding: const EdgeInsets.only(top: 6), child: Text(tr('nh.as_is_note'), style: small)),
        ],
      ]),
    );
  }
}

/// What went wrong, and when yt-dlp / Deno were already the newest: that
/// it is not a matter of versions (the site or the address).
String netFailText(NetError e) => e.latest ? tr('nh.failed_latest', {'why': e.message}) : tr('nh.failed', {'why': e.message});

/// How to open the port in the router by hand.
Future<void> showOutsideSteps(BuildContext context, NetHelper net) async {
  final o = net.outside;
  final port = net.outsidePort;
  final lan = o['lan'] as String?;
  await showLrDialog<void>(
    context: context,
    builder: (c) => AlertDialog(
      title: Text(tr('nh.steps_title')),
      content: SizedBox(
        width: 480,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // What the router's device list calls this PC (its Windows
            // name, not the Keepnear name) and its home address (beta.208).
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              margin: const EdgeInsets.only(bottom: 12),
              decoration: BoxDecoration(color: Theme.of(c).colorScheme.primaryContainer, borderRadius: BorderRadius.circular(8)),
              child: SelectableText(
                '${tr('nh.one_port')}\n\n${tr('nh.steps_pc', {'host': Platform.localHostname, 'lan': lan ?? '?', 'port': port})}',
                style: TextStyle(height: 1.5, fontWeight: FontWeight.w600, color: Theme.of(c).colorScheme.onPrimaryContainer),
              ),
            ),
            SelectableText(tr('nh.steps_body', {'port': port, 'pc': Platform.localHostname, 'lan': lan ?? '?'}), style: const TextStyle(height: 1.6)),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => unawaited(Process.start('cmd', ['/c', 'start', '', 'http://192.168.1.254'])),
          child: const Text('192.168.1.254'),
        ),
        TextButton(
          onPressed: () => unawaited(Process.start('cmd', ['/c', 'start', '', 'http://192.168.1.1'])),
          child: const Text('192.168.1.1'),
        ),
        FilledButton(onPressed: () => Navigator.pop(c), child: Text(tr('common.ok'))),
      ],
    ),
  );
}

/// Settings → 联网功能 → 在外面也能连 (beta.206): paired phones away
/// from home reach this PC through the network helper.
class OutsideCard extends StatefulWidget {
  const OutsideCard({super.key, required this.services});

  final AppServices services;

  @override
  State<OutsideCard> createState() => _OutsideCardState();
}

class _OutsideCardState extends State<OutsideCard> {
  NetHelper get net => widget.services.net;
  bool _busy = false;

  Future<void> _toggle(bool on) async {
    if (on && !await ensureNetHelper(context, widget.services)) return;
    setState(() => _busy = true);
    await net.setOutside(on);
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _steps() => showOutsideSteps(context, net);

  static String _hm(DateTime t) => '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

  Widget _line(bool ok, String text, {Widget? trailing}) => Padding(
        padding: const EdgeInsets.only(top: 4),
        child: Row(children: [
          Icon(ok ? Icons.check_circle_rounded : Icons.error_outline_rounded, size: 17, color: ok ? LrColors.verified : LrColors.safelight),
          const SizedBox(width: 8),
          Flexible(child: Text(text, style: const TextStyle(fontSize: 13))),
          ?trailing,
        ]),
      );

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: net,
        builder: (context, _) {
          final small = Theme.of(context).textTheme.bodySmall;
          final on = net.outsideOn;
          final o = net.outside;
          final listening = o['listening'] == true;
          final pub = o['public'] as String?;
          final upnpOk = o['upnp'] == 'ok';
          return Padding(
            padding: const EdgeInsets.fromLTRB(16, 10, 8, 12),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                const Icon(Icons.travel_explore_rounded),
                const SizedBox(width: 12),
                Text(tr('nh.out_title'), style: const TextStyle(fontWeight: FontWeight.w600)),
                const Spacer(),
                if (_busy) const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
                Switch(value: on, onChanged: _busy ? null : (v) => unawaited(_toggle(v))),
              ]),
              Text(tr('nh.out_why'), style: small),
              if (on) ...[
                const SizedBox(height: 6),
                if (o['error'] != null || o['listenError'] != null)
                  _line(false, tr('nh.failed', {'why': '${o['error'] ?? o['listenError']}'}))
                else ...[
                  _line(listening && pub != null, pub == null ? tr('nh.out_no_public') : tr('nh.out_public', {'ip': pub, 'port': net.outsidePort})),
                  _line(
                    upnpOk,
                    upnpOk ? tr('nh.out_upnp_ok') : tr('nh.out_upnp_no'),
                    trailing: upnpOk ? null : TextButton(onPressed: _steps, child: Text(tr('nh.out_steps'))),
                  ),
                  _line(true, tr('nh.out_test')),
                ],
                // Which devices may (default: yes, once they have their
                // certificate — they send it at home by themselves).
                const SizedBox(height: 8),
                Text(tr('nh.out_devices'), style: const TextStyle(fontSize: 13)),
                for (final d in widget.services.settings.trusted.values.where((d) => d.secure && !isDesktopPlatform(d.platform)))
                  Row(children: [
                    Checkbox(
                      value: d.outsideCert != null && d.outsideOn,
                      onChanged: d.outsideCert == null ? null : (v) => unawaited(net.allowFromOutside(d, v == true)),
                    ),
                    Flexible(child: Text(d.name, style: const TextStyle(fontSize: 13))),
                    if (d.outsideCert == null) ...[
                      const SizedBox(width: 8),
                      Flexible(child: Text(tr('nh.out_needs_home'), style: small)),
                    ],
                  ]),
                if (net.outsideEvents.isNotEmpty) ...[
                  const SizedBox(height: 8),
                  Text(tr('nh.out_recent'), style: const TextStyle(fontSize: 13)),
                  for (final (t, what) in net.outsideEvents.take(6))
                    Text('${_hm(t)}  ${what == '!brake' ? tr('nh.out_braked') : what}', style: small),
                ],
              ],
            ]),
          );
        },
      );
}
