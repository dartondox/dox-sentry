// Tests of the eighth QA round. Each one compares the count with the real
// envelope: the bytes that `SentryEnvelope.envelopeStream` writes.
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

/// holds the envelopes after it measured them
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

/// gives back a new event: it has no throwable
class FreshScrubber extends SentryScrubber {
  const FreshScrubber();

  @override
  SentryEvent? event(SentryEvent event) => SentryEvent(
    exceptions: event.exceptions,
    message: SentryMessage('m' * 300000),
    request: event.request,
  );
}

class ReplaceProcessor implements EventProcessor {
  @override
  SentryEvent? apply(SentryEvent event, Hint hint) =>
      SentryEvent(message: SentryMessage('p' * 300000));
}

Future<(int, int)> errorRun(
  SentryScrubber scrubber, {
  FutureOr<void> Function(SentryProvider p)? setUp,
}) async {
  RealBytes t = RealBytes();
  SentryProvider p = SentryProvider(testConfig(t, rate: 0, scrubber: scrubber));
  await p.setup();
  t.options = p.host!.options;
  await setUp?.call(p);
  ErrorBridge(p.host!).capture(StateError('x'), StackTrace.current);
  await Future<void>.delayed(const Duration(milliseconds: 200));
  int counted = p.host!.pending.bytesOf(CaptureKind.error);
  t.gate.complete();
  await p.shutdown();
  expect(t.sizes, isNotEmpty);
  return (counted, t.sizes.first);
}

Future<(int, int)> transactionRun(
  FutureOr<void> Function(SentryProvider p, RequestScope rs) change, {
  FutureOr<void> Function(SentryProvider p)? setUp,
}) async {
  RealBytes t = RealBytes();
  SentryProvider p = SentryProvider(testConfig(t));
  await p.setup();
  t.options = p.host!.options;
  await setUp?.call(p);
  TransactionRunner runner = TransactionRunner(p.host!);
  RequestScope rs = runner.begin(
    name: 'GET /x',
    operation: 'http.server',
    source: SentryTransactionNameSource.route,
  );
  await rs.run(() async {
    await change(p, rs);
    runner.end(rs, httpStatus: 200);
  });
  int counted = p.host!.pending.bytesOf(CaptureKind.transaction);
  await Future<void>.delayed(const Duration(milliseconds: 100));
  t.gate.complete();
  await p.shutdown();
  expect(t.sizes, isNotEmpty);
  return (counted, t.sizes.first);
}

void main() {
  group('an event that is replaced is still counted', () {
    test('a scrubber that gives back a new event', () async {
      var (int counted, int real) = await errorRun(const FreshScrubber());
      expect(real, greaterThan(300000));
      expect(counted, greaterThanOrEqualTo(real));
    });

    test('a processor of the scope that replaces the event', () async {
      var (int counted, int real) = await errorRun(
        const SentryScrubber(),
        setUp: (SentryProvider p) => Sentry.configureScope(
          (Scope s) => s.addEventProcessor(ReplaceProcessor()),
        ),
      );
      expect(real, greaterThan(300000));
      expect(counted, greaterThanOrEqualTo(real));
    });

    test('and the limit holds for it', () async {
      RealBytes t = RealBytes();
      SentryProvider p = SentryProvider(
        testConfig(
          t,
          rate: 0,
          scrubber: const FreshScrubber(),
          maxPendingErrorBytes: 100000,
        ),
      );
      await p.setup();
      t.options = p.host!.options;
      ErrorBridge(p.host!).capture(StateError('x'), StackTrace.current);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(p.host!.pending.droppedErrors, 1);
      t.gate.complete();
      await p.shutdown();
      expect(t.events, isEmpty);
    });
  });

  test('an attachment with a long file name counts its real header', () async {
    var (int counted, int real) = await errorRun(
      const SentryScrubber(),
      setUp: (SentryProvider p) => Sentry.configureScope(
        (Scope s) => s.addAttachment(
          SentryAttachment.fromIntList(
            <int>[1, 2],
            'f' * 5000,
            contentType: 'text/${'c' * 3000}',
          ),
        ),
      ),
    );
    await Sentry.configureScope((Scope s) => s.clearAttachments());
    expect(counted, greaterThanOrEqualTo(real));
    expect(counted, lessThan(real + 10000));
  });

  group('the root of the envelope is counted', () {
    test('a transaction with a long release and server name', () async {
      var (int counted, int real) = await transactionRun(
        (SentryProvider p, RequestScope rs) {},
        setUp: (SentryProvider p) {
          p.host!.options.release = 'r' * 50000;
          p.host!.options.serverName = 'n' * 40000;
          p.host!.options.environment = 'e' * 10000;
        },
      );
      expect(real, greaterThan(100000));
      expect(counted, greaterThanOrEqualTo(real));
      // a bound, not a measure: each text is counted twice
      expect(counted, lessThan(real * 2));
    });

    test('a transaction with a long name', () async {
      RealBytes t = RealBytes();
      SentryProvider p = SentryProvider(testConfig(t));
      await p.setup();
      t.options = p.host!.options;
      TransactionRunner runner = TransactionRunner(p.host!);
      RequestScope rs = runner.begin(
        name: 'GET /${'x' * 30000}',
        operation: 'http.server',
        source: SentryTransactionNameSource.route,
      );
      rs.run(() => runner.end(rs, httpStatus: 200));
      int counted = p.host!.pending.bytesOf(CaptureKind.transaction);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      t.gate.complete();
      await p.shutdown();
      expect(counted, greaterThanOrEqualTo(t.sizes.first));
    });

    test('an error with a long release', () async {
      var (int counted, int real) = await errorRun(
        const SentryScrubber(),
        setUp: (SentryProvider p) {
          p.host!.options.release = 'r' * 60000;
          p.host!.options.serverName = 'n' * 30000;
        },
      );
      expect(counted, greaterThanOrEqualTo(real));
    });

    test('a plain transaction', () async {
      var (int counted, int real) = await transactionRun(
        (SentryProvider p, RequestScope rs) {},
      );
      expect(counted, greaterThanOrEqualTo(real));
    });
  });
}
