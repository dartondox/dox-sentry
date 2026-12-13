// Tests of the sixth QA round.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dox_http_client/dox_http_client.dart';
import 'package:dox_sentry/dox_sentry.dart';
import 'package:dox_sentry/src/sentry_provider.dart' show SentryProviderHost;
import 'package:dox_sentry/src/error_bridge.dart';
import 'package:dox_sentry/src/pending_captures.dart';
import 'package:dox_sentry/src/size_estimate.dart';
import 'package:dox_sentry/src/transaction_runner.dart';
import 'package:sentry/sentry.dart';
import 'package:test/test.dart';

import 'review2_test.dart' show HangTransport;
import 'support/fake_transport.dart';
import 'support/harness.dart';

class Money {
  @override
  String toString() => '12 USD';
}

/// the UTF-8 JSON that the SDK writes: a value that JSON can not write is
/// its `toString()`
int sdkBytes(Object? json) =>
    utf8.encode(jsonEncode(json, toEncodable: (Object? o) => '$o')).length;

class ProcessorThatSends implements EventProcessor {
  ProcessorThatSends(this.send);

  final void Function() send;

  @override
  SentryEvent? apply(SentryEvent event, Hint hint) {
    send();
    return event;
  }
}

Future<void> cleanShared() async {
  await Sentry.configureScope((Scope s) async {
    await s.clearBreadcrumbs();
    await s.setUser(null);
    await s.removeContexts('big');
    // ignore: deprecated_member_use
    await s.removeExtra('price');
    s.clearAttachments();
  });
}

void main() {
  group('an event that JSON can not write is still sent and counted', () {
    test('a shared extra that is an object', () async {
      HangTransport t = HangTransport();
      SentryProvider p = SentryProvider(testConfig(t, rate: 0));
      await p.setup();
      // ignore: deprecated_member_use
      await Sentry.configureScope((Scope s) => s.setExtra('price', Money()));
      ErrorBridge(p.host!).capture(StateError('x'), StackTrace.current);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      PendingCaptures pc = p.host!.pending;
      int counted = pc.bytesOf(CaptureKind.error);
      expect(pc.droppedErrors, 0);
      t.gate.complete();
      await p.shutdown();
      await cleanShared();
      expect(t.events, hasLength(1));
      int real = sdkBytes(t.events.single.toJson());
      expect(counted, greaterThanOrEqualTo(real));
      expect(counted, lessThan(real + 10000), reason: 'measured, not a bound');
    });

    test('a shared breadcrumb and a shared user with objects', () async {
      FakeTransport t = FakeTransport();
      SentryProvider p = SentryProvider(testConfig(t, rate: 0));
      await p.setup();
      await Sentry.addBreadcrumb(
        Breadcrumb(message: 'b', data: <String, dynamic>{'m': Money()}),
      );
      ErrorBridge(p.host!).capture(StateError('a'), StackTrace.current);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await Sentry.configureScope((Scope s) => s.clearBreadcrumbs());
      await Sentry.configureScope(
        (Scope s) => s.setUser(
          SentryUser(id: '1', data: <String, dynamic>{'at': DateTime.now()}),
        ),
      );
      ErrorBridge(p.host!).capture(StateError('b'), StackTrace.current);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(p.host!.pending.droppedErrors, 0);
      await p.shutdown();
      await cleanShared();
      expect(t.events, hasLength(2));
    });

    test('a request breadcrumb with a DateTime and an object', () async {
      FakeTransport t = FakeTransport();
      SentryProvider p = SentryProvider(testConfig(t, rate: 0));
      await p.setup();
      RequestScope rs = RequestScope(p.host!.options, sampled: false);
      rs.run(() {
        rs.addBreadcrumb(
          Breadcrumb(
            message: 'm',
            data: <String, dynamic>{'at': DateTime.now(), 'm': Money()},
          ),
        );
        ErrorBridge(p.host!).capture(StateError('x'), StackTrace.current);
      });
      await p.shutdown();
      expect(t.events, hasLength(1));
    });

    test(
      'a DateTime in a shared extra does not make a transaction 1 MiB',
      () async {
        HangTransport t = HangTransport();
        SentryProvider p = SentryProvider(testConfig(t));
        await p.setup();
        // ignore: deprecated_member_use
        await Sentry.configureScope((Scope s) => s.setExtra('price', Money()));
        await Sentry.configureScope(
          // ignore: deprecated_member_use
          (Scope s) => s.setExtra('at', DateTime.now()),
        );
        TransactionRunner runner = TransactionRunner(p.host!);
        RequestScope rs = runner.begin(
          name: 'GET /x',
          operation: 'http.server',
          source: SentryTransactionNameSource.route,
        );
        rs.run(() => runner.end(rs, httpStatus: 200));
        int counted = p.host!.pending.bytesOf(CaptureKind.transaction);
        t.gate.complete();
        await p.shutdown();
        await Sentry.configureScope(
          // ignore: deprecated_member_use
          (Scope s) async => s.removeExtra('at'),
        );
        await cleanShared();
        int real = sdkBytes(t.transactions.single.toJson());
        expect(counted, greaterThanOrEqualTo(real));
        expect(counted, lessThan(real + 10000));
      },
    );
  });

  group('an edit in place of a context object', () {
    test('of the shared scope is seen within a second', () async {
      HangTransport t = HangTransport();
      SentryProvider p = SentryProvider(testConfig(t));
      await p.setup();
      Duration now = Duration.zero;
      p.host!.contextSizes.clock = () => now;
      TransactionRunner runner = TransactionRunner(p.host!);
      Map<String, String> ctx = <String, String>{'a': 'small'};
      await Sentry.configureScope((Scope s) => s.setContexts('big', ctx));
      List<int> counted = <int>[];
      int before = 0;
      Future<void> one() async {
        RequestScope rs = runner.begin(
          name: 'GET /x',
          operation: 'http.server',
          source: SentryTransactionNameSource.route,
        );
        rs.run(() => runner.end(rs, httpStatus: 200));
        int total = p.host!.pending.bytesOf(CaptureKind.transaction);
        counted.add(total - before);
        before = total;
      }

      await one();
      ctx['a'] = 'x' * 700000;
      // the edit did not reach the observer, and the kept size is young
      now += const Duration(milliseconds: 500);
      await one();
      expect(counted[1], lessThan(100000), reason: 'kept, as designed');
      now += const Duration(milliseconds: 600);
      await one();
      expect(counted[2], greaterThan(700000), reason: 'older than 1 second');
      await Future<void>.delayed(const Duration(milliseconds: 30));
      t.gate.complete();
      await p.shutdown();
      await cleanShared();
      int real = sdkBytes(t.transactions[2].toJson());
      expect(counted[2], greaterThanOrEqualTo(real));
    });

    test('of a request scope is counted when the request ends', () async {
      HangTransport t = HangTransport();
      SentryProvider p = SentryProvider(testConfig(t));
      await p.setup();
      TransactionRunner runner = TransactionRunner(p.host!);
      RequestScope rs = runner.begin(
        name: 'GET /x',
        operation: 'http.server',
        source: SentryTransactionNameSource.route,
      );
      Map<String, String> ctx = <String, String>{'a': 'small'};
      await rs.run(() async {
        await rs.scope.setContexts('big', ctx);
        ctx['a'] = 'é' * 400000;
        runner.end(rs, httpStatus: 200);
      });
      int counted = p.host!.pending.bytesOf(CaptureKind.transaction);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      t.gate.complete();
      await p.shutdown();
      expect(
        counted,
        greaterThanOrEqualTo(sdkBytes(t.transactions.single.toJson())),
      );
    });
  });

  test('an event sent inside our capture does not leak bytes', () async {
    FakeTransport t = FakeTransport();
    SentryProvider p = SentryProvider(testConfig(t, rate: 0));
    await p.setup();
    bool once = false;
    await Sentry.configureScope(
      (Scope s) => s.addEventProcessor(
        ProcessorThatSends(() {
          if (once) return;
          once = true;
          unawaited(Sentry.captureMessage('inner'));
        }),
      ),
    );
    ErrorBridge(p.host!).capture(StateError('outer'), StackTrace.current);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    int left = p.host!.pending.bytesOf(CaptureKind.error);
    await p.shutdown();
    expect(t.events, hasLength(2), reason: 'the inner event is sent');
    expect(left, 0);
  });

  test('an HTTP client span counts the masked URL that is sent', () async {
    HttpServer server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((HttpRequest req) async {
      await req.response.close();
    });
    Harness h = await Harness.start();
    DoxHttpClient client = DoxHttpClient();
    String query = List<String>.filled(300, 'token=abc').join('&');
    RequestScope rs = await h.inRequest(
      () => client.get(Uri.parse('http://127.0.0.1:${server.port}/x?$query')),
    );
    client.close();
    await server.close(force: true);
    await h.stop();
    SentrySpan span = h.transport.transactions.single.spans.single;
    String description = span.context.description!;
    expect(description, contains('token=REDACTED'));
    // the count holds the text that is sent: longer than the raw URL
    expect(
      rs.spanBytes,
      greaterThanOrEqualTo(
        SizeEstimate.spanFixed + SizeEstimate.jsonText(description),
      ),
    );
  });
}
