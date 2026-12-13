import 'dart:async';

import 'package:dox_core/dox_core.dart';
import 'package:sentry/sentry.dart';

import 'url_mask.dart';

/// The Sentry data of ONE request, job run or task run.
///
/// The Sentry package keeps one scope for each isolate, and many requests
/// run at once in an isolate. So dox_sentry gives each request a `Scope` of
/// its own and keeps it in a zone. An event that is captured inside the
/// zone gets the tags, user, breadcrumbs and trace of this request only.
/// App code can reach it with [RequestScope.current]:
/// ```
/// RequestScope.current?.setTag('plan', 'pro');
/// ```
/// It is null outside a request (and when dox_sentry is off).
class RequestScope {
  RequestScope(SentryOptions options, {this.request}) : scope = Scope(options);

  /// the Sentry scope of this request
  final Scope scope;

  /// the trace of this request: the caller's, or a new one
  SentryId traceId = const SentryId.empty();

  /// the request; null for a job or a task
  final DoxRequest? request;

  /// The transaction of this request. Null when the request is not
  /// sampled (or the sample rate is 0): no transaction, no child spans.
  ISentrySpan? get span => scope.span;

  set span(ISentrySpan? value) => scope.span = value;

  /// the `baggage` of the caller, passed on to the calls of this request
  SentryBaggage? baggage;

  /// the sample decision of the trace; null when it is not known
  bool? sampled;

  /// true when an error was captured in this request
  bool failed = false;

  /// true when the transaction was finished
  bool ended = false;

  static final Object _key = Object();

  /// the scope of the request that runs now, or null
  static RequestScope? get current => Zone.current[_key] as RequestScope?;

  /// Runs [body] in a zone with this scope.
  R run<R>(R Function() body) =>
      runZoned(body, zoneValues: <Object, Object>{_key: this});

  /// A tag on the events of this request.
  void setTag(String key, String value) => unawaited(scope.setTag(key, value));

  /// The user of this request. Sentry shows it on each event.
  void setUser(SentryUser? user) => unawaited(scope.setUser(user));

  /// A breadcrumb on the events of this request.
  void addBreadcrumb(Breadcrumb breadcrumb) =>
      unawaited(scope.addBreadcrumb(breadcrumb));

  /// A context (a block of fields) on the events of this request.
  void setContext(String key, Map<String, String> value) =>
      scope.setContexts(key, value);
}

/// Adds the scope of the request to every event and transaction that is
/// captured inside the request zone. Not for app code.
class RequestScopeProcessor implements EventProcessor {
  RequestScopeProcessor(this._urlMask);

  final UrlMask _urlMask;

  @override
  FutureOr<SentryEvent?> apply(SentryEvent event, Hint hint) {
    RequestScope? rs = RequestScope.current;
    if (rs == null) return event;
    // the hub scope put its shared (isolate-wide) trace here; a
    // transaction carries its own trace context, keep it
    if (event is! SentryTransaction) event.contexts.trace = null;
    DoxRequest? req = rs.request;
    if (req != null && event.request == null) event.request = _requestOf(req);
    return rs.scope.applyToEvent(event, hint).then((SentryEvent? e) {
      // a transaction is not a place for breadcrumbs
      if (e is SentryTransaction) e.breadcrumbs = null;
      return e;
    });
  }

  /// The method and the URL, with the secret values of the query hidden.
  /// No header, no cookie, no body.
  SentryRequest _requestOf(DoxRequest req) {
    String url = req.uri.path;
    try {
      Uri full = req.httpRequest.requestedUri;
      url = Uri(
        scheme: full.scheme,
        host: full.host,
        port: full.hasPort ? full.port : null,
        path: full.path,
      ).toString();
    } catch (_) {
      // a server that has no Host header gives only the path
    }
    String query = req.uri.query;
    return SentryRequest(
      method: req.method,
      url: url,
      queryString: query.isEmpty ? null : _urlMask.query(query),
    );
  }
}

/// Gives each Sentry log the trace of the request that wrote it. Without
/// it a log gets the trace of the isolate, which every request shares.
/// Not for app code.
class LogTraceProcessor {
  const LogTraceProcessor();

  SentryLog? apply(SentryLog log, Hint hint) {
    RequestScope? rs = RequestScope.current;
    if (rs != null) {
      log.traceId = rs.traceId;
      log.spanId = rs.span?.context.spanId;
    }
    return log;
  }
}
