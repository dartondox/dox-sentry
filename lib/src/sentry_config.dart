import 'dart:io';

import 'package:dox_core/dox_core.dart';
import 'package:sentry/sentry.dart' show Transport;

import 'key_mask.dart';
import 'sentry_scrubber.dart';
import 'url_mask.dart';

/// Which sources send data to Sentry. All are on by default.
class SentryInstruments {
  const SentryInstruments({
    this.requests = true,
    this.errors = true,
    this.queries = true,
    this.cache = true,
    this.redis = true,
    this.httpClient = true,
    this.jobs = true,
    this.schedule = true,
    this.views = true,
    this.mail = true,
  });

  /// the scope, the trace and the transaction of each request. When it is
  /// off, the other sources have no request to add their spans and
  /// breadcrumbs to, and an error has no request data.
  final bool requests;

  /// an issue for each error that Dox reports (`ExceptionHandler`)
  final bool errors;

  /// a span and a breadcrumb for each SQL query of dox_orm
  final bool queries;

  /// a span and a breadcrumb for each call of dox_cache
  final bool cache;

  /// a span and a breadcrumb for each Redis command of ioredis
  final bool redis;

  /// a span and a breadcrumb for each request of dox_http_client, and the
  /// `sentry-trace`, `baggage` and `traceparent` headers on it
  final bool httpClient;

  /// a transaction for each job run of dox_queue, and its errors
  final bool jobs;

  /// a transaction for each task run of dox_scheduler, and its errors
  final bool schedule;

  /// a span and a breadcrumb for each render of dox_view and dox_inertia
  final bool views;

  /// a span and a breadcrumb for each email and notification of dox_mailer
  final bool mail;
}

/// The settings of dox_sentry.
/// ```
/// SentryConfig(
///   dsn: 'https://key@o1.ingest.sentry.io/2',
///   tracesSampleRate: 0.1,
///   ignorePaths: <String>['/health'],
/// )
/// ```
/// [SentryConfig.fromEnv] reads them from `.env`.
class SentryConfig {
  SentryConfig({
    this.dsn,
    this.enabled = true,
    String? environment,
    this.release,
    this.tracesSampleRate = 0,
    this.enableLogs = true,
    this.sendDefaultPii = false,
    this.debug = false,
    this.propagateTraceparent = true,
    this.ignorePaths = const <String>[],
    this.instruments = const SentryInstruments(),
    this.captureQueryText = true,
    this.hiddenQueryKeys = UrlMask.defaultHiddenKeys,
    this.hiddenKeyPrefixes = KeyMask.defaultPrefixes,
    this.maxQueueSize = 1000,
    this.maxPendingErrors = 1000,
    this.maxPendingTransactions = 200,
    this.maxPendingErrorBytes = 64 * 1024 * 1024,
    this.maxPendingTransactionBytes = 64 * 1024 * 1024,
    this.maxBreadcrumbs = 100,
    this.sendTimeout = const Duration(seconds: 10),
    this.shutdownTimeout = const Duration(seconds: 5),
    this.transport,
    this.scrubber = const SentryScrubber(),
  }) : environment = environment ?? _appEnvironment() {
    if (!(tracesSampleRate >= 0 && tracesSampleRate <= 1)) {
      throw ArgumentError.value(
        tracesSampleRate,
        'tracesSampleRate',
        'must be 0 to 1',
      );
    }
    if (maxQueueSize < 1) {
      throw ArgumentError.value(
        maxQueueSize,
        'maxQueueSize',
        'must be 1 or more',
      );
    }
    _atLeast1(maxPendingErrors, 'maxPendingErrors');
    _atLeast1(maxPendingTransactions, 'maxPendingTransactions');
    _atLeast1(maxPendingErrorBytes, 'maxPendingErrorBytes');
    _atLeast1(maxPendingTransactionBytes, 'maxPendingTransactionBytes');
    if (maxBreadcrumbs < 0) {
      throw ArgumentError.value(maxBreadcrumbs, 'maxBreadcrumbs', 'negative');
    }
    // 0 is "no timeout" for the HTTP client
    if (sendTimeout <= Duration.zero) {
      throw ArgumentError.value(sendTimeout, 'sendTimeout', 'must be > 0');
    }
    if (shutdownTimeout.isNegative) {
      throw ArgumentError.value(shutdownTimeout, 'shutdownTimeout', 'negative');
    }
  }

  /// The settings from these `.env` keys (a key that is not set, or is
  /// empty, gives the default):
  /// - `SENTRY_DSN`: the DSN of the project. No DSN: dox_sentry is off.
  /// - `SENTRY_ENABLED`: `false` turns dox_sentry off. Default: `true`.
  /// - `SENTRY_ENVIRONMENT`: the environment. Default: `APP_ENV`.
  /// - `SENTRY_RELEASE`: the release.
  /// - `SENTRY_TRACES_SAMPLE_RATE`: from 0 to 1. Default: 0 (no
  ///   transactions; errors and logs are still sent).
  /// - `SENTRY_ENABLE_LOGS`: `false` stops the Dox log lines going to
  ///   Sentry (logs and breadcrumbs). Default: `true`.
  ///
  /// A value that is not valid is ignored, with one line on [warnings]
  /// (stderr by default). [env] reads the keys: the environment, then
  /// `.env`. Every other setting comes from the arguments, with the
  /// defaults of the constructor.
  factory SentryConfig.fromEnv({
    EnvReader? env,
    StringSink? warnings,
    bool sendDefaultPii = false,
    bool debug = false,
    bool propagateTraceparent = true,
    List<String> ignorePaths = const <String>[],
    SentryInstruments instruments = const SentryInstruments(),
    bool captureQueryText = true,
    List<String> hiddenQueryKeys = UrlMask.defaultHiddenKeys,
    List<String> hiddenKeyPrefixes = KeyMask.defaultPrefixes,
    int maxQueueSize = 1000,
    int maxPendingErrors = 1000,
    int maxPendingTransactions = 200,
    int maxPendingErrorBytes = 64 * 1024 * 1024,
    int maxPendingTransactionBytes = 64 * 1024 * 1024,
    int maxBreadcrumbs = 100,
    Duration sendTimeout = const Duration(seconds: 10),
    Duration shutdownTimeout = const Duration(seconds: 5),
    Transport? transport,
    SentryScrubber scrubber = const SentryScrubber(),
  }) {
    EnvReader read = env ?? EnvReader();
    StringSink warn = warnings ?? stderr;
    double rate = _rate(read, warn);
    return SentryConfig(
      dsn: read.raw('SENTRY_DSN'),
      enabled: _flag(read, 'SENTRY_ENABLED', true, warn),
      environment: read.raw('SENTRY_ENVIRONMENT') ?? _appEnvironment(read),
      release: read.raw('SENTRY_RELEASE'),
      tracesSampleRate: rate,
      enableLogs: _flag(read, 'SENTRY_ENABLE_LOGS', true, warn),
      sendDefaultPii: sendDefaultPii,
      debug: debug,
      propagateTraceparent: propagateTraceparent,
      ignorePaths: ignorePaths,
      instruments: instruments,
      captureQueryText: captureQueryText,
      hiddenQueryKeys: hiddenQueryKeys,
      hiddenKeyPrefixes: hiddenKeyPrefixes,
      maxQueueSize: maxQueueSize,
      maxPendingErrors: maxPendingErrors,
      maxPendingTransactions: maxPendingTransactions,
      maxPendingErrorBytes: maxPendingErrorBytes,
      maxPendingTransactionBytes: maxPendingTransactionBytes,
      maxBreadcrumbs: maxBreadcrumbs,
      sendTimeout: sendTimeout,
      shutdownTimeout: shutdownTimeout,
      transport: transport,
      scrubber: scrubber,
    );
  }

  static void _atLeast1(int value, String name) {
    if (value < 1) {
      throw ArgumentError.value(value, name, 'must be 1 or more');
    }
  }

  static double _rate(EnvReader read, StringSink warn) {
    String? text = read.raw('SENTRY_TRACES_SAMPLE_RATE');
    if (text == null) return 0;
    double? value = double.tryParse(text);
    if (value == null || !(value >= 0 && value <= 1)) {
      _warn(
        warn,
        'SENTRY_TRACES_SAMPLE_RATE=$text is not a number from 0 to 1; 0',
      );
      return 0;
    }
    return value;
  }

  static bool _flag(
    EnvReader read,
    String key,
    bool fallback,
    StringSink warn,
  ) {
    String? text = read.raw(key);
    if (text == null) return fallback;
    switch (text.toLowerCase()) {
      case 'true' || '1' || 'yes' || 'on':
        return true;
      case 'false' || '0' || 'no' || 'off':
        return false;
    }
    _warn(warn, '$key=$text is not true or false; $fallback');
    return fallback;
  }

  static void _warn(StringSink warn, String line) {
    try {
      warn.writeln('[dox_sentry] $line');
    } catch (_) {
      // stderr closed
    }
  }

  static String? _appEnvironment([EnvReader? read]) =>
      read != null ? read.raw('APP_ENV') : Env.get<String?>('APP_ENV');

  /// The DSN of the Sentry project. Null or empty: dox_sentry is off.
  final String? dsn;

  /// False turns dox_sentry off, also with a DSN.
  final bool enabled;

  /// the Sentry `environment`; `SENTRY_ENVIRONMENT`, else `APP_ENV`
  final String? environment;

  /// the Sentry `release`
  final String? release;

  /// From 0 to 1: the part of the requests, jobs and tasks that make a
  /// transaction. A caller's `sentry-trace` or `traceparent` that says
  /// sampled does not change a rate of 0: nothing is recorded then. The
  /// default 0 sends errors and logs only. For a busy app use 0.01 to 0.1.
  final double tracesSampleRate;

  /// Send the Dox log lines to Sentry Logs, and keep them as breadcrumbs
  /// of the request. Lines with the tag `error` are skipped: Dox writes
  /// them for each error that Sentry has as an issue already.
  final bool enableLogs;

  /// Sentry's own switch: IP address and user data. Off by default.
  final bool sendDefaultPii;

  /// The debug log of the Sentry SDK. Off by default.
  final bool debug;

  /// Send `traceparent` (W3C) with `sentry-trace` and `baggage` on calls
  /// of dox_http_client.
  final bool propagateTraceparent;

  /// Requests to these paths (and the paths under them) get no scope, no
  /// transaction, eg. a health check.
  final List<String> ignorePaths;

  final SentryInstruments instruments;

  /// Send the SQL text of the queries. Their values are never sent.
  final bool captureQueryText;

  /// query fields whose values are sent as `REDACTED`, any case
  final List<String> hiddenQueryKeys;

  /// Cache keys with one of these parts are sent as the part and
  /// `REDACTED`. Redis spans send no key at all.
  final List<String> hiddenKeyPrefixes;

  /// The length of the queue of the static `Sentry.captureException`,
  /// `Sentry.captureEvent` and `Sentry.captureMessage` of the SDK, which
  /// your own code can call. The SDK drops a capture of these past this
  /// number that are in flight, with no sign. Its own default is 30; the
  /// default here is 1000. The errors that dox_sentry captures itself do
  /// not use this queue: [maxPendingErrors] limits them.
  final int maxQueueSize;

  /// The most errors that dox_sentry sends and that are not sent yet in
  /// one isolate. Each holds its event in memory until the upload ends, so
  /// a Sentry that does not answer would fill the memory. Past the limit an
  /// error is dropped and counted, and one line on stderr tells it, at most
  /// once a minute. Transactions have their own limit, so they never make
  /// an error drop.
  final int maxPendingErrors;

  /// The most transactions that are not sent yet in one isolate. A
  /// transaction can hold many spans, so this is lower than
  /// [maxPendingErrors].
  final int maxPendingTransactions;

  /// The most bytes of the errors that wait, in one isolate. The size is
  /// measured: when the event of an error is complete (after the processors
  /// and the scrubber), dox_sentry counts the UTF-8 length of its JSON as
  /// the SDK writes it, the bytes of the attachments (of the shared scope
  /// and of the capture, with the length of each attachment header), and
  /// the texts that the SDK writes from its options (release, environment,
  /// dist, server name, `sdk`) with a fixed part. A scrubber or a processor
  /// that replaces the event does not change the count. An object that JSON
  /// can not write is counted as its `toString()`, and the event is sent.
  /// Past the limit the event is dropped and counted. An error that your
  /// own code sends with `Sentry.captureException` is not counted. The
  /// default is 64 MiB.
  final int maxPendingErrorBytes;

  /// The same for the transactions that wait. It has its own number, so
  /// transactions never make an error drop. The scope fields of the
  /// transaction (user, contexts, extra, fingerprint), its request
  /// data and the attachments that go with transactions are measured when
  /// it ends. The size of the contexts of the shared scope is kept for at
  /// most 1 second (and measured again when a context is set or removed),
  /// so an edit in place of a context object is seen within that time. Its
  /// spans are counted when they are made, from the UTF-8
  /// length of their texts after the JSON escapes. The tags, the data and
  /// the measurements that the app put on the root, and the spans that the
  /// app started, are counted when the event is final (after the scrubber);
  /// if they do not fit, the transaction is dropped. The default is 64 MiB.
  final int maxPendingTransactionBytes;

  /// the most breadcrumbs of one request
  final int maxBreadcrumbs;

  /// the time limit of one upload to Sentry
  final Duration sendTimeout;

  /// The most time of the whole shutdown: the wait for captures that are
  /// not sent yet, and the flush of the logs when Sentry closes. What is
  /// not sent by then is lost.
  final Duration shutdownTimeout;

  /// Replaces the upload of the Sentry SDK, eg. in tests, or to send
  /// through a proxy of your own. Null (the default): the SDK sends with
  /// `DoxSentryHttpClient`.
  final Transport? transport;

  /// Your own cleaning of the events, transactions, logs and breadcrumbs.
  /// The default sends them as they are.
  final SentryScrubber scrubber;

  /// True when dox_sentry sets up: it has a DSN and is [enabled].
  bool get active {
    String? text = dsn;
    return enabled && text != null && text.trim().isNotEmpty;
  }
}
