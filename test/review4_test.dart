// Tests of the fourth QA round.
import 'dart:async';
import 'dart:convert';

import 'package:dox_core/dox_core.dart';
import 'package:dox_queue/dox_queue.dart';
import 'package:dox_sentry/dox_sentry.dart';
import 'package:dox_sentry/src/sentry_provider.dart' show SentryProviderHost;
import 'package:dox_sentry/src/error_bridge.dart';
import 'package:dox_sentry/src/instruments/span_recorder.dart';
import 'package:dox_sentry/src/pending_captures.dart';
import 'package:dox_sentry/src/request_scope.dart' show copyCrumb;
import 'package:dox_sentry/src/transaction_runner.dart';
import 'package:sentry/sentry.dart';
import 'package:test/test.dart';

import 'review2_test.dart' show HangTransport;
import 'support/fake_transport.dart';
import 'support/harness.dart';

class BadToString implements Exception {
  @override
  String toString() => throw StateError('toString broke');
}

class BadJob extends DoxJob {
  @override
  Future<void> handle() async => throw BadToString();
}

class NestedScrubber extends SentryScrubber {
  const NestedScrubber();

  @override
  Breadcrumb? breadcrumb(Breadcrumb breadcrumb) {
    Map<String, dynamic>? inner =
        breadcrumb.data?['inner'] as Map<String, dynamic>?;
    inner?['secret'] = 'REMOVED';
    (breadcrumb.data?['list'] as List<dynamic>?)?.add('added');
    return breadcrumb;
  }
}

PendingCaptures pending({
  int errors = 10,
  int transactions = 10,
  int errorBytes = 1000,
  int transactionBytes = 1000,
}) => PendingCaptures(
  maxErrors: errors,
  maxTransactions: transactions,
  maxErrorBytes: errorBytes,
  maxTransactionBytes: transactionBytes,
  warnings: StringBuffer(),
);

int jsonSize(SentryEvent e) => utf8.encode(jsonEncode(e.toJson())).length;

Future<void> cleanShared() async {
  await Sentry.configureScope((Scope s) => s.clearBreadcrumbs());
}

void main() {
  group('the byte estimate is not less than the real size', () {
    test(
      '100 big crumbs on the shared scope, an error outside a request',
      () async {
        HangTransport t = HangTransport();
        SentryProvider p = SentryProvider(testConfig(t));
        await p.setup();
        String big = 'x' * 10000;
        for (int i = 0; i < 100; i++) {
          await Sentry.addBreadcrumb(Breadcrumb(message: big));
        }
        ExceptionHandler.notifyListeners(
          StateError('outside'),
          StackTrace.current,
        );
        await Future<void>.delayed(const Duration(milliseconds: 30));
        int estimate = p.host!.pending.bytes;
        t.gate.complete();
        await p.shutdown();
        expect(estimate, greaterThanOrEqualTo(jsonSize(t.events.single)));
        await cleanShared();
      },
    );

    test('100 big crumbs of the request, with data', () async {
      HangTransport t = HangTransport();
      SentryProvider p = SentryProvider(testConfig(t));
      await p.setup();
      String big = 'x' * 10000;
      RequestScope rs = RequestScope(p.host!.options, sampled: false);
      rs.run(() {
        for (int i = 0; i < 100; i++) {
          Sentry.addBreadcrumb(
            Breadcrumb(message: big, data: <String, dynamic>{'k': big}),
          );
        }
        ExceptionHandler.notifyListeners(
          StateError('inside'),
          StackTrace.current,
        );
      });
      await Future<void>.delayed(const Duration(milliseconds: 30));
      int estimate = p.host!.pending.bytes;
      t.gate.complete();
      await p.shutdown();
      expect(estimate, greaterThanOrEqualTo(jsonSize(t.events.single)));
    });

    test('100 query crumbs of 8 KB', () async {
      HangTransport t = HangTransport();
      SentryProvider p = SentryProvider(testConfig(t, rate: 0));
      await p.setup();
      String sql = 'SELECT * FROM "t" WHERE "id" IN (${'?, ' * 3000})'
          .substring(0, 8192);
      TransactionRunner runner = TransactionRunner(p.host!);
      RequestScope rs = runner.begin(
        name: 'GET /x',
        operation: 'http.server',
        source: SentryTransactionNameSource.route,
      );
      rs.run(() {
        for (int i = 0; i < 100; i++) {
          const SpanRecorder().record(
            operation: 'db.sql.query',
            description: sql,
          );
        }
        ExceptionHandler.notifyListeners(
          StateError('boom'),
          StackTrace.current,
        );
      });
      await Future<void>.delayed(const Duration(milliseconds: 30));
      int estimate = p.host!.pending.bytes;
      t.gate.complete();
      await p.shutdown();
      expect(estimate, greaterThanOrEqualTo(jsonSize(t.events.single)));
    });

    test('a transaction with long spans', () async {
      HangTransport t = HangTransport();
      SentryProvider p = SentryProvider(testConfig(t));
      await p.setup();
      TransactionRunner runner = TransactionRunner(p.host!);
      RequestScope rs = runner.begin(
        name: 'GET /x',
        operation: 'http.server',
        source: SentryTransactionNameSource.route,
      );
      rs.run(() {
        for (int i = 0; i < 50; i++) {
          const SpanRecorder().record(
            operation: 'db.sql.query',
            description: 'SELECT ${'y' * 5000}',
            data: () => <String, Object>{
              'db.system': 'sqlite',
              'q': 'z' * 1000,
            },
          );
        }
        runner.end(rs, httpStatus: 200);
      });
      await Future<void>.delayed(const Duration(milliseconds: 30));
      int estimate = p.host!.pending.bytes;
      t.gate.complete();
      await p.shutdown();
      expect(
        estimate,
        greaterThanOrEqualTo(
          utf8.encode(jsonEncode(t.transactions.single.toJson())).length,
        ),
      );
    });
  });

  group('the budgets of errors and transactions are separate', () {
    test('transactions that fill their bytes never drop an error', () async {
      HangTransport t = HangTransport();
      SentryProvider p = SentryProvider(
        testConfig(t, maxPendingTransactionBytes: 60000),
      );
      await p.setup();
      TransactionRunner runner = TransactionRunner(p.host!);
      for (int r = 0; r < 20; r++) {
        RequestScope rs = runner.begin(
          name: 'GET /$r',
          operation: 'http.server',
          source: SentryTransactionNameSource.route,
        );
        rs.run(() {
          const SpanRecorder().record(
            operation: 'db.sql.query',
            description: 'SELECT ${'x' * 4000}',
          );
          runner.end(rs, httpStatus: 200);
        });
      }
      PendingCaptures pc = p.host!.pending;
      expect(
        pc.droppedTransactions,
        greaterThan(0),
        reason: 'the bytes are full',
      );
      ExceptionHandler.notifyListeners(
        StateError('important'),
        StackTrace.current,
      );
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(pc.droppedErrors, 0);
      expect(pc.lengthOf(CaptureKind.error), 1);
      t.gate.complete();
      await p.shutdown();
    });

    test('errors that fill their bytes never drop a transaction', () async {
      HangTransport t = HangTransport();
      SentryProvider p = SentryProvider(
        testConfig(t, maxPendingErrorBytes: 30000),
      );
      await p.setup();
      for (int i = 0; i < 5; i++) {
        ExceptionHandler.notifyListeners(
          StateError('x' * 9000),
          StackTrace.current,
        );
      }
      // the size of an event is counted when the event is built
      await Future<void>.delayed(const Duration(milliseconds: 80));
      PendingCaptures pc = p.host!.pending;
      expect(pc.droppedErrors, greaterThan(0));
      TransactionRunner runner = TransactionRunner(p.host!);
      RequestScope rs = runner.begin(
        name: 'GET /a',
        operation: 'http.server',
        source: SentryTransactionNameSource.route,
      );
      rs.run(() => runner.end(rs, httpStatus: 200));
      expect(pc.droppedTransactions, 0);
      expect(pc.lengthOf(CaptureKind.transaction), 1);
      t.gate.complete();
      await p.shutdown();
    });

    test('the counts are separate', () {
      PendingCaptures pc = pending(errors: 3, transactions: 3);
      for (int i = 0; i < 3; i++) {
        expect(pc.admit(CaptureKind.error), isTrue);
        pc.add(CaptureKind.error, Completer<void>().future);
      }
      expect(pc.admit(CaptureKind.error), isFalse);
      // three more of the other kind still go
      for (int i = 0; i < 3; i++) {
        expect(pc.admit(CaptureKind.transaction), isTrue);
        pc.add(CaptureKind.transaction, Completer<void>().future);
      }
      expect(pc.admit(CaptureKind.transaction), isFalse);
      expect(pc.lengthOf(CaptureKind.error), 3);
      expect(pc.lengthOf(CaptureKind.transaction), 3);
    });

    test('the bytes of a capture are given back when it is done', () async {
      PendingCaptures pc = pending();
      for (int round = 0; round < 20; round++) {
        Completer<void> done = Completer<void>();
        Completer<void> doneTx = Completer<void>();
        expect(
          pc.admit(CaptureKind.error, bytes: 800),
          isTrue,
          reason: '$round',
        );
        pc.add(CaptureKind.error, done.future, bytes: 800);
        expect(pc.admit(CaptureKind.error, bytes: 800), isFalse);
        expect(pc.admit(CaptureKind.transaction, bytes: 800), isTrue);
        pc.add(CaptureKind.transaction, doneTx.future, bytes: 800);
        done.complete();
        doneTx.complete();
        await Future<void>.delayed(Duration.zero);
        expect(pc.bytes, 0);
        expect(pc.length, 0);
      }
      // a failed capture gives them back too
      Completer<void> failing = Completer<void>();
      pc.add(CaptureKind.error, failing.future, bytes: 900);
      failing.completeError(StateError('x'));
      await Future<void>.delayed(Duration.zero);
      expect(pc.bytesOf(CaptureKind.error), 0);
    });
  });

  group('an error whose toString throws', () {
    test('the event is still sent', () async {
      FakeTransport t = FakeTransport();
      SentryProvider p = SentryProvider(testConfig(t, rate: 0));
      await p.setup();
      ExceptionHandler.notifyListeners(BadToString(), StackTrace.current);
      await p.shutdown();
      expect(t.events, hasLength(1));
    });

    test('capture never throws', () async {
      FakeTransport t = FakeTransport();
      SentryProvider p = SentryProvider(testConfig(t, rate: 0));
      await p.setup();
      ErrorBridge(p.host!).capture(BadToString(), StackTrace.current);
      await p.shutdown();
    });

    test('a job rethrows its own error and its transaction is sent', () async {
      Harness h = await Harness.start();
      await expectLater(BadJob().dispatchSync(), throwsA(isA<BadToString>()));
      await h.stop();
      expect(h.transport.transactions, hasLength(1));
      expect(
        h.transport.transactions.single.contexts.trace!.status,
        SpanStatus.internalError(),
      );
      expect(h.transport.events, hasLength(1));
    });
  });

  group('the copy of a breadcrumb for the scrubber', () {
    test('copies the nested data; the object of the app stays', () async {
      FakeTransport t = FakeTransport();
      SentryProvider p = SentryProvider(
        testConfig(t, rate: 0, scrubber: const NestedScrubber()),
      );
      await p.setup();
      Map<String, dynamic> inner = <String, dynamic>{'secret': 'hunter2'};
      List<dynamic> list = <dynamic>['a'];
      Breadcrumb mine = Breadcrumb(
        message: 'x',
        data: <String, dynamic>{'inner': inner, 'list': list},
      );
      RequestScope rs = RequestScope(
        p.host!.options,
        sampled: false,
        scrubber: const NestedScrubber(),
      );
      await rs.run(() async {
        rs.addBreadcrumb(mine);
        await Sentry.captureMessage('one');
      });
      await p.shutdown();
      expect(
        inner['secret'],
        'hunter2',
        reason: 'the nested map is not changed',
      );
      expect(list, <dynamic>['a']);
      Breadcrumb sent = t.events.single.breadcrumbs!.single;
      expect(
        (sent.data!['inner'] as Map<String, dynamic>)['secret'],
        'REMOVED',
      );
      expect(sent.data!['list'], <dynamic>['a', 'added']);
    });

    test('keeps the fields that the SDK does not know', () {
      Breadcrumb b = Breadcrumb.fromJson(<String, dynamic>{
        'message': 'm',
        'timestamp': '2026-12-13T10:00:00Z',
        'new_field': 'kept',
      });
      Breadcrumb copy = copyCrumb(b);
      expect(copy.toJson()['new_field'], 'kept');
      expect(copy.message, 'm');
    });
  });
}
