// apps/mobile/lib/ui/home_page.dart
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:localroll_core/localroll_core.dart';
import 'package:photo_manager/photo_manager.dart';

import '../l10n/l10n.dart';
import '../services/auto_sender.dart';
import '../services/direct_link.dart';
import '../services/discovery.dart';
import '../services/live_service.dart';
import '../services/mobile_settings.dart';
import '../services/outside.dart';
import '../services/owner_key.dart';
import '../services/phone_extras.dart';
import '../services/phone_names.dart';
import 'phone_name_dialog.dart';
import '../services/clipboard_sync.dart';
import '../services/my_library.dart';
import '../services/phone_server.dart';
import '../services/uploader.dart';
import '../services/background_transfer.dart';
import '../services/backup_plan.dart';
import 'backup_page.dart';
import 'cleanup_page.dart';
import 'connect_page.dart';
import 'device_badge.dart';
import 'device_strip.dart';
import 'home_look.dart';
import 'incoming.dart';
import 'lost_notice.dart';
import 'meet_phone.dart';
import 'new_phone_page.dart';
import 'my_library_page.dart';
import 'phone_photo_viewer.dart';
import 'document_scan_page.dart';
import 'pc_library_page.dart';
import 'presence_toasts.dart';
import 'send_flow.dart';
import '../services/pending_sends.dart';
import '../services/reminders.dart';
import '../services/send_turns.dart';
import '../services/shared_in.dart';
import '../services/snap_queue.dart';
import 'scan_kinds.dart';
import 'snap_ask.dart';
import 'settings_page.dart';
import 'simple_home.dart';
import 'theme.dart';
import 'tools_page.dart';
import 'waiting_box.dart';
import 'transfer_page.dart';
import 'select_actions.dart';
import 'package:share_plus/share_plus.dart';
import 'remote_pc_page.dart';

/// Photo library grid: pick photos/videos and send them to the PC.
class HomePage extends StatefulWidget {
  const HomePage({super.key, required this.settings, required this.discovery});

  final MobileSettings settings;
  final DesktopDiscovery discovery;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> with WidgetsBindingObserver {
  static const int _pageSize = 120;

  PermissionState? _permission;

  /// Shown instead of an endless spinner when the photo library can't be read.
  String? _error;

  /// Diagnostic line under the permission message (state + how we got it).
  String _diag = '';
  AssetPathEntity? _all;
  final List<AssetEntity> _assets = [];
  int _nextPage = 0;
  bool _loading = false;
  bool _hasMore = true;
  bool _onlyUnsent = false;
  final Set<String> _selected = {};

  /// Simple mode: browsing the full grid for a moment ("Pick photos").
  bool _browse = false;

  /// Bottom navigation: 0 Home, 1 Photos, 2 Free up space, 3 PC.
  int _tab = 0;

  /// Home: what is not on the PC yet, and how much cleanup could free.
  BackupPlan? _pending;

  /// The backup screen is open (the PC's "Back up now" doesn't open another).
  bool _backingUp = false;

  /// What was last told to each PC about the backup left (not again and
  /// again: only when it changed, or every 10 minutes).
  final Map<String, (int, DateTime)> _reported = {};

  Future<void> _reportPending(PairedDesktop d, BackupPlan plan) async {
    final n = plan.assets.length;
    final last = _reported[d.id];
    if (last != null && last.$1 == n && DateTime.now().difference(last.$2) < const Duration(minutes: 10)) return;
    try {
      final c = await connectToDesktop(widget.settings, d, discovered: widget.discovery.found);
      try {
        await c.backupStatus(n, plan.totalBytes);
        _reported[d.id] = (n, DateTime.now());
      } finally {
        c.close();
      }
    } catch (_) {}
  }
  int _freeable = -1;
  bool _counting = false;
  final Map<String, Future<Uint8List?>> _thumbs = {};

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    // First start: the phone's own name, and a word that it can be renamed.
    WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_firstName()));
    widget.discovery.addListener(_onDiscovery);
    widget.settings.addListener(_onSettings);
    _waiting.start();
    _liveEvents = _live.events.listen((e) {
      if (mounted) _note(e.id, e.name, pc: e.pc, online: e.online);
    });
    // The PC says photos were deleted there: ask it now ("not backed up any
    // more" shows without a pull-down).
    _lostSub = widget.settings.lostAdded.listen(_onLostNews);
    // The PC's "Back up now".
    _live.onBackupAsked = (pcId) {
      if (!mounted || _backingUp || widget.settings.current?.id != pcId) return;
      unawaited(() async {
        if (_pending == null) await _refreshHome();
        if (!mounted || _backingUp) return;
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(tr('home.pc_asked_backup'))));
        await _backupNow();
      }());
    };
    // "Take a photo for me" (beta.240): asked here every time.
    _live.onSnapAsked = (pcId, id, use, app) {
      final pc = widget.settings.byId(pcId);
      if (mounted && pc != null) unawaited(_snapAsk.ask(context, pc, id, use, app));
    };
    _live.onSnapOver = _snapAsk.over;
    if (SnapQueue.instance == null) unawaited((SnapQueue.instance = SnapQueue(widget.settings, widget.discovery)).load());
    _live.onChanged = (pcId) {
      if (mounted) unawaited(refreshPairedLooks(widget.settings, widget.discovery, now: true, only: pcId));
    };
    // Every device is equal: this phone can receive while LocalRoll is open.
    // The receiver starts first, so the PCs learn where to send right away.
    widget.discovery.selfId = widget.settings.deviceId;
    _server.asks.addListener(_onAsks);
    _server.meeting.addListener(_onMeeting);
    _packSub = _server.packs.listen((_) => unawaited(_takePacks()));
    WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_takePacks()));
    _receivedSub = _server.finished.listen((r) {
      unawaited(Reminders.instance.arrived(from: r.from.name, count: r.done));
      if (mounted) unawaited(showReceived(context, r, onOpen: () => _lookAt(r)));
    });
    _textSub = _server.texts.listen(_onText);
    SharedIn.listen(() => unawaited(_takeShared()));
    WidgetsBinding.instance.addPostFrameCallback((_) => unawaited(_takeShared()));
    _server.asksForData = (onlyPhotos) async {
      final p = widget.settings.cellPolicy;
      if (p == CellPolicy.all || (p == CellPolicy.photos && onlyPhotos)) return false;
      return Outside.onCellular();
    };
    _live.receiveInfo = (pcId) => {
          // Connects back when the PC wants to send while we are away.
          'rback': '1',
          // Can be asked for a photo (beta.240).
          'snap': '1',
          if (_server.running) 'rport': '${_server.port}',
          if (_server.fingerprint != null) 'rfp': _server.fingerprint!,
          // The secret this PC shows when it sends here — only over an
          // encrypted link.
          if (_server.running && widget.settings.byId(pcId)?.fingerprint != null) 'rtk': _server.receiveTokenFor(pcId),
        };
    _queue(_comeBack);
    _lastDesktop = widget.settings.current?.id;
    _lastLost = _lostCount();
    // Ask the PC now and then what was deleted there (not only when it
    // re-appears on the Wi-Fi), so the phone notices without a restart.
    _changesTimer = Timer.periodic(const Duration(seconds: 20), (_) {
      if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
        refreshPairedLooks(widget.settings, widget.discovery);
        _checkPresence(); // "went offline" also when nothing else changes
        // On screen but not receiving / not linked (start failed earlier):
        // set it up again.
        if (!_saidBye && (!_server.running || !_live.running)) _queue(_comeBack);
      }
    });
    // "I'm here" every 10 s while on screen (one small request per PC).
    _beatTimer = Timer.periodic(const Duration(seconds: 10), (_) {
      if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
        unawaited(heartbeat(widget.settings, widget.discovery));
      }
    });
    _init();
    unawaited(MyLibrary.instance.load().then((_) {
      if (mounted) setState(() {});
    }));
  }

  late final SnapAsk _snapAsk = SnapAsk(widget.settings, widget.discovery);

  String? _lastDesktop;
  int _lastLost = 0;
  Timer? _changesTimer;
  Timer? _beatTimer;

  int _lostCount() {
    final d = widget.settings.current;
    return d == null ? 0 : widget.settings.lostOn(d.id).length;
  }

  /// Another PC chosen, or the PC reported deletions: count again.
  void _onSettings() {
    _live.sync(); // a PC paired or forgotten
    final id = widget.settings.current?.id;
    final lost = _lostCount();
    if (id != _lastDesktop || lost != _lastLost) {
      _lastDesktop = id;
      _lastLost = lost;
      unawaited(_refreshHome());
    }
  }

  Future<void> _firstName() async {
    if (!await PhoneNames.firstStart(widget.settings, widget.discovery) || !mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      duration: const Duration(seconds: 10),
      content: Text(tr('phone.first_hint', {'name': widget.settings.deviceName})),
      action: SnackBarAction(
        label: tr('phone.rename'),
        onPressed: () => unawaited(editPhoneName(context, widget.settings, widget.discovery)),
      ),
    ));
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.discovery.removeListener(_onDiscovery);
    widget.settings.removeListener(_onSettings);
    _changesTimer?.cancel();
    _beatTimer?.cancel();
    _liveEvents?.cancel();
    _lostSub?.cancel();
    unawaited(_live.stop());
    _server.asks.removeListener(_onAsks);
    _server.meeting.removeListener(_onMeeting);
    _receivedSub?.cancel();
    _textSub?.cancel();
    _packSub?.cancel();
    unawaited(_server.stop());
    _auto.dispose();
    _waiting.stop();
    _waiting.dispose();
    super.dispose();
  }

  late final AutoSender _auto = AutoSender(widget.settings, widget.discovery);

  /// Photos sent to a PC that was off: they go when it is on (beta.200).
  late final PendingSends _waiting = PendingSends(widget.settings, widget.discovery, onSent: (name, n) {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(tr('send.waiting_sent', {'n': n, 'name': name}))));
  });

  /// A paired PC showed up on the Wi-Fi: refresh its name / icon / picture,
  /// and send waiting photos if auto-send is on.
  /// Devices online last time we looked, id -> (name, is a PC); null = not
  /// looked yet (no notes for what was already there when the app opened).
  Map<String, (String, bool)>? _onlineNow;

  /// "X is online / went offline" — older PCs without live links only
  /// (compared now and then); everything else comes from [_live] events.
  void _checkPresence() {
    if (!mounted) return;
    final now = {
      for (final d in widget.settings.desktops)
        if (!widget.discovery.linked(d.id) && widget.discovery.isOnline(d.id)) d.id: (d.name, true),
    };
    final before = _onlineNow;
    _onlineNow = now;
    // Just came on: what we find now was already there.
    if (before == null || _live.quiet) {
      now.keys.forEach(_live.markSeen);
      return;
    }
    for (final id in now.keys) {
      if (!before.containsKey(id) && !widget.discovery.linked(id) && _live.announceOnline(id)) {
        _note(id, now[id]!.$1, pc: true, online: true);
      }
    }
    for (final id in before.keys) {
      if (!now.containsKey(id) && !widget.discovery.linked(id)) _note(id, before[id]!.$1, pc: true, online: false);
    }
  }

  /// One note per device; a newer one about the same device replaces it.
  void _note(String id, String name, {required bool pc, required bool online}) {
    final overlay = Navigator.maybeOf(context)?.overlay;
    if (overlay == null || name.isEmpty) return;
    PresenceToasts.show(
      overlay,
      key: id,
      text: tr(online ? 'presence.online' : 'presence.offline', {'name': name}),
      icon: pc ? Icons.computer_rounded : Icons.smartphone_rounded,
      online: online,
    );
  }

  /// Receiving (from phones and PCs nearby).
  late final PhoneServer _server = PhoneServer(widget.settings);
  StreamSubscription<Receiving>? _receivedSub;
  StreamSubscription<IncomingText>? _textSub;

  /// Texts shown one after the other.
  Future<void> _texts = Future.value();
  void _onText(IncomingText t) {
    unawaited(Reminders.instance.arrived(from: t.from.name));
    _texts = _texts.then((_) async {
      if (mounted) await showIncomingText(context, t, onKeep: (s) => keepText(widget.settings, s));
    }).catchError((Object e) {
      DiagLog.error('receiver', e);
    });
  }

  /// Shared from another app (beta.239): to whom, then sent.
  bool _sharing = false, _shareAgain = false;
  Future<void> _takeShared() async {
    if (!mounted) return;
    if (_sharing) {
      // The next one came while looking: looked at once more afterwards.
      _shareAgain = true;
      return;
    }
    _sharing = true;
    _shareAgain = false;
    try {
      final m = ScaffoldMessenger.maybeOf(context);
      final got = await SharedIn.take(
          onCopying: () => m?.showSnackBar(SnackBar(content: Text(tr('shared.copying')), duration: const Duration(minutes: 10))));
      m?.hideCurrentSnackBar();
      if (got == null || !mounted) return;
      if (got.empty) {
        m?.showSnackBar(SnackBar(content: Text(tr('shared.failed'))));
        return;
      }
      if (got.missing > 0) m?.showSnackBar(SnackBar(content: Text(tr('shared.missing', {'n': got.missing})), duration: const Duration(seconds: 8)));
      if (got.text case final text?) {
        final ts = await chooseTargets(context, widget.settings, widget.discovery, what: tr('shared.text'), files: true, onAdd: _openConnect);
        if (ts != null && ts.isNotEmpty && mounted) await sendText(context, widget.settings, widget.discovery, ts, text);
      } else if (got.assets.isNotEmpty) {
        final ts = await chooseTargets(context, widget.settings, widget.discovery, what: assetsWhat(got.assets), files: false, onAdd: _openConnect);
        if (ts != null && ts.isNotEmpty && mounted) await sendAssets(context, widget.settings, widget.discovery, ts, got.assets);
      } else {
        final ts = await chooseTargets(context, widget.settings, widget.discovery,
            what: tr('send.n_files', {'n': got.files.length}), files: true, onAdd: _openConnect);
        if (ts != null && ts.isNotEmpty && mounted) await sendFilesTo(context, widget.settings, widget.discovery, ts, got.files);
        await got.drop();
      }
    } catch (e) {
      DiagLog.error('shared', e);
    } finally {
      _sharing = false;
    }
    if (_shareAgain) unawaited(_takeShared());
  }

  final Set<IncomingAsk> _shownAsks = {};
  IncomingAsk? _openAsk;

  /// Someone wants to send: ask (one dialog at a time, in order).
  Future<void> _onAsks() async {
    if (_openAsk != null || !mounted) return;
    final next = _server.asks.value.where((a) => !_shownAsks.contains(a)).firstOrNull;
    if (next == null) return;
    _shownAsks.add(next);
    _openAsk = next;
    // Answered elsewhere / timed out: close the dialog.
    unawaited(next.answer.future.then((_) {
      if (_openAsk == next && mounted) Navigator.of(context, rootNavigator: true).maybePop();
    }));
    final reply = await askIncoming(context, next);
    _openAsk = null;
    _server.answer(next, reply);
    if (mounted) unawaited(_onAsks());
  }

  StreamSubscription<void>? _packSub;
  bool _takingPacks = false;

  /// Contacts and calendar of a phone that moves here (beta.252), accepted
  /// when it asked: put in now, this phone asks for its permissions.
  Future<void> _takePacks() async {
    if (_takingPacks) return;
    _takingPacks = true;
    try {
      for (final f in await _server.waitingPacks()) {
        PhonePack p;
        try {
          p = PhonePack.unpack(await f.readAsBytes());
        } catch (e) {
          DiagLog.log('extras', 'a pack that cannot be read: $e');
          await f.delete();
          continue;
        }
        if (!p.hasPersonal) {
          await f.delete();
          continue;
        }
        if (!mounted) return;
        // Asked for right after "Accept", while the photos still come.
        final r = await PhoneExtras.instance.putIn(p, title: 'Keepnear · ${p.from.name}', remindersTitle: tr('np.reminders'));
        await f.delete();
        if (!mounted || r.nothing) continue;
        await showDialog<void>(
          context: context,
          builder: (c) => AlertDialog(
            title: Text(tr('np.came_from', {'name': p.from.name})),
            content: PackResultView(result: r),
            actions: [
              if (r.refused.isNotEmpty) TextButton(onPressed: () => unawaited(PhoneExtras.instance.openSettings()), child: Text(tr('np.open_settings'))),
              FilledButton(onPressed: () => Navigator.pop(c), child: Text(tr('common.ok'))),
            ],
          ),
        );
      }
    } finally {
      _takingPacks = false;
    }
  }

  // ------------------------------------------- is this a new phone?

  (PairedDesktop, PhoneBackupInfo)? _newPhone;
  final Set<String> _askedForOld = {};

  /// Nothing of this phone is on the PC, but the backup of another one is:
  /// offered once.
  Future<void> _lookForOld() async {
    final pc = widget.settings.current;
    if (pc == null || widget.settings.newPhoneAsked(pc.id) || !widget.discovery.isOnline(pc.id) || widget.settings.sentTo(pc.id).isNotEmpty || !_askedForOld.add(pc.id)) return;
    try {
      final c = await connectToDesktop(widget.settings, pc, discovered: widget.discovery.found);
      try {
        final l = [for (final (i, _) in await c.phoneBackups()) if (i.id != widget.settings.deviceId) i];
        if (mounted && l.isNotEmpty) setState(() => _newPhone = (pc, l.first));
      } finally {
        c.close();
      }
    } catch (_) {
      // An older PC, or not reached: not offered.
    }
  }

  Widget _newPhoneCard(BuildContext context) {
    final n = _newPhone;
    if (n == null || widget.settings.newPhoneAsked(n.$1.id)) return const SizedBox.shrink();
    final (pc, i) = n;
    return Card(
      margin: const EdgeInsets.only(top: 10),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(tr('np.is_new'), style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 16, color: HomeColors.ink)),
          const SizedBox(height: 4),
          Text('${tr('np.is_new_body', {'pc': pc.name, 'phone': i.name})}\n${backupText(context, i)}', style: const TextStyle(fontSize: 13, color: HomeColors.muted)),
          const SizedBox(height: 8),
          Wrap(spacing: 8, runSpacing: 4, children: [
            FilledButton(
              onPressed: () => unawaited(Navigator.of(context).push(MaterialPageRoute<void>(
                builder: (_) => RestorePage(settings: widget.settings, discovery: widget.discovery, pc: pc, only: i),
              ))),
              child: Text(tr('np.restore_here')),
            ),
            TextButton(onPressed: () => unawaited(widget.settings.setNewPhoneAsked(pc.id)), child: Text(tr('np.start_fresh'))),
          ]),
        ]),
      ),
    );
  }

  void _openNewPhone() => unawaited(Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => NewPhonePage(settings: widget.settings, discovery: widget.discovery))));

  /// Another phone compares symbols with this one (beta.251): shown until it
  /// has.
  MeetAsk? _met;
  Future<void> _onMeeting() async {
    final m = _server.meeting.value;
    if (!mounted) return;
    if (m == null) {
      if (_met != null) Navigator.of(context, rootNavigator: true).pop(false);
      return;
    }
    if (_met != null) return;
    _met = m;
    final differ = await showMeeting(context, m);
    _met = null;
    if (differ) _server.meetDiffers(m);
  }

  /// Live links to the paired PCs (online state and notes).
  late final LiveService _live = LiveService(widget.settings, widget.discovery);
  StreamSubscription<PresenceEvent>? _liveEvents;

  void _onDiscovery() {
    _checkPresence();
    _live.kick();
    unawaited(_lookForOld());
    refreshPairedLooks(widget.settings, widget.discovery);
    final d = widget.settings.current;
    if (_auto.state == AutoState.waiting && d != null && widget.discovery.found.any((f) => f.id == d.id)) {
      _auto.check();
    }
  }

  /// Pull-down on Home: ask the PCs what changed there now (not only once a
  /// minute), then count again.
  Future<void> _pullDown() async {
    await refreshPairedLooks(widget.settings, widget.discovery, now: true);
    await _refreshHome();
  }

  /// Back in the app: re-check photo access, and look for new photos to send.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Leaving the app: "I'm leaving" (unless a transfer keeps going in the
    // background — then the phone is still talking to the PC).
    // "hidden" comes first (as soon as the app leaves the screen); "paused"
    // as a fallback. Once per leaving.
    if (Platform.isAndroid && OwnerKey.asking && state != AppLifecycleState.resumed) return;
    // Put away: from outside, whoever opens it next confirms again.
    if (state == AppLifecycleState.paused) OwnerKey.forget();
    if ((state == AppLifecycleState.hidden || state == AppLifecycleState.paused) && !BackgroundTransfer.active) {
      if (!_saidBye) {
        _saidBye = true;
        _queue(_goodbye);
      }
      return;
    }
    if (state != AppLifecycleState.resumed) return;
    unawaited(_takeShared());
    // Back: "I'm here" at once.
    final back = _saidBye;
    _saidBye = false;
    if (back) _queue(_comeBack);
    if (!(_permission?.hasAccess ?? false)) {
      _reload();
      if (back) refreshPairedLooks(widget.settings, widget.discovery, now: true);
    } else {
      _auto.check();
      refreshPairedLooks(widget.settings, widget.discovery, now: back);
      unawaited(_refreshHome());
    }
  }

  bool _saidBye = false;

  /// Leaving and coming back run one after the other, never interleaved:
  /// coming back quickly must not end with the links closed and the
  /// receiver stopped while the app is on screen (the PC then sees the
  /// phone as "online" from its check-ins but can't send to it).
  Future<void> _lifecycle = Future.value();
  void _queue(Future<void> Function() step) {
    _lifecycle = _lifecycle.then((_) => step()).catchError((Object e) {
      debugPrint('lifecycle: $e');
    });
  }

  /// On screen: receiver up first (its port goes with the live links), then
  /// the live links. If the receiver came up only now, links opened
  /// without it are reopened so the PCs learn where to send.
  Future<void> _comeBack() async {
    if (_saidBye || !mounted) return; // left again meanwhile
    DirectLink.instance.resumed();
    final had = _server.running;
    await _server.start();
    if (_saidBye || !mounted) return;
    if (!had && _server.running && _live.running) await _live.stop();
    if (!_live.running) _live.start();
  }

  Future<void> _goodbye() async {
    if (!_saidBye) return; // already back: nothing to say
    await BackgroundTransfer.grace(true); // iPhone: a few seconds to say it
    if (!_saidBye) {
      await BackgroundTransfer.grace(false);
      return;
    }
    try {
      // Closing the live links is the goodbye; older PCs get a message.
      await Future.wait([
        _live.stop(),
        sayBye(widget.settings, widget.discovery),
        // Not visible to nearby phones while away (unless something is arriving).
        if (!_server.busy) _server.stop(),
      ]);
    } finally {
      // Coming back later is a new visit (announced even if this goodbye
      // never arrived).
      widget.discovery.newSession();
      await BackgroundTransfer.grace(false);
    }
  }

  /// Switched in Settings.
  Future<void> _onAutoSendChanged() => _auto.check();

  /// Reverse signal: the PC deleted items that are still on this phone.
  Widget _lostBanner(BuildContext context) {
    final d = widget.settings.current;
    if (d == null) return const SizedBox.shrink();
    final lost = widget.settings.lostOn(d.id);
    if (lost.isEmpty) return const SizedBox.shrink();
    final theme = Theme.of(context);
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 8, 12, 0),
      padding: const EdgeInsets.fromLTRB(14, 12, 8, 8),
      decoration: BoxDecoration(
        color: LrColors.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: LrColors.safelight, width: 1.5),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(children: [
            const Icon(Icons.warning_amber_rounded, color: LrColors.safelight, size: 20),
            const SizedBox(width: 10),
            Expanded(
              child: Text(tr('lost.title', {'count': lost.length, 'pc': d.name}), style: theme.textTheme.titleSmall),
            ),
          ]),
          const SizedBox(height: 4),
          Text(tr('lost.body'), style: theme.textTheme.bodySmall),
          const SizedBox(height: 8),
          LostThumbs(ids: lost.toList()),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton(onPressed: () => widget.settings.clearLost(d.id), child: Text(tr('lost.ignore'))),
              FilledButton.tonal(onPressed: () => _rebackupLost(d), child: Text(tr('lost.rebackup'))),
            ],
          ),
        ],
      ),
    );
  }

  /// Just deleted on a PC: say so clearly, with the pictures (one notice at
  /// a time; news arriving meanwhile is added to the next one).
  StreamSubscription<LostNews>? _lostSub;
  final Map<String, List<String>> _lostWaiting = {};
  bool _lostShowing = false;

  void _onLostNews(LostNews n) {
    (_lostWaiting[n.desktopId] ??= []).addAll(n.ids);
    unawaited(_showLostNews());
  }

  Future<void> _showLostNews() async {
    if (_lostShowing || !mounted || _lostWaiting.isEmpty) return;
    final pcId = _lostWaiting.keys.first;
    final ids = _lostWaiting.remove(pcId)!.toSet().toList();
    final d = widget.settings.byId(pcId);
    // Still lost (not re-sent or dismissed meanwhile).
    final still = d == null ? const <String>[] : ids.where(widget.settings.lostOn(pcId).contains).toList();
    if (d == null || still.isEmpty) return _showLostNews();
    _lostShowing = true;
    try {
      final again = await showLostNotice(context, pc: d.name, ids: still);
      if (again && mounted) await _rebackupLost(d, only: still);
    } finally {
      _lostShowing = false;
    }
    if (mounted) unawaited(_showLostNews());
  }

  Future<void> _rebackupLost(PairedDesktop d, {List<String>? only}) async {
    final ids = only ?? widget.settings.lostOn(d.id).toList();
    final assets = <AssetEntity>[];
    for (final id in ids) {
      final a = await AssetEntity.fromId(id);
      if (a != null) assets.add(a);
    }
    // Deleted on the phone too: nothing to back up for those.
    await widget.settings.clearLost(d.id, ids.where((id) => !assets.any((a) => a.id == id)));
    if (!mounted || assets.isEmpty) return;
    await Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => TransferPage(
        settings: widget.settings,
        discovery: widget.discovery,
        desktop: d,
        assets: assets,
      ),
    ));
  }

  /// Status line for auto-send (waiting / sending / sent).
  Widget _autoBanner(BuildContext context) {
    return ListenableBuilder(
      listenable: Listenable.merge([_auto, SendTurns.instance]),
      builder: (context, _) {
        final d = widget.settings.current;
        if (d == null || _auto.state == AutoState.idle) return const SizedBox.shrink();
        final theme = Theme.of(context);
        final up = _auto.uploader;
        final (IconData icon, Color color, String title, String? body) = switch (_auto.state) {
          AutoState.waiting => (
              Icons.cloud_off_rounded,
              LrColors.safelight,
              tr('auto.waiting', {'count': _auto.pending, 'pc': d.name}),
              tr('auto.waiting_hint'),
            ),
          AutoState.guest => (
              Icons.lock_clock_rounded,
              LrColors.safelight,
              tr('auto.guest', {'count': _auto.pending, 'pc': d.name}),
              tr('auto.guest_hint'),
            ),
          AutoState.sending => (
              Icons.bolt_rounded,
              LrColors.safelight,
              tr('auto.sending', {'done': up?.doneCount ?? 0, 'total': _auto.pending, 'pc': d.name}),
              SendTurns.instance.taken ? tr('auto.aside') : null,
            ),
          _ => (Icons.verified_rounded, LrColors.verified, tr('auto.done', {'count': _auto.lastSent, 'pc': d.name}), null),
        };
        return Container(
          margin: const EdgeInsets.fromLTRB(12, 8, 12, 0),
          padding: const EdgeInsets.fromLTRB(14, 12, 6, 12),
          decoration: BoxDecoration(
            color: LrColors.surface,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: color.withValues(alpha: 0.6)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(children: [
                Icon(icon, color: color, size: 20),
                const SizedBox(width: 10),
                Expanded(child: Text(title, style: theme.textTheme.titleSmall)),
                if (_auto.state == AutoState.done)
                  IconButton(
                    visualDensity: VisualDensity.compact,
                    onPressed: _auto.dismiss,
                    icon: const Icon(Icons.close_rounded, size: 18),
                  ),
              ]),
              if (body != null) ...[
                const SizedBox(height: 4),
                Text(body, style: theme.textTheme.bodySmall),
              ],
              if (_auto.state == AutoState.sending && up != null) ...[
                const SizedBox(height: 8),
                ListenableBuilder(
                  listenable: up,
                  builder: (context, _) {
                    final n = up.items.length;
                    final cur = up.items.where((i) => i.state == UploadState.uploading).firstOrNull;
                    final frac = n == 0 ? 0.0 : (up.doneCount + up.skippedCount + (cur?.fraction ?? 0)) / n;
                    return LinearProgressIndicator(value: frac.clamp(0.0, 1.0), minHeight: 4);
                  },
                ),
              ],
            ],
          ),
        );
      },
    );
  }

  /// Android 10+ removes the GPS position from photos handed to apps unless
  /// "media location" access is asked for too — ask, so originals arrive on
  /// the PC with their location (iPhone always includes it).
  static const PermissionRequestOption _permissionOption = PermissionRequestOption(
    androidPermission: AndroidPermission(type: RequestType.common, mediaLocation: true),
  );

  Future<void> _init() async {
    if (mounted) setState(() => _error = null);
    PermissionState ps;
    try {
      // Ask for photos first and only then start LAN discovery: two system
      // permission prompts at once can leave one callback never firing on iOS.
      await _waitUntilForeground();
      final before = await PhotoManager.getPermissionState(requestOption: _permissionOption)
          .timeout(const Duration(seconds: 5));
      final sw = Stopwatch()..start();
      ps = await PhotoManager.requestPermissionExtend(requestOption: _permissionOption).timeout(const Duration(seconds: 20));
      _diag = 'before=${before.name} after=${ps.name} ${sw.elapsedMilliseconds}ms';
    } on TimeoutException {
      // The prompt never answered; read the current state instead of hanging.
      try {
        ps = await PhotoManager.getPermissionState(requestOption: _permissionOption);
        _diag = 'request timed out, state=${ps.name}';
      } catch (e) {
        _fail(e);
        return;
      }
    } catch (e) {
      _fail(e);
      return;
    } finally {
      widget.discovery.start();
    }
    if (!mounted) return;
    setState(() => _permission = ps);
    if (!ps.hasAccess) return;
    try {
      final paths = await PhotoManager.getAssetPathList(
        type: RequestType.common,
        onlyAll: true,
        filterOption: FilterOptionGroup(
          orders: [const OrderOption(type: OrderOptionType.createDate, asc: false)],
        ),
      );
      if (paths.isEmpty) {
        if (mounted) setState(() => _hasMore = false);
        return;
      }
      _all = paths.first;
      await _loadMore();
      // Photos taken while the PC was off go out now.
      _auto.check();
      unawaited(_refreshHome());
    } catch (e) {
      _fail(e);
    }
  }

  /// iOS drops permission prompts requested before the scene is active, so
  /// wait (up to 5 s) until the app is really in the foreground.
  Future<void> _waitUntilForeground() async {
    final sw = Stopwatch()..start();
    while (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed &&
        sw.elapsed < const Duration(seconds: 5)) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    // One more frame so the first screen is on display before the alert.
    await WidgetsBinding.instance.endOfFrame;
  }

  void _fail(Object e) {
    if (!mounted) return;
    setState(() {
      _error = e.toString();
      _loading = false;
      _permission ??= PermissionState.notDetermined;
    });
  }

  Future<void> _reload() async {
    _assets.clear();
    _thumbs.clear();
    _nextPage = 0;
    _hasMore = true;
    await _init();
    unawaited(_refreshHome());
  }

  /// Counts for the Home tab (whole library, in the background).
  /// Asked again while counting (e.g. the PC reported deletions): count
  /// once more when done, so nothing is missed.
  bool _countAgain = false;

  Future<void> _refreshHome() async {
    if (!(_permission?.hasAccess ?? false)) return;
    if (_counting) {
      _countAgain = true;
      if (mounted) setState(() {}); // the "not backed up any more" banner
      return;
    }
    final d = widget.settings.current;
    setState(() => _counting = true);
    try {
      // No PC yet: everything is "not backed up".
      final sent = d == null ? <String>{} : widget.settings.sentTo(d.id);
      final plan = await BackupPlanner.plan(BackupFilter(), sent);
      final sizes = sent.isEmpty ? const <String, int>{} : await BackgroundTransfer.originalSizes(sent.toList());
      if (!mounted) return;
      setState(() {
        _pending = plan;
        _freeable = sizes.values.fold<int>(0, (a, b) => a + b);
      });
      if (d != null) unawaited(_reportPending(d, plan));
      unawaited(Reminders.instance.plan(pending: plan.assets.length));
    } catch (_) {
    } finally {
      if (mounted) setState(() => _counting = false);
    }
    if (_countAgain && mounted) {
      _countAgain = false;
      await _refreshHome();
    }
  }

  /// What "Received files" opens with chosen (held down on Home).
  String? _pickMine;

  void _selectTab(int i, {String? pick}) {
    setState(() {
      _tab = i;
      _pickMine = pick;
    });
    if (i == 0) unawaited(_refreshHome());
  }

  Future<void> _loadMore() async {
    final all = _all;
    if (_loading || !_hasMore || all == null) return;
    _loading = true;
    final List<AssetEntity> page;
    try {
      page = await all.getAssetListPaged(page: _nextPage, size: _pageSize);
    } catch (e) {
      _fail(e);
      return;
    }
    _nextPage++;
    if (!mounted) return;
    setState(() {
      _assets.addAll(page);
      _hasMore = page.length == _pageSize;
      _loading = false;
    });
  }

  Future<Uint8List?> _thumb(AssetEntity a) =>
      _thumbs.putIfAbsent(a.id, () => a.thumbnailDataWithSize(const ThumbnailSize.square(240), quality: 80));

  Future<void> _openConnect() async {
    await Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => ConnectPage(settings: widget.settings, discovery: widget.discovery),
    ));
    if (mounted) setState(() {});
  }

  /// "My files": what arrived here, by sender.
  void _openMyLibrary() => _selectTab(2);

  /// "Look" after receiving: one photo opens at once, several are the
  /// newest in "Received files".
  void _lookAt(Receiving r) {
    _openMyLibrary();
    final i = MyLibrary.instance.items.firstOrNull;
    if (r.done != 1 || r.toAlbum != 1 || i == null || !i.kind.isMedia || i.fromId != r.from.id) return;
    unawaited(openMine(context, i));
  }

  /// Scan paper into a PDF, then send / share / keep it.
  Future<void> _openScan() => Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => DocumentScanPage(settings: widget.settings, discovery: widget.discovery),
      ));

  Future<void> _openCleanup(PairedDesktop desktop) async {
    await Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => CleanupPage(settings: widget.settings, discovery: widget.discovery, desktop: desktop),
    ));
    // Deleted items disappear from the grid.
    if (mounted) await _reload();
  }

  Future<void> _openSettings() => Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => SettingsPage(
          settings: widget.settings,
          discovery: widget.discovery,
          onAutoSendChanged: _onAutoSendChanged,
        ),
      ));

  /// Family group: change who may see already-sent items.
  Future<void> _setVisibility(List<String> ids, {required bool private}) async {
    final desktop = widget.settings.current;
    if (desktop == null || ids.isEmpty) return;
    final messenger = ScaffoldMessenger.of(context);
    try {
      final client = await connectToDesktop(widget.settings, desktop, discovered: widget.discovery.found);
      try {
        await client.setVisibility(ids, private: private);
      } finally {
        client.close();
      }
      if (!mounted) return;
      setState(_selected.clear);
      messenger.showSnackBar(SnackBar(
        content: Text(tr(private ? 'family.now_private' : 'family.now_shared', {'count': ids.length})),
      ));
    } catch (_) {
      messenger.showSnackBar(SnackBar(content: Text(tr('family.visibility_failed', {'pc': desktop.name}))));
    }
  }

  /// "Back up…": choose what and when to stop (whole library by default).
  Future<void> _backupAll() async {
    final desktop = widget.settings.current;
    if (desktop == null) {
      await _openConnect();
      return;
    }
    await Navigator.of(context).push(MaterialPageRoute(
      builder: (_) => BackupPage(settings: widget.settings, discovery: widget.discovery, desktop: desktop),
    ));
  }

  /// What first: the chosen photos → "Send to…" (several can be ticked).
  Future<void> _send() async {
    final chosen = _assets.where((a) => _selected.contains(a.id)).toList();
    if (chosen.isEmpty) return;
    if (widget.settings.desktops.isEmpty && widget.discovery.phones.isEmpty) {
      await _openConnect();
      return;
    }
    final ts = await chooseTargets(context, widget.settings, widget.discovery,
        what: assetsWhat(chosen), files: false, onAdd: () => unawaited(_openConnect()));
    if (ts == null || ts.isEmpty || !mounted) return;
    final ok = await sendAssets(context, widget.settings, widget.discovery, ts, chosen);
    if (ok && mounted) {
      setState(() {
        _selected.clear();
        _choosing = false;
      });
    }
  }


  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      // Discovery too: online dots and "online now" follow it.
      listenable: Listenable.merge([widget.settings, widget.discovery]),
      builder: (context, _) {
        final desktop = widget.settings.current;
        final sent = desktop == null ? const <String>{} : widget.settings.sentTo(desktop.id);
        final visible = _onlyUnsent ? _assets.where((a) => !sent.contains(a.id)).toList() : _assets;
        if (widget.settings.simpleMode && !_browse) {
          return SimpleHome(
            settings: widget.settings,
            auto: _auto,
            onConnect: _openConnect,
            onSettings: _openSettings,
            onPick: () => setState(() {
              _browse = true;
              _onlyUnsent = true;
            }),
            devices: DeviceStrip(
              settings: widget.settings,
              discovery: widget.discovery,
              onTap: _onDevice,
              onAdd: _openConnect,
              big: true,
            ),
          );
        }
        if (widget.settings.simpleMode) return _photos(context, desktop, sent, visible);
        return Scaffold(
          body: switch (_tab) {
            0 => _home(context, desktop),
            1 => _photos(context, desktop, sent, visible),
            2 => MyLibraryPage(settings: widget.settings, discovery: widget.discovery, pick: _pickMine),
            _ => _pcTabPage(context),
          },
          bottomNavigationBar: _tab == 0
              ? Theme(data: homeTheme(Theme.of(context)), child: _nav())
              : _nav(),
        );
      },
    );
  }

  Widget _nav() => NavigationBar(
            selectedIndex: _tab,
            onDestinationSelected: _selectTab,
            destinations: [
              NavigationDestination(icon: const Icon(Icons.home_outlined), selectedIcon: const Icon(Icons.home_rounded), label: tr('nav.home')),
              NavigationDestination(
                  icon: const Icon(Icons.photo_library_outlined), selectedIcon: const Icon(Icons.photo_library_rounded), label: tr('nav.photos')),
              NavigationDestination(
                  icon: const Icon(Icons.folder_outlined), selectedIcon: const Icon(Icons.folder_rounded), label: tr('nav.files')),
              NavigationDestination(icon: const Icon(Icons.computer_outlined), selectedIcon: const Icon(Icons.computer_rounded), label: tr('nav.pc')),
            ],
          );

  /// "PC" tab: the PC's library (the backup PC, or the one picked at the
  /// top); no PC yet: pair one.
  Widget _pcTabPage(BuildContext context) {
    final pcs = widget.settings.desktops;
    final pc = (_pcTab == null ? null : widget.settings.byId(_pcTab!)) ?? widget.settings.current ?? pcs.firstOrNull;
    if (pc == null) {
      return ConnectPage(settings: widget.settings, discovery: widget.discovery, onDone: () => _selectTab(0));
    }
    final album = PcLibraryPage(
      key: ValueKey('pclib-${pc.id}'),
      settings: widget.settings,
      discovery: widget.discovery,
      desktop: pc,
      server: _server,
      onSwitch: pcs.length < 2
          ? null
          : () async {
              final id = await showModalBottomSheet<String>(
                context: context,
                showDragHandle: true,
                builder: (c) => SafeArea(
                  child: Column(mainAxisSize: MainAxisSize.min, children: [
                    for (final d in pcs)
                      ListTile(
                        leading: DeviceBadge(
                          icon: d.icon,
                          color: d.color,
                          image: d.avatarUrl == null ? null : NetworkImage(d.avatarUrl!),
                          size: 36,
                        ),
                        title: Text(d.name),
                        subtitle: Text(pcStateText(widget.discovery, d.id)),
                        trailing: d.id == pc.id ? const Icon(Icons.check_rounded, color: LrColors.safelight) : null,
                        onTap: () => Navigator.pop(c, d.id),
                      ),
                  ]),
                ),
              );
              if (id != null && mounted) setState(() => _pcTab = id);
            },
    );
    // Two parts: the PC's album, and controlling the PC (its files, tasks,
    // screen…), both a tap away.
    return Column(children: [
      Material(
        color: Colors.white,
        child: SafeArea(
          bottom: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 6, 12, 4),
            child: SizedBox(
              width: double.infinity,
              child: SegmentedButton<bool>(
                showSelectedIcon: false,
                segments: [
                  ButtonSegment(value: false, icon: const Icon(Icons.photo_library_outlined), label: Text(tr('pctab.album'))),
                  ButtonSegment(value: true, icon: const Icon(Icons.desktop_windows_outlined), label: Text(tr('pctab.control'))),
                ],
                selected: {_pcControl},
                onSelectionChanged: (v) => setState(() => _pcControl = v.first),
              ),
            ),
          ),
        ),
      ),
      Expanded(
        child: MediaQuery.removePadding(
          context: context,
          removeTop: true,
          child: _pcControl
              ? RemotePcPage(key: ValueKey('rpc-${pc.id}'), settings: widget.settings, discovery: widget.discovery, desktop: pc)
              : album,
        ),
      ),
    ]);
  }

  /// The PC tab shows controlling the PC (not its album).
  bool _pcControl = false;

  Widget _photos(BuildContext context, PairedDesktop? desktop, Set<String> sent, List<AssetEntity> visible) {
    return Scaffold(
          appBar: AppBar(
            // Simple mode: a clear way back from the photo grid.
            leading: widget.settings.simpleMode
                ? IconButton(
                    onPressed: () => setState(() {
                      _browse = false;
                      _selected.clear();
                    }),
                    icon: const Icon(Icons.arrow_back_rounded),
                  )
                : null,
            title: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(widget.settings.simpleMode ? appName : tr('photos.title')),
                // Simple mode picks photos to send: where to stays in sight.
                if (widget.settings.simpleMode) Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (desktop != null) ...[
                      DeviceBadge(
                        icon: desktop.icon,
                        color: desktop.color,
                        image: desktop.avatarUrl == null ? null : NetworkImage(desktop.avatarUrl!),
                        size: 18,
                      ),
                      const SizedBox(width: 6),
                    ],
                    Flexible(
                      child: Text(
                        desktop == null ? tr('home.not_connected') : tr('home.send_to', {'name': desktop.name}),
                        style: Theme.of(context).textTheme.bodySmall,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
              ],
            ),
            actions: [
              if (!widget.settings.simpleMode && _selected.isEmpty)
                TextButton(style: barButton, onPressed: () => setState(() => _choosing = true), child: Text(tr('photos.select'))),
              if (!widget.settings.simpleMode)
                PopupMenuButton<String>(
                  onSelected: (v) {
                    if (v == 'deleted') _whereDeleted();
                  },
                  itemBuilder: (_) => [
                    PopupMenuItem(
                      value: 'deleted',
                      child: ListTile(leading: const Icon(Icons.history_rounded), title: Text(tr('photos.find_deleted'))),
                    ),
                  ],
                ),
              IconButton(
                tooltip: tr('settings.title'),
                onPressed: _openSettings,
                icon: const Icon(Icons.settings_rounded),
              ),
              if (desktop != null)
                IconButton(
                  tooltip: tr('home.cleanup'),
                  onPressed: () => _openCleanup(desktop),
                  icon: const Icon(Icons.cleaning_services_rounded),
                ),
              IconButton(
                tooltip: tr('home.connect_pc'),
                onPressed: _openConnect,
                icon: Icon(desktop == null ? Icons.add_link : Icons.computer),
              ),
            ],
          ),
          body: _body(context, visible, sent),
          // Browsing: the bar comes when something is chosen.
          bottomNavigationBar: _assets.isEmpty || (!widget.settings.simpleMode && _selected.isEmpty && !_choosing)
              ? null
              : _bottomBar(context, visible, sent),
        );
  }

  /// "Select" pressed on the Photos tab: a tap chooses until done.
  bool _choosing = false;

  /// Full screen: swipe through; send or delete from there.
  Future<void> _view(List<AssetEntity> visible, int index, Set<String> sent) async {
    final r = await Navigator.of(context).push<(PhotoAction, String)>(MaterialPageRoute(
      builder: (_) => PhonePhotoViewer(assets: visible, start: index, sent: sent),
    ));
    if (r == null || !mounted) return;
    final (action, id) = r;
    if (action == PhotoAction.delete) return _deletePhotos([id]);
    setState(() => _selected
      ..clear()
      ..add(id));
    if (action == PhotoAction.send) return _send();
    action == PhotoAction.share ? await _sharePhotos() : await _morePhotos(sent);
    // (It was only looked at, not chosen.)
    if (mounted) setState(() => _selected.remove(id));
  }

  /// Deletes from this phone's photos (the system asks first); they go to
  /// the system's own "Recently Deleted".
  Future<void> _deletePhotos(List<String> ids) async {
    if (ids.isEmpty) return;
    try {
      final gone = (await removeFromPhone(ids)).ids;
      if (!mounted || gone.isEmpty) return;
      setState(() {
        _selected.removeAll(gone);
        if (_selected.isEmpty) _choosing = false;
      });
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('photos.deleted_hint', {'count': gone.length}))));
      await _reload();
    } catch (e) {
      DiagLog.error('photos', e);
    }
  }

  /// Where deleted photos are, in the system's own app.
  void _whereDeleted() => showDialog<void>(
        context: context,
        builder: (c) => AlertDialog(
          icon: const Icon(Icons.history_rounded),
          title: Text(tr('photos.find_deleted')),
          content: Text(tr(Platform.isIOS ? 'photos.find_deleted_ios' : 'photos.find_deleted_android')),
          actions: [FilledButton(onPressed: () => Navigator.pop(c), child: Text(tr('common.ok')))],
        ),
      );

  /// The rest about backing up: when last, choose what, new photos by
  /// themselves.
  Future<void> _backupSheet(PairedDesktop d) async {
    final last = widget.settings.lastBackup(d.id);
    final pending = _pending;
    final go = await showModalBottomSheet<bool>(
      context: context,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (c) => ListenableBuilder(
        listenable: widget.settings,
        builder: (c, _) => SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
            child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Text(tr('home.backup_to', {'pc': d.name}), style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w800)),
              const SizedBox(height: 6),
              Text([
                if (pending != null)
                  pending.assets.isEmpty
                      ? tr('home.left_none')
                      : tr('home.left', {'count': pending.assets.length}) +
                          (pending.sizesKnown && pending.totalBytes > 0 ? ' · ${tr('home.about', {'size': formatSize(pending.totalBytes)})}' : ''),
                if (last != null)
                  tr('home.last_backup', {
                    'when': MaterialLocalizations.of(c).formatShortDate(last.time),
                    'time': TimeOfDay.fromDateTime(last.time).format(c),
                    'count': last.count,
                  }),
              ].join('\n')),
              const SizedBox(height: 8),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(tr('home.auto_new')),
                value: widget.settings.autoSend,
                onChanged: (on) async {
                  await widget.settings.setAutoSend(on);
                  await _onAutoSendChanged();
                },
              ),
              const SizedBox(height: 8),
              FilledButton.icon(
                style: FilledButton.styleFrom(minimumSize: const Size.fromHeight(50)),
                onPressed: pending == null || pending.assets.isEmpty ? null : () => Navigator.pop(c, true),
                icon: const Icon(Icons.cloud_upload_rounded),
                label: Text(tr('home.backup_now')),
              ),
              const SizedBox(height: 6),
              OutlinedButton(
                style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48)),
                onPressed: () => Navigator.pop(c, false),
                child: Text(tr('home.backup_choose')),
              ),
            ]),
          ),
        ),
      ),
    );
    if (go == null || !mounted) return;
    if (go) return _backupNow();
    await _backupAll();
    unawaited(_refreshHome());
  }

  /// Home (beta.242): name, devices and backup in a line each, then what the
  /// app does, all in sight; notices when there are any; what arrived lately.
  Widget _home(BuildContext context, PairedDesktop? d) {
    final pending = _pending;
    final left = pending?.assets.length ?? 0;
    final top = MediaQuery.of(context).padding.top;
    final backup = d == null
        ? HomeBackupRow(title: tr('home.not_connected'), sub: tr('home.connect_hint'), done: false, button: tr('home.connect_short'), onButton: _openConnect)
        : HomeBackupRow(
            title: pending == null ? tr('home.counting') : (left == 0 ? tr('home.left_none') : tr('home.left', {'count': left})),
            sub: tr(widget.settings.autoSend ? 'home.auto_is_on' : 'home.auto_is_off'),
            done: pending != null && left == 0,
            busy: pending == null,
            button: left > 0 ? tr('home.backup_short') : null,
            onButton: () => unawaited(_backupNow()),
            onTap: () => unawaited(_backupSheet(d)),
          );
    void tool(PhoneTool t) => unawaited(openPhoneTool(context, widget.settings, widget.discovery, t));
    return Theme(
      data: homeTheme(Theme.of(context)),
      child: AnnotatedRegion<SystemUiOverlayStyle>(
        value: SystemUiOverlayStyle.light,
        child: Scaffold(
          backgroundColor: HomeColors.page,
          body: Stack(children: [
            HomeBackdrop(height: top + 176),
            // Below the clock and battery: nothing slides under them.
            Padding(
              padding: EdgeInsets.only(top: top),
              child: RefreshIndicator(
                onRefresh: _pullDown,
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(16, 4, 16, 24),
                  children: [
                    Row(children: [
                      const LogoMark(size: 34),
                      const SizedBox(width: 8),
                      const Expanded(child: Text(appName, style: TextStyle(color: Colors.white, fontSize: 22, fontWeight: FontWeight.w900, letterSpacing: -0.4))),
                      IconButton(
                        tooltip: tr('settings.title'),
                        onPressed: _openSettings,
                        icon: const Icon(Icons.settings_rounded, color: Colors.white),
                      ),
                    ]),
                    const SizedBox(height: 4),
                    DeviceStrip(settings: widget.settings, discovery: widget.discovery, onTap: _onDevice, onAdd: _openConnect, light: true),
                    const SizedBox(height: 12),
                    backup,
                    _newPhoneCard(context),
                    ReceivingBanner(server: _server),
                    _lostBanner(context),
                    WaitingCard(sends: _waiting),
                    _autoBanner(context),
                    const SizedBox(height: 14),
                    HomeTiles(tiles: [
                      HomeTile(Icons.send_rounded, const Color(0xFF2F6BFF), tr('home.act_send'), tr('home.act_send_sub'), () => unawaited(_startSend())),
                      HomeTile(Icons.document_scanner_rounded, const Color(0xFF12A35F), tr('home.tile_scan'), tr('home.tile_scan_sub'),
                          () => unawaited(openScan(context, widget.settings, widget.discovery))),
                      for (final t in PhoneTool.onHome) HomeTile(t.icon, t.color, t.title, t.sub, () => tool(t)),
                      HomeTile(
                        Icons.cleaning_services_rounded,
                        const Color(0xFFE8740C),
                        tr('home.cleanup'),
                        _freeable > 0 ? tr('home.tile_free_sub', {'size': formatSize(_freeable)}) : tr('home.tile_free_none'),
                        () => unawaited(d == null ? _openConnect() : _openCleanup(d)),
                        lit: _freeable > 0,
                      ),
                    ]),
                    const SizedBox(height: 12),
                    Card(
                      clipBehavior: Clip.antiAlias,
                      child: ListTile(
                        leading: const Icon(Icons.phonelink_ring_rounded, color: HomeColors.blue, size: 28),
                        title: Text(tr('np.title'), style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 15.5, color: HomeColors.ink)),
                        subtitle: Text(tr('np.home_sub'), style: const TextStyle(fontSize: 12.5, color: HomeColors.muted)),
                        trailing: const Icon(Icons.chevron_right_rounded),
                        onTap: _openNewPhone,
                      ),
                    ),
                    _recentStrip(context),
                  ],
                ),
              ),
            ),
          ]),
        ),
      ),
    );
  }

  /// "Recently received": the latest few from My files.
  Widget _recentStrip(BuildContext context) {
    final items = MyLibrary.instance.items.take(4).toList();
    if (items.isEmpty) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 18),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          const Icon(Icons.schedule_rounded, color: HomeColors.blue, size: 22),
          const SizedBox(width: 8),
          Expanded(child: Text(tr('home.recent'), style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 17, color: HomeColors.ink))),
          TextButton(onPressed: () => _selectTab(2), child: Text(tr('home.recent_all'))),
        ]),
        Row(children: [
          for (var k = 0; k < 4; k++) ...[
            if (k > 0) const SizedBox(width: 6),
            Expanded(
              child: AspectRatio(
                aspectRatio: 1,
                child: k < items.length
                    ? InkWell(
                        borderRadius: BorderRadius.circular(10),
                        // As in "Received files": a tap opens, held down
                        // chooses (there, with the buttons).
                        onTap: () => unawaited(openMine(context, items[k])),
                        onLongPress: () => _selectTab(2, pick: items[k].id),
                        child: Container(
                          padding: const EdgeInsets.all(3),
                          decoration: BoxDecoration(
                            color: Colors.white,
                            borderRadius: BorderRadius.circular(14),
                            boxShadow: const [BoxShadow(color: Color(0x141E4FB8), blurRadius: 10, offset: Offset(0, 4))],
                          ),
                          child: ClipRRect(borderRadius: BorderRadius.circular(11), child: MyItemThumb(item: items[k])),
                        ),
                      )
                    : const SizedBox.shrink(),
              ),
            ),
          ],
        ]),
      ]),
    );
  }

  /// Back up now: everything not on the backup PC yet, no questions.
  Future<void> _backupNow() async {
    final d = widget.settings.current;
    final pending = _pending;
    if (d == null) return _openConnect();
    if (pending == null || pending.assets.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('home.all_backed_up'))));
      return;
    }
    _backingUp = true;
    try {
      await Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => TransferPage(settings: widget.settings, discovery: widget.discovery, desktop: d, assets: pending.assets),
      ));
    } finally {
      _backingUp = false;
    }
    if (mounted) unawaited(_refreshHome());
  }

  /// A device chip tapped: its card, then what was chosen.
  Future<void> _onDevice(StripDevice dev) async {
    final a = await showDeviceSheet(context, dev, isBackupPc: dev.id == widget.settings.current?.id);
    if (a == null || !mounted) return;
    final target = dev.pc ?? dev.phone;
    switch (a) {
      case DeviceAction.sendPhotos:
        if (target != null) await sendFrom(context, widget.settings, widget.discovery, [target], SendWhat.photos);
      case DeviceAction.sendFiles:
        if (target != null) await sendFrom(context, widget.settings, widget.discovery, [target], SendWhat.files);
      case DeviceAction.sendClip:
        await _startSend(start: SendKind.clipboard, to: dev.id);
      case DeviceAction.takeClip:
        if (dev.pc case final pc?) await _takeClip(pc);
      case DeviceAction.browse:
        final pc = dev.pc;
        if (pc == null) break;
        if (widget.settings.simpleMode) {
          await Navigator.of(context).push(MaterialPageRoute(
            builder: (_) => PcLibraryPage(settings: widget.settings, discovery: widget.discovery, desktop: pc, server: _server),
          ));
        } else {
          setState(() => _pcTab = pc.id);
          _selectTab(3);
        }
      case DeviceAction.makeBackup:
        await widget.settings.selectDesktop(dev.id);
        if (mounted) unawaited(_refreshHome());
      case DeviceAction.settings:
        await _openConnect();
    }
  }

  /// What is copied on [pc], onto this phone (ready to paste).
  Future<void> _takeClip(PairedDesktop pc) async {
    final m = ScaffoldMessenger.maybeOf(context);
    try {
      final t = await ClipboardSync.take(widget.settings, widget.discovery, pc);
      m?.showSnackBar(SnackBar(content: Text(t == null ? tr('cb.pc_empty', {'pc': pc.name}) : tr('cb.taken'))));
    } catch (e) {
      m?.showSnackBar(SnackBar(content: Text(e is LrHttpError && e.code == 'clipboard_closed' ? tr('cb.closed') : OwnerKey.text(e, pc.name) ?? tr('cb.failed', {'pc': pc.name}))));
    }
  }

  /// "Send": what, then to whom.
  Future<void> _startSend({SendKind start = SendKind.photos, String? to}) async {
    final r = await showSendSheet(context, widget.settings, widget.discovery, start: start, to: to);
    if (r == null || !mounted) return;
    switch (r.kind) {
      case SendKind.photos:
        await sendFrom(context, widget.settings, widget.discovery, r.targets, SendWhat.photos);
      case SendKind.files:
        await sendFrom(context, widget.settings, widget.discovery, r.targets, SendWhat.files);
      case SendKind.clipboard:
        if (r.clip case final c?) await sendClipboard(context, widget.settings, widget.discovery, r.targets, c);
      case SendKind.scan:
        await _openScan();
    }
  }

  /// The PC shown in the "PC" tab (null: the backup PC).
  String? _pcTab;

  Widget _body(BuildContext context, List<AssetEntity> visible, Set<String> sent) {
    final ps = _permission;
    if (_error == null && ps == null) {
      return Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          const CircularProgressIndicator(),
          const SizedBox(height: 16),
          Text(tr('home.waiting_permission')),
        ]),
      );
    }
    if (_error != null || !ps!.hasAccess) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(tr('home.need_photos'), textAlign: TextAlign.center),
              if (_diag.isNotEmpty) ...[
                const SizedBox(height: 8),
                SelectableText(_diag, textAlign: TextAlign.center, style: Theme.of(context).textTheme.bodySmall),
              ],
              if (_error != null) ...[
                const SizedBox(height: 8),
                Text(tr('home.permission_error', {'error': _error}),
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Theme.of(context).colorScheme.error, fontSize: 12)),
              ],
              const SizedBox(height: 16),
              FilledButton(
                onPressed: () async {
                  await PhotoManager.openSetting();
                },
                child: Text(tr('home.open_settings')),
              ),
              TextButton(onPressed: _reload, child: Text(tr('home.reload'))),
            ],
          ),
        ),
      );
    }
    return Column(
      children: [
        if (ps == PermissionState.limited)
          MaterialBanner(
            content: Text(tr('home.limited')),
            actions: [
              TextButton(
                onPressed: () async {
                  await PhotoManager.presentLimited();
                  await _reload();
                },
                child: Text(tr('home.select_more')),
              ),
            ],
          ),
        _lostBanner(context),
        WaitingCard(sends: _waiting),
        _autoBanner(context),
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
          child: Row(
            children: [
              FilterChip(
                label: Text(tr('home.only_unsent')),
                selected: _onlyUnsent,
                onSelected: (v) => setState(() => _onlyUnsent = v),
              ),
              const Spacer(),
              // The whole library, not just what is loaded on screen.
              FilledButton.tonalIcon(
                onPressed: _backupAll,
                icon: const Icon(Icons.backup_rounded, size: 18),
                label: Text(tr('home.backup_more')),
              ),
            ],
          ),
        ),
        Expanded(
          child: NotificationListener<ScrollNotification>(
            onNotification: (n) {
              if (n.metrics.pixels > n.metrics.maxScrollExtent - 800) _loadMore();
              return false;
            },
            child: RefreshIndicator(
              onRefresh: _reload,
              child: GridView.builder(
                padding: const EdgeInsets.all(2),
                gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: 4,
                  mainAxisSpacing: 2,
                  crossAxisSpacing: 2,
                ),
                itemCount: visible.length,
                itemBuilder: (context, i) => _tile(visible[i], sent.contains(visible[i].id), () => _view(visible, i, sent)),
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _tile(AssetEntity a, bool alreadySent, VoidCallback open) {
    final selected = _selected.contains(a.id);
    final scheme = Theme.of(context).colorScheme;
    void toggle() => setState(() {
          selected ? _selected.remove(a.id) : _selected.add(a.id);
          if (_selected.isEmpty) _choosing = false;
        });
    // Tap: look at it (choosing: pick it). Long press: start choosing.
    // Simple mode picks photos to send: a tap picks.
    final picking = widget.settings.simpleMode || _choosing || _selected.isNotEmpty;
    return GestureDetector(
      onTap: picking ? toggle : open,
      onLongPress: toggle,
      child: Stack(
        fit: StackFit.expand,
        children: [
          FutureBuilder<Uint8List?>(
            future: _thumb(a),
            builder: (context, snap) => snap.data == null
                ? Container(color: scheme.surfaceContainerHighest)
                : Image.memory(snap.data!, fit: BoxFit.cover, gaplessPlayback: true),
          ),
          if (a.type == AssetType.video)
            Positioned(
              right: 4,
              bottom: 4,
              child: Text(
                _duration(a.videoDuration),
                style: const TextStyle(color: Colors.white, fontSize: 11, shadows: [Shadow(blurRadius: 3)]),
              ),
            ),
          if (alreadySent)
            const Positioned(
              left: 4,
              bottom: 4,
              child: Icon(Icons.cloud_done, color: Colors.white, size: 16, shadows: [Shadow(blurRadius: 3)]),
            ),
          if (selected)
            Container(
              color: Colors.black38,
              alignment: Alignment.topRight,
              padding: const EdgeInsets.all(4),
              child: Icon(Icons.check_circle, color: scheme.primary),
            ),
        ],
      ),
    );
  }

  Widget _bottomBar(BuildContext context, List<AssetEntity> visible, Set<String> sent) {
    if (!widget.settings.simpleMode) {
      // The same bar as everywhere a selection is made.
      final none = _selected.isEmpty;
      return SelectionBar(
        header: tr('sel.chosen', {'count': _selected.length}),
        onClear: () => setState(() {
          _selected.clear();
          _choosing = false;
        }),
        sendLabel: tr('send.to_dots'),
        onSend: none ? null : _send,
        onShare: none ? null : _sharePhotos,
        onDelete: none ? null : () => _deletePhotos(_selected.toList()),
        onMore: none ? null : () => _morePhotos(sent),
      );
    }
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
        child: Row(
          children: [
            if (_selected.isNotEmpty || _choosing)
              TextButton(
                  onPressed: () => setState(() {
                        _selected.clear();
                        _choosing = false;
                      }),
                  child: Text(tr('home.clear_selection'))),
            if (!widget.settings.simpleMode && _selected.isNotEmpty)
              IconButton(
                tooltip: tr('photos.delete'),
                onPressed: () => _deletePhotos(_selected.toList()),
                icon: const Icon(Icons.delete_outline_rounded),
              ),
            // Family group: already-sent items can be made "only me" / shared.
            if (_selected.any(sent.contains))
              PopupMenuButton<bool>(
                tooltip: tr('family.who_can_see'),
                icon: const Icon(Icons.lock_person_rounded),
                onSelected: (private) => _setVisibility(_selected.where(sent.contains).toList(), private: private),
                itemBuilder: (_) => [
                  PopupMenuItem(
                    value: false,
                    child: ListTile(leading: const Icon(Icons.groups_rounded), title: Text(tr('family.shared'))),
                  ),
                  PopupMenuItem(
                    value: true,
                    child: ListTile(leading: const Icon(Icons.lock_rounded), title: Text(tr('family.only_me'))),
                  ),
                ],
              ),
            const Spacer(),
            FilledButton.icon(
              onPressed: _selected.isEmpty ? null : _send,
              icon: const Icon(Icons.send),
              label: Text(_selected.isEmpty
                  ? tr('home.pick')
                  : tr('send.to_dots_n', {'n': _selected.length})),
            ),
          ],
        ),
      ),
    );
  }

  List<AssetEntity> get _chosenAssets => _assets.where((a) => _selected.contains(a.id)).toList();

  /// The chosen photos / videos as files (copied out of the album).
  Future<List<String>> _chosenFiles() async {
    final out = <String>[];
    for (final a in _chosenAssets) {
      final f = await a.originFile;
      if (f != null) out.add(f.path);
    }
    return out;
  }

  Future<void> _sharePhotos() async {
    var paths = await _chosenFiles();
    if (paths.isEmpty || !mounted) return;
    // HEIC (iPhone photos) many apps can't open: offer JPG (beta.200).
    bool heic(String p) => p.toLowerCase().endsWith('.heic') || p.toLowerCase().endsWith('.heif');
    if (paths.any(heic)) {
      final jpg = await showModalBottomSheet<bool>(
        context: context,
        showDragHandle: true,
        builder: (c) => SafeArea(
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Padding(padding: const EdgeInsets.fromLTRB(20, 0, 20, 8), child: Text(tr('share.heic_ask'))),
            ListTile(leading: const Icon(Icons.image_outlined), title: Text(tr('share.as_is')), onTap: () => Navigator.pop(c, false)),
            ListTile(leading: const Icon(Icons.transform_rounded), title: Text(tr('share.as_jpg')), onTap: () => Navigator.pop(c, true)),
          ]),
        ),
      );
      if (jpg == null || !mounted) return;
      if (jpg) {
        final dir = await Directory.systemTemp.createTemp('share');
        final out = <String>[];
        for (final p in paths) {
          if (!heic(p)) {
            out.add(p);
            continue;
          }
          final bytes = await phoneJpeg(p);
          if (bytes == null) {
            out.add(p);
            continue;
          }
          final base = p.split(Platform.pathSeparator).last;
          final f = File('${dir.path}${Platform.pathSeparator}${base.substring(0, base.lastIndexOf('.'))}.jpg');
          await f.writeAsBytes(bytes);
          out.add(f.path);
        }
        paths = out;
      }
    }
    if (!mounted) return;
    await SharePlus.instance.share(ShareParams(files: [for (final p in paths) XFile(p)]));
  }

  Future<void> _morePhotos(Set<String> sent) async {
    final chosen = _chosenAssets;
    final names = [for (final a in chosen) a.title ?? (a.type == AssetType.video ? 'video.mov' : 'photo.jpg')];
    final shared = _selected.where(sent.contains).toList();
    await showMoreSheet(context, tr('sel.chosen', {'count': chosen.length}), [
      ...phoneToolSections(context, widget.settings, widget.discovery, names, _chosenFiles),
      (tr('family.who_can_see'), [
        if (shared.isNotEmpty) MoreItem(Icons.groups_rounded, tr('family.shared'), () => _setVisibility(shared, private: false)),
        if (shared.isNotEmpty) MoreItem(Icons.lock_rounded, tr('family.only_me'), () => _setVisibility(shared, private: true)),
      ]),
    ]);
  }


  static String _duration(Duration d) {
    final m = d.inMinutes;
    final s = d.inSeconds % 60;
    return '$m:${s.toString().padLeft(2, '0')}';
  }
}
