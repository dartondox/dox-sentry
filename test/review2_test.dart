// Tests of the second QA round.
import 'dart:async';
import 'dart:io';

import 'package:dox_cache/dox_cache.dart';
import 'package:dox_core/dox_core.dart';
import 'package:dox_http_client/dox_http_client.dart';
import 'package:dox_mailer/dox_mailer.dart'
    show Notification, NotificationChannel;
import 'package:dox_sentry/dox_sentry.dart';
import 'package:dox_sentry/src/sentry_provider.dart' show SentryProviderHost;
import 'package:dox_sentry/src/incoming_trace.dart';
import 'package:dox_sentry/src/pending_captures.dart';
import 'package:sentry/sentry.dart';
import 'package:test/test.dart';

import 'support/app.dart';
import 'support/fake_transport.dart';
import 'support/harness.dart';

class HangTransport extends FakeTransport {
  final Completer<void> gate = Completer<void>();
  int started = 0;

  @override
  Future<SentryId?> send(SentryEnvelope envelope) async {
    started++;
    await gate.future;
    return super.send(envelope);
  }
}

class Sink implements StringSink {
  final StringBuffer lines = StringBuffer();

  @override
  void write(Object? object) => lines.write(object);

  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) =>
      lines.writeAll(objects, separator);

  @override
  void writeCharCode(int charCode) => lines.writeCharCode(charCode);

  @override
  void writeln([Object? object = '']) => lines.writeln(object);
}

class CleaningScrubber extends SentryScrubber {
  const CleaningScrubber();

  @override
  SentryEvent? event(SentryEvent event) {
    event.user = null;
    event.tags = <String, String>{
      for (MapEntry<String, String> t
          in (event.tags ?? <String, String>{}).entries)
        if (t.key != 'drop_me') t.key: t.value,
    };
    return event;
  }

  @override
  SentryTransaction? transaction(SentryTransaction transaction) {
    transaction.tags = <String, String>{'scrubbed': 'yes'};
    return transaction;
  }

  @override
  SentryLog? log(SentryLog log) => log.body.contains('drop') ? null : log;

  @override
  Breadcrumb? breadcrumb(Breadcrumb breadcrumb) {
    if (breadcrumb.category == 'cache.get') return null;
    if (breadcrumb.message == 'secret crumb') breadcrumb.message = 'cleaned';
    return breadcrumb;
  }
}

List<String?> messages(SentryEvent e) => <String?>[
  for (Breadcrumb b in e.breadcrumbs ?? <Breadcrumb>[]) b.message,
];

void main() {
  group('an error has the URL at rate 0 and when it is not sampled', () {
    test('rate 0', () async {
      FakeTransport t = FakeTransport();
      TestApp client = await TestApp.start(testConfig(t, rate: 0));
      expect((await client.get('/boom?token=abc&page=2')).status, 500);
      await client.close();
      SentryRequest r = t.events.single.request!;
      expect(r.method, 'GET');
      expect(r.url, endsWith('/boom'));
      expect(r.queryString, 'token=REDACTED&page=2');
    });

    test('a request that a caller marked as not sampled', () async {
      FakeTransport t = FakeTransport();
      TestApp client = await TestApp.start(testConfig(t));
      await client.get(
        '/boom?token=abc&page=2',
        headers: <String, String>{'sentry-trace': '${'a' * 32}-${'b' * 16}-0'},
      );
      await client.close();
      expect(t.transactions, isEmpty);
      SentryRequest r = t.events.single.request!;
      expect(r.url, endsWith('/boom'));
      expect(r.queryString, 'token=REDACTED&page=2');
    });
  });

  group('the captures that wait for an upload have a limit', () {
    test('past maxPendingErrors an error is dropped and counted', () async {
      HangTransport t = HangTransport();
      SentryProvider p = SentryProvider(
        testConfig(t, rate: 0, maxPendingErrors: 10),
      );
      await p.setup();
      for (int i = 0; i < 50; i++) {
        ExceptionHandler.notifyListeners(StateError('e$i'), StackTrace.current);
      }
      await until(() => t.started >= 10 && p.host!.pending.dropped >= 40);
      expect(p.host!.pending.length, 10);
      expect(p.host!.pending.dropped, 40);
      // the shutdown does not wait for the hung uploads for ever
      t.gate.complete();
      await p.shutdown();
      expect(t.events, hasLength(10));
    });

    test('one line a minute tells the drops', () {
      Sink sink = Sink();
      PendingCaptures p = PendingCaptures(
        maxErrors: 1,
        maxTransactions: 1,
        maxErrorBytes: 1 << 20,
        maxTransactionBytes: 1 << 20,
        warnings: sink,
      );
      p.add(CaptureKind.error, Completer<void>().future);
      expect(p.admit(CaptureKind.error), isFalse);
      expect(p.admit(CaptureKind.error), isFalse);
      expect(p.admit(CaptureKind.error), isFalse);
      expect(p.dropped, 3);
      List<String> lines = '${sink.lines}'.trim().split('\n');
      expect(lines, hasLength(1));
      expect(lines.single, contains('dropped'));
      // with no wait between the lines, each drop tells
      Sink loud = Sink();
      PendingCaptures q = PendingCaptures(
        maxErrors: 1,
        maxTransactions: 1,
        maxErrorBytes: 1 << 20,
        maxTransactionBytes: 1 << 20,
        warnings: loud,
        warnEvery: Duration.zero,
      );
      q.add(CaptureKind.error, Completer<void>().future);
      q.admit(CaptureKind.error);
      q.admit(CaptureKind.error);
      expect('${loud.lines}'.trim().split('\n'), hasLength(2));
    });

    test('a bad limit throws', () {
      expect(() => SentryConfig(maxPendingErrors: 0), throwsArgumentError);
      expect(
        () => SentryConfig(maxPendingTransactions: 0),
        throwsArgumentError,
      );
      expect(() => SentryConfig(maxPendingErrorBytes: 0), throwsArgumentError);
      expect(
        () => SentryConfig(maxPendingTransactionBytes: 0),
        throwsArgumentError,
      );
    });
  });

  group('breadcrumbs, contexts and the shared scope', () {
    Future<void> clean() async {
      await Sentry.configureScope((Scope s) async {
        await s.clearBreadcrumbs();
        await s.removeContexts('app_ctx');
      });
    }

    test('scope.addBreadcrumb in a request is not lost', () async {
      Harness h = await Harness.start(rate: 0);
      RequestScope rs = RequestScope(h.host.options, sampled: false);
      await rs.run(() async {
        await rs.scope.addBreadcrumb(Breadcrumb(message: 'via the scope'));
        rs.addBreadcrumb(Breadcrumb(message: 'via the request'));
        await Sentry.captureMessage('x');
      });
      await h.stop();
      expect(messages(h.transport.events.single), <String?>[
        'via the scope',
        'via the request',
      ]);
    });

    test('a request context wins over a shared one', () async {
      Harness h = await Harness.start(rate: 0);
      await Sentry.configureScope(
        (Scope s) => s.setContexts('app_ctx', <String, String>{'v': 'shared'}),
      );
      RequestScope rs = RequestScope(h.host.options, sampled: false);
      rs.setContext('app_ctx', <ContextField>[ContextField('v', 'request')]);
      await rs.run(() => Sentry.captureMessage('x'));
      await h.stop();
      Map<String, Object?> ctx =
          h.transport.events.single.contexts['app_ctx'] as Map<String, Object?>;
      expect(ctx['v'], 'request');
      await clean();
    });

    test(
      'Sentry.addBreadcrumb in request A does not show on request B',
      () async {
        Harness h = await Harness.start(rate: 0);
        RequestScope a = RequestScope(h.host.options, sampled: false);
        await a.run(
          () => Sentry.addBreadcrumb(Breadcrumb(message: 'user A email a@x')),
        );
        RequestScope b = RequestScope(h.host.options, sampled: false);
        await b.run(() => Sentry.captureMessage('B'));
        // the error of A has it
        await a.run(() => Sentry.captureMessage('A'));
        await h.stop();
        Map<String?, SentryEvent> byMessage = <String?, SentryEvent>{
          for (SentryEvent e in h.transport.events) e.message?.formatted: e,
        };
        expect(messages(byMessage['B']!), isNot(contains('user A email a@x')));
        expect(messages(byMessage['A']!), contains('user A email a@x'));
        await clean();
      },
    );
  });

  group('the flag of sentry-trace', () {
    String? Function(String) h(String v) =>
        (String name) => name == 'sentry-trace' ? v : null;
    const String ids = '0af7651916cd43dd8448eb211c80319c-b7ad6b7169203331';

    test('only 1 and 0 are a flag', () {
      expect(IncomingTrace.read(h('$ids-1'))!.header.sampled, isTrue);
      expect(IncomingTrace.read(h('$ids-0'))!.header.sampled, isFalse);
      expect(IncomingTrace.read(h(ids))!.header.sampled, isNull);
      for (String bad in <String>['-x', '-01', '-true', '-1-extra', '-']) {
        IncomingTrace? t = IncomingTrace.read(h('$ids$bad'));
        expect(t, isNotNull, reason: bad);
        expect(t!.header.sampled, isNull, reason: 'no flag for $bad');
      }
    });

    test('the header is trimmed, like traceparent', () {
      expect(IncomingTrace.read(h('  $ids-1 '))!.header.sampled, isTrue);
      expect(IncomingTrace.read(h('$ids-1\t'))!.header.sampled, isTrue);
    });
  });

  group('breadcrumbs keep their data', () {
    test('http and notification breadcrumbs have structured data', () async {
      HttpServer server = await HttpServer.bind('127.0.0.1', 0);
      server.listen((HttpRequest req) async {
        req.response.statusCode = int.parse(req.uri.pathSegments.last);
        await req.response.close();
      });
      Harness h = await Harness.start(rate: 0);
      DoxHttpClient client = DoxHttpClient();
      await h.inUnsampled(() async {
        await client.get(
          Uri.parse(
            'http://127.0.0.1:${server.port}/ok/200?token=abc123&page=1',
          ),
        );
        Notification.sentListener!(
          Object(),
          const WelcomeNote(),
          const SmsChannel(),
          null,
        );
        await Sentry.captureMessage('after');
      });
      client.close();
      await server.close(force: true);
      await h.stop();
      SentryEvent e = h.transport.events.single;
      Breadcrumb http = e.breadcrumbs!.firstWhere(
        (Breadcrumb b) => b.category == 'http',
      );
      expect(http.type, 'http');
      expect(http.data!['method'], 'GET');
      expect(http.data!['status_code'], 200);
      expect(http.data!['url'], contains('/ok/200?token=REDACTED&page=1'));
      expect('$http', isNot(contains('abc123')));
      Breadcrumb note = e.breadcrumbs!.firstWhere(
        (Breadcrumb b) => b.category == 'notification.send',
      );
      expect(note.data!['notification'], 'WelcomeNote');
      expect(note.data!['channel'], 'SmsChannel');
    });

    test('the data is built only when an event takes the breadcrumb', () async {
      Harness h = await Harness.start(rate: 0);
      int built = 0;
      RequestScope rs = RequestScope(h.host.options, sampled: false);
      await rs.run(() async {
        rs.addCrumb(
          'GET /x',
          'http',
          SentryLevel.info,
          type: 'http',
          data: () {
            built++;
            return <String, Object>{'url': '/x'};
          },
        );
      });
      expect(built, 0, reason: 'no event: no map');
      await rs.run(() => Sentry.captureMessage('x'));
      await h.stop();
      expect(built, 1);
    });
  });

  group('the scrubber of the app', () {
    test('cleans events, transactions, logs and request breadcrumbs', () async {
      FakeTransport t = FakeTransport();
      SentryProvider p = SentryProvider(
        testConfig(t, scrubber: const CleaningScrubber()),
      );
      await p.setup();
      CacheStore cache = CacheStore(MemoryDriver());
      RequestScope rs = RequestScope(
        p.host!.options,
        sampled: true,
        name: 'GET /x',
        scrubber: const CleaningScrubber(),
      );
      rs.setUser(SentryUser(id: 'u1', email: 'a@x'));
      rs.setTag('drop_me', 'secret');
      rs.setTag('keep', 'yes');
      await rs.run(() async {
        rs.addBreadcrumb(Breadcrumb(message: 'secret crumb'));
        // a cache call makes a `cache.get` crumb, which the scrubber drops
        await cache.get('users:1');
        Sentry.logger.info('a line to drop');
        Sentry.logger.info('a line to keep');
        await Sentry.captureMessage('x');
      });
      await p.shutdown();
      SentryEvent e = t.events.single;
      expect(e.user, isNull, reason: 'the scrubber removed the user');
      expect(e.tags, <String, String>{'keep': 'yes'});
      expect(messages(e), <String?>['cleaned']);
      expect(t.logs.map((Map<String, Object?> l) => l['body']), <Object?>[
        'a line to keep',
      ]);
    });

    test('a transaction goes through the scrubber', () async {
      FakeTransport t = FakeTransport();
      Harness h = await Harness.start();
      await h.stop();
      TestApp client = await TestApp.start(
        testConfig(t, scrubber: const CleaningScrubber()),
      );
      await client.get('/ok/1');
      await client.close();
      expect(t.transactions.single.tags, <String, String>{'scrubbed': 'yes'});
    });

    test('the default scrubber sends everything as it is', () {
      SentryScrubber s = const SentryScrubber();
      Breadcrumb b = Breadcrumb(message: 'x');
      expect(identical(s.breadcrumb(b), b), isTrue);
      SentryEvent e = SentryEvent();
      expect(identical(s.event(e), e), isTrue);
    });
  });
}

class WelcomeNote extends Notification {
  const WelcomeNote();

  @override
  List<NotificationChannel> via(Object notifiable) => <NotificationChannel>[];
}

class SmsChannel implements NotificationChannel {
  const SmsChannel();

  @override
  Future<void> send(Object notifiable, Notification notification) async {}
}
