// apps/mobile/lib/services/outside.dart
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:local_auth/local_auth.dart';
import 'package:localroll_core/localroll_core.dart' show DiagLog;
import 'package:shared_preferences/shared_preferences.dart';

import '../l10n/l10n.dart';
import 'direct_link.dart';
import 'mobile_settings.dart' show PairedDesktop;

/// Away from home (beta.206): PCs reached through the internet (their
/// network helper) rather than on this Wi-Fi.
class Outside extends ChangeNotifier {
  Outside._();

  static final Outside instance = Outside._();

  final Set<String> _away = {};

  /// PC [id] is reached from outside now.
  bool away(String id) => _away.contains(id);

  final Set<String> _home = {};

  /// Its live link stands in this very network now.
  bool home(String id) => _home.contains(id);
  void linked(String id, {required bool home}) => home ? _home.add(id) : _home.remove(id);

  void mark(String id, bool outside) {
    final changed = outside ? _away.add(id) : _away.remove(id);
    if (changed) notifyListeners();
  }

  /// On mobile data now (no Wi-Fi / cable).
  static Future<bool> onCellular() async {
    try {
      final r = await Connectivity().checkConnectivity();
      return r.contains(ConnectivityResult.mobile) && !r.contains(ConnectivityResult.wifi) && !r.contains(ConnectivityResult.ethernet);
    } catch (_) {
      return false;
    }
  }
}

/// The phone's owner, once a day (face / fingerprint / code), before a PC
/// is reached from outside: a lost phone opens nothing.
Future<bool> outsideOwnerCheck() async {
  final prefs = await SharedPreferences.getInstance();
  final today = DateTime.now().toIso8601String().substring(0, 10);
  if (prefs.getString('outsideAuthDay') == today) return true;
  final auth = LocalAuthentication();
  try {
    if (!await auth.isDeviceSupported()) return true; // no lock set up on this phone
    final ok = await auth.authenticate(localizedReason: tr('out.auth_reason'), options: const AuthenticationOptions(stickyAuth: true));
    if (ok) await prefs.setString('outsideAuthDay', today);
    return ok;
  } catch (e) {
    DiagLog.log('outside', 'owner check failed: $e');
    return false;
  }
}

/// On mobile data: 'photos' (only photos go without asking), 'all', 'ask'.
enum CellPolicy { photos, all, ask }

/// Why a try from outside failed, in a few words for the log.
String outsideReason(Object e) {
  final s = e.toString();
  return switch (outsideKind(e)) {
    OutsideFail.noAnswer => 'no answer (router port not forwarded to the PC, the PC is off, or this address was stopped)',
    OutsideFail.refusedCert => 'the PC did not accept this phone\'s certificate',
    OutsideFail.refusedSignIn => 'the PC refused this phone (not allowed from outside)',
    OutsideFail.wrongPc => 'another PC answered',
    OutsideFail.notFound => 'not found for a direct connection (the PC or its network helper is off)',
    OutsideFail.noDirect => 'the two networks let no direct connection through',
    OutsideFail.other => s.length > 120 ? s.substring(0, 120) : s,
  };
}

enum OutsideFail { noAnswer, refusedCert, refusedSignIn, wrongPc, notFound, noDirect, other }

OutsideFail outsideKind(Object e) {
  final s = e.toString();
  if (s.contains('no direct way')) return OutsideFail.noDirect;
  if (s.contains('not found')) return OutsideFail.notFound;
  if (s.contains('TimeoutException') || s.contains('timed out') || s.contains('Connection refused') ||
      s.contains('No route to host') || s.contains('Network is unreachable') || s.contains('Connection reset')) {
    return OutsideFail.noAnswer;
  }
  if (s.contains('HandshakeException') || s.contains('CERTIFICATE') || s.contains('Connection terminated during handshake') ||
      s.contains('closed before full header')) {
    return OutsideFail.refusedCert;
  }
  if (s.contains('not_paired') || s.contains('401') || s.contains('403')) return OutsideFail.refusedSignIn;
  if (s.contains('other PC')) return OutsideFail.wrongPc;
  return OutsideFail.other;
}

/// One way to reach a PC from outside (beta.210): its own router port, or
/// through another PC of the same home ([viaId]) whose network helper
/// passes the still-encrypted connection on to [lan] ("ip:port" at home).
class OutsideRoute {
  const OutsideRoute(this.host, this.port, {this.lan, this.viaId, this.viaName}) : p2p = null;

  /// Directly, no open port (beta.221).
  const OutsideRoute.direct(String this.p2p)
      : host = 'afar.keepnear',
        port = 1,
        lan = null,
        viaId = null,
        viaName = null;

  final String host;
  final int port;
  final String? lan;
  final String? viaId;
  final String? viaName;
  final String? p2p;

  /// Opens connections this way (null: to [host] and [port] as they are).
  Future<Future<Socket> Function(String, int)?> dial() async => p2p == null ? null : await DirectLink.instance.way(p2p!);

  String get label => p2p != null ? 'direct' : viaName == null ? '$host:$port' : '$host:$port through $viaName';
}

/// Ways to reach [pc] from outside, the one that worked last time first.
/// Another PC qualifies when it is reached at the same public address
/// (same home) and [pc]'s address at home is known.
List<OutsideRoute> outsideRoutes(List<PairedDesktop> all, PairedDesktop pc) {
  final oh = pc.outHost, op = pc.outPort;
  final first = [if (pc.directKnown) OutsideRoute.direct(pc.p2p!)];
  if (oh == null || op == null || pc.fingerprint == null) return first;
  final own = OutsideRoute(oh, op);
  final lan = homeAddress(pc);
  final via = <OutsideRoute>[
    if (lan != null)
      for (final e in all)
        if (e.id != pc.id && e.outHost == oh && e.outPort != null && e.outPort != op)
          OutsideRoute(oh, e.outPort!, lan: '$lan:$op', viaId: e.id, viaName: e.name),
  ];
  final last = via.where((r) => r.viaId == pc.outVia).firstOrNull;
  if (last != null) return [...first, last, own, ...via.where((r) => r != last)];
  return [...first, own, ...via];
}

/// [pc]'s address in its home network (the one that worked last there).
String? homeAddress(PairedDesktop pc) {
  bool lan(String h) {
    final m = RegExp(r'^(\d+)\.(\d+)\.\d+\.\d+$').firstMatch(h);
    if (m == null) return false;
    final a = int.parse(m.group(1)!), b = int.parse(m.group(2)!);
    return a == 10 || (a == 192 && b == 168) || (a == 172 && b >= 16 && b <= 31);
  }

  final last = pc.lastHost;
  if (last != null && lan(last)) return last;
  return pc.hosts.where(lan).firstOrNull;
}
