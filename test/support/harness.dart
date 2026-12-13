import 'dart:async';

import 'package:dox_sentry/dox_sentry.dart';
import 'package:dox_sentry/src/sentry_provider.dart' show SentryProviderHost;
import 'package:dox_sentry/src/incoming_trace.dart';
import 'package:dox_sentry/src/sentry_host.dart';
import 'package:dox_sentry/src/transaction_runner.dart';
import 'package:sentry/sentry.dart';

import 'fake_transport.dart';

/// Waits until [ok] is true: a test waits for what it needs, not for a
/// fixed time (a CI runner is slower than a laptop).
Future<void> until(
  bool Function() ok, {
  Duration timeout = const Duration(seconds: 10),
}) async {
  Stopwatch sw = Stopwatch()..start();
  while (!ok()) {
    if (sw.elapsed > timeout) {
      throw TimeoutException('until: the condition did not come true');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

const String testDsn = 'https://public@example.invalid/1';

/// A [SentryConfig] with a fake transport.
SentryConfig testConfig(
  FakeTransport transport, {
  double rate = 1,
  SentryInstruments instruments = const SentryInstruments(),
  bool enableLogs = true,
  List<String> ignorePaths = const <String>[],
  bool captureQueryText = true,
  int maxQueueSize = 1000,
  bool propagateTraceparent = true,
  int maxBreadcrumbs = 100,
  int maxPendingErrors = 1000,
  int maxPendingTransactions = 200,
  int maxPendingErrorBytes = 64 * 1024 * 1024,
  int maxPendingTransactionBytes = 64 * 1024 * 1024,
  SentryScrubber scrubber = const SentryScrubber(),
}) {
  return SentryConfig(
    dsn: testDsn,
    environment: 'test',
    release: 'test@1',
    tracesSampleRate: rate,
    instruments: instruments,
    enableLogs: enableLogs,
    ignorePaths: ignorePaths,
    captureQueryText: captureQueryText,
    maxQueueSize: maxQueueSize,
    propagateTraceparent: propagateTraceparent,
    maxBreadcrumbs: maxBreadcrumbs,
    maxPendingErrors: maxPendingErrors,
    maxPendingTransactions: maxPendingTransactions,
    maxPendingErrorBytes: maxPendingErrorBytes,
    maxPendingTransactionBytes: maxPendingTransactionBytes,
    scrubber: scrubber,
    transport: transport,
  );
}

/// dox_sentry set up in this isolate, with no server: for the tests of one
/// instrument or bridge.
class Harness {
  Harness._(this.transport, this.provider);

  final FakeTransport transport;
  final SentryProvider provider;

  SentryHost get host => provider.host!;

  static Future<Harness> start({
    double rate = 1,
    SentryInstruments instruments = const SentryInstruments(),
    bool enableLogs = true,
    bool captureQueryText = true,
    bool propagateTraceparent = true,
  }) async {
    FakeTransport transport = FakeTransport();
    SentryProvider provider = SentryProvider(
      testConfig(
        transport,
        rate: rate,
        instruments: instruments,
        enableLogs: enableLogs,
        captureQueryText: captureQueryText,
        propagateTraceparent: propagateTraceparent,
      ),
    );
    await provider.setup();
    provider.boot();
    return Harness._(transport, provider);
  }

  /// Runs [body] as a request: a scope, and a transaction when it is
  /// sampled. Gives the transaction.
  Future<RequestScope> inRequest(
    FutureOr<void> Function() body, {
    String name = 'GET /test',
    IncomingTrace? incoming,
  }) async {
    TransactionRunner runner = TransactionRunner(host);
    RequestScope rs = runner.begin(
      name: name,
      operation: 'http.server',
      source: SentryTransactionNameSource.route,
      incoming: incoming,
    );
    await rs.run(() async {
      await body();
      runner.end(rs, httpStatus: 200);
    });
    return rs;
  }

  /// Runs [body] in a sampled request, then captures one message in it
  /// and stops. Gives the transaction and the event.
  Future<(SentryTransaction, SentryEvent)> run(
    FutureOr<void> Function() body,
  ) async {
    await inRequest(() async {
      await body();
      await Sentry.captureMessage('after');
    });
    await stop();
    return (transport.transactions.single, transport.events.single);
  }

  /// Like [run], in a request that is not sampled: only the event.
  Future<SentryEvent> runUnsampled(FutureOr<void> Function() body) async {
    await inUnsampled(() async {
      await body();
      await Sentry.captureMessage('after');
    });
    await stop();
    expectNoTransaction();
    return transport.events.single;
  }

  void expectNoTransaction() {
    if (transport.transactions.isNotEmpty) {
      throw StateError('a transaction was sent');
    }
  }

  /// A request that is not sampled: a scope with no transaction.
  Future<void> inUnsampled(FutureOr<void> Function() body) async {
    RequestScope rs = RequestScope(host.options, sampled: false);
    await rs.run(() async => body());
  }

  /// Sends what waits and closes Sentry (this flushes the logs).
  Future<void> stop() => provider.shutdown();
}
