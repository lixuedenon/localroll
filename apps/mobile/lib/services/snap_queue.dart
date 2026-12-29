// apps/mobile/lib/services/snap_queue.dart
import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:localroll_core/localroll_core.dart';
import 'package:path_provider/path_provider.dart';

import 'discovery.dart';
import 'file_sender.dart';
import 'mobile_settings.dart';

/// Photos taken "straight to the PC" (beta.240): never in this phone's
/// album; kept in the app's own folder until the PC has them for certain
/// (checked by size and SHA-256 like everything sent), then deleted.
class SnapQueue extends ChangeNotifier {
  SnapQueue(this.settings, this.discovery, {Future<Directory> Function()? root, Future<bool> Function(PairedDesktop pc, File f)? send})
      : _root = root ?? (() async => Directory('${(await getApplicationSupportDirectory()).path}/snaps')) {
    _send = send ?? _sendFile;
  }

  static SnapQueue? instance;

  final MobileSettings settings;
  final DesktopDiscovery discovery;
  final Future<Directory> Function() _root;
  late final Future<bool> Function(PairedDesktop pc, File f) _send;

  final Map<String, List<File>> _wait = {};
  final Map<String, int> _sent = {};
  final Set<String> _busy = {};
  Timer? _again;
  int _n = 0;

  int waiting(String pcId) => _wait[pcId]?.length ?? 0;

  /// Sent since the page was opened ([begin]).
  int sent(String pcId) => _sent[pcId] ?? 0;
  void begin(String pcId) => _sent[pcId] = 0;

  /// What was not sent when the app was closed; goes on by itself.
  Future<void> load() async {
    try {
      final root = await _root();
      if (await root.exists()) {
        await for (final d in root.list()) {
          if (d is! Directory) continue;
          final id = d.uri.pathSegments.lastWhere((s) => s.isNotEmpty);
          final files = [await for (final f in d.list()) if (f is File && f.path.endsWith('.jpg')) f]..sort((a, b) => a.path.compareTo(b.path));
          final pc = settings.desktops.where((x) => _folder(x.id) == id).firstOrNull;
          if (pc != null && files.isNotEmpty) (_wait[pc.id] ??= []).addAll(files);
        }
      }
    } catch (e) {
      DiagLog.log('snap', 'not read: $e');
    }
    discovery.addListener(_look);
    _look();
  }

  static String _folder(String id) => shortKey(id);

  /// [photo] goes to [pc] as soon as it can (moved into the queue).
  Future<void> add(PairedDesktop pc, File photo) async {
    final dir = await Directory('${(await _root()).path}/${_folder(pc.id)}').create(recursive: true);
    final t = DateTime.now();
    String two(int v) => v.toString().padLeft(2, '0');
    final name = 'IMG_${t.year}${two(t.month)}${two(t.day)}_${two(t.hour)}${two(t.minute)}${two(t.second)}_${(++_n).toString().padLeft(3, '0')}.jpg';
    final f = await photo.copy('${dir.path}/$name');
    unawaited(photo.delete().then((_) {}, onError: (Object _) {}));
    (_wait[pc.id] ??= []).add(f);
    notifyListeners();
    unawaited(_pump(pc.id));
  }

  void _look() {
    for (final id in _wait.keys.toList()) {
      if (discovery.isOnline(id)) unawaited(_pump(id));
    }
  }

  Future<void> _pump(String id) async {
    if (!_busy.add(id)) return;
    try {
      while (_wait[id]?.isNotEmpty ?? false) {
        final pc = settings.byId(id);
        if (pc == null) return;
        final f = _wait[id]!.first;
        if (!await _send(pc, f)) {
          // Tried again when the PC shows up, and in a while anyway.
          _again?.cancel();
          _again = Timer(const Duration(seconds: 15), _look);
          return;
        }
        _wait[id]!.remove(f);
        _sent[id] = sent(id) + 1;
        notifyListeners();
        try {
          await f.delete();
        } catch (_) {}
      }
    } finally {
      _busy.remove(id);
    }
  }

  Future<bool> _sendFile(PairedDesktop pc, File f) async {
    if (!await f.exists()) return true;
    final s = FileSender(settings: settings, discovery: discovery, files: [f], desktop: pc, quiet: true);
    await s.run();
    return s.state == FileSendState.done;
  }

  @override
  void dispose() {
    discovery.removeListener(_look);
    _again?.cancel();
    super.dispose();
  }
}
