// apps/mobile/lib/ui/new_phone_page.dart
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:localroll_core/localroll_core.dart';

import '../l10n/l10n.dart';
import '../services/background_transfer.dart';
import '../services/desktop_client.dart';
import '../services/discovery.dart';
import '../services/mobile_settings.dart';
import '../services/phone_extras.dart';
import '../services/phone_mover.dart';
import '../services/phone_restore.dart';
import 'cleanup_page.dart' show formatSize;
import 'connect_page.dart';
import 'meet_phone.dart';
import 'send_flow.dart' show okOnMobileData;
import 'theme.dart';
import 'waiting_box.dart';

const _ok = Color(0xFF12A35F);

String _nameOf(Extra e) => tr(switch (e) { Extra.contacts => 'np.contacts', Extra.calendar => 'np.calendar', _ => 'np.reminders' });
IconData _iconOf(Extra e) => switch (e) { Extra.contacts => Icons.contacts_rounded, Extra.calendar => Icons.calendar_month_rounded, _ => Icons.checklist_rounded };

/// "New phone, whole backup" (beta.252): straight to another phone, or kept
/// on the PC and brought back from there.
class NewPhonePage extends StatelessWidget {
  const NewPhonePage({super.key, required this.settings, required this.discovery});

  final MobileSettings settings;
  final DesktopDiscovery discovery;

  void _go(BuildContext context, Widget page) => unawaited(Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page)));

  Future<void> _move(BuildContext context) async {
    final phone = await showModalBottomSheet<NearbyPhone>(context: context, showDragHandle: true, isScrollControlled: true, builder: (c) => _PickPhone(discovery: discovery));
    if (phone == null || !context.mounted) return;
    final room = await readyToMove(context, settings, phone);
    if (room == null || !context.mounted) return;
    _go(context, WholePhonePage(mover: PhoneMover(settings: settings, discovery: discovery, phone: phone)..room = room));
  }

  PairedDesktop? _pc(BuildContext context) {
    final pc = settings.current;
    if (pc == null) _go(context, ConnectPage(settings: settings, discovery: discovery));
    return pc;
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: Text(tr('np.title'))),
        body: ListenableBuilder(
          listenable: settings,
          builder: (context, _) {
            final pc = settings.current;
            final last = pc == null ? 0 : settings.wholeBackup(pc.id);
            return ListView(padding: const EdgeInsets.all(16), children: [
              _Choice(
                icon: Icons.phonelink_ring_rounded,
                title: tr('np.move'),
                sub: tr('np.move_sub'),
                onTap: () => unawaited(_move(context)),
              ),
              _Choice(
                icon: Icons.backup_rounded,
                title: tr('np.backup'),
                sub: last == 0
                    ? tr('np.backup_sub')
                    : tr('np.backup_last', {'day': MaterialLocalizations.of(context).formatMediumDate(DateTime.fromMillisecondsSinceEpoch(last)), 'pc': pc!.name}),
                onTap: () {
                  final d = _pc(context);
                  if (d != null) _go(context, WholePhonePage(mover: PhoneMover(settings: settings, discovery: discovery, pc: d)));
                },
              ),
              _Choice(
                icon: Icons.settings_backup_restore_rounded,
                title: tr('np.restore'),
                sub: tr('np.restore_sub'),
                onTap: () {
                  final d = _pc(context);
                  if (d != null) _go(context, RestorePage(settings: settings, discovery: discovery, pc: d));
                },
              ),
              const SizedBox(height: 8),
              Text(tr('np.not_possible'), style: Theme.of(context).textTheme.bodySmall),
            ]);
          },
        ),
      );
}

class _Choice extends StatelessWidget {
  const _Choice({required this.icon, required this.title, required this.sub, required this.onTap});

  final IconData icon;
  final String title, sub;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Card(
        margin: const EdgeInsets.only(bottom: 12),
        clipBehavior: Clip.antiAlias,
        child: ListTile(
          contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
          leading: Icon(icon, size: 32, color: LrColors.safelight),
          title: Text(title, style: const TextStyle(fontWeight: FontWeight.w700, fontSize: 16.5)),
          subtitle: Padding(padding: const EdgeInsets.only(top: 4), child: Text(sub)),
          trailing: const Icon(Icons.chevron_right_rounded),
          onTap: onTap,
        ),
      );
}

/// Is it that phone, and does it know how? The room there (-1: not said);
/// null: no, and it was said why.
Future<int?> readyToMove(BuildContext context, MobileSettings settings, NearbyPhone phone) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  void say(String t) => messenger?.showSnackBar(SnackBar(content: Text(t), duration: const Duration(seconds: 6)));
  if (!await meetPhone(context, settings, phone)) return null;
  DesktopClient? c;
  try {
    c = await connectToPhone(settings, phone);
    if (c == null) throw const FormatException();
    return await c.moveRoom();
  } on LrHttpException catch (e) {
    say(e.status == 404 ? tr('meet.old', {'name': phone.name}) : e.message);
  } catch (_) {
    say(tr('send.phone_gone', {'name': phone.name}));
  } finally {
    c?.close();
  }
  return null;
}

class _PickPhone extends StatelessWidget {
  const _PickPhone({required this.discovery});

  final DesktopDiscovery discovery;

  @override
  Widget build(BuildContext context) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
          child: ListenableBuilder(
            listenable: discovery,
            builder: (context, _) => Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Text(tr('np.to_which'), style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 6),
              Text(tr('np.open_there'), style: Theme.of(context).textTheme.bodySmall),
              const SizedBox(height: 10),
              for (final p in discovery.phones)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(p.platform == 'android' ? Icons.phone_android_rounded : Icons.phone_iphone_rounded, size: 30),
                  title: Text(p.name),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: () => Navigator.pop(context, p),
                ),
              if (discovery.phones.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 20),
                  child: Row(children: [
                    const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2)),
                    const SizedBox(width: 12),
                    Expanded(child: Text(tr('np.searching'))),
                  ]),
                ),
            ]),
          ),
        ),
      );
}

Widget _row(BuildContext context, IconData icon, String title, String sub, {bool? on, ValueChanged<bool>? onTick, Widget? trailing, Color? color}) => ListTile(
      contentPadding: EdgeInsets.zero,
      leading: Icon(icon, color: color),
      title: Text(title),
      subtitle: sub.isEmpty ? null : Text(sub),
      trailing: trailing ?? (on == null ? null : Checkbox(value: on, onChanged: onTick == null ? null : (v) => onTick(v ?? false))),
      onTap: on == null || onTick == null ? null : () => onTick(!on),
    );

/// The button at the bottom, above what the phone itself has there.
class _Bottom extends StatelessWidget {
  const _Bottom({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 12),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: children),
        ),
      );
}

Widget _stepRow(BuildContext context, String title, String sub, {required bool done, required bool now}) => Padding(
      padding: const EdgeInsets.symmetric(vertical: 7),
      child: Row(children: [
        SizedBox(
          width: 24,
          height: 24,
          child: done
              ? const Icon(Icons.check_circle_rounded, color: _ok)
              : now
                  ? const Padding(padding: EdgeInsets.all(3), child: CircularProgressIndicator(strokeWidth: 2.5))
                  : const Icon(Icons.radio_button_unchecked_rounded, color: LrColors.muted),
        ),
        const SizedBox(width: 12),
        Expanded(child: Text(title, style: TextStyle(fontWeight: now ? FontWeight.w700 : null))),
        const SizedBox(width: 8),
        Text(sub, style: Theme.of(context).textTheme.bodySmall),
      ]),
    );

String? _stayText(BackgroundMode m) => switch (m) {
      BackgroundMode.service || BackgroundMode.continued => tr('transfer.background_ok'),
      BackgroundMode.short => tr('transfer.keep_open'),
      _ => null,
    };

/// This whole phone, to another one or to the PC.
class WholePhonePage extends StatefulWidget {
  const WholePhonePage({super.key, required this.mover});

  final PhoneMover mover;

  @override
  State<WholePhonePage> createState() => _WholePhonePageState();
}

class _WholePhonePageState extends State<WholePhonePage> with WidgetsBindingObserver {
  PhoneMover get m => widget.mover;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    unawaited(m.look());
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState s) {
    if (s == AppLifecycleState.resumed) unawaited(m.lookAgain());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  Future<void> _start() async {
    if (m.pc case final pc?) {
      if (!await okOnMobileData(context, m.settings, pc, what: tr('np.backup'), onlyPhotos: false)) return;
    }
    await m.run();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: m,
        builder: (context, _) {
          final busy = m.state == MoveState.running;
          return PopScope(
            canPop: !busy,
            child: Scaffold(
              appBar: AppBar(title: Text(m.phone == null ? tr('np.backup') : tr('np.move_to', {'name': m.targetName})), automaticallyImplyLeading: !busy),
              body: switch (m.state) { MoveState.ready => _choose(context), MoveState.running => _going(context), _ => _over(context) },
            ),
          );
        },
      );

  Widget _choose(BuildContext context) {
    final full = m.room >= 0 && m.bytes > m.room;
    final useless = m.useless;
    String countOf(Extra e) => switch (m.access[e]) {
          ExtraAccess.yes => e == Extra.contacts ? tr('np.people', {'n': m.counts[e] ?? 0}) : tr('np.entries', {'n': m.counts[e] ?? 0}),
          ExtraAccess.no => tr('np.allow_in_settings'),
          _ => tr('np.will_ask'),
        };
    return Column(children: [
      Expanded(
        child: ListView(padding: const EdgeInsets.fromLTRB(20, 8, 20, 8), children: [
          Text(m.phone == null ? tr('np.backup_to', {'pc': m.targetName}) : (m.room < 0 ? tr('np.move_note') : '${tr('np.room', {'size': formatSize(m.room)})}\n${tr('np.move_note')}'),
              style: Theme.of(context).textTheme.bodySmall),
          const SizedBox(height: 6),
          _row(
            context,
            Icons.photo_library_rounded,
            tr('np.photos'),
            [
              if (m.looking && m.assets.isEmpty) tr('np.counting') else tr('np.items_size', {'n': m.assets.length, 'size': formatSize(m.photoBytes)}),
              if (m.there > 0) tr('np.there_already', {'n': m.there}),
            ].join('\n'),
            on: m.photos,
            onTick: (v) => setState(() => m.photos = v),
          ),
          for (final e in Extra.values)
            if (m.access[e] != ExtraAccess.none) _row(context, _iconOf(e), _nameOf(e), countOf(e), on: m.wanted.contains(e), onTick: (v) => unawaited(m.want(e, v))),
          _row(
            context,
            Icons.folder_rounded,
            tr('np.files'),
            m.folders.isEmpty ? tr('np.files_hint') : tr('np.items_size', {'n': m.fileCount, 'size': formatSize(m.fileBytes)}),
            trailing: TextButton(onPressed: () => unawaited(m.addFolder()), child: Text(tr(m.folders.isEmpty ? 'np.pick_folder' : 'np.another_folder'))),
          ),
          for (final (f, l) in m.folders)
            Padding(
              padding: const EdgeInsetsDirectional.only(start: 40),
              child: Row(children: [
                Expanded(child: Text(l == null ? '${f.name}\n${tr('np.folder_gone')}' : f.name, style: TextStyle(color: l == null ? LrColors.danger : null))),
                IconButton(tooltip: tr('np.drop_folder'), onPressed: () => unawaited(m.dropFolder(f)), icon: const Icon(Icons.close_rounded, size: 20)),
              ]),
            ),
          if (useless.isNotEmpty)
            _row(context, Icons.warning_amber_rounded, tr('np.useless', {'n': useless.length}), tr('np.useless_how'),
                color: LrColors.safelight, trailing: TextButton(onPressed: () => _showUseless(context, [for (final f in useless) f.name]), child: Text(tr('np.look')))),
          if (full)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Text(tr('np.no_room', {'size': formatSize(m.bytes - m.room)}), style: const TextStyle(color: LrColors.danger)),
            ),
        ]),
      ),
      _Bottom(children: [
        FilledButton(
          onPressed: m.looking || full ? null : () => unawaited(_start()),
          child: Padding(padding: const EdgeInsets.symmetric(vertical: 8), child: Text(tr(m.phone == null ? 'np.start_backup' : 'np.start_move'))),
        ),
      ]),
    ]);
  }

  void _showUseless(BuildContext context, List<String> names) => unawaited(showDialog<void>(
        context: context,
        builder: (c) => AlertDialog(
          title: Text(tr('np.useless', {'n': names.length})),
          content: SizedBox(
            width: double.maxFinite,
            child: ListView(shrinkWrap: true, children: [for (final n in names.take(500)) Padding(padding: const EdgeInsets.symmetric(vertical: 4), child: Text(n))]),
          ),
          actions: [TextButton(onPressed: () => Navigator.pop(c), child: Text(tr('files.close')))],
        ),
      ));

  Widget _going(BuildContext context) {
    final up = m.uploader, s = m.sender;
    final files = m.filesDone + (m.step == MoveStep.files && s != null ? s.done + s.skipped : 0);
    final all = (m.photos ? m.assets.length : 0) + m.fileCount;
    final done = m.photosDone + files;
    final stay = _stayText(m.backgroundMode);
    return Column(children: [
      Expanded(
        child: ListView(padding: const EdgeInsets.all(20), children: [
          Text(tr(m.phone == null ? 'np.backing_up' : 'np.moving', {'name': m.targetName}), style: Theme.of(context).textTheme.titleLarge),
          const SizedBox(height: 16),
          LinearProgressIndicator(value: all == 0 || done == 0 ? null : (done / all).clamp(0.0, 1.0), minHeight: 6, borderRadius: BorderRadius.circular(3)),
          const SizedBox(height: 10),
          if (up?.current case final it?) Text(it.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: Theme.of(context).textTheme.bodySmall) else if (s?.current case final n?) Text(n, maxLines: 1, overflow: TextOverflow.ellipsis, style: Theme.of(context).textTheme.bodySmall),
          if (m.step == MoveStep.extras && m.phone != null && s != null)
            Padding(padding: const EdgeInsets.only(top: 6), child: Text(tr('np.accept_there', {'name': m.targetName}), style: const TextStyle(fontWeight: FontWeight.w700))),
          const SizedBox(height: 10),
          if (m.waiting) WaitingBox(name: m.targetName, done: done, left: all - done, onRetry: m.retryNow, onStop: m.cancel),
          _stepRow(context, tr('np.extras'), '', done: m.finished.contains(MoveStep.extras), now: m.step == MoveStep.extras),
          if (m.photos)
            _stepRow(context, tr('np.photos'), '${m.photosDone} / ${m.assets.length}', done: m.finished.contains(MoveStep.photos), now: m.step == MoveStep.photos && !m.finished.contains(MoveStep.photos)),
          if (m.fileCount > 0) _stepRow(context, tr('np.files'), '$files / ${m.fileCount}', done: m.finished.contains(MoveStep.files), now: m.step == MoveStep.files),
          if (stay != null) Padding(padding: const EdgeInsets.only(top: 12), child: Text(stay, style: Theme.of(context).textTheme.bodySmall)),
          Padding(padding: const EdgeInsets.only(top: 6), child: Text(tr('np.plug_in'), style: Theme.of(context).textTheme.bodySmall)),
        ]),
      ),
      if (!m.waiting) _Bottom(children: [OutlinedButton(onPressed: m.cancel, child: Text(tr('transfer.stop_now')))]),
    ]);
  }

  Widget _over(BuildContext context) {
    final ok = m.state == MoveState.done;
    final notSent = [...m.useless.map((f) => f.name), ...m.unread];
    return Column(children: [
      Expanded(
        child: ListView(padding: const EdgeInsets.all(20), children: [
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: Icon(ok ? Icons.check_circle_rounded : Icons.pause_circle_outline_rounded, size: 44, color: ok ? _ok : LrColors.safelight),
          ),
          const SizedBox(height: 10),
          Text(ok ? tr(m.phone == null ? 'np.backed_up' : 'np.moved', {'name': m.targetName}) : tr('files.stopped'), style: Theme.of(context).textTheme.titleLarge),
          if (m.error != null) Padding(padding: const EdgeInsets.only(top: 8), child: Text(m.error!)),
          const SizedBox(height: 12),
          if (m.finished.contains(MoveStep.extras))
            for (final e in Extra.values)
              if (m.wanted.contains(e) && m.access[e] == ExtraAccess.yes)
                _stepRow(context, _nameOf(e), e == Extra.contacts ? tr('np.people', {'n': m.counts[e] ?? 0}) : tr('np.entries', {'n': m.counts[e] ?? 0}), done: true, now: false),
          if (m.photos) _stepRow(context, tr('np.photos'), '${m.photosDone} / ${m.assets.length}', done: m.finished.contains(MoveStep.photos), now: false),
          if (m.fileCount > 0) _stepRow(context, tr('np.files'), '${m.filesDone} / ${m.fileCount}', done: m.finished.contains(MoveStep.files), now: false),
          const SizedBox(height: 10),
          if (m.photosFailed > 0) Text(tr('np.photos_failed', {'n': m.photosFailed}), style: const TextStyle(color: LrColors.danger)),
          if (notSent.isNotEmpty)
            Row(children: [
              Expanded(child: Text(tr('np.not_sent', {'n': notSent.length}))),
              TextButton(onPressed: () => _showUseless(context, notSent), child: Text(tr('np.look'))),
            ]),
          if (ok) Padding(padding: const EdgeInsets.only(top: 8), child: Text(tr(m.phone == null ? 'np.backed_up_note' : 'np.nothing_deleted'), style: Theme.of(context).textTheme.bodySmall)),
        ]),
      ),
      _Bottom(children: [
        if (!ok || m.photosFailed > 0) FilledButton(onPressed: () => unawaited(_start()), child: Text(tr('np.go_on'))),
        const SizedBox(height: 8),
        OutlinedButton(onPressed: () => Navigator.of(context).pop(ok), child: Text(tr(ok ? 'common.ok' : 'files.close'))),
      ]),
    ]);
  }
}

/// The backup of a phone back into this one.
class RestorePage extends StatefulWidget {
  const RestorePage({super.key, required this.settings, required this.discovery, required this.pc, this.only});

  final MobileSettings settings;
  final DesktopDiscovery discovery;
  final PairedDesktop pc;

  /// This one (asked about on Home); null: choose.
  final PhoneBackupInfo? only;

  @override
  State<RestorePage> createState() => _RestorePageState();
}

class _RestorePageState extends State<RestorePage> {
  List<(PhoneBackupInfo, bool)>? _list;
  String? _error;
  PhoneRestore? _r;
  bool _asking = false;

  @override
  void initState() {
    super.initState();
    if (widget.only case final i?) {
      WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_take(i)));
    } else {
      unawaited(_look());
    }
  }

  @override
  void dispose() {
    _r?.dispose();
    super.dispose();
  }

  String _say(Object e) => e is LrHttpException
      ? (e.status == 404 ? tr('np.pc_old', {'name': widget.pc.name}) : e.body['error'] == 'home_only' ? tr('np.home_only') : e.message)
      : '$e'.replaceFirst('Exception: ', '');

  Future<void> _look() async {
    setState(() => _error = null);
    try {
      final c = await connectToDesktop(widget.settings, widget.pc, discovered: widget.discovery.found);
      try {
        final l = await c.phoneBackups();
        if (mounted) setState(() => _list = l);
      } finally {
        c.close();
      }
    } catch (e) {
      if (mounted) setState(() => _error = _say(e));
    }
  }

  Future<void> _take(PhoneBackupInfo i) async {
    final r = PhoneRestore(settings: widget.settings, discovery: widget.discovery, pc: widget.pc, info: i);
    setState(() {
      _asking = true;
      _error = null;
    });
    try {
      final ok = await r.ask();
      if (!mounted) return r.dispose();
      if (!ok) {
        r.dispose();
        setState(() => _error = tr('np.not_allowed', {'pc': widget.pc.name}));
      } else {
        setState(() => _r = r);
      }
    } catch (e) {
      r.dispose();
      if (mounted) setState(() => _error = _say(e));
    } finally {
      if (mounted) setState(() => _asking = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final r = _r;
    if (r == null) return Scaffold(appBar: AppBar(title: Text(tr('np.restore_here'))), body: _pick(context));
    return ListenableBuilder(
      listenable: r,
      builder: (context, _) {
        final busy = r.state == MoveState.running;
        return PopScope(
          canPop: !busy,
          child: Scaffold(
            appBar: AppBar(title: Text(tr('np.restore_here')), automaticallyImplyLeading: !busy),
            body: RestoreView(r: r),
          ),
        );
      },
    );
  }

  Widget _pick(BuildContext context) {
    final t = Theme.of(context).textTheme;
    if (_asking) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const CircularProgressIndicator(),
            const SizedBox(height: 20),
            Text(tr('np.allow_there', {'pc': widget.pc.name}), textAlign: TextAlign.center, style: t.titleMedium),
          ]),
        ),
      );
    }
    final l = _list;
    return ListView(padding: const EdgeInsets.all(16), children: [
      if (_error != null) ...[
        Text(_error!, style: const TextStyle(color: LrColors.danger)),
        const SizedBox(height: 12),
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: FilledButton(onPressed: () => unawaited(widget.only == null ? _look() : _take(widget.only!)), child: Text(tr('common.retry'))),
        ),
        const SizedBox(height: 16),
      ] else if (l == null)
        const Padding(padding: EdgeInsets.all(40), child: Center(child: CircularProgressIndicator())),
      if (l != null && l.isEmpty) Padding(padding: const EdgeInsets.all(12), child: Text(tr('np.none_there', {'pc': widget.pc.name}))),
      if (l != null && l.isNotEmpty) Padding(padding: const EdgeInsets.only(bottom: 10), child: Text(tr('np.which_backup'), style: t.titleMedium)),
      for (final (i, _) in l ?? const <(PhoneBackupInfo, bool)>[])
        _Choice(
          icon: i.platform == 'android' ? Icons.phone_android_rounded : Icons.phone_iphone_rounded,
          title: i.id == widget.settings.deviceId ? tr('np.this_phone', {'name': i.name}) : i.name,
          sub: backupText(context, i),
          onTap: () => unawaited(_take(i)),
        ),
    ]);
  }
}

String backupText(BuildContext context, PhoneBackupInfo i) => [
      tr('np.media_line', {'photos': i.photos, 'videos': i.videos, 'size': formatSize(i.mediaBytes)}),
      tr('np.extras_line', {'contacts': i.contacts, 'events': i.events, 'files': i.files}),
      tr('np.backed_on', {'day': MaterialLocalizations.of(context).formatMediumDate(DateTime.fromMillisecondsSinceEpoch(i.atMs))}),
    ].join('\n');

/// Choosing how much, and watching it come.
class RestoreView extends StatelessWidget {
  const RestoreView({super.key, required this.r});

  final PhoneRestore r;

  @override
  Widget build(BuildContext context) => switch (r.state) { MoveState.ready => _choose(context), MoveState.running => _going(context), _ => _over(context) };

  Widget _choose(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final fits = r.fits(r.scope);
    final p = r.pack;
    String size(RestoreScope s) => tr('np.items_size', {'n': r.mediaOf(s).length, 'size': formatSize(r.bytesOf(s))});
    return Column(children: [
      Expanded(
        child: ListView(padding: const EdgeInsets.fromLTRB(20, 12, 20, 8), children: [
          Text(tr('np.photos'), style: t.titleMedium),
          RadioGroup<RestoreScope>(
            groupValue: r.scope,
            onChanged: (v) => r.choose(scope: v),
            child: Column(children: [
              for (final (s, k) in const [(RestoreScope.all, 'np.scope_all'), (RestoreScope.year, 'np.scope_year'), (RestoreScope.chosen, 'np.scope_chosen')])
                RadioListTile<RestoreScope>(contentPadding: EdgeInsets.zero, value: s, title: Text(tr(k)), subtitle: Text(size(s))),
            ]),
          ),
          const Divider(),
          if (p != null && p.hasPersonal)
            _row(context, Icons.contacts_rounded, tr('np.extras'), '${tr('np.contacts')} ${p.contacts.length} · ${tr('np.calendar')} ${p.events.length} · ${tr('np.reminders')} ${p.reminders.length}',
                on: r.withExtras, onTick: (v) => r.choose(withExtras: v)),
          if (r.fileCount > 0)
            _row(context, Icons.folder_rounded, tr('np.files'), tr('np.items_size', {'n': r.fileCount, 'size': formatSize(r.fileBytes)}), on: r.withFiles, onTick: (v) => r.choose(withFiles: v)),
          const SizedBox(height: 8),
          if (r.room >= 0) Text(tr('np.room', {'size': formatSize(r.room)}), style: t.bodySmall),
          if (!fits) Padding(padding: const EdgeInsets.only(top: 6), child: Text(tr('np.no_room', {'size': formatSize(r.missing)}), style: const TextStyle(color: LrColors.danger))),
          const SizedBox(height: 8),
          Text(tr('np.restore_note'), style: t.bodySmall),
          if (Theme.of(context).platform == TargetPlatform.iOS) Padding(padding: const EdgeInsets.only(top: 6), child: Text(tr('np.icloud'), style: t.bodySmall)),
        ]),
      ),
      _Bottom(children: [
        FilledButton(
          onPressed: fits ? () => unawaited(r.run()) : null,
          child: Padding(padding: const EdgeInsets.symmetric(vertical: 8), child: Text(tr('np.start_restore'))),
        ),
      ]),
    ]);
  }

  Widget _going(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final stay = _stayText(r.backgroundMode);
    return Column(children: [
      Expanded(
        child: ListView(padding: const EdgeInsets.all(20), children: [
          Text(tr('np.restoring'), style: t.titleLarge),
          const SizedBox(height: 16),
          LinearProgressIndicator(value: r.totalBytes == 0 || r.doneBytes == 0 ? null : (r.doneBytes / r.totalBytes).clamp(0.0, 1.0), minHeight: 6, borderRadius: BorderRadius.circular(3)),
          const SizedBox(height: 10),
          Text('${r.done} / ${r.total} · ${formatSize(r.doneBytes)} / ${formatSize(r.totalBytes)}'),
          if (r.current != null) Text(r.current!, maxLines: 1, overflow: TextOverflow.ellipsis, style: t.bodySmall),
          const SizedBox(height: 10),
          if (r.waitingSince != null) WaitingBox(name: r.pc.name, done: r.done, left: r.total - r.done, onRetry: r.retryNow, onStop: r.cancel),
          _stepRow(context, tr('np.extras'), '', done: r.finished.contains(MoveStep.extras), now: r.step == MoveStep.extras),
          _stepRow(context, tr('np.photos'), '', done: r.finished.contains(MoveStep.photos), now: r.step == MoveStep.photos),
          if (r.withFiles && r.fileCount > 0) _stepRow(context, tr('np.files'), '', done: r.finished.contains(MoveStep.files), now: r.step == MoveStep.files),
          if (stay != null) Padding(padding: const EdgeInsets.only(top: 12), child: Text(stay, style: t.bodySmall)),
          Padding(padding: const EdgeInsets.only(top: 6), child: Text(tr('np.plug_in'), style: t.bodySmall)),
        ]),
      ),
      if (r.waitingSince == null) _Bottom(children: [OutlinedButton(onPressed: r.cancel, child: Text(tr('transfer.stop_now')))]),
    ]);
  }

  Widget _over(BuildContext context) {
    final t = Theme.of(context).textTheme;
    final ok = r.state == MoveState.done;
    return Column(children: [
      Expanded(
        child: ListView(padding: const EdgeInsets.all(20), children: [
          Align(
            alignment: AlignmentDirectional.centerStart,
            child: Icon(ok ? Icons.check_circle_rounded : Icons.pause_circle_outline_rounded, size: 44, color: ok ? _ok : LrColors.safelight),
          ),
          const SizedBox(height: 10),
          Text(tr(ok ? 'np.restored' : 'files.stopped'), style: t.titleLarge),
          if (r.error != null) Padding(padding: const EdgeInsets.only(top: 8), child: Text(r.error!)),
          const SizedBox(height: 12),
          Text(tr('np.back_count', {'n': r.done, 'all': r.total})),
          if (r.failed > 0) Text(tr('np.photos_failed', {'n': r.failed}), style: const TextStyle(color: LrColors.danger)),
          if (r.result != null) ...[const SizedBox(height: 10), PackResultView(result: r.result!)],
        ]),
      ),
      _Bottom(children: [
        if (!ok) FilledButton(onPressed: () => unawaited(r.run()), child: Text(tr('np.go_on'))),
        const SizedBox(height: 8),
        OutlinedButton(onPressed: () => Navigator.of(context).pop(ok), child: Text(tr(ok ? 'common.ok' : 'files.close'))),
      ]),
    ]);
  }
}

/// Contacts 400 new, 12 were here…
class PackResultView extends StatelessWidget {
  const PackResultView({super.key, required this.result});

  final PackResult result;

  @override
  Widget build(BuildContext context) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        for (final e in Extra.values)
          if (result.refused.contains(e))
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Text('${_nameOf(e)}: ${tr('np.was_refused')}', style: const TextStyle(color: LrColors.danger)),
            )
          else if (result.added.containsKey(e))
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Text('${_nameOf(e)}: ${tr('np.added', {'n': result.added[e]!, 'had': result.had[e] ?? 0})}'
                  '${result.failed.contains(e) ? '\n${tr('np.some_failed')}' : ''}'),
            )
          else if (result.failed.contains(e))
            Padding(padding: const EdgeInsets.symmetric(vertical: 4), child: Text('${_nameOf(e)}: ${tr('np.some_failed')}', style: const TextStyle(color: LrColors.danger))),
        if (result.remindersInCalendar) Text(tr('np.reminders_in_calendar'), style: Theme.of(context).textTheme.bodySmall),
      ]);
}
