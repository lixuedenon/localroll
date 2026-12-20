// apps/mobile/lib/services/outside.dart
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:local_auth/local_auth.dart';
import 'package:localroll_core/localroll_core.dart' show DiagLog;
import 'package:shared_preferences/shared_preferences.dart';

import '../l10n/l10n.dart';

/// Away from home (beta.206): PCs reached through the internet (their
/// network helper) rather than on this Wi-Fi.
class Outside extends ChangeNotifier {
  Outside._();

  static final Outside instance = Outside._();

  final Set<String> _away = {};

  /// PC [id] is reached from outside now.
  bool away(String id) => _away.contains(id);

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
