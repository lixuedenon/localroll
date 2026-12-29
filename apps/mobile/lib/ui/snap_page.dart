// apps/mobile/lib/ui/snap_page.dart
import 'dart:async';
import 'dart:io';

import 'package:camera/camera.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:localroll_core/localroll_core.dart';
import 'package:photo_manager/photo_manager.dart' show PhotoManager;

import '../l10n/l10n.dart';
import '../services/discovery.dart';
import '../services/mobile_settings.dart';
import '../services/outside.dart';
import '../services/snap_queue.dart';
import 'theme.dart';

/// Photos straight to a PC (beta.240): each goes as it is taken and stays
/// out of the phone's album. Work photos: receipts, goods, a building site.
class SnapPage extends StatefulWidget {
  const SnapPage({super.key, required this.settings, required this.discovery});

  final MobileSettings settings;
  final DesktopDiscovery discovery;

  @override
  State<SnapPage> createState() => _SnapPageState();
}

class _SnapPageState extends State<SnapPage> with WidgetsBindingObserver {
  CameraController? _cam;
  String? _error;
  bool _denied = false, _taking = false, _flash = false, _opening = false;
  late PairedDesktop? _pc = widget.settings.current ?? widget.settings.desktops.firstOrNull;

  SnapQueue get _queue => SnapQueue.instance!;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (_pc case final pc?) {
      _queue.begin(pc.id);
      unawaited(_open());
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_cam?.dispose());
    super.dispose();
  }

  /// The camera is given back while the app is away.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (_pc == null) return;
    if (state == AppLifecycleState.paused || state == AppLifecycleState.hidden) {
      final c = _cam;
      _cam = null;
      if (c != null) {
        if (mounted) setState(() {});
        unawaited(c.dispose());
      }
    } else if (state == AppLifecycleState.resumed && _cam == null) {
      unawaited(_open());
    }
  }

  Future<void> _open() async {
    if (_opening) return;
    _opening = true;
    CameraController? c;
    try {
      final all = await availableCameras();
      final back = all.where((x) => x.lensDirection == CameraLensDirection.back).firstOrNull ?? all.firstOrNull;
      if (back == null) throw CameraException('none', 'no camera');
      c = CameraController(back, ResolutionPreset.max, enableAudio: false, imageFormatGroup: ImageFormatGroup.jpeg);
      await c.initialize();
      await c.setFlashMode(_flash ? FlashMode.auto : FlashMode.off);
      if (!mounted) {
        await c.dispose();
        return;
      }
      setState(() {
        _cam = c;
        _error = null;
      });
    } catch (e) {
      DiagLog.log('snap', 'camera: $e');
      unawaited(c?.dispose());
      if (mounted) {
        setState(() {
          _denied = e is CameraException && e.code.contains('AccessDenied');
          _error = tr(_denied ? 'snap.denied' : 'snap.no_camera');
        });
      }
    } finally {
      _opening = false;
    }
  }

  Future<void> _take() async {
    final c = _cam, pc = _pc;
    if (c == null || pc == null || _taking) return;
    setState(() => _taking = true);
    try {
      unawaited(HapticFeedback.mediumImpact());
      final x = await c.takePicture();
      final show = await File(x.path).readAsBytes();
      await _queue.add(pc, File(x.path));
      if (mounted) setState(() => _thumb = show);
    } catch (e) {
      DiagLog.error('snap', e);
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(tr('ptool.failed'))));
    } finally {
      if (mounted) setState(() => _taking = false);
    }
  }

  Uint8List? _thumb;

  Future<void> _focus(TapDownDetails d, Size size) async {
    final c = _cam;
    if (c == null) return;
    final p = Offset((d.localPosition.dx / size.width).clamp(0.0, 1.0), (d.localPosition.dy / size.height).clamp(0.0, 1.0));
    try {
      await c.setFocusPoint(p);
      await c.setExposurePoint(p);
    } catch (_) {} // a camera that can't
  }

  Future<void> _pick() async {
    final got = await showModalBottomSheet<PairedDesktop>(
      context: context,
      showDragHandle: true,
      builder: (c) => SafeArea(
        child: ListView(shrinkWrap: true, children: [
          for (final d in widget.settings.desktops)
            ListTile(
              leading: const Icon(Icons.computer_rounded),
              title: Text(d.name),
              subtitle: Text(tr(widget.discovery.isOnline(d.id) ? 'home.pc_online' : 'send.off_waits')),
              trailing: d.id == _pc?.id ? const Icon(Icons.check_rounded, color: LrColors.safelight) : null,
              onTap: () => Navigator.pop(c, d),
            ),
        ]),
      ),
    );
    if (got == null || got.id == _pc?.id || !mounted) return;
    _queue.begin(got.id);
    setState(() => _pc = got);
  }

  @override
  Widget build(BuildContext context) => Theme(data: buildLrTheme(), child: Builder(builder: _build));

  Widget _build(BuildContext context) {
    final pc = _pc, c = _cam;
    if (pc == null) {
      return Scaffold(
        appBar: AppBar(title: Text(tr('scank.snap'))),
        body: Center(child: Padding(padding: const EdgeInsets.all(32), child: Text(tr('home.tile_pc_library_none'), textAlign: TextAlign.center))),
      );
    }
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        title: InkWell(
          onTap: widget.settings.desktops.length > 1 ? _pick : null,
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Flexible(child: Text(tr('home.send_to', {'name': pc.name}), overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 16))),
            if (widget.settings.desktops.length > 1) const Icon(Icons.arrow_drop_down_rounded),
          ]),
        ),
        actions: [
          IconButton(
            tooltip: tr('snap.flash'),
            onPressed: () async {
              setState(() => _flash = !_flash);
              try {
                await _cam?.setFlashMode(_flash ? FlashMode.auto : FlashMode.off);
              } catch (_) {}
            },
            icon: Icon(_flash ? Icons.flash_auto_rounded : Icons.flash_off_rounded),
          ),
        ],
      ),
      body: Column(children: [
        Expanded(
          child: _error != null
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(32),
                    child: Column(mainAxisSize: MainAxisSize.min, children: [
                      Text(_error!, textAlign: TextAlign.center),
                      if (_denied) ...[
                        const SizedBox(height: 16),
                        FilledButton(onPressed: () => unawaited(PhotoManager.openSetting()), child: Text(tr('home.open_settings'))),
                      ],
                    ]),
                  ),
                )
              : c == null || !c.value.isInitialized
                  ? const Center(child: CircularProgressIndicator())
                  : Center(
                      child: CameraPreview(
                        c,
                        child: LayoutBuilder(
                          builder: (_, b) => GestureDetector(
                            behavior: HitTestBehavior.opaque,
                            onTapDown: (d) => unawaited(_focus(d, b.biggest)),
                            child: AnimatedOpacity(
                              opacity: _taking ? 0.6 : 0,
                              duration: const Duration(milliseconds: 80),
                              child: const ColoredBox(color: Colors.black),
                            ),
                          ),
                        ),
                      ),
                    ),
        ),
        ListenableBuilder(
          listenable: Listenable.merge([_queue, widget.discovery]),
          builder: (context, _) {
            final sent = _queue.sent(pc.id), wait = _queue.waiting(pc.id);
            final on = widget.discovery.isOnline(pc.id) || Outside.instance.away(pc.id);
            return Padding(
              padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
              child: Text(
                [
                  if (sent > 0) tr('snap.sent', {'n': sent, 'pc': pc.name}),
                  if (wait > 0) tr(on ? 'snap.going' : 'snap.waiting', {'n': wait}),
                  if (sent == 0 && wait == 0) tr('snap.hint'),
                ].join(' · '),
                textAlign: TextAlign.center,
                maxLines: 2,
              ),
            );
          },
        ),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(20, 14, 20, 16),
            child: Row(children: [
              SizedBox(
                width: 84,
                height: 56,
                child: _thumb == null
                    ? null
                    : Align(
                        alignment: AlignmentDirectional.centerStart,
                        child: ClipRRect(borderRadius: BorderRadius.circular(8), child: Image.memory(_thumb!, width: 56, height: 56, fit: BoxFit.cover, cacheWidth: 170, gaplessPlayback: true)),
                      ),
              ),
              Expanded(
                child: Center(
                  child: Semantics(
                    button: true,
                    label: tr('snap.take'),
                    child: GestureDetector(
                      onTap: _take,
                      child: Container(
                        width: 72,
                        height: 72,
                        padding: const EdgeInsets.all(5),
                        decoration: BoxDecoration(shape: BoxShape.circle, border: Border.all(color: Colors.white, width: 4)),
                        child: DecoratedBox(decoration: BoxDecoration(shape: BoxShape.circle, color: c == null || _taking ? Colors.white38 : Colors.white)),
                      ),
                    ),
                  ),
                ),
              ),
              SizedBox(
                width: 84,
                child: TextButton(onPressed: () => Navigator.pop(context), child: Text(tr('snap.end'), textAlign: TextAlign.center, maxLines: 2)),
              ),
            ]),
          ),
        ),
      ]),
    );
  }
}
