import 'dart:convert';

import 'package:dox_core/testing/test_response.dart';
import 'package:dox_sentry/dox_sentry.dart';
import 'package:sentry/sentry.dart';
import 'package:test/test.dart';

import 'support/app.dart';
import 'support/fake_transport.dart';
import 'support/harness.dart';

String dump(Object? x) => jsonEncode(x);

Future<TestApp> start(FakeTransport t, {SentryConfig? config}) =>
    TestApp.start(config ?? testConfig(t));

void main() {
  test(
    'a transaction named by the route pattern, with the sent status',
    () async {
      FakeTransport t = FakeTransport();
      TestApp client = await start(t);
      await client.get('/ok/1');
      await client.get('/ok/2');
      expect((await client.get('/missing')).status, 404);
      await client.close();
      Map<String?, List<SentryTransaction>> by =
          <String?, List<SentryTransaction>>{};
      for (SentryTransaction x in t.transactions) {
        (by[x.transaction] ??= <SentryTransaction>[]).add(x);
      }
      expect(by.keys.toSet(), <String?>{'GET /ok/{id}', 'GET /missing'});
      SentryTransaction ok = by['GET /ok/{id}']!.first;
      expect(ok.contexts.trace!.operation, 'http.server');
      expect(ok.contexts.trace!.status, SpanStatus.ok());
      expect(ok.contexts.trace!.data!['http.response.status_code'], 200);
      SentryTransaction missing = by['GET /missing']!.single;
      expect(missing.contexts.trace!.status, SpanStatus.notFound());
      expect(missing.transactionInfo!.source, 'route');
      expect(ok.request!.method, 'GET');
    },
  );

  test(
    'an error is an issue with the request, and the transaction fails',
    () async {
      FakeTransport t = FakeTransport();
      TestApp client = await start(t);
      expect((await client.get('/boom?token=abc123&page=2')).status, 500);
      await client.close();
      SentryEvent e = t.events.single;
      expect('${e.throwable}', contains('boom here'));
      expect(e.exceptions!.single.type, 'StateError');
      expect(e.exceptions!.single.value, contains('boom here'));
      expect(e.transaction, 'GET /boom');
      expect(e.request!.method, 'GET');
      expect(e.request!.url, endsWith('/boom'));
      expect(e.request!.queryString, 'token=REDACTED&page=2');
      expect(e.environment, 'test');
      expect(e.release, 'test@1');
      SentryTransaction tx = t.transactions.single;
      expect(tx.contexts.trace!.status, SpanStatus.internalError());
      expect(tx.contexts.trace!.data!['http.response.status_code'], 500);
      expect(e.contexts.trace!.traceId, tx.contexts.trace!.traceId);
    },
  );

  test('no body, cookie, session or header value is sent', () async {
    FakeTransport t = FakeTransport();
    TestApp client = await start(t);
    await client.post(
      '/fail',
      body: <String, String>{'password': 'hunter2-body'},
      headers: <String, String>{
        'cookie': 'session=cookie-secret',
        'authorization': 'Bearer auth-secret',
      },
    );
    await client.close();
    String all =
        dump(t.events.single.toJson()) + dump(t.transactions.single.toJson());
    for (String secret in <String>[
      'hunter2-body',
      'cookie-secret',
      'auth-secret',
    ]) {
      expect(all, isNot(contains(secret)));
    }
    expect(t.events.single.request!.headers, isEmpty);
    expect(t.events.single.request!.data, isNull);
    expect(t.events.single.request!.cookies, isNull);
  });

  test('a caller trace that is not valid is ignored', () async {
    FakeTransport t = FakeTransport();
    TestApp client = await start(t);
    await client.get(
      '/ok/1',
      headers: <String, String>{
        'sentry-trace': 'nonsense',
        'traceparent': 'x-y',
      },
    );
    await client.close();
    expect(t.transactions.single.contexts.trace!.parentSpanId, isNull);
  });

  test('a caller that is not sampled keeps the request out', () async {
    FakeTransport t = FakeTransport();
    TestApp client = await start(t);
    String trace = SentryId.newId().toString();
    await client.get(
      '/ok/1',
      headers: <String, String>{'sentry-trace': '$trace-${SpanId.newId()}-0'},
    );
    await client.close();
    expect(t.transactions, isEmpty);
  });

  test('ignorePaths: no zone, no transaction', () async {
    FakeTransport t = FakeTransport();
    TestApp client = await start(
      t,
      config: testConfig(t, ignorePaths: <String>['/health']),
    );
    TestResponse res = await client.get('/health');
    expect(res.body, 'no zone');
    expect((await client.get('/ok/1')).status, 200);
    await client.close();
    expect(
      t.transactions.map((SentryTransaction x) => x.transaction),
      <String?>['GET /ok/{id}'],
    );
  });

  test('rate 0: errors and logs are sent, no transaction', () async {
    FakeTransport t = FakeTransport();
    TestApp client = await start(t, config: testConfig(t, rate: 0));
    await client.get('/logs-boom');
    await client.get('/ok/1');
    await client.close();
    expect(t.transactions, isEmpty);
    expect(t.events, hasLength(1));
    expect(t.events.single.transaction, 'GET /logs-boom');
    expect(t.logs, isNotEmpty);
    // the log still has the trace of its request
    expect(
      t.logs.first['trace_id'],
      t.events.single.contexts.trace!.traceId.toString(),
    );
  });

  test('each request has its own trace id', () async {
    FakeTransport t = FakeTransport();
    TestApp client = await start(t);
    Set<String> ids = <String>{};
    for (int i = 0; i < 3; i++) {
      ids.add((await client.get('/info')).body);
    }
    await client.close();
    expect(ids, hasLength(3));
    expect(ids, isNot(contains('00000000000000000000000000000000')));
  });

  test('a request has no zone when the provider is off', () async {
    FakeTransport t = FakeTransport();
    TestApp client = await start(
      t,
      config: SentryConfig(dsn: testDsn, enabled: false, transport: t),
    );
    expect((await client.get('/boom')).status, 500);
    await client.close();
    expect(t.events, isEmpty);
    expect(t.transactions, isEmpty);
  });
}
