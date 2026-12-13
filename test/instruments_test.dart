// One test per source of child spans and breadcrumbs.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:dox_cache/dox_cache.dart';
import 'package:dox_http_client/dox_http_client.dart';
import 'package:dox_inertia/dox_inertia.dart';
import 'package:dox_mailer/dox_mailer.dart';
import 'package:dox_orm/dox_orm.dart';
import 'package:dox_queue/dox_queue.dart';
import 'package:dox_sentry/dox_sentry.dart';
import 'package:dox_scheduler/dox_scheduler.dart';
import 'package:dox_sentry/src/instruments/mail_instrument.dart';
import 'package:dox_view/dox_view.dart';
import 'package:ioredis/ioredis.dart';
import 'package:sentry/sentry.dart';
import 'package:test/test.dart';

import 'support/harness.dart';

String dump(Object? x) => jsonEncode(x);

/// the spans of [tx] with the operation [op]
List<SentrySpan> spansOf(SentryTransaction tx, String op) => <SentrySpan>[
  for (SentrySpan s in tx.spans)
    if (s.context.operation == op) s,
];

/// the breadcrumbs of [e] with the category [category]
List<Breadcrumb> crumbsOf(SentryEvent e, String category) => <Breadcrumb>[
  for (Breadcrumb b in e.breadcrumbs ?? <Breadcrumb>[])
    if (b.category == category) b,
];

class QueryJob extends DoxJob {
  @override
  String get queue => 'reports';

  @override
  Future<void> handle() async {
    await QueryBuilder.table('items').get();
  }
}

class FailingJob extends DoxJob {
  @override
  Future<void> handle() async {
    await Future<void>.delayed(const Duration(milliseconds: 1));
    throw StateError('job broke');
  }
}

class HangingJob extends DoxJob {
  HangingJob(this._wait);

  final Future<void> _wait;

  @override
  Future<void> handle() => _wait;
}

class Welcome extends Notification {
  const Welcome();

  @override
  List<NotificationChannel> via(Object notifiable) => <NotificationChannel>[];
}

class SmsChannel implements NotificationChannel {
  const SmsChannel();

  @override
  Future<void> send(Object notifiable, Notification notification) async {}
}

void main() {
  setUpAll(() async {
    SqlQueryBuilder.initializeWithDatabaseConfig(
      DatabaseConfig(
        connection: 'sqlite',
        connections: <String, ConnectionConfig>{
          'sqlite': ConnectionConfig(
            driver: Driver.sqlite,
            database: ':memory:',
            debug: false,
          ),
        },
      ),
    );
    await SqlQueryBuilder().getDBDriver().execute(
      'CREATE TABLE items (id INTEGER, name TEXT)',
    );
  });

  group('queries', () {
    test('a span and a breadcrumb per query, with no values', () async {
      Harness h = await Harness.start();
      var (SentryTransaction tx, SentryEvent e) = await h.run(() async {
        await QueryBuilder.table('items').where('name', 'secret-value').get();
        await QueryBuilder.table('items')
            .insert(<String, Object>{'id': 4, 'name': 'other-secret'});
      });
      List<SentrySpan> spans = spansOf(tx, 'db.sql.query');
      expect(spans, hasLength(2));
      expect(spans[0].context.description, contains('SELECT'));
      expect(spans[0].context.description, contains('items'));
      expect(spans[0].data['db.system'], 'sqlite');
      expect(spans[0].data['db.collection.name'], 'items');
      expect(spans[0].data['db.operation'], 'SELECT');
      expect(spans[0].context.parentSpanId, tx.contexts.trace!.spanId);
      expect(spans[0].endTimestamp!.isBefore(spans[0].startTimestamp), isFalse);
      expect(crumbsOf(e, 'db.sql.query'), hasLength(2));
      expect(dump(tx.toJson()), isNot(contains('secret-value')));
      expect(dump(e.toJson()), isNot(contains('other-secret')));
    });

    test('not sampled: a breadcrumb, no span', () async {
      Harness h = await Harness.start();
      SentryEvent e = await h.runUnsampled(
        () => QueryBuilder.table('items').get(),
      );
      expect(crumbsOf(e, 'db.sql.query'), hasLength(1));
    });

    test('captureQueryText off sends no SQL text', () async {
      Harness h = await Harness.start(captureQueryText: false);
      var (SentryTransaction tx, _) = await h.run(
        () => QueryBuilder.table('items').get(),
      );
      expect(
        spansOf(tx, 'db.sql.query').single.context.description,
        'SELECT items',
      );
    });

    test('raw SQL with a literal sends no text', () async {
      Harness h = await Harness.start();
      var (SentryTransaction tx, SentryEvent e) = await h.run(
        () => SqlQueryBuilder().queryOn(
          SqlQueryBuilder().getDBDriver(),
          "SELECT * FROM items WHERE 'hunter2' = 'hunter2'",
        ),
      );
      SentrySpan span = spansOf(tx, 'db.sql.query').single;
      expect(span.data['dox.db.query.text_withheld'], isTrue);
      expect(dump(tx.toJson()), isNot(contains('hunter2')));
      expect(dump(e.toJson()), isNot(contains('hunter2')));
    });
  });

  test('cache: a span per call, secret keys hidden, no value', () async {
    Harness h = await Harness.start();
    CacheStore cache = CacheStore(MemoryDriver());
    var (SentryTransaction tx, SentryEvent e) = await h.run(() async {
      await cache.put('users:1', 'secret-value');
      await cache.get('users:1');
      await cache.get('nothing');
      await cache.put('session:abc123', 'x');
    });
    expect(tx.spans.map((SentrySpan s) => s.context.operation), <String?>[
      'cache.put',
      'cache.get',
      'cache.get',
      'cache.put',
    ]);
    expect(tx.spans[1].data['cache.hit'], isTrue);
    expect(tx.spans[2].data['cache.hit'], isFalse);
    expect(tx.spans[0].context.description, 'users:1');
    expect(tx.spans[3].context.description, 'session:REDACTED');
    expect(crumbsOf(e, 'cache.get'), hasLength(2));
    expect(dump(tx.toJson()), isNot(contains('secret-value')));
    expect(dump(e.toJson()), isNot(contains('abc123')));
  });

  test('redis: a span per command, name only', () async {
    RedisConnection.commandListener = null;
    Harness h = await Harness.start();
    RedisCommandListener listener = RedisConnection.commandListener!;
    var (SentryTransaction tx, SentryEvent e) = await h.run(() async {
      await Future<void>.delayed(const Duration(milliseconds: 40));
      listener(<Object>[
        'set',
        'session:abc',
        'secret-value',
      ], const Duration(milliseconds: 30));
    });
    SentrySpan span = spansOf(tx, 'db.redis').single;
    expect(span.context.description, 'set');
    expect(span.data['db.system'], 'redis');
    expect(span.data['db.operation'], 'set');
    Duration took = span.endTimestamp!.difference(span.startTimestamp);
    expect(took, greaterThanOrEqualTo(const Duration(milliseconds: 25)));
    expect(crumbsOf(e, 'db.redis'), hasLength(1));
    expect(dump(tx.toJson()), isNot(contains('secret-value')));
    expect(dump(e.toJson()), isNot(contains('session')));
  });

  test('views: a span per dox_view and Inertia render, no data', () async {
    ViewEngine.renderListener = null;
    Inertia.renderListener = null;
    Harness h = await Harness.start();
    var (SentryTransaction tx, SentryEvent e) = await h.run(() {
      ViewEngine.renderListener!('users/show', <String, Object?>{
        'secret': 'secret-value',
      });
      Inertia.renderListener!('Users/Index', <String>['users']);
    });
    expect(
      spansOf(tx, 'view.render').map((SentrySpan s) => s.context.description),
      <String?>['users/show', 'Users/Index'],
    );
    expect(crumbsOf(e, 'view.render'), hasLength(2));
    expect(dump(tx.toJson()), isNot(contains('secret-value')));
  });

  test('mail: a span per email, no address; notifications by class', () async {
    Mail.clearHooks();
    MailInstrument.forgetHooks();
    Notification.sentListener = null;
    Harness h = await Harness.start();
    Mailer mailer = Mailer('array', ArrayTransport());
    Message message = Message(
      from: Address('from@example.com'),
      to: <Address>[Address('secret-person@example.com')],
      subject: 'secret subject',
      text: 'secret body',
    );
    var (SentryTransaction tx, SentryEvent e) = await h.run(() async {
      await mailer.send(message);
      Notification.sentListener!(
        Object(),
        const Welcome(),
        const SmsChannel(),
        null,
      );
      Notification.sentListener!(
        Object(),
        const Welcome(),
        const SmsChannel(),
        StateError('down'),
      );
    });
    expect(tx.spans.map((SentrySpan s) => s.context.operation), <String?>[
      'mail.send',
      'notification.send',
      'notification.send',
    ]);
    expect(tx.spans[1].data['dox.notification.name'], 'Welcome');
    expect(tx.spans[1].data['dox.notification.channel'], 'SmsChannel');
    expect(tx.spans[2].status, SpanStatus.internalError());
    expect(dump(tx.toJson()), isNot(contains('secret')));
    expect(dump(e.toJson()), isNot(contains('secret')));
  });

  test('the hooks of Mail do not grow with each setup', () async {
    Mail.clearHooks();
    MailInstrument.forgetHooks();
    for (int i = 0; i < 5; i++) {
      Harness h = await Harness.start();
      await h.stop();
    }
    Harness h = await Harness.start();
    MailInstrument.hookCalls = 0;
    await Mailer('array', ArrayTransport()).send(
      Message(
        from: Address('from@example.com'),
        to: <Address>[Address('to@example.com')],
        subject: 's',
        text: 't',
      ),
    );
    await h.stop();
    // one from start() and one from boot(), not one for each setup
    expect(MailInstrument.hookCalls, lessThanOrEqualTo(2));
    expect(MailInstrument.hookCalls, greaterThan(0));
  });

  group('http client', () {
    late HttpServer server;
    late DoxHttpClient client;
    List<Map<String, String>> seen = <Map<String, String>>[];

    setUpAll(() async {
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((HttpRequest req) async {
        Map<String, String> h = <String, String>{'path': req.uri.path};
        req.headers.forEach((String k, List<String> v) => h[k] = v.join(','));
        seen.add(h);
        req.response.statusCode = int.parse(req.uri.pathSegments.last);
        await req.response.close();
      });
      client = DoxHttpClient();
    });

    tearDownAll(() async {
      client.close();
      await server.close(force: true);
    });

    test('a span per request; the trace goes out; 4xx is an error', () async {
      seen.clear();
      Harness h = await Harness.start();
      Uri base = Uri.parse('http://u:pw@127.0.0.1:${server.port}');
      var (SentryTransaction tx, SentryEvent e) = await h.run(() async {
        await client.get(base.resolve('/ok/200?token=abc123&page=1'));
        await client.post(base.resolve('/bad/404'));
      });
      List<SentrySpan> spans = spansOf(tx, 'http.client');
      expect(spans, hasLength(2));
      expect(
        spans[0].context.description,
        'GET http://127.0.0.1:${server.port}/ok/200?token=REDACTED&page=1',
      );
      expect(spans[0].data['http.response.status_code'], 200);
      expect(spans[1].status, SpanStatus.notFound());
      expect(spans[0].context.parentSpanId, tx.contexts.trace!.spanId);
      // the headers: the span ID that went out is the span of the call
      String trace = seen[0]['sentry-trace']!;
      expect(
        trace,
        '${tx.contexts.trace!.traceId}-${spans[0].context.spanId}-1',
      );
      expect(
        seen[0]['traceparent'],
        '00-${tx.contexts.trace!.traceId}-${spans[0].context.spanId}-01',
      );
      expect(
        seen[0]['baggage'],
        contains('sentry-trace_id=${tx.contexts.trace!.traceId}'),
      );
      expect(crumbsOf(e, 'http.client'), hasLength(2));
      expect(dump(tx.toJson()), isNot(contains('abc123')));
      expect(dump(tx.toJson()), isNot(contains('pw@')));
      expect(dump(e.toJson()), isNot(contains('abc123')));
    });

    test('not sampled: the trace goes out with flag 0, no span', () async {
      seen.clear();
      Harness h = await Harness.start();
      Uri base = Uri.parse('http://127.0.0.1:${server.port}');
      SentryEvent e = await h.runUnsampled(
        () => client.get(base.resolve('/ok/200')),
      );
      expect(seen.single['sentry-trace'], endsWith('-0'));
      expect(seen.single['traceparent'], endsWith('-00'));
      expect(crumbsOf(e, 'http.client'), hasLength(1));
    });

    test(
      'a sentry-trace of the app stays; outside a request nothing is added',
      () async {
        seen.clear();
        Harness h = await Harness.start();
        Uri base = Uri.parse('http://127.0.0.1:${server.port}');
        String own = '${'a' * 32}-${'b' * 16}-1';
        await h.inRequest(
          () => client.get(
            base.resolve('/own/200'),
            headers: <String, String>{'Sentry-Trace': own},
          ),
        );
        await client.get(base.resolve('/none/200'));
        await h.stop();
        expect(seen[0]['sentry-trace'], own);
        expect(seen[1].containsKey('sentry-trace'), isFalse);
        expect(seen[1].containsKey('traceparent'), isFalse);
      },
    );

    test('the uploads of dox_sentry get no header and make no span', () async {
      seen.clear();
      Harness h = await Harness.start();
      http.Client upload = DoxSentryHttpClient();
      Uri url = Uri.parse('http://127.0.0.1:${server.port}/upload/200');
      var (SentryTransaction tx, SentryEvent e) = await h.run(() async {
        http.Response res = await upload.post(url, body: 'envelope');
        expect(res.statusCode, 200);
      });
      upload.close();
      expect(seen.single.containsKey('sentry-trace'), isFalse);
      expect(seen.single.containsKey('traceparent'), isFalse);
      expect(seen.single.containsKey('baggage'), isFalse);
      expect(spansOf(tx, 'http.client'), isEmpty);
      expect(crumbsOf(e, 'http.client'), isEmpty);
    });

    test('propagateTraceparent false sends no traceparent', () async {
      seen.clear();
      Harness h = await Harness.start(propagateTraceparent: false);
      Uri base = Uri.parse('http://127.0.0.1:${server.port}');
      await h.inRequest(() => client.get(base.resolve('/ok/200')));
      await h.stop();
      expect(seen.single.containsKey('sentry-trace'), isTrue);
      expect(seen.single.containsKey('traceparent'), isFalse);
    });
  });

  group('jobs', () {
    test(
      'a job is a transaction of its own; its query sits below it',
      () async {
        Harness h = await Harness.start();
        QueryJob job = QueryJob();
        await QueueEvent(
          QueueEventType.processing,
          job: job,
          name: 'query-job',
          id: 'job-7',
          queue: 'emails',
          attempts: 2,
        ).fire();
        await job.dispatchSync();
        await h.stop();
        SentryTransaction tx = h.transport.transactions.single;
        expect(tx.transaction, 'query-job');
        expect(tx.contexts.trace!.operation, 'queue.process');
        expect(
          tx.contexts.trace!.data!['messaging.destination.name'],
          'emails',
        );
        expect(tx.contexts.trace!.data!['messaging.message.id'], 'job-7');
        expect(tx.contexts.trace!.data!['dox.job.attempt'], 2);
        expect(tx.contexts.trace!.status, SpanStatus.ok());
        expect(spansOf(tx, 'db.sql.query'), hasLength(1));
      },
    );

    test('a job that throws is an issue; the error goes on', () async {
      Harness h = await Harness.start();
      await expectLater(FailingJob().dispatchSync(), throwsStateError);
      await h.stop();
      SentryEvent e = h.transport.events.single;
      expect('${e.throwable}', contains('job broke'));
      expect((e.contexts['job'] as Map<String, Object?>)['name'], 'FailingJob');
      SentryTransaction tx = h.transport.transactions.single;
      expect(tx.contexts.trace!.status, SpanStatus.internalError());
      expect(e.contexts.trace!.traceId, tx.contexts.trace!.traceId);
    });

    test('a job that hits the worker timeout ends and is an issue', () async {
      Harness h = await Harness.start();
      Completer<void> hang = Completer<void>();
      HangingJob job = HangingJob(hang.future);
      Future<void> run = job.dispatchSync();
      await Future<void>.delayed(const Duration(milliseconds: 20));
      // what the worker does when `run.timeout(...)` fires
      await QueueEvent(
        QueueEventType.exceptionOccurred,
        job: job,
        name: 'hanging-job',
        error: TimeoutException('job timed out', const Duration(seconds: 1)),
      ).fire();
      // the job runs on, the transaction is finished already
      hang.complete();
      await run;
      await h.stop();
      SentryTransaction tx = h.transport.transactions.single;
      expect(tx.contexts.trace!.status, SpanStatus.deadlineExceeded());
      SentryEvent e = h.transport.events.single;
      expect('${e.throwable}', contains('job timed out'));
      expect(e.contexts.trace!.traceId, tx.contexts.trace!.traceId);
    });

    test('rate 0: the error is sent, no transaction', () async {
      Harness h = await Harness.start(rate: 0);
      await expectLater(FailingJob().dispatchSync(), throwsStateError);
      await h.stop();
      expect(h.transport.events, hasLength(1));
      expect(h.transport.transactions, isEmpty);
    });
  });

  group('scheduler', () {
    Future<void> report() async {
      await QueryBuilder.table('items').get();
    }

    Future<void> broken() async {
      throw StateError('task broke');
    }

    test('a task run is a transaction; a failed run is an issue', () async {
      Scheduler.around = null;
      Harness h = await Harness.start();
      Schedule s = Schedule();
      ScheduledTask ok = s.call('nightly-report', report).everyMinute();
      ScheduledTask bad = s.call('broken-task', broken).everyMinute();
      Scheduler scheduler = Scheduler(
        tasks: s.tasks,
        store: CacheStore(MemoryDriver()),
      );
      DateTime now = DateTime.now().toUtc();
      expect(await scheduler.runTask(ok, now, force: true), TaskOutcome.ran);
      expect(
        await scheduler.runTask(bad, now, force: true),
        TaskOutcome.failed,
      );
      await h.stop();
      Map<String?, SentryTransaction> byName = <String?, SentryTransaction>{
        for (SentryTransaction t in h.transport.transactions) t.transaction: t,
      };
      SentryTransaction run = byName['nightly-report']!;
      expect(run.contexts.trace!.operation, 'schedule.run');
      expect(run.contexts.trace!.data!['dox.schedule.outcome'], 'ran');
      expect(run.contexts.trace!.status, SpanStatus.ok());
      expect(spansOf(run, 'db.sql.query'), hasLength(1));
      SentryTransaction failed = byName['broken-task']!;
      expect(failed.contexts.trace!.status, SpanStatus.internalError());
      expect(failed.contexts.trace!.data!['dox.schedule.outcome'], 'failed');
      expect(h.transport.events, hasLength(1));
      expect('${h.transport.events.single.throwable}', contains('task broke'));
    });

    test('a run that a filter skips sends nothing', () async {
      Scheduler.around = null;
      Harness h = await Harness.start();
      Schedule s = Schedule();
      ScheduledTask task = s
          .call('report', report)
          .everyMinute()
          .when(() async => false);
      Scheduler scheduler = Scheduler(
        tasks: s.tasks,
        store: CacheStore(MemoryDriver()),
      );
      expect(
        await scheduler.runTask(task, DateTime.now().toUtc()),
        TaskOutcome.skipped,
      );
      await h.stop();
      expect(h.transport.transactions, isEmpty);
      expect(h.transport.events, isEmpty);
    });
  });

  test('each source turns off with SentryInstruments', () async {
    Harness h = await Harness.start(
      instruments: const SentryInstruments(queries: false, cache: false),
    );
    CacheStore cache = CacheStore(MemoryDriver());
    var (SentryTransaction tx, _) = await h.run(() async {
      await cache.put('a', 1);
      await QueryBuilder.table('items').get();
    });
    expect(tx.spans, isEmpty);
  });
}
