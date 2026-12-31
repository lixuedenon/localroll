// apps/desktop/lib/ui/home_shell.dart
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:localroll_core/localroll_core.dart' show appName;

import '../app_services.dart';
import '../l10n/l10n.dart';
import 'app_nav.dart';
import 'away_page.dart';
import 'dashboard_page.dart';
import 'devices_page.dart';
import 'jobs_page.dart';
import 'library_page.dart';
import 'notices.dart';
import 'pair_prompt.dart';
import 'player/player_home.dart';
import 'screen/screen_page.dart';
import 'screen/screen_record.dart';
import 'settings_page.dart';
import 'text_window.dart';
import 'theme.dart';
import 'title_bar.dart';

class HomeShell extends StatefulWidget {
  const HomeShell({super.key, required this.services});

  final AppServices services;

  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<HomeShell> {
  final AppNav _nav = AppNav.instance;
  late final PairPrompter _prompter;
  late final Notices _notices;

  int _textsSeen = 0;
  bool _textOpen = false;

  /// Text from another device: show it in the text window, one at a time.
  Future<void> _showTexts() async {
    if (_textOpen) return;
    final hub = widget.services.hub;
    while (_textsSeen < hub.texts.length) {
      final t = hub.texts[_textsSeen++];
      // From a guest: in the corner, taken only with "Copy" (beta.250).
      if (t.guest) {
        _notices.showGuestText(t);
        continue;
      }
      final ctx = AppNav.instance.navigatorKey.currentContext;
      if (ctx == null) return;
      _textOpen = true;
      try {
        await showReceivedText(ctx, widget.services, t);
      } finally {
        _textOpen = false;
      }
    }
  }

  /// Texts from other devices pop up in the text window.
  void _onHub() {
    if (widget.services.hub.texts.length > _textsSeen) unawaited(_showTexts());
  }

  @override
  void dispose() {
    _prompter.dispose();
    _notices.dispose();
    widget.services.hub.removeListener(_onHub);
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    _prompter = PairPrompter(widget.services.server); // tap-to-pair dialogs
    _notices = Notices(widget.services); // accept? / all received / all sent
    _textsSeen = widget.services.hub.texts.length;
    widget.services.hub.addListener(_onHub);
    // Always start on Home: status, main actions, what needs attention.
    _nav.initialTab(AppNav.home);
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.services;
    // Same order as AppNav.home … AppNav.away.
    final pages = [
      DashboardPage(services: s),
      DevicesPage(services: s),
      LibraryPage(services: s),
      PlayerHome(services: s),
      ScreenPage(services: s),
      JobsPage(services: s),
      SettingsPage(services: s),
      AwayPage(services: s),
    ];
    return Scaffold(
      body: Row(
        children: [
          AppRail(services: s),
          Expanded(
            child: ListenableBuilder(
              listenable: _nav,
              builder: (context, _) => IndexedStack(index: _nav.tab, children: pages),
            ),
          ),
        ],
      ),
    );
  }
}

/// The left rail: the main sections. Also shown beside the player (so it
/// stays in reach); [onSelect] then leaves the player first.
class AppRail extends StatelessWidget {
  const AppRail({super.key, required this.services, this.selected, this.onSelect});

  final AppServices services;

  /// Shown as selected (null: the current section).
  final int? selected;
  final void Function(int tab)? onSelect;

  AppNav get _nav => AppNav.instance;

  void _go(int tab) => onSelect != null ? onSelect!(tab) : _nav.selectTab(tab);

  @override
  Widget build(BuildContext context) {
    final s = services;
    return ListenableBuilder(
      listenable: Listenable.merge([s.hub, s.converter, s.library, s.sender, s.net, s.server, s.peers, _nav, _nav.attention, ScreenRecorder.instance]),
      builder: (context, _) {
        final receiving = s.hub.transfers.any((t) => t.fraction != null && t.fraction! < 1);
        return Container(
          width: 184,
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Color(0xFF2563F0), Color(0xFF1A4FD6), Color(0xFF1640B8)],
            ),
          ),
          child: Column(
            children: [
              Expanded(
                // (A low window: the sections scroll, settings and exit stay.)
                child: SingleChildScrollView(
                  child: Column(
                    children: [
              const SizedBox(height: 18),
              const _Logo(),
              const SizedBox(height: 14),
              _RailItem(
                icon: Icons.home_outlined,
                selectedIcon: Icons.home_rounded,
                label: tr('nav.home'),
                selected: (selected ?? _nav.tab) == AppNav.home,
                onTap: () => _go(AppNav.home),
              ),
              // In this network / somewhere else (beta.225).
              _RailLabel(tr('nav.local')),
              _RailItem(
                icon: Icons.devices_other_outlined,
                selectedIcon: Icons.devices_other_rounded,
                label: tr('nav.transfer'),
                selected: (selected ?? _nav.tab) == AppNav.devices,
                dot: receiving || s.sender.busy,
                flash: _nav.attention.value > 0,
                onTap: () => _go(AppNav.devices),
              ),
              _RailItem(
                icon: Icons.photo_library_outlined,
                selectedIcon: Icons.photo_library_rounded,
                label: tr('nav.library'),
                selected: (selected ?? _nav.tab) == AppNav.library,
                dot: s.library.offline || s.library.missingAll > 0,
                onTap: () => _go(AppNav.library),
              ),
              _RailItem(
                icon: Icons.play_circle_outline_rounded,
                selectedIcon: Icons.play_circle_rounded,
                label: tr('nav.player'),
                selected: (selected ?? _nav.tab) == AppNav.player,
                onTap: () => _go(AppNav.player),
              ),
              _RailItem(
                icon: Icons.videocam_outlined,
                selectedIcon: Icons.videocam_rounded,
                label: tr('nav.screen'),
                selected: (selected ?? _nav.tab) == AppNav.screen,
                dot: ScreenRecorder.instance.recording,
                onTap: () => _go(AppNav.screen),
              ),
              _RailItem(
                icon: Icons.auto_fix_high_outlined,
                selectedIcon: Icons.auto_fix_high_rounded,
                label: tr('nav.convert'),
                selected: (selected ?? _nav.tab) == AppNav.convert,
                count: s.converter.pending,
                onTap: () => _go(AppNav.convert),
              ),
              _RailLabel(tr('nav.remote')),
              _RailItem(
                icon: Icons.public_outlined,
                selectedIcon: Icons.public_rounded,
                label: tr('nav.away'),
                selected: (selected ?? _nav.tab) == AppNav.away,
                state: (s.net.outsideOn, tr(s.net.outsideOn ? 'away.on' : 'away.off')),
                onTap: () => _go(AppNav.away),
              ),
                      const SizedBox(height: 8),
                    ],
                  ),
                ),
              ),
              _RailItem(
                icon: Icons.tune_outlined,
                selectedIcon: Icons.tune_rounded,
                label: tr('nav.settings'),
                selected: (selected ?? _nav.tab) == AppNav.settings,
                onTap: () => _go(AppNav.settings),
              ),
              _RailItem(
                icon: Icons.power_settings_new_rounded,
                selectedIcon: Icons.power_settings_new_rounded,
                label: tr('app.exit'),
                selected: false,
                quiet: true,
                onTap: () => confirmExit(s),
              ),
              const SizedBox(height: 14),
            ],
          ),
        );
      },
    );
  }
}

/// The app's mark and name at the top of the rail.
class _Logo extends StatelessWidget {
  const _Logo();

  @override
  Widget build(BuildContext context) => Column(children: [
        Container(
          width: 58,
          height: 58,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            gradient: const LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: [Color(0xFF7DD3FC), Color(0xFF3B82F6), Color(0xFF6D28D9)]),
            border: Border.all(color: Colors.white.withValues(alpha: 0.9), width: 2.5),
            boxShadow: const [BoxShadow(color: Color(0x5532E0C4), blurRadius: 16, spreadRadius: 1)],
          ),
          child: const Icon(Icons.play_arrow_rounded, color: Colors.white, size: 36),
        ),
        const SizedBox(height: 8),
        const Text(appName, style: TextStyle(color: Colors.white, fontSize: 20, fontWeight: FontWeight.w800, letterSpacing: -0.3)),
      ]);
}

/// Names a part of the rail.
class _RailLabel extends StatelessWidget {
  const _RailLabel(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(26, 12, 20, 4),
        child: Row(children: [
          Text(text, style: TextStyle(color: Colors.white.withValues(alpha: 0.7), fontSize: 12.5, fontWeight: FontWeight.w600)),
          const SizedBox(width: 10),
          Expanded(child: Container(height: 1, color: Colors.white.withValues(alpha: 0.2))),
        ]),
      );
}

/// Rail entry. The selected one glows like a safelight; nothing else moves.
class _RailItem extends StatefulWidget {
  const _RailItem({
    required this.icon,
    required this.selectedIcon,
    required this.label,
    required this.selected,
    required this.onTap,
    this.dot = false,
    this.count = 0,
    this.quiet = false,
    this.flash = false,
    this.state,
  });

  /// On / off, said at the end of the line ("reach it from outside").
  final (bool, String)? state;

  /// Needs the person: pulses until answered.
  final bool flash;

  final IconData icon;
  final IconData selectedIcon;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  /// Something is happening here (e.g. a phone is sending).
  final bool dot;

  /// Pending items (conversion queue).
  final int count;

  /// Exit: muted until hovered.
  final bool quiet;

  @override
  State<_RailItem> createState() => _RailItemState();
}

class _RailItemState extends State<_RailItem> with SingleTickerProviderStateMixin {
  bool _hover = false;
  late final AnimationController _pulse = AnimationController(vsync: this, duration: const Duration(milliseconds: 700));

  @override
  void initState() {
    super.initState();
    if (widget.flash) _pulse.repeat(reverse: true);
  }

  @override
  void didUpdateWidget(_RailItem old) {
    super.didUpdateWidget(old);
    if (widget.flash && !_pulse.isAnimating) _pulse.repeat(reverse: true);
    if (!widget.flash && _pulse.isAnimating) {
      _pulse
        ..stop()
        ..value = 0;
    }
  }

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (widget.flash) {
      return AnimatedBuilder(
        animation: _pulse,
        builder: (context, child) => DecoratedBox(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(14),
            color: LrColors.safelight.withValues(alpha: 0.10 + 0.35 * _pulse.value),
          ),
          child: child,
        ),
        child: _item(context),
      );
    }
    return _item(context);
  }

  Widget _item(BuildContext context) {
    final sel = widget.selected;
    final color = sel
        ? Colors.white
        : widget.quiet
            ? (_hover ? const Color(0xFFFFC2BD) : Colors.white.withValues(alpha: 0.72))
            : Colors.white.withValues(alpha: _hover ? 1 : 0.86);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 3),
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        onEnter: (_) => setState(() => _hover = true),
        onExit: (_) => setState(() => _hover = false),
        child: GestureDetector(
          onTap: widget.onTap,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 180),
            curve: Curves.easeOut,
            height: widget.quiet ? 40 : 48,
            padding: const EdgeInsets.symmetric(horizontal: 14),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(16),
              gradient: sel ? const LinearGradient(colors: [Color(0xFF4D8BFF), Color(0xFF3374FF)]) : null,
              color: sel ? null : (_hover ? Colors.white.withValues(alpha: 0.10) : Colors.transparent),
              boxShadow: sel ? const [BoxShadow(color: Color(0x55102A80), blurRadius: 14, offset: Offset(0, 5))] : null,
            ),
            child: Row(children: [
              Stack(clipBehavior: Clip.none, children: [
                Icon(sel ? widget.selectedIcon : widget.icon, color: color, size: widget.quiet ? 20 : 23),
                if (widget.dot)
                  Positioned(
                    right: -3,
                    top: -2,
                    child: Container(
                      width: 9,
                      height: 9,
                      decoration: BoxDecoration(color: LrColors.safelight, shape: BoxShape.circle, border: Border.all(color: Colors.white, width: 1.5)),
                    ),
                  ),
              ]),
              const SizedBox(width: 14),
              Expanded(
                child: Text(
                  widget.label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: widget.quiet ? 13 : 15, fontWeight: sel ? FontWeight.w700 : FontWeight.w500, color: color),
                ),
              ),
              if (widget.state case (final on, final text))
                Tooltip(
                  message: text,
                  child: Container(
                    width: 10,
                    height: 10,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: on ? const Color(0xFF3EE08A) : Colors.white.withValues(alpha: 0.35),
                    ),
                  ),
                ),
              if (widget.count > 0)
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
                  decoration: BoxDecoration(color: LrColors.safelight, borderRadius: BorderRadius.circular(8)),
                  child: Text('${widget.count}', style: const TextStyle(color: Color(0xFF2B1A00), fontSize: 11, fontWeight: FontWeight.w700)),
                ),
            ]),
          ),
        ),
      ),
    );
  }
}
