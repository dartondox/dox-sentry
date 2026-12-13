// Tests of the tenth QA round. The size tests compare with the real
// envelope: the bytes that `SentryEnvelope.envelopeStream` writes.
import 'dart:async';

import 'package:dox_sentry/dox_sentry.dart';
import 'package:dox_sentry/src/sentry_provider.dart' show SentryProviderHost;
import 'package:dox_sentry/src/pending_captures.dart';
import 'package:dox_sentry/src/transaction_runner.dart';
import 'package:sentry/sentry.dart';
import 'package:test/test.dart';

import 'review9_test.dart' show RealBytes;
import 'support/fake_transport.dart';
import 'support/harness.dart';

RequestScope begin(TransactionRunner runner, {String name = 'GET /x'}) =>
    runner.begin(
      name: name,
      operation: 'http.server',
      source: SentryTransactionNameSource.route,
    );

/// takes the tags and the data off the transaction
class StripScrubber extends SentryScrubber {
  const StripScrubber();

  @override
  SentryTransaction? transaction(SentryTransaction transaction) {
    transaction.tags = <String, String>{};
    // ignore: deprecated_member_use
    transaction.extra = <String, dynamic>{};
    transaction.contexts.trace?.data = null;
    transaction.measurements.clear();
    return transaction;
  }
}

void main() {
  group('a transaction that is not the request itself', () {
    test(
      'finished in the zone after the capture is done leaks nothing',
      () async {
        FakeTransport t = FakeTransport();
        SentryProvider p = SentryProvider(testConfig(t));
        await p.setup();
        TransactionRunner runner = TransactionRunner(p.host!);
        RequestScope rs = begin(runner);
        Completer<void> later = Completer<void>();
        await rs.run(() async {
          ISentrySpan background = Sentry.startTransaction(
            'bg',
            'task',
            bindToScope: false,
          );
          background.setData('payload', 'z' * 5000);
          runner.end(rs, httpStatus: 200);
          // work in the zone of the request that ends after the request
          unawaited(
            later.future.then(
              (_) => background.finish(status: const SpanStatus.ok()),
            ),
          );
        });
        await until(() => t.transactions.isNotEmpty);
        expect(
          p.host!.pending.bytes,
          0,
          reason: 'the capture of the request is done',
        );
        later.complete();
        await until(() => t.transactions.length >= 2);
        expect(t.transactions, hasLength(2));
        expect(p.host!.pending.bytes, 0, reason: 'no bytes stay in the totals');
        await p.shutdown();
      },
    );

    test('a ticket that is done does not grow', () {
      CaptureTicket ticket = CaptureTicket()..done = true;
      expect(ticket.grow(1000), isTrue);
      expect(ticket.bytes, 0);
    });
  });

  test('the data on the root keeps to the byte limit', () async {
    RealBytes t = RealBytes();
    SentryProvider p = SentryProvider(
      testConfig(t, maxPendingTransactionBytes: 200000),
    );
    await p.setup();
    t.options = p.host!.options;
    TransactionRunner runner = TransactionRunner(p.host!);
    for (int i = 0; i < 3; i++) {
      RequestScope rs = begin(runner);
      await rs.run(() async {
        rs.span!.setData('big', 'b' * 100000);
        runner.end(rs, httpStatus: 200);
      });
    }
    PendingCaptures pc = p.host!.pending;
    await until(
      () => pc.droppedTransactions > 0 && t.sizes.length >= pc.length,
    );
    expect(pc.bytesOf(CaptureKind.transaction), lessThanOrEqualTo(200000));
    expect(pc.droppedTransactions, greaterThan(0));
    t.gate.complete();
    await p.shutdown();
    // a transaction that was dropped is not sent
    expect(t.transactions.length, lessThan(3));
    expect(pc.bytes, 0);
  });

  test('spans that the app starts are counted', () async {
    RealBytes t = RealBytes();
    SentryProvider p = SentryProvider(testConfig(t));
    await p.setup();
    t.options = p.host!.options;
    TransactionRunner runner = TransactionRunner(p.host!);
    RequestScope rs = begin(runner);
    await rs.run(() async {
      for (int i = 0; i < 100; i++) {
        ISentrySpan child = rs.span!.startChild(
          'app.work',
          description: 'step $i ${'d' * 400}',
        );
        child.setData('k', 'v' * 50);
        await child.finish();
      }
      runner.end(rs, httpStatus: 200);
    });
    await until(() => t.sizes.isNotEmpty);
    int counted = p.host!.pending.bytesOf(CaptureKind.transaction);
    t.gate.complete();
    await p.shutdown();
    expect(t.sizes.first, greaterThan(40000));
    expect(counted, greaterThanOrEqualTo(t.sizes.first));
  });

  test('the data is counted after the scrubber of the transaction', () async {
    RealBytes t = RealBytes();
    SentryProvider p = SentryProvider(
      testConfig(t, scrubber: const StripScrubber()),
    );
    await p.setup();
    t.options = p.host!.options;
    TransactionRunner runner = TransactionRunner(p.host!);
    RequestScope rs = begin(runner);
    await rs.run(() async {
      rs.span!.setData('big', 'b' * 30000);
      rs.span!.setTag('t', 't' * 30000);
      runner.end(rs, httpStatus: 200);
    });
    await until(() => t.sizes.isNotEmpty);
    int counted = p.host!.pending.bytesOf(CaptureKind.transaction);
    t.gate.complete();
    await p.shutdown();
    expect(
      t.sizes.first,
      lessThan(10000),
      reason: 'the scrubber took them off',
    );
    expect(counted, greaterThanOrEqualTo(t.sizes.first));
    expect(
      counted,
      lessThan(20000),
      reason: 'not the 90 KB before the scrubber',
    );
  });

  test('the tags of the shared scope are counted once', () async {
    RealBytes t = RealBytes();
    SentryProvider p = SentryProvider(testConfig(t));
    await p.setup();
    t.options = p.host!.options;
    await Sentry.configureScope((Scope s) => s.setTag('shared', 's' * 20000));
    TransactionRunner runner = TransactionRunner(p.host!);
    RequestScope rs = begin(runner);
    rs.run(() => runner.end(rs, httpStatus: 200));
    await until(() => t.sizes.isNotEmpty);
    int counted = p.host!.pending.bytesOf(CaptureKind.transaction);
    t.gate.complete();
    await p.shutdown();
    await Sentry.configureScope((Scope s) => s.removeTag('shared'));
    expect(counted, greaterThanOrEqualTo(t.sizes.first));
    // before: the tag was counted twice (20 KB more)
    expect(counted, lessThan(t.sizes.first + 12000));
  });

  test('the name or the version of the sdk edited in place', () async {
    RealBytes t = RealBytes();
    SentryProvider p = SentryProvider(testConfig(t));
    await p.setup();
    t.options = p.host!.options;
    TransactionRunner runner = TransactionRunner(p.host!);
    Future<int> one(int at) async {
      RequestScope rs = begin(runner);
      rs.run(() => runner.end(rs, httpStatus: 200));
      await until(() => t.sizes.length >= at);
      return p.host!.pending.bytesOf(CaptureKind.transaction);
    }

    int first = await one(1);
    p.host!.options.sdk.name = 'n' * 50000;
    int second = await one(2);
    p.host!.options.sdk.version = 'v' * 50000;
    int third = await one(3);
    expect(t.sizes, hasLength(3));
    expect(second - first, greaterThanOrEqualTo(t.sizes[1]));
    expect(third - second, greaterThanOrEqualTo(t.sizes[2]));
    t.gate.complete();
    await p.shutdown();
  });
}
