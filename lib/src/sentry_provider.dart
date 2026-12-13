import 'dart:async';
import 'dart:io';

import 'package:dox_core/dox_core.dart';
import 'package:sentry/sentry.dart';

import 'error_bridge.dart';
import 'instruments/cache_instrument.dart';
import 'instruments/http_client_instrument.dart';
import 'instruments/instrument.dart';
import 'instruments/job_instrument.dart';
import 'instruments/mail_instrument.dart';
import 'instruments/query_instrument.dart';
import 'instruments/redis_instrument.dart';
import 'instruments/schedule_instrument.dart';
import 'instruments/view_instrument.dart';
import 'log_bridge.dart';
import 'request_hook.dart';
import 'request_scope.dart';
import 'scope_changes.dart';
import 'sentry_config.dart';
import 'sentry_host.dart';
import 'sentry_http_client.dart';
import 'pending_captures.dart';
import 'sentry_scrubber.dart';
import 'transaction_runner.dart';
import 'size_estimate.dart';
import 'url_mask.dart';
import 'version.dart';

/// Turns on dox_sentry in every isolate. Extend it in `lib/` so the
/// generated container finds it:
/// ```
/// class AppSentryProvider extends SentryProvider {
///   AppSentryProvider() : super(SentryConfig.fromEnv());
/// }
/// ```
/// Each isolate runs `Sentry.init` in its own `setup()`, and has its own
/// hub, HTTP client and queue; nothing goes between isolates. When
/// `SentryConfig.active` is false (no DSN, or `enabled` is false), it adds
/// nothing: no hook, no listener, no zone, no timer, and Sentry does not
/// start.
class SentryProvider extends DoxProvider {
  SentryProvider([SentryConfig? config])
    : config = config ?? SentryConfig.fromEnv();

  final SentryConfig config;

  SentryHost? _host;

  /// counts the changes of the contexts; made for each start
  ScopeChanges _changes = ScopeChanges();

  /// the started instruments of this isolate
  List<Instrument> _instruments = const <Instrument>[];

  ErrorBridge? _errors;
  LogBridge? _logs;
  SentryRequestHook? _hook;

  /// the provider whose hook runs in this isolate
  static SentryProvider? _active;

  /// true when the wrapper of dox_sentry is in `DoxRequest.around`
  static bool _put = false;

  /// `DoxRequest.around` has one slot: the wrapper goes in once per
  /// isolate and calls the wrapper that was there before when dox_sentry
  /// does nothing for a request
  static void _putAround() {
    if (_put && DoxRequest.around != null) return;
    _put = true;
    RequestAround? previous = DoxRequest.around;
    DoxRequest.around = previous == null
        ? _around
        : (DoxRequest req, RequestHandling handle) =>
              _around(req, (DoxRequest r) => previous(r, handle));
  }

  static FutureOr<void> _around(DoxRequest req, RequestHandling handle) {
    SentryRequestHook? hook = _active?._hook;
    return hook == null ? handle(req) : hook.around(req, handle);
  }

  @override
  Future<void> setup() async {
    if (!config.active) return;
    // a second start in the same isolate (tests): the old one stops first
    await _stop();
    _changes = ScopeChanges();
    SentryOptions? options;
    try {
      await Sentry.init((SentryOptions o) {
        _configure(o);
        options = o;
      });
    } catch (error) {
      stderr.writeln('[dox_sentry] Sentry did not start: $error');
      return;
    }
    SentryOptions started = options!;
    SentryHost host = SentryHost(
      hub: HubAdapter(),
      options: started,
      config: config,
      changes: _changes,
    );
    _host = host;
    TransactionRunner runner = TransactionRunner(host);
    ErrorBridge errors = ErrorBridge(host);
    _errors = errors;
    SentryInstruments on = config.instruments;
    if (on.requests) {
      _hook = SentryRequestHook(runner, config.ignorePaths);
      _active = this;
      _putAround();
    }
    if (on.errors) ExceptionHandler.listen(errors.onError);
    if (config.enableLogs) {
      LogBridge logs = const LogBridge();
      _logs = logs;
      Logger.listen(logs.onLog);
    }
    _instruments = <Instrument>[
      if (on.queries) QueryInstrument(host),
      if (on.cache) CacheInstrument(host),
      if (on.redis) RedisInstrument(),
      if (on.httpClient) HttpClientInstrument(host),
      if (on.views) ViewInstrument(),
      if (on.mail) MailInstrument(),
      if (on.jobs) JobInstrument(runner, errors),
      if (on.schedule) ScheduleInstrument(runner, errors),
    ];
    for (Instrument instrument in _instruments) {
      instrument.start();
    }
  }

  /// the settings of the Sentry SDK for a server
  void _configure(SentryOptions o) {
    o.dsn = config.dsn;
    o.environment = config.environment;
    o.release = config.release;
    o.tracesSampleRate = config.tracesSampleRate;
    // the static lifecycle is the only one with `startTransaction`
    o.traceLifecycle = SentryTraceLifecycle.static;
    o.propagateTraceparent = config.propagateTraceparent;
    o.sendDefaultPii = config.sendDefaultPii;
    // `dart run` turns it on, and then each dropped transaction is logged
    o.debug = config.debug;
    o.enablePrintBreadcrumbs = false;
    // the static `Sentry.captureException` drops captures past this
    o.maxQueueSize = config.maxQueueSize;
    o.maxBreadcrumbs = config.maxBreadcrumbs;
    // these belong to apps with a UI or a `package:http` client of the SDK
    o.captureFailedRequests = false;
    o.recordHttpBreadcrumbs = false;
    // the observer counts the changes of the contexts of the scopes, for
    // the size of the transactions; there is no native side to sync
    o.enableScopeSync = true;
    o.addScopeObserver(_changes);
    o.attachThreads = false;
    Transport? transport = config.transport;
    if (transport != null) {
      o.transport = transport;
    } else {
      o.httpClient = DoxSentryHttpClient(timeout: config.sendTimeout);
    }
    o.sdk.addPackage('pub:dox_sentry', sentryVersion);
    SentryScrubber scrubber = config.scrubber;
    o.addEventProcessor(
      RequestScopeProcessor(
        UrlMask(config.hiddenQueryKeys),
        config.maxBreadcrumbs,
        scrubber,
      ),
    );
    o.beforeBreadcrumb = BreadcrumbRouter(scrubber).route;
    o.beforeSend = (SentryEvent event, Hint hint) async {
      SentryEvent? cleaned = scrubber.event(event);
      return cleaned == null ? null : await _count(cleaned, hint);
    };
    o.beforeSendTransaction = (SentryTransaction transaction, Hint hint) {
      SentryTransaction? cleaned = scrubber.transaction(transaction);
      return cleaned == null ? null : _countTransaction(cleaned);
    };
    o.beforeSendLog = LogTraceProcessor(scrubber).apply;
  }

  /// Counts what the app put on the root of the transaction of a request
  /// (data, tags, measurements, and the spans that the app started), when
  /// the event is final (after the processors and the scrubber). Gives null
  /// (the transaction is dropped, and counted) when it does not fit in
  /// `maxPendingTransactionBytes`. Only the transaction of the request itself
  /// is counted: its root span is the span of the request. A transaction
  /// that app code starts and finishes in the zone of the request (a
  /// background task) is none of our captures and is not counted.
  SentryTransaction? _countTransaction(SentryTransaction tx) {
    RequestScope? rs = RequestScope.current;
    if (rs == null) return tx;
    // only the transaction of the request itself: its root span is the span
    // of the request (a transaction that the app made is not ours)
    if (tx.contexts.trace?.spanId != rs.span?.context.spanId) return tx;
    int extra = SizeEstimate.rootExtra(tx);
    // spans that dox_sentry did not make: the app started them
    if (tx.spans.length != rs.spanCount) {
      extra += SizeEstimate.appSpansBytes(tx, rs.isOwnSpan);
    }
    CaptureTicket? ticket = transactionTickets[rs];
    if (ticket == null) {
      // The app finished the transaction of the request before `end()`
      // (`rs.span!.finish()`): there is no capture of ours that holds it.
      // It is checked here against the count and the bytes of the limit,
      // and dropped when it does not fit. It is not held: nothing tells when
      // its upload ends.
      SentryHost? host = _host;
      if (host == null || rs.ended) return tx;
      int bytes = TransactionRunner.sizeOf(host, rs) + extra;
      return host.pending.admit(CaptureKind.transaction, bytes: bytes)
          ? tx
          : null;
    }
    if (ticket.claimed) return tx;
    ticket.claimed = true;
    return ticket.grow(extra) ? tx : null;
  }

  /// Counts the real size of the event of a capture of dox_sentry against
  /// `maxPendingErrorBytes`, when the event is final (after the processors
  /// and the scrubber). Gives null (the event is dropped) when it does not
  /// fit. An event that app code sends with `Sentry.captureException` has no
  /// ticket and is not counted.
  Future<SentryEvent?> _count(SentryEvent event, Hint hint) async {
    Object? found = Zone.current[CaptureTicket.key];
    SentryHost? host = _host;
    if (found is! CaptureTicket || host == null) return event;
    // One ticket is for the event of its capture, found by its hint: an
    // event that an app processor sends with `Sentry.captureMessage` while
    // this one is built has the same zone and the same ticket, but a hint
    // of its own, and is not counted (like each static capture). A scrubber
    // or a processor that gives back a new event keeps the hint.
    //
    // Known limit: a processor that passes its OWN `hint` on to a nested
    // `Sentry.capture...` gives that nested event the same hint, and it can
    // take the ticket first. It is not told from an event that a processor
    // replaced (which has no `throwable` either), so it is not fixed: the
    // inner event is then counted for the outer one, and the outer event is
    // not counted.
    if (found.claimed || !identical(hint, found.hint)) return event;
    found.claimed = true;
    int bytes = await SizeEstimate.eventBytes(
      event,
      host.hub.scope.attachments,
      hint,
      host.envelopeBase(),
    );
    // the name of the transaction of the request is in the header of the
    // envelope (`trace`) too, once more than the event has it
    bytes += SizeEstimate.jsonText(RequestScope.current?.name ?? '');
    return host.pending.reserve(CaptureKind.error, found, bytes) ? event : null;
  }

  @override
  void boot() {
    for (Instrument instrument in _instruments) {
      instrument.boot();
    }
  }

  /// Sends what waits (at most `shutdownTimeout`) and closes Sentry. Dox
  /// runs it after the open requests are done; the uploads have their own
  /// HTTP client, so the shutdown of other providers can not stop them.
  @override
  Future<void> shutdown() => _stop();

  Future<void> _stop() async {
    SentryHost? host = _host;
    if (host == null) return;
    ErrorBridge? errors = _errors;
    if (errors != null) ExceptionHandler.removeListener(errors.onError);
    LogBridge? logs = _logs;
    if (logs != null) Logger.removeListener(logs.onLog);
    if (identical(_active, this)) _active = null;
    for (Instrument instrument in _instruments) {
      instrument.stop();
    }
    _instruments = const <Instrument>[];
    _host = null;
    _errors = null;
    _logs = null;
    _hook = null;
    // the whole shutdown, the wait for captures and the flush of the logs
    // in `Sentry.close()`, takes at most `shutdownTimeout`
    Duration limit = config.shutdownTimeout;
    Stopwatch watch = Stopwatch()..start();
    Future<void> closing = Future<void>.value();
    try {
      await host.pending.drain(limit);
    } finally {
      closing = Sentry.close();
    }
    Duration left = limit - watch.elapsed;
    // a close that is not done by then goes on without us
    await closing
        .catchError((Object _) {})
        .timeout(left.isNegative ? Duration.zero : left, onTimeout: () {});
  }
}

/// The host of the provider (its hub, options and counts). It is on an
/// extension that the package does not export: its type is not public.
extension SentryProviderHost on SentryProvider {
  /// the host of this isolate; null when dox_sentry is off
  SentryHost? get host => _host;
}
