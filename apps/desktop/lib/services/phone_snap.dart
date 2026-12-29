// apps/desktop/lib/services/phone_snap.dart
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:localroll_core/localroll_core.dart';

import '../app_services.dart';
import '../l10n/l10n.dart';
import '../server/transfer_server.dart' show SnapWait;
import 'clipboard_files.dart';

/// "Take it with the phone" (beta.240): a paired phone is asked for a photo
/// — its owner says yes there, every time — and the photo comes here,
/// straight from phone to PC. In any program: a global key or the icon
/// beside the clock; the photo is pasted where the cursor is.
class PhoneSnap {
  PhoneSnap(this.s);

  final AppServices s;

  static const MethodChannel _ch = MethodChannel('keepnear/snap');

  /// Shows Keepnear's window (set by main).
  void Function()? showKeepnear;

  SnapWait? _wait;
  bool _busy = false;

  /// How long to wait for "yes", and then for the photo.
  static const Duration answer = Duration(minutes: 1), taking = Duration(minutes: 5);

  /// The phones that can be asked now: (id, name).
  List<(String, String)> get phones => [
        for (final t in s.phones)
          if (s.server.canSnap(t.id)) (t.id, t.name),
      ];

  void start() {
    _ch.setMethodCallHandler((c) async {
      if (c.method == 'noteClicked') _drop();
      if (c.method == 'trayClicked') unawaited(_fromTray());
      return null;
    });
    unawaited(_ch.invokeMethod<void>('tray', {'tip': appName}).then((_) {}, onError: (Object e) {
      DiagLog.log('snap', 'no icon beside the clock: $e');
    }));
  }

  void _drop() {
    final w = _wait;
    if (w != null) s.server.dropSnap(w);
  }

  Future<void> _note(String text, {String button = '', int hide = 0}) async {
    try {
      await _ch.invokeMethod<void>('note', {'text': text, 'button': button, 'hide': hide});
    } catch (_) {}
  }

  /// Asks phone [id]; the photo's bytes, or null and why ([failed]: a key of
  /// the texts; none: called off here).
  Future<(Uint8List?, String?)> ask(String id, {required String use, String? app, void Function()? onOpen, void Function(SnapWait w)? onWait}) async {
    var open = false;
    final w = s.server.askSnap(id, use: use, app: app, onOpen: () {
      open = true;
      onOpen?.call();
    });
    if (w == null) return (null, 'snap.gone');
    onWait?.call(w);
    DiagLog.log('snap', 'asked ${s.deviceName(id)} for a photo ($use${app == null ? '' : ', $app'})');
    var late = false;
    final a = Timer(answer, () {
      if (open || w.photo.isCompleted) return;
      late = true;
      s.server.dropSnap(w);
    });
    final b = Timer(answer + taking, () {
      if (w.photo.isCompleted) return;
      late = true;
      s.server.dropSnap(w);
    });
    try {
      final got = await w.photo.future;
      if (got != null) return (Uint8List.fromList(got), null);
      return (null, late ? 'snap.late' : 'snap.not_taken');
    } finally {
      a.cancel();
      b.cancel();
    }
  }

  /// A program's everyday name.
  static String programName(String exe, String name) {
    final e = exe.toLowerCase();
    const known = {
      'winword.exe': 'Word',
      'excel.exe': 'Excel',
      'powerpnt.exe': 'PowerPoint',
      'onenote.exe': 'OneNote',
      'outlook.exe': 'Outlook',
      'olk.exe': 'Outlook',
      'wps.exe': 'WPS',
      'et.exe': 'WPS',
      'wpp.exe': 'WPS',
      'chrome.exe': 'Chrome',
      'msedge.exe': 'Edge',
      'firefox.exe': 'Firefox',
    };
    if (e == 'wechat.exe' || e == 'weixin.exe') return tr('snap.wechat');
    final n = known[e] ?? (name.trim().isNotEmpty ? name.trim() : exe.replaceAll(RegExp(r'\.exe$', caseSensitive: false), ''));
    return n.length > 40 ? n.substring(0, 40) : n;
  }

  /// The global key: which phone (asked only when there are several).
  Future<void> fromKey() async {
    if (_busy) return; // already waiting: its note is on the screen
    final list = phones;
    if (list.isEmpty) return _note(tr('snap.none'), hide: 9000);
    var n = 0;
    if (list.length > 1) {
      n = (await _ch.invokeMethod<int>('menu', ['\u0001${tr('snap.title')}', '', for (final (_, name) in list) name]) ?? -1) - 2;
      if (n < 0) return;
    }
    await _into(list[n].$1);
  }

  Future<void> _fromTray() async {
    final list = _busy ? const <(String, String)>[] : phones;
    final n = await _ch.invokeMethod<int>('menu', [
          if (list.isEmpty) '\u0001${tr(_busy ? 'snap.waiting_short' : 'snap.none_short')}',
          for (final (_, name) in list) '${tr('snap.title')}: $name',
          '',
          tr('snap.show'),
        ]) ??
        -1;
    if (n < 0) return;
    if (n < list.length) {
      await _into(list[n].$1);
    } else {
      showKeepnear?.call();
    }
  }

  Future<void> _into(String id) async {
    if (_busy) return;
    _busy = true;
    final phone = s.deviceName(id);
    try {
      final t = await _ch.invokeMethod<Map<Object?, Object?>>('target') ?? const {};
      final hwnd = (t['hwnd'] as num?)?.toInt() ?? 0;
      final own = t['own'] == true || hwnd == 0;
      final app = own ? null : programName(t['exe'] as String? ?? '', t['name'] as String? ?? '');
      await _note(tr('snap.asked', {'name': phone}), button: tr('common.cancel'));
      final (photo, why) = await ask(
        id,
        use: 'app',
        app: app,
        onWait: (w) => _wait = w,
        onOpen: () => unawaited(_note(tr('snap.taking', {'name': phone}), button: tr('common.cancel'))),
      );
      if (photo == null) return await _note(tr(why ?? 'snap.not_taken', {'name': phone}), hide: 6000);
      if (!await copyPhoto(photo)) return await _note(tr('snap.failed'), hide: 8000);
      // Kept off the front meanwhile, or run as administrator: the person
      // pastes it.
      final done = own ? 'own' : await _ch.invokeMethod<String>('paste', hwnd) ?? 'gone';
      DiagLog.log('snap', 'into ${t['exe']}: $done');
      await _note(done == 'ok' ? tr('snap.pasted', {'prog': app!}) : tr('snap.copied'), hide: done == 'ok' ? 4000 : 12000);
    } catch (e) {
      DiagLog.error('snap', e);
      await _note(tr('snap.failed'), hide: 8000);
    } finally {
      _wait = null;
      _busy = false;
    }
  }

  /// Off Windows (tests): nothing to do.
  static bool get supported => Platform.isWindows;
}
