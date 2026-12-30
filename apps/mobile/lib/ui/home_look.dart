// apps/mobile/lib/ui/home_look.dart
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// The home page's light look: a blue sky at the top with soft swirls,
/// frosted white cards, pastel tiles. (The other pages keep the dark look
/// for now.)
class HomeColors {
  HomeColors._();

  static const skyTop = Color(0xFF1456E8);
  static const skyMid = Color(0xFF2F7BFF);
  static const skyLow = Color(0xFF7DB4FF);
  static const page = Color(0xFFEFF4FD);
  static const ink = Color(0xFF0C1E45);
  static const muted = Color(0xFF5D6D8E);
  static const blue = Color(0xFF1E63F0);
  static const blueDeep = Color(0xFF0B47C9);
  static const green = Color(0xFF1FB86A);
  static const line = Color(0xFFDDE6F6);
  static const glass = Color(0xE6FFFFFF);
}

/// The app's look: light, blue (full-screen viewers stay dark).
ThemeData buildLightTheme() => homeTheme(ThemeData(useMaterial3: true, brightness: Brightness.light));

/// The light blue theme on top of [base].
ThemeData homeTheme(ThemeData base) {
  final scheme = ColorScheme.fromSeed(seedColor: HomeColors.blue, brightness: Brightness.light).copyWith(
    primary: HomeColors.blue,
    onPrimary: Colors.white,
    surface: Colors.white,
    onSurface: HomeColors.ink,
    onSurfaceVariant: HomeColors.muted,
    outline: HomeColors.line,
  );
  return base.copyWith(
    colorScheme: scheme,
    scaffoldBackgroundColor: HomeColors.page,
    textTheme: base.textTheme.apply(bodyColor: HomeColors.ink, displayColor: HomeColors.ink),
    iconTheme: const IconThemeData(color: HomeColors.blue),
    dividerTheme: const DividerThemeData(color: HomeColors.line),
    switchTheme: SwitchThemeData(
      thumbColor: WidgetStateProperty.resolveWith((s) => Colors.white),
      trackColor: WidgetStateProperty.resolveWith((s) => s.contains(WidgetState.selected) ? HomeColors.blue : const Color(0xFFC9D4E8)),
      trackOutlineColor: WidgetStateProperty.all(Colors.transparent),
    ),
    textButtonTheme: TextButtonThemeData(style: TextButton.styleFrom(foregroundColor: HomeColors.blue)),
    appBarTheme: const AppBarTheme(
      backgroundColor: HomeColors.skyTop,
      foregroundColor: Colors.white,
      elevation: 0,
      scrolledUnderElevation: 0,
      systemOverlayStyle: SystemUiOverlayStyle.light,
    ),
    cardTheme: CardThemeData(
      color: Colors.white,
      elevation: 0,
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16), side: const BorderSide(color: HomeColors.line)),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: HomeColors.blue,
        foregroundColor: Colors.white,
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
        shape: const StadiumBorder(),
      ),
    ),
    dialogTheme: DialogThemeData(backgroundColor: Colors.white, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20))),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: Colors.white,
      border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: HomeColors.line)),
      enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: const BorderSide(color: HomeColors.line)),
    ),
    snackBarTheme: const SnackBarThemeData(behavior: SnackBarBehavior.floating),
    progressIndicatorTheme: const ProgressIndicatorThemeData(color: HomeColors.blue),
    chipTheme: base.chipTheme.copyWith(selectedColor: HomeColors.blue.withValues(alpha: 0.15)),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: HomeColors.blue,
        side: const BorderSide(color: Color(0xFFB9CDF5)),
        backgroundColor: Colors.white.withValues(alpha: 0.7),
        shape: const StadiumBorder(),
      ),
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: Colors.white,
      indicatorColor: HomeColors.blue,
      iconTheme: WidgetStateProperty.resolveWith(
        (s) => IconThemeData(color: s.contains(WidgetState.selected) ? Colors.white : const Color(0xFF7A88A6)),
      ),
      labelTextStyle: WidgetStateProperty.resolveWith(
        (s) => TextStyle(
          fontSize: 12,
          fontWeight: s.contains(WidgetState.selected) ? FontWeight.w700 : FontWeight.w500,
          color: s.contains(WidgetState.selected) ? HomeColors.blue : const Color(0xFF7A88A6),
        ),
      ),
    ),
  );
}

/// The sky behind the top of the home page: a blue gradient fading into
/// the page, with a few soft light swirls.
/// Words to tap on the blue bar at the top (blue on blue until beta.242).
final ButtonStyle barButton = TextButton.styleFrom(foregroundColor: Colors.white, textStyle: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w700));

class HomeBackdrop extends StatelessWidget {
  const HomeBackdrop({super.key, required this.height});

  /// How much is shown of it; its light lower part stays out of sight.
  final double height;

  @override
  Widget build(BuildContext context) => SizedBox(
        height: height,
        width: double.infinity,
        child: ClipRect(
          child: OverflowBox(
            alignment: Alignment.topCenter,
            minHeight: height * 1.7,
            maxHeight: height * 1.7,
            child: SizedBox.expand(child: CustomPaint(painter: _SkyPainter())),
          ),
        ),
      );
}

class _SkyPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final r = Offset.zero & size;
    canvas.drawRect(
      r,
      Paint()
        ..shader = const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomCenter,
          colors: [HomeColors.skyTop, HomeColors.skyMid, HomeColors.skyLow, HomeColors.page],
          stops: [0, 0.45, 0.78, 1],
        ).createShader(r),
    );
    // Swirls: wide soft strokes of light.
    void swirl(double y, double amp, double width, double alpha, double phase) {
      final p = Path()..moveTo(-20, y);
      for (var x = -20.0; x <= size.width + 20; x += 8) {
        p.lineTo(x, y + math.sin(x / size.width * math.pi * 1.4 + phase) * amp);
      }
      canvas.drawPath(
        p,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = width
          ..strokeCap = StrokeCap.round
          ..color = Colors.white.withValues(alpha: alpha)
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 6),
      );
    }

    swirl(size.height * 0.18, 26, 38, 0.10, 0.6);
    swirl(size.height * 0.34, 34, 22, 0.14, 2.2);
    swirl(size.height * 0.52, 20, 54, 0.08, 4.0);
    // A glow at the top right.
    canvas.drawCircle(
      Offset(size.width * 0.88, size.height * 0.08),
      size.width * 0.38,
      Paint()
        ..shader = RadialGradient(colors: [Colors.white.withValues(alpha: 0.22), Colors.white.withValues(alpha: 0)])
            .createShader(Rect.fromCircle(center: Offset(size.width * 0.88, size.height * 0.08), radius: size.width * 0.38)),
    );
  }

  @override
  bool shouldRepaint(_SkyPainter old) => false;
}

/// LocalRoll's mark drawn here: a play button in a soft rounded tile, with
/// a blue and a green arrow going round it (send and receive).
class LogoMark extends StatelessWidget {
  const LogoMark({super.key, this.size = 52});

  final double size;

  @override
  Widget build(BuildContext context) => SizedBox(width: size, height: size, child: CustomPaint(painter: _LogoPainter()));
}

class _LogoPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size s) {
    final c = s.center(Offset.zero);
    final r = s.width / 2;
    // The tile.
    final tile = RRect.fromRectAndRadius(Rect.fromCircle(center: c, radius: r * 0.62), Radius.circular(r * 0.36));
    canvas.drawRRect(
      tile.shift(Offset(0, r * 0.06)),
      Paint()
        ..color = const Color(0x33000A40)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 4),
    );
    canvas.drawRRect(
      tile,
      Paint()
        ..shader = const LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: [Colors.white, Color(0xFFD9E7FF)])
            .createShader(tile.outerRect),
    );
    // Play.
    final t = Path()
      ..moveTo(c.dx - r * 0.18, c.dy - r * 0.26)
      ..lineTo(c.dx + r * 0.28, c.dy)
      ..lineTo(c.dx - r * 0.18, c.dy + r * 0.26)
      ..close();
    canvas.drawPath(
      t,
      Paint()
        ..shader = const LinearGradient(colors: [HomeColors.blue, Color(0xFF00B4FF)]).createShader(t.getBounds()),
    );
    // Two arrows round it.
    void arc(double start, double sweep, List<Color> colors) {
      final rect = Rect.fromCircle(center: c, radius: r * 0.86);
      final p = Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = r * 0.16
        ..strokeCap = StrokeCap.round
        ..shader = SweepGradient(startAngle: start, endAngle: start + sweep, colors: colors).createShader(rect);
      canvas.drawArc(rect, start, sweep, false, p);
      // The arrow head.
      final end = start + sweep;
      final tip = c + Offset(math.cos(end), math.sin(end)) * r * 0.86;
      final dir = Offset(-math.sin(end), math.cos(end));
      final side = Offset(math.cos(end), math.sin(end));
      final head = Path()
        ..moveTo(tip.dx + dir.dx * r * 0.2, tip.dy + dir.dy * r * 0.2)
        ..lineTo(tip.dx + side.dx * r * 0.16, tip.dy + side.dy * r * 0.16)
        ..lineTo(tip.dx - side.dx * r * 0.16, tip.dy - side.dy * r * 0.16)
        ..close();
      canvas.drawPath(head, Paint()..color = colors.last);
    }

    arc(math.pi * 0.95, math.pi * 0.85, const [Color(0xFF7FC4FF), Color(0xFF29A8FF)]);
    arc(-math.pi * 0.05, math.pi * 0.85, const [Color(0xFF9BE38C), Color(0xFF2CC46B)]);
  }

  @override
  bool shouldRepaint(_LogoPainter old) => false;
}

/// What Home does, two in a row (beta.242): a coloured icon, the name, a
/// line under it. All the same size, names shown in full.
class HomeTile {
  const HomeTile(this.icon, this.tint, this.title, this.sub, this.onTap, {this.lit = false});

  final IconData icon;
  final Color tint;
  final String title, sub;
  final VoidCallback onTap;

  /// The line under it in blue (there is something to do).
  final bool lit;
}

class HomeTiles extends StatelessWidget {
  const HomeTiles({super.key, required this.tiles});

  final List<HomeTile> tiles;

  Widget _tile(HomeTile t) => Material(
        color: Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(18), side: const BorderSide(color: HomeColors.line)),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: t.onTap,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 14, 8, 14),
            child: Row(children: [
              Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(color: t.tint.withValues(alpha: 0.13), borderRadius: BorderRadius.circular(14)),
                child: Icon(t.icon, color: t.tint, size: 25),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(mainAxisAlignment: MainAxisAlignment.center, crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(t.title, maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontWeight: FontWeight.w800, fontSize: 15.5, height: 1.15, color: HomeColors.ink)),
                  const SizedBox(height: 3),
                  Text(t.sub, maxLines: 2, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12, height: 1.2, color: t.lit ? HomeColors.blue : HomeColors.muted)),
                ]),
              ),
            ]),
          ),
        ),
      );

  @override
  Widget build(BuildContext context) => Column(children: [
        for (var i = 0; i < tiles.length; i += 2)
          Padding(
            padding: EdgeInsets.only(top: i == 0 ? 0 : 10),
            child: IntrinsicHeight(
              child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                Expanded(child: _tile(tiles[i])),
                const SizedBox(width: 10),
                Expanded(child: i + 1 < tiles.length ? _tile(tiles[i + 1]) : const SizedBox.shrink()),
              ]),
            ),
          ),
      ]);
}

/// Backup in one line: what is left, whether new photos go by themselves,
/// "Back up". A tap elsewhere opens the rest.
class HomeBackupRow extends StatelessWidget {
  const HomeBackupRow({super.key, required this.title, required this.sub, required this.done, this.button, this.onButton, this.onTap, this.busy = false});

  final String title, sub;

  /// Everything is on the PC.
  final bool done;
  final String? button;
  final VoidCallback? onButton, onTap;
  final bool busy;

  @override
  Widget build(BuildContext context) => Material(
        color: Colors.white,
        borderRadius: BorderRadius.circular(18),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 10, 10),
            child: Row(children: [
              SizedBox(
                width: 32,
                height: 32,
                child: busy
                    ? const Padding(padding: EdgeInsets.all(6), child: CircularProgressIndicator(strokeWidth: 2.5))
                    : Icon(done ? Icons.cloud_done_rounded : Icons.cloud_upload_rounded, color: done ? HomeColors.green : HomeColors.blue, size: 28),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(title, maxLines: 2, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w800, height: 1.2, color: HomeColors.ink)),
                  const SizedBox(height: 2),
                  Row(children: [
                    Flexible(child: Text(sub, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12.5, color: HomeColors.muted))),
                    if (onTap != null) const Icon(Icons.chevron_right_rounded, size: 17, color: HomeColors.muted),
                  ]),
                ]),
              ),
              if (button case final b?) ...[
                const SizedBox(width: 8),
                FilledButton(
                  style: FilledButton.styleFrom(padding: const EdgeInsets.symmetric(horizontal: 18), minimumSize: const Size(0, 44), textStyle: const TextStyle(fontSize: 15.5, fontWeight: FontWeight.w800)),
                  onPressed: onButton,
                  child: Text(b),
                ),
              ],
            ]),
          ),
        ),
      );
}
