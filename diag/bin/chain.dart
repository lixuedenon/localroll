import 'dart:async'; import 'dart:io'; import 'dart:typed_data';
import 'package:localroll_core/localroll_core.dart';
Future<void> oldJoin(Socket a, Socket b) => Future.wait([a.cast<List<int>>().pipe(b).catchError((Object _) {}), b.cast<List<int>>().pipe(a).catchError((Object _) {})]);
SecurityContext ctx()=>SecurityContext()..useCertificateChain('pc.crt')..usePrivateKey('pc.key');
void main(List<String> av) async {
  final neu = av.contains('new'); final cut = av[0]; // rst | fin | one
  Future<void> join(Socket a, Socket b) => neu ? joinSockets(a,b) : oldJoin(a,b);
  // Sender's server
  final back = Completer<Socket>();
  final ss = await HttpServer.bindSecure('127.0.0.1',0,ctx());
  ss.listen((q) async { await q.drain<void>(); q.response..statusCode=101..headers.set('connection','Upgrade')..headers.set('upgrade','x'); back.complete(await q.response.detachSocket()); });
  // the line, cut later
  final ends=<Socket>[];
  final line = await ServerSocket.bind('127.0.0.1',0);
  line.listen((s) async { final k=await Socket.connect('127.0.0.1',ss.port); ends.addAll([s,k]);
    unawaited(s.done.then((_){},onError:(_){})); unawaited(k.done.then((_){},onError:(_){}));
    s.listen(k.add,onError:(_){},onDone:(){}); k.listen(s.add,onError:(_){},onDone:(){}); });
  // Receiver
  var got=0; final rs = await HttpServer.bindSecure('127.0.0.1',0,ctx());
  rs.listen((q) async { try { await for (final d in q) {got+=d.length; await Future.delayed(const Duration(milliseconds:2));} q.response.write('{}'); await q.response.close(); } catch(_){} });
  final h=HttpClient()..badCertificateCallback=(_,_,_)=>true;
  final rq=await h.postUrl(Uri.parse('https://127.0.0.1:${line.port}/')); rq.headers..set('connection','Upgrade')..set('upgrade','x'); rq.contentLength=0;
  final up=await (await rq.close()).detachSocket();
  final loc=await Socket.connect('127.0.0.1',rs.port); unawaited(join(up,loc));
  final handed=await back.future;
  // sender side pair
  final srv=await ServerSocket.bind('127.0.0.1',0); final inner=srv.first; final outer=await Socket.connect('127.0.0.1',srv.port); final peer=await inner;
  unawaited(join(handed,peer));
  final c=lrHttpClient(onCertificate:(_){}, pin: certFingerprint(ctxDer()), dial:(_,_) async=>outer);
  final r=await c.putUrl(Uri.parse('https://a.b:1/')); r.contentLength=16<<20; r.add(Uint8List(16<<20));
  final t=Stopwatch();
  Timer(const Duration(milliseconds:600),(){ t.start(); print('cut at $got');
    if(cut=='rst'){for(final e in ends)e.destroy();} else if(cut=='fin'){ends[1].close();ends[0].close();} else {ends[1].destroy();}});
  try{ final x=await r.close().timeout(const Duration(seconds:20)); print('status ${x.statusCode}');}catch(e){print('$cut ${neu?'new':'old'}: ${t.elapsedMilliseconds} ms ${'$e'.split('\n').first}');}
  exit(0);
}
Uint8List ctxDer(){ final b=File('pc.crt').readAsStringSync(); return decodePem(b);}
Uint8List decodePem(String p){final s=p.split('-----BEGIN CERTIFICATE-----')[1].split('-----END')[0].replaceAll(RegExp(r'\s'),'');return Uint8List.fromList(UriData.parse('data:;base64,$s').contentAsBytes());}
