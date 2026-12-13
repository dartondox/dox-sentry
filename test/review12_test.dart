// Tests of the eleventh QA round.
import 'dart:async';

import 'package:dox_sentry/dox_sentry.dart';
import 'package:dox_sentry/src/instruments/span_recorder.dart';
import 'package:dox_sentry/src/pending_captures.dart';
import 'package:dox_sentry/src/request_scope.dart' show RequestScopeSizes;
import 'package:dox_sentry/src/size_estimate.dart';
import 'package:dox_sentry/src/sentry_provider.dart' show SentryProviderHost;
import 'package:dox_sentry/src/transaction_runner.dart';
import 'package:sentry/sentry.dart';
import 'package:test/test.dart';

import 'review9_test.dart' show RealBytes;
import 'support/fake_transport.dart';
import 'support/harness.dart';

RequestScope begin(TransactionRunner runner) => runner.begin(
  name: 'GET /x',
  operation: 'http.server',
  source: SentryTransactionNameSource.route,
);

void main() {
  test(
    'a transaction of the app that finishes first does not take the ticket',
    () async {
      RealBytes t = RealBytes();
      SentryProvider p = SentryProvider(testConfig(t));
      await p.setup();
      t.options = p.host!.options;
      TransactionRunner runner = TransactionRunner(p.host!);
      RequestScope rs = begin(runner);
      await rs.run(() async {
        rs.span!.setData('big', 'b' * 31000);
        ISentrySpan background = Sentry.startTransaction(
          'bg',
          'task',
          bindToScope: false,
        );
        // the app finishes its own transaction, and the request ends at once
        unawaited(background.finish(status: const SpanStatus.ok()));
        runner.end(rs, httpStatus: 200);
      });
      await until(() => t.sizes.length >= 2);
      int counted = p.host!.pending.bytesOf(CaptureKind.transaction);
      t.gate.complete();
      await p.shutdown();
      int biggest = t.sizes.reduce((int a, int b) => a > b ? a : b);
      expect(t.sizes, hasLength(2));
      expect(
        biggest,
        greaterThan(60000),
        reason: 'the data of the request, twice',
      );
      expect(counted, greaterThanOrEqualTo(biggest));
    },
  );

  test('a ticket that is done does not grow', () async {
    PendingCaptures pc = PendingCaptures(
      maxErrors: 10,
      maxTransactions: 10,
      maxErrorBytes: 1 << 30,
      maxTransactionBytes: 1 << 30,
      warnings: StringBuffer(),
    );
    CaptureTicket ticket = CaptureTicket();
    Completer<void> capture = Completer<void>();
    pc.add(CaptureKind.transaction, capture.future, ticket: ticket);
    expect(ticket.grow(1000), isTrue);
    expect(pc.bytesOf(CaptureKind.transaction), 1000);
    capture.complete();
    await Future<void>.delayed(Duration.zero);
    expect(ticket.done, isTrue);
    expect(pc.bytesOf(CaptureKind.transaction), 0, reason: 'given back');
    // the capture is done: nothing holds the bytes
    expect(ticket.grow(1000), isTrue);
    expect(ticket.bytes, 1000, reason: 'unchanged by the late call');
    expect(pc.bytesOf(CaptureKind.transaction), 0);
  });

  group('the app finishes the transaction of the request before end()', () {
    Future<(int, int, int)> run(int maxBytes, int dataBytes) async {
      FakeTransport t = FakeTransport();
      SentryProvider p = SentryProvider(
        testConfig(t, maxPendingTransactionBytes: maxBytes),
      );
      await p.setup();
      TransactionRunner runner = TransactionRunner(p.host!);
      RequestScope rs = begin(runner);
      await rs.run(() async {
        rs.span!.setData('big', 'b' * dataBytes);
        await rs.span!.finish(status: const SpanStatus.ok());
        runner.end(rs, httpStatus: 200);
      });
      await until(
        () =>
            t.transactions.isNotEmpty ||
            p.host!.pending.droppedTransactions > 0,
      );
      int dropped = p.host!.pending.droppedTransactions;
      int held = p.host!.pending.bytes;
      await p.shutdown();
      return (t.transactions.length, dropped, held);
    }

    test('a transaction that does not fit is dropped and counted', () async {
      var (int sent, int dropped, int held) = await run(30000, 40000);
      expect(sent, 0);
      expect(dropped, greaterThanOrEqualTo(1));
      expect(held, 0);
    });

    test('a transaction that fits is sent', () async {
      var (int sent, int dropped, _) = await run(1 << 20, 1000);
      expect(sent, 1);
      expect(dropped, 0);
    });
  });

  test(
    'only the spans of the app are measured, not those of dox_sentry',
    () async {
      RealBytes t = RealBytes();
      SentryProvider p = SentryProvider(testConfig(t));
      await p.setup();
      t.options = p.host!.options;
      TransactionRunner runner = TransactionRunner(p.host!);
      RequestScope rs = begin(runner);
      await rs.run(() async {
        for (int i = 0; i < 20; i++) {
          // spans of dox_sentry with long texts: a second count would show
          const SpanRecorder().record(
            operation: 'db.sql.query',
            description: 'SELECT ${'q' * 3000}',
          );
        }
        for (int i = 0; i < 3; i++) {
          ISentrySpan child = rs.span!.startChild(
            'app.work',
            description: 'app step $i ${'a' * 200}',
          );
          child.setData('k', 'v' * 20);
          await child.finish();
        }
        runner.end(rs, httpStatus: 200);
      });
      await until(() => t.sizes.isNotEmpty);
      int counted = p.host!.pending.bytesOf(CaptureKind.transaction);
      t.gate.complete();
      await p.shutdown();
      expect(counted, greaterThanOrEqualTo(t.sizes.first));
      // the 20 long spans are counted once (when they were made): a second
      // count of them would add more than 60 KB
      expect(counted, lessThan(t.sizes.first + 20000));
      // the size of the 3 spans of the app is about their own encode
      SentryTransaction tx = t.transactions.single;
      int measured = SizeEstimate.appSpansBytes(tx, rs.isOwnSpan);
      int encoded = 0;
      int apps = 0;
      for (SentrySpan span in tx.spans) {
        if (rs.isOwnSpan(span)) continue;
        apps++;
        encoded += SizeEstimate.jsonBytes(span.toJson())!;
      }
      expect(apps, 3);
      expect(measured, greaterThanOrEqualTo(encoded));
      expect(measured, lessThan(encoded + 3 * 600));
    },
  );
}
