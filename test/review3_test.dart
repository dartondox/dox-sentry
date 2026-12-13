// Tests of the third QA round.
import 'dart:async';

import 'package:dox_core/dox_core.dart';
import 'package:dox_sentry/dox_sentry.dart';
import 'package:dox_sentry/src/sentry_provider.dart' show SentryProviderHost;
import 'package:dox_sentry/src/instruments/span_recorder.dart';
import 'package:dox_sentry/src/pending_captures.dart';
import 'package:dox_sentry/src/transaction_runner.dart';
import 'package:sentry/sentry.dart';
import 'package:test/test.dart';

import 'review2_test.dart' show HangTransport;
import 'support/fake_transport.dart';
import 'support/harness.dart';

List<String?> msgs(SentryEvent e) => <String?>[
  for (Breadcrumb b in e.breadcrumbs ?? <Breadcrumb>[]) b.message,
];

class ThrowingCrumbScrubber extends SentryScrubber {
  const ThrowingCrumbScrubber();

  @override
  Breadcrumb? breadcrumb(Breadcrumb breadcrumb) =>
      breadcrumb.message == 'bad' ? throw StateError('bad crumb') : breadcrumb;
}

class ThrowingEventScrubber extends SentryScrubber {
  const ThrowingEventScrubber();

  @override
  SentryEvent? event(SentryEvent event) => throw StateError('bad event');
}

/// adds `!` to each message: a second run on the same object shows
class BangScrubber extends SentryScrubber {
  const BangScrubber();

  @override
  Breadcrumb? breadcrumb(Breadcrumb breadcrumb) {
    breadcrumb.message = '${breadcrumb.message}!';
    return breadcrumb;
  }
}

/// the transactions of [runner], ended at once
void endTransactions(TransactionRunner runner, int count) {
  for (int i = 0; i < count; i++) {
    RequestScope rs = runner.begin(
      name: 'GET /$i',
      operation: 'http.server',
      source: SentryTransactionNameSource.route,
    );
    rs.run(() => runner.end(rs, httpStatus: 200));
  }
}

void main() {
  group('errors and transactions have their own limits', () {
    test('a full transaction budget does not drop an error', () async {
      HangTransport t = HangTransport();
      SentryProvider p = SentryProvider(
        testConfig(t, maxPendingTransactions: 5),
      );
      await p.setup();
      endTransactions(TransactionRunner(p.host!), 5);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      ExceptionHandler.notifyListeners(
        StateError('important'),
        StackTrace.current,
      );
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(p.host!.pending.lengthOf(CaptureKind.transaction), 5);
      expect(p.host!.pending.droppedErrors, 0);
      t.gate.complete();
      await p.shutdown();
      expect(
        t.events.map((SentryEvent e) => '${e.throwable}'),
        contains(contains('important')),
      );
    });

    test('past maxPendingTransactions a transaction is dropped', () async {
      HangTransport t = HangTransport();
      SentryProvider p = SentryProvider(
        testConfig(t, maxPendingTransactions: 5),
      );
      await p.setup();
      endTransactions(TransactionRunner(p.host!), 8);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(p.host!.pending.droppedTransactions, 3);
      t.gate.complete();
      await p.shutdown();
      expect(t.transactions, hasLength(5));
    });

    test('a full error budget does not drop a transaction', () async {
      HangTransport t = HangTransport();
      SentryProvider p = SentryProvider(testConfig(t, maxPendingErrors: 3));
      await p.setup();
      for (int i = 0; i < 6; i++) {
        ExceptionHandler.notifyListeners(StateError('e$i'), StackTrace.current);
      }
      endTransactions(TransactionRunner(p.host!), 2);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(p.host!.pending.droppedErrors, 3);
      expect(p.host!.pending.droppedTransactions, 0);
      t.gate.complete();
      await p.shutdown();
      expect(t.transactions, hasLength(2));
    });

    test('the byte limit drops errors with big texts', () async {
      HangTransport t = HangTransport();
      SentryProvider p = SentryProvider(
        testConfig(t, maxPendingErrorBytes: 40000),
      );
      await p.setup();
      for (int i = 0; i < 10; i++) {
        ExceptionHandler.notifyListeners(
          StateError('x' * 10000),
          StackTrace.current,
        );
      }
      PendingCapturesView v = PendingCapturesView(p);
      // The size of an event is counted when the event is built, which is
      // later than the capture and takes longer on a slow machine (CI): wait
      // until the drops are counted, not for a fixed time.
      for (int i = 0; i < 100 && v.droppedErrors < 7; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(v.waiting, inInclusiveRange(1, 3));
      expect(v.droppedErrors, greaterThanOrEqualTo(7));
      expect(v.bytes, lessThanOrEqualTo(40000));
      t.gate.complete();
      await p.shutdown();
    });

    test('the byte limit drops a transaction with many long spans', () async {
      HangTransport t = HangTransport();
      SentryProvider p = SentryProvider(
        testConfig(t, maxPendingTransactionBytes: 100000),
      );
      await p.setup();
      TransactionRunner runner = TransactionRunner(p.host!);
      RequestScope big = runner.begin(
        name: 'GET /big',
        operation: 'http.server',
        source: SentryTransactionNameSource.route,
      );
      big.run(() {
        for (int i = 0; i < 100; i++) {
          const SpanRecorder().record(
            operation: 'db.sql.query',
            description: 'SELECT ${'x' * 2000}',
          );
        }
        runner.end(big, httpStatus: 200);
      });
      // a small one still goes
      endTransactions(runner, 1);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(p.host!.pending.droppedTransactions, 1);
      t.gate.complete();
      await p.shutdown();
      expect(
        t.transactions.map((SentryTransaction x) => x.transaction),
        <String?>['GET /0'],
      );
    });

    test('the defaults', () {
      SentryConfig c = SentryConfig();
      expect(c.maxPendingErrors, 1000);
      expect(c.maxPendingTransactions, 200);
      expect(c.maxPendingErrorBytes, 64 * 1024 * 1024);
      expect(c.maxPendingTransactionBytes, 64 * 1024 * 1024);
    });
  });

  group('a breadcrumb object that the app adds again', () {
    test(
      'goes to the shared scope only when it is added outside a request',
      () async {
        Harness h = await Harness.start(rate: 0);
        Breadcrumb reused = Breadcrumb(message: 'reused');
        // once outside a request: shared
        await Sentry.addBreadcrumb(reused);
        RequestScope a = RequestScope(h.host.options, sampled: false);
        await a.run(() async {
          for (int i = 0; i < 5; i++) {
            await Sentry.addBreadcrumb(reused);
          }
        });
        RequestScope b = RequestScope(h.host.options, sampled: false);
        await b.run(() => Sentry.captureMessage('B'));
        await a.run(() => Sentry.captureMessage('A'));
        await h.stop();
        Map<String?, SentryEvent> by = <String?, SentryEvent>{
          for (SentryEvent e in h.transport.events) e.message?.formatted: e,
        };
        // B sees the one shared crumb, and none of the five of request A
        expect(msgs(by['B']!), <String?>['reused']);
        expect(msgs(by['A']!), <String?>[
          'reused',
          ...List<String>.filled(5, 'reused'),
        ]);
        await Sentry.configureScope((Scope s) => s.clearBreadcrumbs());
      },
    );
  });

  group('the scrubber for breadcrumbs', () {
    test('a throwing breadcrumb scrubber drops only that breadcrumb', () async {
      FakeTransport t = FakeTransport();
      SentryProvider p = SentryProvider(
        testConfig(t, rate: 0, scrubber: const ThrowingCrumbScrubber()),
      );
      await p.setup();
      RequestScope rs = RequestScope(
        p.host!.options,
        sampled: false,
        scrubber: const ThrowingCrumbScrubber(),
      );
      await rs.run(() async {
        rs.addBreadcrumb(Breadcrumb(message: 'bad'));
        rs.addBreadcrumb(Breadcrumb(message: 'good'));
        rs.addCrumb('query', 'db.sql.query', SentryLevel.info);
        await Sentry.captureMessage('the error');
      });
      await p.shutdown();
      expect(t.events, hasLength(1));
      expect(msgs(t.events.single), <String?>['good', 'query']);
    });

    test('a throwing event scrubber drops the event (fail closed)', () async {
      FakeTransport t = FakeTransport();
      SentryProvider p = SentryProvider(
        testConfig(t, rate: 0, scrubber: const ThrowingEventScrubber()),
      );
      await p.setup();
      await Sentry.captureMessage('x');
      await p.shutdown();
      expect(t.events, isEmpty);
    });

    test(
      'a breadcrumb of the app is cleaned once, not at each event',
      () async {
        FakeTransport t = FakeTransport();
        SentryProvider p = SentryProvider(
          testConfig(t, rate: 0, scrubber: const BangScrubber()),
        );
        await p.setup();
        Breadcrumb mine = Breadcrumb(message: 'x');
        RequestScope rs = RequestScope(
          p.host!.options,
          sampled: false,
          scrubber: const BangScrubber(),
        );
        await rs.run(() async {
          rs.addBreadcrumb(mine);
          await Sentry.captureMessage('one');
          await Sentry.captureMessage('two');
          await Sentry.captureMessage('three');
        });
        await p.shutdown();
        expect(t.events, hasLength(3));
        for (SentryEvent e in t.events) {
          expect(msgs(e), <String?>['x!']);
        }
        expect(
          mine.message,
          'x',
          reason: 'the object of the app is not changed',
        );
      },
    );
  });
}

/// the counters of the pending captures of a provider
class PendingCapturesView {
  PendingCapturesView(this._p);

  final SentryProvider _p;

  int get waiting => _p.host!.pending.length;
  int get droppedErrors => _p.host!.pending.droppedErrors;
  int get bytes => _p.host!.pending.bytes;
}
