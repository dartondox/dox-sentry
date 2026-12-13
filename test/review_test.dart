// Tests of the first QA round: what the shared scope of the isolate does to
// the events of a request, the trace in the envelope header, the capture
// queue, invalid trace headers, and the data that a scope keeps.
import 'dart:async';

import 'package:dox_core/dox_core.dart';
import 'package:dox_sentry/dox_sentry.dart';
import 'package:dox_sentry/src/incoming_trace.dart';
import 'package:sentry/sentry.dart';
import 'package:test/test.dart';

import 'support/app.dart';
import 'support/fake_transport.dart';
import 'support/harness.dart';

/// keeps the trace ID of the header of each envelope that holds an error
class EnvelopeTransport extends FakeTransport {
  final List<String?> headerTraces = <String?>[];

  @override
  Future<SentryId?> send(SentryEnvelope envelope) {
    for (SentryEnvelopeItem i in envelope.items) {
      Object? o = i.originalObject;
      if (o is SentryEvent && o is! SentryTransaction) {
        headerTraces.add(envelope.header.traceContext?.traceId.toString());
      }
    }
    return super.send(envelope);
  }
}

class SlowTransport extends FakeTransport {
  @override
  Future<SentryId?> send(SentryEnvelope envelope) async {
    await Future<void>.delayed(const Duration(milliseconds: 100));
    return super.send(envelope);
  }
}

class DelayTransport extends FakeTransport {
  DelayTransport(this.delay);

  final Duration delay;

  @override
  Future<SentryId?> send(SentryEnvelope envelope) async {
    await Future<void>.delayed(delay);
    return super.send(envelope);
  }
}

List<String?> messages(SentryEvent e) => <String?>[
  for (Breadcrumb b in e.breadcrumbs ?? <Breadcrumb>[]) b.message,
];

void main() {
  group('the shared scope of the isolate does not hide the request', () {
    test('a breadcrumb, a user and a tag on the shared scope', () async {
      FakeTransport t = FakeTransport();
      TestApp client = await TestApp.start(testConfig(t, rate: 0));
      await Sentry.addBreadcrumb(Breadcrumb(message: 'GLOBAL boot crumb'));
      await Sentry.configureScope((Scope s) async {
        await s.setUser(SentryUser(id: 'shared-user'));
        await s.setTag('req', 'shared-tag');
        await s.setTag('only_shared', 'yes');
      });
      await client.get('/work/7');
      await client.close();
      SentryEvent e = t.events.single;
      // the shared crumb first, then the ones of the request
      expect(messages(e), <String?>['GLOBAL boot crumb', 'crumb 7']);
      expect(e.user?.id, '7', reason: 'the user of the request wins');
      expect(e.tags!['req'], '7', reason: 'the tag of the request wins');
      expect(e.tags!['only_shared'], 'yes');
      // clean up the shared scope for the next tests
      await Sentry.configureScope((Scope s) async {
        await s.clearBreadcrumbs();
        await s.setUser(null);
        await s.removeTag('req');
        await s.removeTag('only_shared');
      });
    });

    test('at most maxBreadcrumbs, the newest kept', () async {
      FakeTransport t = FakeTransport();
      TestApp client = await TestApp.start(
        testConfig(t, rate: 0, maxBreadcrumbs: 3),
      );
      for (int i = 0; i < 5; i++) {
        await Sentry.addBreadcrumb(Breadcrumb(message: 'shared $i'));
      }
      await client.get('/work/9');
      await client.close();
      List<String?> crumbs = messages(t.events.single);
      expect(crumbs, hasLength(3));
      expect(crumbs.last, 'crumb 9');
      await Sentry.configureScope((Scope s) => s.clearBreadcrumbs());
    });
  });

  group('the trace in the header of the error envelope', () {
    for (double rate in <double>[0, 1]) {
      test('is the trace of the request, at rate $rate', () async {
        EnvelopeTransport t = EnvelopeTransport();
        TestApp client = await TestApp.start(testConfig(t, rate: rate));
        await Future.wait(<Future<Object?>>[
          for (int i = 0; i < 30; i++) client.get('/work/$i'),
        ]);
        await client.close();
        expect(t.events, hasLength(30));
        // events and header traces come in the same order
        List<String?> bodies = <String?>[
          for (SentryEvent e in t.events) '${e.contexts.trace?.traceId}',
        ];
        expect(t.headerTraces, bodies);
        expect(bodies.toSet(), hasLength(30), reason: 'one trace for each');
      });
    }
  });

  group('captures have no queue limit', () {
    test('20 errors in flight with maxQueueSize 5 all arrive', () async {
      SlowTransport t = SlowTransport();
      SentryProvider p = SentryProvider(
        testConfig(t, rate: 0, maxQueueSize: 5),
      );
      await p.setup();
      for (int i = 0; i < 20; i++) {
        ExceptionHandler.notifyListeners(StateError('e$i'), StackTrace.current);
      }
      await p.shutdown();
      expect(t.events, hasLength(20));
    });
  });

  group('the shutdown', () {
    test('takes at most shutdownTimeout, also with logs to flush', () async {
      DelayTransport t = DelayTransport(const Duration(seconds: 3));
      SentryProvider p = SentryProvider(
        SentryConfig(
          dsn: testDsn,
          tracesSampleRate: 0,
          transport: t,
          shutdownTimeout: const Duration(milliseconds: 400),
        ),
      );
      await p.setup();
      Sentry.logger.info('a line for the log buffer');
      ExceptionHandler.notifyListeners(StateError('e'), StackTrace.current);
      Stopwatch w = Stopwatch()..start();
      await p.shutdown();
      expect(w.elapsed, lessThan(const Duration(milliseconds: 1500)));
      expect(w.elapsed, greaterThan(const Duration(milliseconds: 300)));
    });
  });

  group('a trace header that is not valid is ignored', () {
    String? Function(String) headers(Map<String, String> m) =>
        (String name) => m[name];
    const String trace = '0af7651916cd43dd8448eb211c80319c';
    const String span = 'b7ad6b7169203331';

    test('traceparent', () {
      for (String bad in <String>[
        '00-00000000000000000000000000000000-$span-01',
        '00-$trace-0000000000000000-01',
        'ff-$trace-$span-01',
        '00-$trace-$span',
        '00-$trace-$span-01-extra',
        '00-${trace.substring(1)}-$span-01',
        '00-$trace-${span}0-01',
        '00-${'g' * 32}-$span-01',
        '00-$trace-$span-zz',
        'x-y',
      ]) {
        expect(
          IncomingTrace.read(headers(<String, String>{'traceparent': bad})),
          isNull,
          reason: bad,
        );
      }
      IncomingTrace ok = IncomingTrace.read(
        headers(<String, String>{'traceparent': '00-$trace-$span-01'}),
      )!;
      expect('${ok.header.traceId}', trace);
      expect(ok.header.sampled, isTrue);
      // a later version may have more fields
      expect(
        IncomingTrace.read(
          headers(<String, String>{'traceparent': '01-$trace-$span-00-more'}),
        )!.header.sampled,
        isFalse,
      );
    });

    test('sentry-trace', () {
      for (String bad in <String>[
        '00000000000000000000000000000000-$span-1',
        '$trace-0000000000000000-1',
        '$trace-${span}0-1',
        'nonsense',
      ]) {
        expect(
          IncomingTrace.read(headers(<String, String>{'sentry-trace': bad})),
          isNull,
          reason: bad,
        );
      }
      expect(
        IncomingTrace.read(
          headers(<String, String>{'sentry-trace': '$trace-$span-1'}),
        ),
        isNotNull,
      );
    });

    test('a request with such a header starts a trace of its own', () async {
      FakeTransport t = FakeTransport();
      TestApp client = await TestApp.start(testConfig(t));
      await client.get(
        '/ok/1',
        headers: <String, String>{
          'traceparent': '00-${'0' * 32}-${'0' * 16}-01',
        },
      );
      await client.get(
        '/ok/2',
        headers: <String, String>{'traceparent': 'ff-$trace-$span-01'},
      );
      await client.close();
      expect(t.transactions, hasLength(2));
      for (SentryTransaction x in t.transactions) {
        expect(x.contexts.trace!.parentSpanId, isNull);
        expect('${x.contexts.trace!.traceId}', isNot('0' * 32));
        expect('${x.contexts.trace!.traceId}', isNot(trace));
      }
    });
  });

  test('each request logs with its own trace id, under concurrency', () async {
    FakeTransport t = FakeTransport();
    TestApp client = await TestApp.start(testConfig(t));
    await Future.wait(<Future<Object?>>[
      for (int i = 0; i < 60; i++) client.get('/log/$i'),
    ]);
    await client.close();
    Map<String?, String> traceOfReq = <String?, String>{
      for (SentryTransaction x in t.transactions)
        x.tags!['req']: '${x.contexts.trace!.traceId}',
    };
    expect(traceOfReq, hasLength(60));
    int checked = 0;
    for (Map<String, Object?> l in t.logs) {
      String body = '${l['body']}';
      if (!body.startsWith('log ')) continue;
      checked++;
      expect(l['trace_id'], traceOfReq[body.substring(4)], reason: body);
    }
    expect(checked, 60);
  });

  test('setContext takes typed fields', () async {
    FakeTransport t = FakeTransport();
    TestApp client = await TestApp.start(testConfig(t, rate: 0));
    await client.get('/work/3');
    await client.close();
    Map<String, Object?> ctx =
        t.events.single.contexts['req'] as Map<String, Object?>;
    expect(ctx['i'], '3');
  });

  group('the scope does not keep the DoxRequest', () {
    test(
      'after the request ended, an event has no URL (not sampled)',
      () async {
        FakeTransport t = FakeTransport();
        TestApp client = await TestApp.start(testConfig(t, rate: 0));
        await client.get('/stash?token=abc123');
        await client.close();
        RequestScope rs = TestRouter.stashed!;
        Harness h = await Harness.start(rate: 0);
        SentryEvent? event;
        await rs.run(() async {
          await Sentry.captureMessage('late');
        });
        await h.stop();
        event = h.transport.events.single;
        expect(event.request?.method, 'GET');
        expect(event.request?.url, isNull, reason: 'the request is let go');
        expect(event.request?.queryString, isNull);
      },
    );

    test(
      'a sampled request keeps the data its transaction was built from',
      () async {
        FakeTransport t = FakeTransport();
        TestApp client = await TestApp.start(testConfig(t));
        await client.get('/stash?token=abc123&page=1');
        await client.close();
        SentryRequest r = t.transactions.single.request!;
        expect(r.url, endsWith('/stash'));
        expect(r.queryString, 'token=REDACTED&page=1');
      },
    );
  });
}
