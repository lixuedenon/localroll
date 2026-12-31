// apps/desktop/lib/ui/tools/web_media_page.dart
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:localroll_core/localroll_core.dart';

import '../../app_services.dart';
import '../../l10n/l10n.dart';
import '../../services/bg_tasks.dart';
import '../../services/converter.dart';
import '../../services/net_helper.dart' show NetError;
import '../../services/network.dart' show revealInExplorer;
import '../../services/tool_outputs.dart';
import '../../services/web_downloads.dart';
import '../../services/win_dialogs.dart';
import '../app_nav.dart';
import '../file_drop_zone.dart';
import '../files_view.dart' show openReceivedFile;
import '../format.dart' show formatBytes;
import '../light_look.dart';
import '../net_ui.dart' show ensureNetHelper, netFailText;
import '../send_page.dart' show baseNameOf;
import '../send_paths.dart';
import 'tools.dart';

/// "Download video and audio" (beta.215): paste web addresses, one click
/// for the video or only its sound; videos of this PC dropped here give
/// their sound too; what is going on and what was made below.
class WebMediaPage extends StatefulWidget {
  const WebMediaPage({super.key, required this.services, this.files = const []});

  final AppServices services;

  /// Videos dropped on the tool's tile: their sound at once.
  final List<String> files;

  @override
  State<WebMediaPage> createState() => _WebMediaPageState();
}

class _WebMediaPageState extends State<WebMediaPage> {
  final TextEditingController _text = TextEditingController();
  int _had = 0;

  AppServices get s => widget.services;
  WebDownloads get w => s.web;

  @override
  void initState() {
    super.initState();
    w.shown = true;
    w.openPage = () {
      if (w.shown) return;
      AppNav.instance.navigatorKey.currentState?.push(MaterialPageRoute(builder: (_) => WebMediaPage(services: s)));
    };
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (widget.files.isNotEmpty) {
        _sound(widget.files);
      } else if (s.net.enabled) {
        unawaited(_clipboard());
      }
    });
  }

  @override
  void dispose() {
    w.shown = false;
    _text.dispose();
    super.dispose();
  }

  /// A web address in the clipboard is taken by itself (nothing else is).
  Future<void> _clipboard() async {
    try {
      final t = (await Clipboard.getData(Clipboard.kTextPlain))?.text ?? '';
      final urls = w.fromClipboard(t);
      if (mounted && urls.isNotEmpty) w.add(urls);
    } catch (e) {
      DiagLog.log('net', 'clipboard: $e');
    }
  }

  Future<void> _paste() async {
    final t = (await Clipboard.getData(Clipboard.kTextPlain))?.text ?? '';
    if (mounted) await _take(t);
  }

  Future<void> _take(String text) async {
    final urls = WebDownloads.addressesIn(text);
    if (urls.isEmpty) {
      if (text.trim().isNotEmpty) _say(tr('nh.bad_url'));
      return;
    }
    if (!await ensureNetHelper(context, s) || !mounted) return;
    _text.clear();
    _had = 0;
    w.add(urls.take(30).toList());
  }

  /// Pasted (a lot at once) or Enter: taken. While typing: not yet.
  void _changed(String t) {
    final pasted = t.length - _had >= 10;
    _had = t.length;
    if ((pasted || t.endsWith('\n')) && WebDownloads.addressesIn(t).isNotEmpty) unawaited(_take(t));
  }

  void _say(String t) => ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(t)));

  /// Only the sound of videos on this PC (the converter's queue).
  void _sound(List<String> paths) {
    final ok = [for (final p in paths) if (Tool.videoToAudio.takes(p)) p];
    if (ok.isEmpty) return _say(tr('tool.wrong_files', {'tool': Tool.web.title}));
    for (final p in ok) {
      s.converter.enqueueFile(p, s.settings.webAudio == 'mp3' ? ConvertFormat.mp3 : ConvertFormat.m4a);
    }
  }

  Future<void> _pickVideos() async {
    final got = await WinDialogs.pickFiles(title: Tool.web.title, multiple: true, extensions: Tool.videoToAudio.extensions);
    if (mounted && got.isNotEmpty) _sound(got);
  }

  static String _len(double secs) {
    final t = secs.round();
    String two(int n) => n.toString().padLeft(2, '0');
    final h = t ~/ 3600, m = (t % 3600) ~/ 60;
    return h > 0 ? '$h:${two(m)}:${two(t % 60)}' : '$m:${two(t % 60)}';
  }

  static const _muted = TextStyle(fontSize: 12.5, color: LightLook.muted);

  Widget _choice<T>(String Function(String v) label, T now, List<(T, String)> all, void Function(T v) set) => PopupMenuButton<T>(
        tooltip: '',
        initialValue: now,
        onSelected: (v) => setState(() => set(v)),
        itemBuilder: (_) => [for (final (v, name) in all) PopupMenuItem(value: v, child: Text(name))],
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 6),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Text(label(all.firstWhere((x) => x.$1 == now, orElse: () => all.first).$2), style: const TextStyle(fontSize: 13, color: LightLook.text)),
            const Icon(Icons.arrow_drop_down_rounded, size: 20, color: LightLook.muted),
          ]),
        ),
      );

  Widget _input(bool over) {
    final found = [for (final i in w.items) if (i.audio == null) i];
    final open = [for (final i in found) if (i.state != WebState.failed) i];
    return Container(
      padding: const EdgeInsets.all(18),
      decoration: LightLook.card(),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (!s.net.enabled)
          Padding(
            padding: const EdgeInsets.only(bottom: 14),
            child: Row(children: [
              const Icon(Icons.public_rounded, color: LightLook.amberText, size: 20),
              const SizedBox(width: 10),
              Expanded(child: Text(tr('wd.need'), style: const TextStyle(fontSize: 13, color: LightLook.text))),
              const SizedBox(width: 10),
              FilledButton(onPressed: () => unawaited(ensureNetHelper(context, s)), child: Text(tr('wd.setup'))),
            ]),
          ),
        Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Expanded(
            child: TextField(
              controller: _text,
              autofocus: true,
              minLines: 1,
              maxLines: 5,
              keyboardType: TextInputType.multiline,
              decoration: InputDecoration(hintText: tr('wd.hint'), isDense: true, border: const OutlineInputBorder()),
              onChanged: _changed,
            ),
          ),
          const SizedBox(width: 10),
          OutlinedButton.icon(onPressed: () => unawaited(_paste()), icon: const Icon(Icons.content_paste_rounded, size: 18), label: Text(tr('text.paste'))),
        ]),
        for (final i in found) _foundRow(i),
        const SizedBox(height: 8),
        Wrap(crossAxisAlignment: WrapCrossAlignment.center, spacing: 8, children: [
          _choice<int>(
            (v) => tr('wd.q_video', {'v': v}),
            s.settings.webHeight,
            [(0, tr('nh.best')), (1080, '1080p'), (720, '720p')],
            (v) => unawaited(s.settings.update((x) => x.webHeight = v)),
          ),
          _choice<String>(
            (v) => tr('wd.q_audio', {'v': v}),
            s.settings.webAudio,
            [('mp3', 'MP3'), ('m4a', 'M4A'), ('orig', tr('nh.as_is'))],
            (v) => unawaited(s.settings.update((x) => x.webAudio = v)),
          ),
          if (open.length > 1) ...[
            TextButton.icon(
              onPressed: () {
                for (final i in open) {
                  if (!i.soundOnly) w.start(i, audio: false);
                }
              },
              icon: const Icon(Icons.movie_rounded, size: 18),
              label: Text(tr('wd.all_video')),
            ),
            TextButton.icon(
              onPressed: () {
                for (final i in open) {
                  w.start(i, audio: true);
                }
              },
              icon: const Icon(Icons.music_note_rounded, size: 18),
              label: Text(tr('wd.all_audio')),
            ),
          ],
        ]),
        const SizedBox(height: 10),
        _dropBox(over),
      ]),
    );
  }

  /// An address just taken in: what it is, and the two buttons.
  Widget _foundRow(WebItem i) {
    final failed = i.state == WebState.failed;
    final reading = i.state == WebState.reading;
    final sub = failed
        ? netFailText(i.error!)
        : reading
            ? (i.toolPct >= 0 ? tr('nh.getting_tools', {'n': i.toolPct.round()}) : tr('nh.reading'))
            : ['${i.site}', if (i.seconds > 0) _len(i.seconds), if (i.heights.isNotEmpty) tr('nh.up_to', {'h': i.heights.first})].join(' · ');
    return Container(
      margin: const EdgeInsets.only(top: 12),
      padding: const EdgeInsets.fromLTRB(14, 10, 6, 10),
      decoration: BoxDecoration(color: LightLook.page, borderRadius: BorderRadius.circular(12)),
      child: Row(children: [
        if (reading)
          const SizedBox(width: 22, height: 22, child: Padding(padding: EdgeInsets.all(2), child: CircularProgressIndicator(strokeWidth: 2)))
        else
          Icon(
            failed ? Icons.error_outline_rounded : (i.soundOnly ? Icons.music_note_rounded : Icons.play_circle_outline_rounded),
            size: 24,
            color: failed ? LightLook.red : LightLook.blue,
          ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(i.label, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w600, color: LightLook.text)),
            Text(sub, maxLines: 3, overflow: TextOverflow.ellipsis, style: _muted),
          ]),
        ),
        const SizedBox(width: 10),
        if (failed)
          TextButton(onPressed: () => w.retry(i), child: Text(tr('common.retry')))
        else ...[
          FilledButton.icon(
            onPressed: i.soundOnly ? null : () => w.start(i, audio: false),
            icon: const Icon(Icons.movie_rounded, size: 18),
            label: Text(tr('wd.video')),
          ),
          const SizedBox(width: 8),
          FilledButton.icon(
            onPressed: () => w.start(i, audio: true),
            icon: const Icon(Icons.music_note_rounded, size: 18),
            label: Text(tr('wd.audio')),
          ),
        ],
        _x(() => w.remove(i)),
      ]),
    );
  }

  Widget _x(VoidCallback f) => IconButton(tooltip: tr('common.cancel'), visualDensity: VisualDensity.compact, onPressed: f, icon: const Icon(Icons.close_rounded, size: 18));

  Widget _dropBox(bool over) => InkWell(
        borderRadius: BorderRadius.circular(12),
        onTap: () => unawaited(_pickVideos()),
        child: Container(
          padding: const EdgeInsets.symmetric(vertical: 16, horizontal: 12),
          decoration: BoxDecoration(
            color: over ? const Color(0xFFE6F0FF) : null,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: over ? LightLook.blue : const Color(0xFFCBD5E8), width: over ? 2 : 1),
          ),
          child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
            Icon(Icons.video_file_rounded, size: 20, color: over ? LightLook.blue : LightLook.muted),
            const SizedBox(width: 10),
            Flexible(child: Text(over ? tr('tool.drop') : tr('wd.drop'), style: const TextStyle(fontSize: 13, color: LightLook.muted))),
          ]),
        ),
      );

  Widget _head(String t) => Padding(
        padding: const EdgeInsets.only(bottom: 6),
        child: Text(t, style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: LightLook.text)),
      );

  static String? _stepText(WebItem i) {
    final st = i.step;
    if (st == null) return null;
    final name = tr('wd.step', {'n': st.step, 'all': i.steps, 'what': tr(switch (st.step) { 1 => 'wd.step_read', 2 => 'wd.step_get', _ => 'wd.step_make' })});
    return [
      name,
      if (st.done > 0) st.total > 0 ? '${formatBytes(st.done)} / ${formatBytes(st.total)}' : formatBytes(st.done),
      if (st.speed > 0) '${formatBytes(st.speed)}/s',
      if (st.eta >= 0 && st.done > 0) tr('xfer.left', {'time': _time(st.eta)}),
    ].join(' · ');
  }

  static String _time(int secs) => secs < 60
      ? tr('xfer.secs', {'n': secs < 1 ? 1 : secs})
      : secs < 3600
          ? tr('xfer.mins', {'n': (secs / 60).ceil()})
          : tr('xfer.hours', {'n': (secs / 3600).toStringAsFixed(1)});

  /// Why a download stopped; how far it was, and that this part is kept.
  static String _whyStopped(NetError e) {
    if (!e.kept) return netFailText(e);
    final why = e.network == true ? tr('wd.net_gone') : netFailText(e);
    final at = e.at;
    return '${at == null ? why : tr('wd.stopped_at', {'n': at.floor(), 'why': why})}\n${tr('wd.kept')}';
  }

  /// One line of what is going on. [progress] 0 or less: a moving bar.
  Widget _going({required IconData icon, required String title, String? note, double? progress, bool failed = false, String? retryText, VoidCallback? retry, VoidCallback? cancel}) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(children: [
          Icon(failed ? Icons.error_outline_rounded : icon, size: 22, color: failed ? LightLook.red : LightLook.blue),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(title, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 13.5, color: LightLook.text)),
              if (progress != null)
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: LinearProgressIndicator(value: progress > 0 ? progress.clamp(0, 1).toDouble() : null, minHeight: 4, borderRadius: BorderRadius.circular(4)),
                ),
              if (note != null) Text(note, maxLines: 3, overflow: TextOverflow.ellipsis, style: _muted),
            ]),
          ),
          const SizedBox(width: 12),
          if (progress != null && progress > 0) Text('${(progress * 100).round()}%', style: _muted),
          if (retry != null) TextButton(onPressed: retry, child: Text(retryText ?? tr('common.retry'))),
          if (cancel != null) _x(cancel),
        ]),
      );

  Widget _running() {
    final web = [for (final i in w.items) if (i.audio != null) i];
    final local = [for (final j in s.converter.jobs) if (j.format?.kind == FormatKind.audio && j.state != JobState.done) j];
    if (web.isEmpty && local.isEmpty) return const SizedBox.shrink();
    return Container(
      margin: const EdgeInsets.only(top: 16),
      padding: const EdgeInsets.all(18),
      decoration: LightLook.card(),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        _head(tr('wd.going')),
        for (final i in web)
          _going(
            icon: i.audio! ? Icons.music_note_rounded : Icons.movie_rounded,
            title: i.label,
            failed: i.state == WebState.failed,
            note: i.state == WebState.failed ? _whyStopped(i.error!) : (i.state == WebState.queued ? tr('wd.waiting') : i.task?.note ?? _stepText(i)),
            progress: i.state == WebState.running ? (i.step?.step == 3 ? 0 : i.task?.progress ?? 0) : null,
            retry: i.state == WebState.failed ? () => w.retry(i) : null,
            retryText: i.state == WebState.failed && i.error!.kept ? tr('wd.go_on') : null,
            cancel: () => w.remove(i),
          ),
        for (final j in local)
          _going(
            icon: Icons.music_note_rounded,
            title: baseNameOf(j.path),
            failed: j.state == JobState.failed,
            note: j.state == JobState.failed ? (j.error ?? tr('common.failed')) : (j.state == JobState.queued ? tr('wd.waiting') : null),
            progress: j.state == JobState.running ? j.progress : null,
            cancel: j.state == JobState.running ? null : () => s.converter.drop(j),
          ),
      ]),
    );
  }

  static bool _mine(ToolRecord r) {
    if (r.tool == Tool.web.name) return true;
    final src = r.src;
    return r.tool == 'convert' && src != null && const {'mp3', 'm4a'}.contains(extensionOf(r.out)) && Tool.videoToAudio.takes(src);
  }

  Widget _made() {
    final done = s.tools.items.where(_mine).take(20).toList();
    if (done.isEmpty) return const SizedBox.shrink();
    return Container(
      margin: const EdgeInsets.only(top: 16),
      padding: const EdgeInsets.all(18),
      decoration: LightLook.card(),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        _head(tr('wd.done')),
        for (final r in done) _madeRow(r),
      ]),
    );
  }

  Widget _madeRow(ToolRecord r) {
    final have = File(r.out).existsSync();
    final name = baseNameOf(r.out);
    final sound = const {'mp3', 'm4a', 'opus', 'ogg', 'webm', 'aac', 'wav', 'flac'}.contains(extensionOf(r.out));
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Row(children: [
        Icon(sound ? Icons.music_note_rounded : Icons.movie_rounded, size: 22, color: have ? LightLook.green : LightLook.muted),
        const SizedBox(width: 12),
        Expanded(
          child: Tooltip(
            message: r.out,
            child: Text(
              name,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 13.5, color: have ? LightLook.text : LightLook.muted, decoration: have ? null : TextDecoration.lineThrough),
            ),
          ),
        ),
        const SizedBox(width: 8),
        if (have) ...[
          TextButton.icon(
            onPressed: () => unawaited(openReceivedFile(context, s, r.out)),
            icon: const Icon(Icons.play_arrow_rounded, size: 18),
            label: Text(tr('conv.done_play')),
          ),
          TextButton.icon(
            onPressed: () async {
              final ids = await pickDevices(context, s, count: 1, first: name);
              if (ids != null && ids.isNotEmpty && mounted) await sendPathsTo(context, s, ids, [r.out]);
            },
            icon: const Icon(Icons.send_rounded, size: 18),
            label: Text(tr('tool.send')),
          ),
          IconButton(
            tooltip: tr('common.show_in_folder'),
            visualDensity: VisualDensity.compact,
            onPressed: () => unawaited(revealInExplorer(r.out)),
            icon: const Icon(Icons.folder_open_rounded, size: 18),
          ),
        ],
      ]),
    );
  }

  @override
  Widget build(BuildContext context) => Theme(
        data: LightLook.theme(Theme.of(context)),
        child: Scaffold(
          backgroundColor: LightLook.page,
          appBar: AppBar(
            automaticallyImplyLeading: false,
            backgroundColor: Colors.transparent,
            foregroundColor: LightLook.text,
            title: Text(Tool.web.title),
          ),
          body: FileDropZone(
            onDrop: _sound,
            builder: (context, over) => DecoratedBox(
              decoration: LightLook.wash,
              child: ListView(padding: const EdgeInsets.fromLTRB(28, 8, 28, 28), children: [
                Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 980),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                      ListenableBuilder(listenable: Listenable.merge([w, s.net]), builder: (_, _) => _input(over)),
                      ListenableBuilder(listenable: Listenable.merge([w, s.converter, BgTasks.instance]), builder: (_, _) => _running()),
                      ListenableBuilder(listenable: s.tools, builder: (_, _) => _made()),
                    ]),
                  ),
                ),
              ]),
            ),
          ),
        ),
      );
}
