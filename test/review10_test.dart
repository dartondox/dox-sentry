// Tests of the ninth QA round. Each size test compares the count with the
// real envelope: the bytes that `SentryEnvelope.envelopeStream` writes.
import 'dart:async';

import 'package:dox_sentry/dox_sentry.dart';
import 'package:dox_sentry/src/sentry_provider.dart' show SentryProviderHost;
import 'package:dox_sentry/src/error_bridge.dart';
import 'package:dox_sentry/src/pending_captures.dart';
import 'package:dox_sentry/src/transaction_runner.dart';
import 'package:sentry/sentry.dart';
import 'package:test/test.dart';

import 'support/fake_transport.dart';
import 'support/harness.dart';

class RealBytes extends FakeTransport {
  final Completer<void> gate = Completer<void>();
  final List<int> sizes = <int>[];
  SentryOptions? options;

  @override
  Future<SentryId?> send(SentryEnvelope envelope) async {
    int n = 0;
    await for (List<int> chunk in envelope.envelopeStream(options!)) {
      n += chunk.length;
    }
    sizes.add(n);
    await gate.future;
    return super.send(envelope);
  }
}

Future<SentryProvider> start(RealBytes t, {double rate = 1}) async {
  SentryProvider p = SentryProvider(testConfig(t, rate: rate));
  await p.setup();
  t.options = p.host!.options;
  return p;
}

RequestScope begin(TransactionRunner runner, {String name = 'GET /x'}) =>
    runner.begin(
      name: name,
      operation: 'http.server',
      source: SentryTransactionNameSource.route,
    );

void main() {
  group('what the app put on the root of a transaction is counted', () {
    test('data, tags and measurements', () async {
      RealBytes t = RealBytes();
      SentryProvider p = await start(t);
      TransactionRunner runner = TransactionRunner(p.host!);
      RequestScope rs = begin(runner);
      await rs.run(() async {
        ISentrySpan root = rs.span!;
        for (int i = 0; i < 20; i++) {
          root.setData('key$i', 'x' * 1000);
        }
        root.setTag('big', 't' * 8000);
        for (int i = 0; i < 50; i++) {
          root.setMeasurement('m_$i' * 20, i * 1.5);
        }
        runner.end(rs, httpStatus: 200);
      });
      await Future<void>.delayed(const Duration(milliseconds: 150));
      int counted = p.host!.pending.bytesOf(CaptureKind.transaction);
      t.gate.complete();
      await p.shutdown();
      expect(t.sizes.first, greaterThan(28000));
      expect(counted, greaterThanOrEqualTo(t.sizes.first));
      // the bytes go back with the capture
      expect(p.host?.pending.bytes ?? 0, 0);
    });

    test('a transaction with no data still counts the same', () async {
      RealBytes t = RealBytes();
      SentryProvider p = await start(t);
      TransactionRunner runner = TransactionRunner(p.host!);
      RequestScope rs = begin(runner);
      rs.run(() => runner.end(rs, httpStatus: 200));
      await Future<void>.delayed(const Duration(milliseconds: 150));
      int counted = p.host!.pending.bytesOf(CaptureKind.transaction);
      t.gate.complete();
      await p.shutdown();
      expect(counted, greaterThanOrEqualTo(t.sizes.first));
      expect(counted, lessThan(t.sizes.first + 8000));
    });
  });

  test(
    'an error in a request counts the transaction name in the header',
    () async {
      RealBytes t = RealBytes();
      SentryProvider p = await start(t);
      TransactionRunner runner = TransactionRunner(p.host!);
      RequestScope rs = begin(runner, name: 'GET /${'n' * 40000}');
      rs.run(() {
        ErrorBridge(p.host!).capture(StateError('x'), StackTrace.current);
      });
      await Future<void>.delayed(const Duration(milliseconds: 150));
      int counted = p.host!.pending.bytesOf(CaptureKind.error);
      t.gate.complete();
      await p.shutdown();
      expect(t.sizes.first, greaterThan(80000), reason: 'name twice');
      expect(counted, greaterThanOrEqualTo(t.sizes.first));
    },
  );

  group('the base of the envelope follows the options and the sdk', () {
    Future<int> countError(SentryProvider p, RealBytes t, int at) async {
      ErrorBridge(p.host!).capture(StateError('x$at'), StackTrace.current);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      return p.host!.pending.bytesOf(CaptureKind.error);
    }

    test('a release that changes after the first capture', () async {
      RealBytes t = RealBytes();
      SentryProvider p = await start(t, rate: 0);
      int first = await countError(p, t, 1);
      expect(first, greaterThanOrEqualTo(t.sizes.first));
      p.host!.options.release = 'r' * 100000;
      int both = await countError(p, t, 2);
      int second = both - first;
      expect(t.sizes, hasLength(2));
      expect(second, greaterThanOrEqualTo(t.sizes[1]));
      t.gate.complete();
      await p.shutdown();
    });

    test('a release that changes between two transactions', () async {
      RealBytes t = RealBytes();
      SentryProvider p = await start(t);
      TransactionRunner runner = TransactionRunner(p.host!);
      Future<int> one() async {
        RequestScope rs = begin(runner);
        rs.run(() => runner.end(rs, httpStatus: 200));
        await Future<void>.delayed(const Duration(milliseconds: 100));
        return p.host!.pending.bytesOf(CaptureKind.transaction);
      }

      int first = await one();
      p.host!.options.release = 'r' * 100000;
      int both = await one();
      expect(t.sizes, hasLength(2));
      expect(both - first, greaterThanOrEqualTo(t.sizes[1]));
      t.gate.complete();
      await p.shutdown();
    });

    test('an integration that is added later', () async {
      RealBytes t = RealBytes();
      SentryProvider p = await start(t, rate: 0);
      int first = await countError(p, t, 1);
      p.host!.options.sdk.addIntegration('i' * 60000);
      int both = await countError(p, t, 2);
      expect(both - first, greaterThanOrEqualTo(t.sizes[1]));
      t.gate.complete();
      await p.shutdown();
    });

    test('a transaction counts the sdk field twice', () async {
      RealBytes t = RealBytes();
      SentryProvider p = await start(t);
      p.host!.options.sdk.addPackage('pub:${'p' * 50000}', '1.0.0');
      TransactionRunner runner = TransactionRunner(p.host!);
      RequestScope rs = begin(runner);
      rs.run(() => runner.end(rs, httpStatus: 200));
      await Future<void>.delayed(const Duration(milliseconds: 150));
      int counted = p.host!.pending.bytesOf(CaptureKind.transaction);
      t.gate.complete();
      await p.shutdown();
      expect(t.sizes.first, greaterThan(100000), reason: 'sdk twice');
      expect(counted, greaterThanOrEqualTo(t.sizes.first));
    });
  });

  test(
    'an event outside a request does not carry the trace of the last request',
    () async {
      FakeTransport t = FakeTransport();
      SentryProvider p = SentryProvider(testConfig(t));
      await p.setup();
      TransactionRunner runner = TransactionRunner(p.host!);
      RequestScope rs = begin(runner);
      rs.run(() => runner.end(rs, httpStatus: 200));
      SentryId requestTrace = rs.traceId;
      await Sentry.captureMessage('outside');
      Sentry.logger.info('a line outside');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      await p.shutdown();
      expect(t.events, hasLength(1));
      expect(t.events.single.contexts.trace?.traceId, isNot(requestTrace));
      Map<String, Object?> line = t.logs.singleWhere(
        (Map<String, Object?> l) => l['body'] == 'a line outside',
      );
      expect(line['trace_id'], isNot('$requestTrace'));
    },
  );
}
