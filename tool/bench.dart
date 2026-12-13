// In-process micro-benchmark of the cost of dox_sentry for one request:
// the scope, the transaction, 3 recorded calls (queries, cache calls, ...)
// and the end. No network, no Dox server. One request at a time.
//
//   dart build cli -t tool/bench.dart -o /tmp/bench && /tmp/bench/bundle/bin/bench rate0
//
// Modes: off (the body only), rate0 (no transaction), rate01, rate1, and
// call0 and call1 (rate 0 and 1, and one outgoing call of dox_http_client in
// each request: the hooks run, there is no network), and
// span1 (rate 1, and 3 spans that the app starts with `startChild`, which
// are measured when the event is final), and
// err0 (rate 0, and one error in each request: its event is measured
// exactly before it goes).
// ignore_for_file: avoid_print
import 'dart:async';

import 'package:dox_http_client/dox_http_client.dart';
import 'package:dox_sentry/dox_sentry.dart';
import 'package:dox_sentry/src/sentry_provider.dart' show SentryProviderHost;
import 'package:dox_sentry/src/error_bridge.dart';
import 'package:dox_sentry/src/instruments/span_recorder.dart';
import 'package:dox_sentry/src/transaction_runner.dart';
import 'package:sentry/sentry.dart';

/// takes the envelope and does nothing with it
class NullTransport implements Transport {
  @override
  Future<SentryId?> send(SentryEnvelope envelope) async => null;
}

Future<void> main(List<String> args) async {
  String mode = args.isEmpty ? 'rate0' : args.first;
  double rate = switch (mode) {
    'rate01' => 0.1,
    'rate1' || 'call1' || 'span1' => 1,
    _ => 0,
  };
  SentryProvider provider = SentryProvider(
    SentryConfig(
      dsn: 'https://k@o.invalid/1',
      tracesSampleRate: rate,
      transport: NullTransport(),
      enableLogs: false,
    ),
  );
  await provider.setup();
  TransactionRunner runner = TransactionRunner(provider.host!);
  ErrorBridge errors = ErrorBridge(provider.host!);
  const SpanRecorder recorder = SpanRecorder();

  Future<void> one() async {
    if (mode == 'off') {
      for (int k = 0; k < 3; k++) {
        await null;
      }
      return;
    }
    RequestScope rs = runner.begin(
      name: 'GET /orders/{id}',
      operation: 'http.server',
      source: SentryTransactionNameSource.route,
    );
    await rs.run(() async {
      for (int k = 0; k < 3; k++) {
        await null;
        recorder.record(
          operation: 'db.sql.query',
          description: 'SELECT orders',
        );
      }
      if (mode == 'span1') {
        for (int k = 0; k < 3; k++) {
          ISentrySpan child = rs.span!.startChild(
            'app.work',
            description: 'step $k of the app',
          );
          child.setData('k', 'v');
          unawaited(child.finish());
        }
      }
      if (mode == 'call0' || mode == 'call1') {
        Uri url = Uri.parse('http://127.0.0.1:1/x?token=abc&page=1');
        Map<String, String>? headers = DoxHttpClient.requestHeaders!(
          'GET',
          url,
          null,
        );
        DoxHttpClient.requestListener!(
          'GET',
          url,
          headers ?? <String, String>{},
          null,
          Duration.zero,
        );
      }
      if (mode == 'err0') {
        errors.capture(StateError('boom'), StackTrace.current);
      }
      runner.end(rs, httpStatus: 200);
    });
  }

  for (int i = 0; i < 20000; i++) {
    await one();
  }
  Stopwatch w = Stopwatch()..start();
  const int n = 100000;
  for (int i = 0; i < n; i++) {
    await one();
  }
  w.stop();
  print('$mode: ${(w.elapsedMicroseconds * 1000 / n).round()} ns/request');
  await provider.shutdown();
}
