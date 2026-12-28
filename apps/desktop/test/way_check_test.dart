// apps/desktop/test/way_check_test.dart
import 'package:flutter_test/flutter_test.dart';
import 'package:localroll_desktop/services/way_check.dart';

void main() {
  test('answers of the router, English and Chinese', () {
    expect(WayCheck.pingOf('Reply from 192.168.1.254: bytes=32 time=1005ms TTL=64\r\nReply from 192.168.1.254: bytes=32 time=3ms TTL=64\r\n', 3), (504, 1005, 1));
    expect(WayCheck.pingOf('\u00c0\u00b4\u00d7\u00d4 192.168.1.254: \u00d7\u00d6=32 \u00ca\u00b1<1ms TTL=64\r\n', 1), (1, 1, 0));
    expect(WayCheck.pingOf('Request timed out.\r\n', 1), (null, null, 1));
    // Somebody else says that it cannot be reached: not an answer.
    expect(WayCheck.pingOf('Reply from 192.168.1.68: Destination host unreachable.\r\n', 1).$1, isNull);
  });

  test('the router: the cheapest default way', () {
    const out = '  0.0.0.0          0.0.0.0      10.8.0.1       10.8.0.2    281\r\n'
        '          0.0.0.0          0.0.0.0    192.168.1.254     192.168.1.68     35\r\n'
        '        127.0.0.0        255.0.0.0         On-link         127.0.0.1    331\r\n';
    expect(WayCheck.gatewayOf(out), '192.168.1.254');
    expect(WayCheck.gatewayOf(''), isNull);
  });

  test('the Wi-Fi', () {
    const out = '    Band                   : 5 GHz\r\n    Receive rate (Mbps)    : 866.7\r\n    Transmit rate (Mbps)   : 866.7\r\n    Signal                 : 100%\r\n';
    expect(WayCheck.wifiOf(out), (true, '5 GHz, 866.7 / 866.7 Mbps, 100%'));
    expect(WayCheck.wifiOf('There is no wireless interface on the system.').$1, isNull);
  });

  test('named only when it is clear', () {
    const good = WayState(avg: 3, max: 8, asked: 6), bad = WayState(avg: 1189, max: 2099, asked: 6);
    expect(slowAt(bad, good), SlowAt.here);
    expect(slowAt(good, bad), SlowAt.there);
    expect(slowAt(bad, bad), SlowAt.both);
    expect(slowAt(good, good), isNull);
    expect(slowAt(good, good.withDisk(true)), SlowAt.disk);
    // Nothing known of the other one (an older version): nothing said.
    expect(slowAt(bad, null), isNull);
    expect(slowAt(const WayState(), bad), isNull);
    final again = WayState.fromJson(bad.toJson())!;
    expect((again.avg, again.max, again.asked), (1189, 2099, 6));
  });
}
