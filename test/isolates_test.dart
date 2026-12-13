// The whole app as a process: 3 isolates, isolateGroups off and on, a local
// fake Sentry ingest. Checks: Sentry starts in every isolate, each error
// arrives with its own data and is linked to its transaction, the logs
// are flushed at SIGTERM, calls out carry the trace headers, and the
// uploads of Sentry carry none.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

void main() {
  for (bool groups in <bool>[false, true]) {
    test(
      'isolateGroups $groups',
      () => _run(groups),
      timeout: const Timeout(Duration(minutes: 4)),
    );
  }
  // a slow ingest (1 s per envelope): captures are still in flight at SIGTERM
  test(
    'slow ingest: the shutdown waits for what is in flight',
    () => _run(false, slow: true),
    timeout: const Timeout(Duration(minutes: 4)),
  );
}

Future<void> _run(bool groups, {bool slow = false}) async {
  Ingest ingest = await Ingest.start()
    ..slow = slow;
  ServerSocket free = await ServerSocket.bind('127.0.0.1', 0);
  int port = free.port;
  await free.close();
  StringBuffer log = StringBuffer();
  Process app = await Process.start(
    Platform.resolvedExecutable,
    <String>['run', 'test/support/isolates_app.dart'],
    environment: <String, String>{
      'APP_PORT': '$port',
      'APP_ISOLATE_GROUPS': '$groups',
      'SENTRY_DSN': 'http://public@127.0.0.1:${ingest.port}/1',
      'ECHO_URL': 'http://127.0.0.1:${ingest.port}/echo',
    },
  );
  app.stdout.transform(utf8.decoder).listen(log.write);
  app.stderr.transform(utf8.decoder).listen(log.write);
  HttpClient http = HttpClient();
  try {
    await until(() => '$log'.contains('Server started'));
    const int n = 30;
    List<int> codes = await Future.wait(<Future<int>>[
      for (int i = 0; i < n; i++) _get(http, port, '/boom/$i'),
      for (int i = 0; i < 6; i++) _get(http, port, '/call/$i'),
    ]);
    expect(codes.take(n), everyElement(500));
    expect(codes.skip(n), everyElement(200));
    // no wait: SIGTERM right after the answers, captures may be in flight
    app.kill();
    int code = await app.exitCode.timeout(const Duration(seconds: 40));
    await Future<void>.delayed(const Duration(milliseconds: 300));
    Map<String, int> perIsolate = <String, int>{};
    int own = 0;
    for (Map<String, Object?> e in ingest.events) {
      Map<String, Object?> tags = (e['tags'] as Map<Object?, Object?>)
          .cast<String, Object?>();
      perIsolate.update(
        '${tags['isolate']}',
        (int v) => v + 1,
        ifAbsent: () => 1,
      );
      String req = '${tags['req']}';
      Map<String, Object?>? user = (e['user'] as Map<Object?, Object?>?)
          ?.cast<String, Object?>();
      String msg = jsonEncode(e['exception']);
      if (user?['id'] == 'user-$req' && msg.contains('test boom $req')) own++;
    }
    Set<String> txTraces = <String>{
      for (Map<String, Object?> t in ingest.transactions)
        '${((t['contexts'] as Map<Object?, Object?>)['trace'] as Map<Object?, Object?>)['trace_id']}',
    };
    int linked = ingest.events
        .where(
          (Map<String, Object?> e) => txTraces.contains(
            '${((e['contexts'] as Map<Object?, Object?>)['trace'] as Map<Object?, Object?>)['trace_id']}',
          ),
        )
        .length;
    int echoTraced = ingest.echoHeaders
        .where(
          (Map<String, String> h) =>
              h.containsKey('sentry-trace') &&
              h.containsKey('baggage') &&
              h.containsKey('traceparent') &&
              txTraces.contains(h['sentry-trace']!.split('-').first) &&
              h['traceparent']!.split('-')[1] ==
                  h['sentry-trace']!.split('-').first,
        )
        .length;
    expect(code, 0, reason: '$log');
    expect(ingest.events, hasLength(n), reason: '$log');
    // Sentry starts in each isolate. The kernel spreads the connections,
    // and an isolate can get none, so the events can come from fewer.
    int ready = RegExp('sentry ready in isolate').allMatches('$log').length;
    expect(ready, 3, reason: '$log');
    expect(perIsolate, isNotEmpty);
    expect(own, n);
    expect(linked, n);
    expect(echoTraced, 6, reason: '${ingest.echoHeaders}');
    expect(ingest.tracedUploads, 0, reason: 'uploads of Sentry carry no trace');
    expect(ingest.logs.length, greaterThanOrEqualTo(n), reason: 'logs flushed');
  } finally {
    http.close(force: true);
    app.kill(ProcessSignal.sigkill);
    await ingest.close();
  }
}

Future<int> _get(HttpClient http, int port, String path) async {
  HttpClientRequest req = await http.get('127.0.0.1', port, path);
  req.persistentConnection = false;
  HttpClientResponse res = await req.close();
  await res.drain<void>();
  return res.statusCode;
}

Future<void> until(bool Function() ok) async {
  Stopwatch sw = Stopwatch()..start();
  while (!ok()) {
    if (sw.elapsed > const Duration(minutes: 2)) {
      throw TimeoutException('start');
    }
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
}

/// A fake Sentry ingest: POST /api/1/envelope/ (gzip or plain), GET /echo.
class Ingest {
  Ingest._(this._server) {
    _server.listen(_handle);
  }

  final HttpServer _server;
  final List<Map<String, Object?>> events = <Map<String, Object?>>[];
  final List<Map<String, Object?>> transactions = <Map<String, Object?>>[];
  final List<Map<String, Object?>> logs = <Map<String, Object?>>[];
  final List<Map<String, String>> echoHeaders = <Map<String, String>>[];
  int requests = 0;
  int tracedUploads = 0;
  bool slow = false;

  int get port => _server.port;

  static Future<Ingest> start() async =>
      Ingest._(await HttpServer.bind('127.0.0.1', 0));

  Future<void> _handle(HttpRequest req) async {
    List<int> body = await req.fold<List<int>>(
      <int>[],
      (List<int> a, List<int> b) => a..addAll(b),
    );
    if (req.uri.path == '/echo') {
      Map<String, String> h = <String, String>{};
      req.headers.forEach((String k, List<String> v) => h[k] = v.join(','));
      echoHeaders.add(h);
      req.response.write('ok');
      await req.response.close();
      return;
    }
    requests++;
    if (slow) await Future<void>.delayed(const Duration(seconds: 1));
    if (req.headers.value('sentry-trace') != null ||
        req.headers.value('traceparent') != null) {
      tracedUploads++;
    }
    if (req.headers.value('content-encoding') == 'gzip') {
      body = gzip.decode(body);
    }
    List<String> lines = utf8.decode(body).split('\n');
    for (int i = 1; i + 1 < lines.length; i += 2) {
      Map<String, Object?> head = jsonDecode(lines[i]) as Map<String, Object?>;
      Object? payload = jsonDecode(lines[i + 1]);
      switch (head['type']) {
        case 'event':
          events.add(payload as Map<String, Object?>);
        case 'transaction':
          transactions.add(payload as Map<String, Object?>);
        case 'log':
          for (Object? l
              in (payload as Map<Object?, Object?>)['items'] as List<Object?>) {
            logs.add(l as Map<String, Object?>);
          }
      }
    }
    req.response.write('{"id":"00000000000000000000000000000000"}');
    await req.response.close();
  }

  Future<void> close() => _server.close(force: true);
}
