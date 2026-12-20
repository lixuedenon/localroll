// apps/mobile/lib/services/outside.dart
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';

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

/// On mobile data: 'photos' (only photos go without asking), 'all', 'ask'.
enum CellPolicy { photos, all, ask }
