// The guard of the scope design: many requests of one isolate run at once,
// and each keeps its own tags, user, breadcrumbs, trace, sampling and
// child spans. If a new version of the sentry package changes the
// `@internal` members of lib/src/sentry_internals.dart, this fails first.
import 'dart:async';
import 'dart:io';

import 'package:dox_sentry/dox_sentry.dart';
import 'package:sentry/sentry.dart';
import 'package:test/test.dart';

import 'support/app.dart';
import 'support/fake_transport.dart';
import 'support/harness.dart';

const int n = 200;

/// true when [e] carries only the data of request [i]
bool own(SentryEvent e, String i) {
  List<String> crumbs = <String>[
    for (Breadcrumb b in e.breadcrumbs ?? <Breadcrumb>[]) '${b.message}',
  ];
  return e.tags?['req'] == i &&
      e.user?.id == i &&
      crumbs.length == 1 &&
      crumbs.single == 'crumb $i' &&
      (e.contexts['req'] as Map<String, Object?>?)?['i'] == i;
}

String reqOf(SentryEvent e) => '${e.throwable}'.split(' ').last;

/// 200 connects at once overflow the macOS listen backlog: one client with
/// at most 64 connections
final HttpClient http = HttpClient()..maxConnectionsPerHost = 64;

Future<int> get(TestApp c, String path, {Map<String, String>? headers}) async {
  HttpClientRequest req = await http.getUrl(c.baseUri.resolve(path));
  headers?.forEach(req.headers.set);
  HttpClientResponse res = await req.close();
  await res.drain<void>();
  return res.statusCode;
}

Future<TestApp> start(FakeTransport t, double rate) =>
    TestApp.start(testConfig(t, rate: rate));

void main() {
  test(
    '200 concurrent requests keep their own data, trace and spans',
    () async {
      FakeTransport t = FakeTransport();
      TestApp client = await start(t, 1);
      String parentTrace = SentryId.newId().toString();
      String parentSpan = SpanId.newId().toString();
      List<int> codes = await Future.wait(<Future<int>>[
        for (int r = 0; r < n; r++)
          get(
            client,
            '/work/$r',
            headers: r == 0
                ? <String, String>{'sentry-trace': '$parentTrace-$parentSpan-1'}
                : r == 1
                ? <String, String>{
                    'traceparent': '00-$parentTrace-$parentSpan-01',
                  }
                : <String, String>{},
          ),
      ]);
      expect(codes, everyElement(500));
      await client.close();
      expect(t.events, hasLength(n));
      expect(t.transactions, hasLength(n));
      Map<String, SentryTransaction> txByReq = <String, SentryTransaction>{
        for (SentryTransaction x in t.transactions) x.tags!['req']!: x,
      };
      int good = 0;
      int linked = 0;
      for (SentryEvent e in t.events) {
        String i = reqOf(e);
        if (own(e, i)) good++;
        SentryTransaction tx = txByReq[i]!;
        SentryTraceContext? c = e.contexts.trace;
        if (c?.traceId == tx.contexts.trace!.traceId &&
            c?.spanId == tx.contexts.trace!.spanId) {
          linked++;
        }
      }
      int spansOwn = 0;
      for (MapEntry<String, SentryTransaction> m in txByReq.entries) {
        SentryTraceContext root = m.value.contexts.trace!;
        bool ok =
            m.value.spans.length == 3 &&
            m.value.spans.every(
              (SentrySpan s) =>
                  s.context.description!.endsWith('of ${m.key}') &&
                  s.context.traceId == root.traceId &&
                  s.context.parentSpanId == root.spanId,
            );
        if (ok) spansOwn++;
      }
      Set<String> traces = <String>{
        for (SentryTransaction x in t.transactions)
          '${x.contexts.trace!.traceId}',
      };
      SentryTraceContext t0 = txByReq['0']!.contexts.trace!;
      SentryTraceContext t1 = txByReq['1']!.contexts.trace!;
      expect(
        good,
        n,
        reason: 'tags, user, breadcrumbs, context of own request',
      );
      expect(linked, n, reason: 'each error is linked to its own transaction');
      expect(spansOwn, n, reason: 'only own child spans');
      expect(
        traces,
        hasLength(n - 1),
        reason: '0 and 1 share the caller trace',
      );
      expect(t0.traceId, SentryId.fromId(parentTrace));
      expect(t0.parentSpanId, SpanId.fromId(parentSpan));
      expect(t1.traceId, SentryId.fromId(parentTrace));
      expect(t1.parentSpanId, SpanId.fromId(parentSpan));
      // the route pattern, not the raw path
      expect(
        t.transactions.map((SentryTransaction x) => x.transaction).toSet(),
        <String?>{'GET /work/{id}'},
      );
    },
  );

  test('sampling is decided for each request', () async {
    FakeTransport t = FakeTransport();
    TestApp client = await start(t, 0.5);
    for (int b = 0; b < n; b += 50) {
      await Future.wait(<Future<int>>[
        for (int r = b; r < b + 50; r++) get(client, '/ok/$r'),
      ]);
    }
    await client.close();
    expect(t.transactions.length, inInclusiveRange(n * 0.3, n * 0.7));
    expect(t.transactions.length, lessThan(n));
  });

  test(
    'no capture is dropped: 200 concurrent errors reach the transport',
    () async {
      FakeTransport t = FakeTransport();
      TestApp client = await start(t, 0);
      List<int> codes = await Future.wait(<Future<int>>[
        for (int r = 0; r < n; r++) get(client, '/work/$r'),
      ]);
      expect(codes, everyElement(500));
      await client.close();
      expect(t.events, hasLength(n));
      expect(t.transactions, isEmpty, reason: 'rate 0 makes no transaction');
      int good = t.events.where((SentryEvent e) => own(e, reqOf(e))).length;
      expect(good, n);
      // the app may use the static API too: the queue is as long as the config
      t.clear();
      FakeTransport s = FakeTransport();
      SentryProvider provider = SentryProvider(testConfig(s, rate: 0));
      await provider.setup();
      await Future.wait(<Future<SentryId>>[
        for (int r = 0; r < n; r++) Sentry.captureException(StateError('x $r')),
      ]);
      await provider.shutdown();
      expect(s.events, hasLength(n));
    },
  );

  test('each request logs with its own trace id', () async {
    FakeTransport t = FakeTransport();
    TestApp client = await start(t, 1);
    List<String> ids = <String>[];
    for (int r = 0; r < 3; r++) {
      ids.add((await client.get('/info')).body);
    }
    await client.close();
    expect(ids.toSet(), hasLength(3));
  });

  tearDownAll(() => http.close(force: true));
}
