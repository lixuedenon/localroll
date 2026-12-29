// apps/desktop/lib/ui/title_bar.dart
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:localroll_core/localroll_core.dart' show DiagLog, appName;
import 'package:window_manager/window_manager.dart';

import '../app_services.dart';
import '../l10n/l10n.dart';
import '../services/peers.dart' show SendJobState;
import '../services/hotspot.dart';
import '../services/update_restart.dart';
import '../services/receive_hub.dart';
import '../services/run_flag.dart';
import '../services/bg_tasks.dart';
import '../services/elevation.dart';
import 'app_nav.dart';
import 'theme.dart';
import 'transfers_panel.dart';
import 'lr_dialog.dart';
import '../services/child_procs.dart';

/// Our own title bar (the native one is hidden): Back, app name, drag area,
/// minimise / maximise / close. Close asks first, so a stray click on the
/// little × never cuts off a transfer.
class LrTitleBar extends StatefulWidget {
  const LrTitleBar({super.key, required this.services});

  final AppServices services;

  @override
  State<LrTitleBar> createState() => _LrTitleBarState();
}

class _LrTitleBarState extends State<LrTitleBar> with WindowListener {
  bool _maximized = false;

  @override
  void initState() {
    super.initState();
    windowManager.addListener(this);
    windowManager.isMaximized().then((v) {
      if (mounted) setState(() => _maximized = v);
    });
  }

  @override
  void dispose() {
    windowManager.removeListener(this);
    super.dispose();
  }

  @override
  void onWindowMaximize() => setState(() => _maximized = true);

  @override
  void onWindowUnmaximize() => setState(() => _maximized = false);

  /// The system close (Alt+F4, taskbar "Close window") lands here too.
  @override
  void onWindowClose() => confirmExit(widget.services);

  @override
  Widget build(BuildContext context) {
    return Container(
      height: 44,
      decoration: const BoxDecoration(
        color: LrColors.ink,
        // The safelight: a thin amber glow along the top edge of the window.
        border: Border(top: BorderSide(color: LrColors.safelight, width: 2)),
        boxShadow: [BoxShadow(color: Color(0x33FFB547), blurRadius: 18, offset: Offset(0, -6))],
      ),
      child: Row(
        children: [
          const SizedBox(width: 6),
          // Back only while a page is open (the main screen has the rail);
          // two or more pages: "Main screen" too.
          ListenableBuilder(
            listenable: AppNav.instance,
            builder: (context, _) => !AppNav.instance.canGoBack
                ? const SizedBox.shrink()
                : Row(mainAxisSize: MainAxisSize.min, children: [
                    _BarButton(
                      tooltip: tr('app.back'),
                      icon: Icons.arrow_back_rounded,
                      label: tr('app.back'),
                      onPressed: AppNav.instance.back,
                    ),
                    if (AppNav.instance.deep) ...[
                      const SizedBox(width: 4),
                      _BarButton(
                        tooltip: tr('app.to_main'),
                        icon: Icons.home_rounded,
                        label: tr('app.to_main'),
                        onPressed: () => unawaited(AppNav.instance.toMain()),
                      ),
                    ],
                    const SizedBox(width: 8),
                  ]),
          ),
          const _Mark(),
          const SizedBox(width: 10),
          Text(appName, style: Theme.of(context).textTheme.titleMedium?.copyWith(letterSpacing: 0.2)),
          const Expanded(child: _DragArea()),
          TransfersButton(services: widget.services),
          const SizedBox(width: 6),
          _BarButton(tooltip: tr('app.minimize'), icon: Icons.remove_rounded, onPressed: windowManager.minimize),
          _BarButton(
            tooltip: tr(_maximized ? 'app.restore' : 'app.maximize'),
            icon: _maximized ? Icons.filter_none_rounded : Icons.crop_square_rounded,
            iconSize: _maximized ? 15 : 18,
            onPressed: () => _maximized ? windowManager.unmaximize() : windowManager.maximize(),
          ),
          // While a photo/video is open, × closes the viewer (back to the
          // library) instead of quitting — the natural "I'm done" click.
          ListenableBuilder(
            listenable: AppNav.instance,
            builder: (context, _) => AppNav.instance.hasPage
                ? _BarButton(
                    tooltip: tr('app.close_viewer'),
                    icon: Icons.close_rounded,
                    onPressed: AppNav.instance.back,
                  )
                : _BarButton(
                    tooltip: tr('app.close'),
                    icon: Icons.close_rounded,
                    danger: true,
                    onPressed: () => confirmExit(widget.services),
                  ),
          ),
        ],
      ),
    );
  }
}

/// The empty part of the bar: drag to move the window (a maximized one is
/// put back to its normal size first, as Windows' own title bars do);
/// double-click to maximize / restore.
class _DragArea extends StatelessWidget {
  const _DragArea();

  @override
  Widget build(BuildContext context) => GestureDetector(
        behavior: HitTestBehavior.translucent,
        onPanStart: (_) async {
          if (await windowManager.isMaximized()) await windowManager.unmaximize();
          await windowManager.startDragging();
        },
        onDoubleTap: () async => await windowManager.isMaximized() ? windowManager.unmaximize() : windowManager.maximize(),
        child: const SizedBox.expand(),
      );
}

/// Aperture-like mark: an amber ring with a cyan core.
class _Mark extends StatelessWidget {
  const _Mark();

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 22,
      height: 22,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: Border.all(color: LrColors.safelight, width: 2.5),
        boxShadow: const [BoxShadow(color: Color(0x55FFB547), blurRadius: 10)],
      ),
      alignment: Alignment.center,
      child: Container(
        width: 7,
        height: 7,
        decoration: const BoxDecoration(shape: BoxShape.circle, color: LrColors.verified),
      ),
    );
  }
}

class _BarButton extends StatefulWidget {
  const _BarButton({
    required this.tooltip,
    required this.icon,
    required this.onPressed,
    this.danger = false,
    this.iconSize = 18,
    this.label,
  });

  /// Shown next to the icon (used for Back, so it reads as a real button).
  final String? label;

  final String tooltip;
  final IconData icon;
  final VoidCallback? onPressed;
  final bool danger;
  final double iconSize;

  @override
  State<_BarButton> createState() => _BarButtonState();
}

class _BarButtonState extends State<_BarButton> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onPressed != null;
    final bg = !_hover || !enabled
        ? Colors.transparent
        : widget.danger
            ? LrColors.danger
            : LrColors.raised;
    final fg = !enabled
        ? LrColors.line
        : (_hover && widget.danger)
            ? Colors.white
            : LrColors.text;
    // No Tooltip here: the title bar lives above the Navigator's Overlay.
    return Semantics(
      button: true,
      label: widget.tooltip,
      child: MouseRegion(
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          onTap: widget.onPressed,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 120),
            constraints: const BoxConstraints(minWidth: 46),
            height: widget.label == null ? 44 : 32,
            padding: widget.label == null ? null : const EdgeInsets.symmetric(horizontal: 10),
            decoration: BoxDecoration(
              color: bg,
              borderRadius: widget.label == null ? null : BorderRadius.circular(8),
            ),
            alignment: Alignment.center,
            child: widget.label == null
                ? Icon(widget.icon, size: widget.iconSize, color: fg)
                : Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(widget.icon, size: widget.iconSize, color: fg),
                      const SizedBox(width: 6),
                      Text(widget.label!, style: TextStyle(color: fg, fontSize: 13)),
                    ],
                  ),
          ),
        ),
      ),
    );
  }
}

bool _asking = false;

/// Asks before quitting; warns when phones are still sending.
Future<void> confirmExit(AppServices services) async {
  final ctx = AppNav.instance.navigatorKey.currentContext;
  if (ctx == null || _asking) return;
  _asking = true;
  final busy = services.hub.transfers
      .where((t) => t.state == TransferState.receiving || t.state == TransferState.verifying)
      .length;
  // Still making something (a recording, a clip, a PDF…).
  final making = BgTasks.instance.busy;
  // Being sent, or next in the queue.
  final sending = services.sender.jobs.where((j) => j.active || j.state == SendJobState.waiting).length;
  final warn = busy > 0 || making > 0 || sending > 0;
  final ok = await showLrDialog<bool>(
    context: ctx,
    builder: (context) => AlertDialog(
      icon: Icon(warn ? Icons.sync_problem_rounded : Icons.power_settings_new_rounded,
          color: warn ? LrColors.safelight : LrColors.muted, size: 32),
      title: Text(tr('exit.title')),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 380),
        child: Text([
          if (busy > 0) tr('exit.body_busy', {'count': busy}),
          if (sending > 0) tr('exit.sending', {'count': sending}),
          if (making > 0) tr('task.exit_busy', {'count': making}),
          if (!warn) tr('exit.body'),
        ].join('\n\n')),
      ),
      actions: [
        OutlinedButton(onPressed: () => Navigator.of(context).pop(false), child: Text(tr('exit.stay'))),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: warn ? LrColors.danger : LrColors.safelight,
            foregroundColor: warn ? Colors.white : const Color(0xFF2B1A00),
          ),
          onPressed: () => Navigator.of(context).pop(true),
          child: Text(tr('exit.quit')),
        ),
      ],
    ),
  );
  _asking = false;
  if (ok == true) await _quit(services);
}

/// Quits at once (the update script asks for it; see [watchQuitRequest]).
Future<void> quitNow(AppServices services) => _quit(services);

/// The update script can't close a Keepnear running as administrator from
/// a normal shell; it leaves a file in the user's temp folder instead, and
/// Keepnear quits by itself when it sees it.
void watchQuitRequest(AppServices services) {
  final f = File('${Directory.systemTemp.path}${Platform.pathSeparator}keepnear-quit.request');
  try {
    if (f.existsSync()) f.deleteSync(); // an old one: not for us
  } catch (_) {}
  Timer.periodic(const Duration(seconds: 1), (t) async {
    if (!f.existsSync()) return;
    t.cancel();
    try {
      f.deleteSync();
    } catch (_) {}
    DiagLog.log('start', 'asked to quit (update)');
    await UpdateRestart.closing(services.settings.dataDir);
    await _quit(services);
  });
}

Future<void> _quit(AppServices services) async {
  // Disappear at once; tidy up behind the scenes, then end the process.
  try {
    await windowManager.hide();
  } catch (_) {}
  // The hotspot was Keepnear's doing: off with it.
  if (Hotspot.instance.on) await Hotspot.instance.stop().timeout(const Duration(seconds: 5), onTimeout: () => false);
  await services.shutdown();
  ChildProcs.killAll(); // no ffmpeg / lr_pdf left behind holding the app folder
  RunFlag.clear();
  try {
    await windowManager.destroy().timeout(const Duration(seconds: 2));
  } catch (_) {}
  exit(0);
}

/// Running as administrator (files can't be dragged in): open again as a
/// normal user, after asking.
Future<void> reopenAsUser(BuildContext context, AppServices services) async {
  final ok = await showLrDialog<bool>(
    context: context,
    builder: (c) => AlertDialog(
      icon: const Icon(Icons.admin_panel_settings_rounded, color: LrColors.safelight, size: 32),
      title: Text(tr('admin.title')),
      content: SizedBox(width: 440, child: Text(tr('admin.body'))),
      actions: [
        TextButton(onPressed: () => Navigator.pop(c, false), child: Text(tr('common.cancel'))),
        FilledButton(onPressed: () => Navigator.pop(c, true), child: Text(tr('admin.reopen'))),
      ],
    ),
  );
  if (ok != true) return;
  if (await Elevation.startAgainAsUser()) await _quit(services);
}
