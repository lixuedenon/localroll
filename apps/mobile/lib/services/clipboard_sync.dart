// apps/mobile/lib/services/clipboard_sync.dart
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';
import 'package:localroll_core/localroll_core.dart';

import 'discovery.dart';
import 'mobile_settings.dart';
import 'owner_key.dart';

/// Clipboard sync with a paired computer (on demand, nothing in the
/// background): this phone's copied text goes there (ready to paste there
/// too), or the computer's copied text comes here.
class ClipboardSync {
  ClipboardSync._();

  static Future<LrClient> _client(MobileSettings settings, DesktopDiscovery discovery, PairedDesktop desktop) async {
    final d = await connectToDesktop(settings, desktop, discovered: discovery.found);
    try {
      return LrClient(host: d.host, port: d.port, deviceId: settings.deviceId, token: d.token, secure: d.secure, pin: d.pin,
          clientCert: d.clientCert, dial: d.dial, gate: d.outside ? OwnerKey.gate(desktop.id, settings.deviceId, desktop.name) : null);
    } finally {
      d.close();
    }
  }

  /// What is copied on this phone: its text, else a picture as a file.
  /// (iOS may ask the person to allow pasting.)
  static Future<ClipContent> read() async {
    String? text;
    try {
      text = (await Clipboard.getData(Clipboard.kTextPlain))?.text;
    } catch (_) {}
    if (text != null && text.trim().isNotEmpty) return ClipContent(text: text);
    return ClipContent(picture: await image());
  }

  /// Sends [text] to [desktop], ready to paste there.
  static Future<void> send(MobileSettings settings, DesktopDiscovery discovery, PairedDesktop desktop, String text) async {
    final c = await _client(settings, discovery, desktop);
    try {
      await c.sendText(text.length > LrProtocol.maxText ? text.substring(0, LrProtocol.maxText) : text);
    } finally {
      c.close();
    }
  }

  /// Sends [text] to a phone nearby (beta.239): its owner is asked first.
  static Future<void> sendToPhone(MobileSettings settings, NearbyPhone phone, String text) async {
    final d = await connectToPhone(settings, phone);
    if (d == null) throw const SocketException('no answer');
    final c = LrClient(host: d.host, port: d.port, deviceId: settings.deviceId, secure: true, pin: d.pin);
    d.close();
    try {
      await c.sendText(text.length > LrProtocol.maxText ? text.substring(0, LrProtocol.maxText) : text,
          from: settings.deviceInfo, timeout: const Duration(seconds: 130));
    } finally {
      c.close();
    }
  }

  /// A picture copied on this phone, as a JPEG file to send (null: none).
  static Future<File?> image() async {
    try {
      final bytes = await const MethodChannel('localroll/files').invokeMethod<Uint8List>('clipboardImage');
      if (bytes == null || bytes.isEmpty) return null;
      final dir = await getTemporaryDirectory();
      final f = File('${dir.path}${Platform.pathSeparator}clipboard_${DateTime.now().millisecondsSinceEpoch}.jpg');
      await f.writeAsBytes(bytes, flush: true);
      return f;
    } catch (e) {
      DiagLog.log('clipboard', 'picture not read: $e');
      return null;
    }
  }

  /// Copies what is copied on the computer; returns it (null: nothing).
  static Future<String?> take(MobileSettings settings, DesktopDiscovery discovery, PairedDesktop desktop) async {
    final c = await _client(settings, discovery, desktop);
    try {
      final t = await c.clipboard();
      if (t != null) await Clipboard.setData(ClipboardData(text: t));
      return t;
    } finally {
      c.close();
    }
  }
}

/// What is copied on this phone (both null: nothing).
class ClipContent {
  const ClipContent({this.text, this.picture});

  final String? text;
  final File? picture;

  bool get empty => text == null && picture == null;
}
