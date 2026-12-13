// Tests of the fifth QA round.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:dox_core/dox_core.dart';
import 'package:dox_sentry/dox_sentry.dart';
import 'package:dox_sentry/src/sentry_provider.dart' show SentryProviderHost;
import 'package:dox_sentry/src/error_bridge.dart';
import 'package:dox_sentry/src/instruments/span_recorder.dart';
import 'package:dox_sentry/src/pending_captures.dart';
import 'package:dox_sentry/src/sentry_host.dart';
import 'package:dox_sentry/src/transaction_runner.dart';
import 'package:sentry/sentry.dart';
import 'package:test/test.dart';

import 'review2_test.dart' show HangTransport;
import 'support/fake_transport.dart';
import 'support/harness.dart';

int utf8Json(Object? json) => utf8.encode(jsonEncode(json)).length;

Future<void> cleanShared() async {
  await Sentry.configureScope((Scope s) async {
    await s.clearBreadcrumbs();
    await s.setUser(null);
    await s.removeContexts('deep');
    s.clearAttachments();
    s.fingerprint = <String>[];
  });
}

/// What an error counted, and the real size of what was sent (the UTF-8
/// JSON of the event and the attachments)
Future<(int, int)> measureError(
  FutureOr<void> Function(SentryProvider p) body, {
  int attachmentBytes = 0,
}) async {
  HangTransport t = HangTransport();
  SentryProvider p = SentryProvider(testConfig(t));
  await p.setup();
  await body(p);
  await Future<void>.delayed(const Duration(milliseconds: 80));
  int counted = p.host!.pending.bytesOf(CaptureKind.error);
  t.gate.complete();
  await p.shutdown();
  await cleanShared();
  expect(t.events, hasLength(1));
  return (counted, utf8Json(t.events.single.toJson()) + attachmentBytes);
}

class BadStack implements StackTrace {
  @override
  String toString() => throw StateError('stack toString broke');
}

class BadHash implements Exception {
  @override
  int get hashCode => throw StateError('hash broke');

  @override
  bool operator ==(Object other) => throw StateError('eq broke');

  @override
  String toString() => 'BadHash';
}

class BrokenHost extends SentryHost {
  BrokenHost(SentryHost real)
    : super(hub: real.hub, options: real.options, config: real.config);

  @override
  PendingCaptures get pending => throw StateError('pending broke');
}

void main() {
  group('an error counts the real size of its event', () {
    void caseOf(String name, FutureOr<void> Function(SentryProvider p) body) {
      test(name, () async {
        var (int counted, int real) = await measureError(body);
        expect(counted, greaterThanOrEqualTo(real));
        // a real measure, not a guess of many times the size
        expect(counted, lessThan(real + 100000));
      });
    }

    caseOf('a message of control characters', (SentryProvider p) {
      ExceptionHandler.notifyListeners(
        StateError('\u0001' * 200000),
        StackTrace.empty,
      );
    });
    caseOf('a message of CJK characters', (SentryProvider p) {
      ExceptionHandler.notifyListeners(
        StateError('中' * 200000),
        StackTrace.empty,
      );
    });
    caseOf('a 1 MB user of the request', (SentryProvider p) {
      RequestScope rs = RequestScope(p.host!.options, sampled: false);
      rs.run(() {
        rs.setUser(
          SentryUser(
            id: 'x' * 500000,
            data: <String, dynamic>{'b': 'y' * 500000},
          ),
        );
        ExceptionHandler.notifyListeners(StateError('e'), StackTrace.empty);
      });
    });
    caseOf('a 1 MB email of the shared user', (SentryProvider p) async {
      await Sentry.configureScope(
        (Scope s) => s.setUser(SentryUser(email: 'x' * 1000000)),
      );
      ExceptionHandler.notifyListeners(StateError('e'), StackTrace.empty);
    });
    caseOf('a 1 MB shared fingerprint', (SentryProvider p) async {
      await Sentry.configureScope(
        (Scope s) => s.fingerprint = <String>['x' * 1000000],
      );
      ExceptionHandler.notifyListeners(StateError('e'), StackTrace.empty);
    });
    caseOf('a 1 MB text in a context nested 5 deep', (SentryProvider p) async {
      await Sentry.configureScope(
        (Scope s) => s.setContexts('deep', <String, Object>{
          'a': <String, Object>{
            'b': <String, Object>{
              'c': <String, Object>{
                'd': <String, Object>{'e': 'x' * 1000000},
              },
            },
          },
        }),
      );
      ExceptionHandler.notifyListeners(StateError('e'), StackTrace.empty);
    });
    caseOf('100 shared crumbs of 10 KB', (SentryProvider p) async {
      for (int i = 0; i < 100; i++) {
        await Sentry.addBreadcrumb(Breadcrumb(message: 'é' * 10000));
      }
      ExceptionHandler.notifyListeners(StateError('e'), StackTrace.empty);
    });

    test('a shared attachment of 4 MB counts its bytes', () async {
      var (int counted, int real) = await measureError((
        SentryProvider p,
      ) async {
        await Sentry.configureScope(
          (Scope s) => s.addAttachment(
            SentryAttachment.fromUint8List(Uint8List(4 << 20), 'a.bin'),
          ),
        );
        ExceptionHandler.notifyListeners(StateError('e'), StackTrace.empty);
      }, attachmentBytes: 4 << 20);
      expect(counted, greaterThanOrEqualTo(real));
    });

    test(
      'an event that does not fit is dropped and the bytes come back',
      () async {
        HangTransport t = HangTransport();
        SentryProvider p = SentryProvider(
          testConfig(t, maxPendingErrorBytes: 100000),
        );
        await p.setup();
        ExceptionHandler.notifyListeners(
          StateError('x' * 200000),
          StackTrace.empty,
        );
        ExceptionHandler.notifyListeners(StateError('small'), StackTrace.empty);
        await Future<void>.delayed(const Duration(milliseconds: 80));
        PendingCaptures pc = p.host!.pending;
        expect(pc.droppedErrors, 1);
        // the big one is gone at once (its event was dropped), the small
        // one waits
        expect(pc.lengthOf(CaptureKind.error), 1);
        t.gate.complete();
        await p.shutdown();
        expect(t.events, hasLength(1));
        expect(pc.bytes, 0);
      },
    );
  });

  group('a transaction counts the real size of what it carries', () {
    Future<(int, int)> measureTx(
      FutureOr<void> Function(SentryProvider p, RequestScope rs) body,
    ) async {
      HangTransport t = HangTransport();
      SentryProvider p = SentryProvider(testConfig(t));
      await p.setup();
      TransactionRunner runner = TransactionRunner(p.host!);
      RequestScope rs = runner.begin(
        name: 'GET /x',
        operation: 'http.server',
        source: SentryTransactionNameSource.route,
      );
      await rs.run(() async {
        await body(p, rs);
        runner.end(rs, httpStatus: 200);
      });
      await Future<void>.delayed(const Duration(milliseconds: 50));
      int counted = p.host!.pending.bytesOf(CaptureKind.transaction);
      t.gate.complete();
      await p.shutdown();
      await cleanShared();
      return (counted, utf8Json(t.transactions.single.toJson()));
    }

    test('a 1 MB user of the request', () async {
      var (int counted, int real) = await measureTx((
        SentryProvider p,
        RequestScope rs,
      ) {
        rs.setUser(SentryUser(id: 'x' * 1000000));
      });
      expect(counted, greaterThanOrEqualTo(real));
    });

    test('a 1 MB shared user and fingerprint', () async {
      var (int counted, int real) = await measureTx((
        SentryProvider p,
        RequestScope rs,
      ) async {
        await Sentry.configureScope((Scope s) async {
          await s.setUser(SentryUser(email: 'é' * 500000));
          s.fingerprint = <String>['x' * 500000];
        });
      });
      expect(counted, greaterThanOrEqualTo(real));
    });

    test('spans with control characters and CJK texts', () async {
      var (int counted, int real) = await measureTx((
        SentryProvider p,
        RequestScope rs,
      ) {
        for (int i = 0; i < 20; i++) {
          const SpanRecorder().record(
            operation: 'db.sql.query',
            description: '\u0001' * 20000,
            data: () => <String, Object>{'q': '中' * 20000, 'n': 1},
          );
        }
      });
      expect(counted, greaterThanOrEqualTo(real));
      expect(counted, lessThan(real + 100000));
    });

    test('a shared attachment that goes with transactions', () async {
      var (int counted, int real) = await measureTx((
        SentryProvider p,
        RequestScope rs,
      ) async {
        await Sentry.configureScope(
          (Scope s) => s.addAttachment(
            SentryAttachment.fromUint8List(
              Uint8List(1 << 20),
              'a.bin',
              addToTransactions: true,
            ),
          ),
        );
      });
      expect(counted, greaterThanOrEqualTo(real + (1 << 20)));
    });
  });

  group('a breadcrumb with data that points to itself', () {
    test('no add throws, and the event is sent', () async {
      FakeTransport t = FakeTransport();
      SentryProvider p = SentryProvider(testConfig(t, rate: 0));
      await p.setup();
      Map<String, dynamic> m = <String, dynamic>{'a': 1};
      m['self'] = m;
      List<dynamic> l = <dynamic>[];
      l.add(l);
      m['list'] = l;
      RequestScope rs = RequestScope(p.host!.options, sampled: false);
      await rs.run(() async {
        rs.addBreadcrumb(Breadcrumb(message: 'direct', data: m));
        await Sentry.addBreadcrumb(Breadcrumb(message: 'routed', data: m));
        ExceptionHandler.notifyListeners(
          StateError('after'),
          StackTrace.current,
        );
      });
      await p.shutdown();
      expect(t.events, hasLength(1));
      Breadcrumb sent = t.events.single.breadcrumbs!.first;
      expect(sent.data!['self'], '<cycle>');
      expect(sent.data!['a'], 1);
    });

    test('data deeper than the limit is cut', () async {
      FakeTransport t = FakeTransport();
      SentryProvider p = SentryProvider(testConfig(t, rate: 0));
      await p.setup();
      Map<String, dynamic> deep = <String, dynamic>{};
      Map<String, dynamic> at = deep;
      for (int i = 0; i < 100; i++) {
        Map<String, dynamic> next = <String, dynamic>{};
        at['n'] = next;
        at = next;
      }
      RequestScope rs = RequestScope(p.host!.options, sampled: false);
      await rs.run(() async {
        rs.addBreadcrumb(Breadcrumb(message: 'deep', data: deep));
        await Sentry.captureMessage('x');
      });
      await p.shutdown();
      expect(t.events, hasLength(1));
    });
  });

  test(
    "the trace of the app's own Sentry.captureException in a request",
    () async {
      FakeTransport t = FakeTransport();
      SentryProvider p = SentryProvider(testConfig(t, rate: 0));
      await p.setup();
      RequestScope rs = RequestScope(p.host!.options, sampled: false);
      SentryId? id;
      await rs.run(() async {
        id = rs.traceId;
        await Sentry.captureException(
          StateError('app'),
          stackTrace: StackTrace.current,
        );
      });
      await p.shutdown();
      expect(t.events.single.contexts.trace?.traceId, id);
      // not the trace of the isolate
      expect(id, isNot(const SentryId.empty()));
    },
  );

  group('capture never throws', () {
    test('when something inside it throws', () async {
      FakeTransport t = FakeTransport();
      SentryProvider p = SentryProvider(testConfig(t, rate: 0));
      await p.setup();
      ErrorBridge broken = ErrorBridge(BrokenHost(p.host!));
      expect(
        () => broken.capture(StateError('x'), StackTrace.current),
        returnsNormally,
      );
      await p.shutdown();
    });

    test('a stack trace whose toString throws: the event is sent', () async {
      FakeTransport t = FakeTransport();
      SentryProvider p = SentryProvider(testConfig(t, rate: 0));
      await p.setup();
      ErrorBridge(p.host!).capture(StateError('s'), BadStack());
      await p.shutdown();
      expect(t.events, hasLength(1));
    });

    test('an error whose hashCode and == throw: the event is sent', () async {
      FakeTransport t = FakeTransport();
      SentryProvider p = SentryProvider(testConfig(t, rate: 1));
      await p.setup();
      ErrorBridge(p.host!).capture(BadHash(), StackTrace.current);
      RequestScope rs = RequestScope(p.host!.options, sampled: false);
      rs.run(() => ErrorBridge(p.host!).capture(BadHash(), StackTrace.current));
      await p.shutdown();
      expect(t.events, hasLength(2));
    });
  });

  test('a full transaction BYTES budget does not drop an error', () async {
    // both byte limits are small and equal: a check against the sum of
    // the two kinds would drop the error
    HangTransport t = HangTransport();
    SentryProvider p = SentryProvider(
      testConfig(
        t,
        maxPendingTransactionBytes: 60000,
        maxPendingErrorBytes: 60000,
      ),
    );
    await p.setup();
    TransactionRunner runner = TransactionRunner(p.host!);
    for (int r = 0; r < 6; r++) {
      RequestScope rs = runner.begin(
        name: 'GET /$r',
        operation: 'http.server',
        source: SentryTransactionNameSource.route,
      );
      rs.run(() {
        const SpanRecorder().record(
          operation: 'db.sql.query',
          description: 'SELECT ${'x' * 6800}',
        );
        runner.end(rs, httpStatus: 200);
      });
    }
    PendingCaptures pc = p.host!.pending;
    expect(pc.droppedTransactions, greaterThan(0));
    expect(pc.bytesOf(CaptureKind.transaction), greaterThan(55000));
    ExceptionHandler.notifyListeners(
      StateError('important'),
      StackTrace.current,
    );
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(pc.droppedErrors, 0);
    expect(pc.lengthOf(CaptureKind.error), 1);
    t.gate.complete();
    await p.shutdown();
    expect(t.events, hasLength(1));
  });
}
