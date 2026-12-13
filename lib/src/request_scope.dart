import 'dart:async';
import 'dart:collection';

import 'package:dox_core/dox_core.dart';
import 'package:meta/meta.dart';
import 'package:sentry/sentry.dart';

import 'scope_changes.dart';
import 'sentry_internals.dart';
import 'sentry_scrubber.dart';
import 'size_estimate.dart';
import 'url_mask.dart';

/// One field of a context, see [RequestScope.setContext].
class ContextField {
  const ContextField(this.name, this.value);

  final String name;
  final String value;
}

/// a copy of [b] that the scrubber can change: the nested maps and lists
/// of the data are copied too
Breadcrumb copyCrumb(Breadcrumb b) => const SentryInternals().copyBreadcrumb(b);

/// A breadcrumb that waits: a plain record, made into a `Breadcrumb` only
/// when an event needs it. Not for app code.
class CrumbRecord {
  CrumbRecord(
    this.message,
    this.category,
    this.level,
    this.timestamp, {
    this.type,
    this.data,
  }) : ready = null;

  CrumbRecord.ready(Breadcrumb this.ready)
    : message = null,
      category = null,
      level = null,
      timestamp = null,
      type = null,
      data = null;

  final String? message;
  final String? category;
  final SentryLevel? level;
  final DateTime? timestamp;
  final Breadcrumb? ready;

  /// the Sentry type of the breadcrumb, eg. `http`
  final String? type;

  /// builds the structured data of the breadcrumb, when it is needed
  final Map<String, Object> Function()? data;

  Breadcrumb toBreadcrumb() =>
      ready ??
      Breadcrumb(
        message: message,
        category: category,
        level: level,
        timestamp: timestamp,
        type: type,
        data: data?.call(),
      );
}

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
///
/// The `Scope` and the trace ID are made when something needs them (an
/// event, a tag, an outgoing call, a transaction), not for each request.
/// The breadcrumbs wait as small records, and the scope does not keep the
/// `DoxRequest` after the request ended, so a send that is in flight does
/// not keep the request and its body in memory.
///
/// The constructor is not for app code.
class RequestScope {
  RequestScope(
    this._options, {
    DoxRequest? request,
    this._incomingTraceId,
    this.sampled,
    this._sampleRand,
    this._name,
    this.scrubber = const SentryScrubber(),
  }) : _request = request,
       _method = request?.method;

  final SentryOptions _options;
  ScopeChanges? _changes;

  /// the value of the counter of context changes when the scope was made
  int _builtAt = -1;

  /// cleans the breadcrumbs that the code adds to this request
  final SentryScrubber scrubber;
  final SentryId? _incomingTraceId;
  final double? _sampleRand;
  final String? _name;
  static const SentryInternals _internals = SentryInternals();

  Scope? _scope;
  SentryId _traceId = const SentryId.empty();

  /// the request; null for a job or a task, and after the request ended
  DoxRequest? _request;
  final String? _method;
  SentryRequest? _requestInfo;

  ListQueue<CrumbRecord>? _crumbs;

  /// the Sentry scope of this request
  Scope get scope => _scope ??= _build();

  Scope _build() {
    Scope scope = Scope(_options);
    _builtAt = _changes?.contexts ?? -1;
    String? name = _name;
    if (name != null) scope.transaction = name;
    _traceId = _internals.prepare(
      scope,
      traceId: _incomingTraceId,
      sampleRand: _sampleRand,
      sampled: sampled,
    );
    return scope;
  }

  /// the name of the transaction, for its size. Not for app code.
  @internal
  String? get name => _name;

  /// whether the scope was made already
  bool get hasScope => _scope != null;

  /// the trace of this request: the caller's, or a new one
  SentryId get traceId {
    scope;
    return _traceId;
  }

  /// The transaction of this request. Null when the request is not
  /// sampled (or the sample rate is 0): no transaction, no child spans.
  ISentrySpan? get span => _scope?.span;

  set span(ISentrySpan? value) => scope.span = value;

  /// the `baggage` of the caller, passed on to the calls of this request
  SentryBaggage? baggage;

  /// the sample decision of the trace; null when it is not known
  final bool? sampled;

  /// true when an error was captured in this request
  bool failed = false;

  /// true when the transaction was finished
  bool ended = false;

  /// about how many bytes the spans of this request hold (their texts and
  /// a fixed part for each); for the limit of the captures that wait. Not
  /// for app code.
  @internal
  int spanBytes = 0;

  /// how many spans [spanBytes] counts. Not for app code.
  @internal
  int spanCount = 0;

  /// the spans that dox_sentry made (by identity), to tell them from the
  /// spans that the app started. It is made with the first one.
  Set<Object>? _ownSpans;

  static final Object _key = Object();

  /// the scope of the request that runs now, or null
  static RequestScope? get current => Zone.current[_key] as RequestScope?;

  /// Runs [body] in a zone with this scope.
  R run<R>(R Function() body) =>
      runZoned(body, zoneValues: <Object, Object>{_key: this});

  /// A tag on the events of this request.
  void setTag(String key, String value) => unawaited(scope.setTag(key, value));

  /// The user of this request. Sentry shows it on each event. It wins over
  /// a user that was set on the shared scope of the isolate.
  void setUser(SentryUser? user) => unawaited(scope.setUser(user));

  /// A breadcrumb on the events of this request.
  void addBreadcrumb(Breadcrumb breadcrumb) => keepCrumb(breadcrumb);

  /// A context (a block of fields) on the events of this request.
  void setContext(String key, List<ContextField> fields) {
    // counted at once: the scope tells its observers later
    _changes?.contexts++;
    scope.setContexts(key, <String, String>{
      for (ContextField f in fields) f.name: f.value,
    });
  }

  /// A breadcrumb as a plain record. [data] runs only when an event takes
  /// the breadcrumb. Not for app code.
  void addCrumb(
    String message,
    String category,
    SentryLevel level, {
    String? type,
    Map<String, Object> Function()? data,
  }) => _add(
    CrumbRecord(
      message,
      category,
      level,
      DateTime.now(),
      type: type,
      data: data,
    ),
  );

  void _add(CrumbRecord record) {
    int max = _options.maxBreadcrumbs;
    if (max <= 0) return;
    ListQueue<CrumbRecord> crumbs = _crumbs ??= ListQueue<CrumbRecord>();
    if (crumbs.length >= max) crumbs.removeFirst();
    crumbs.add(record);
  }

  /// the breadcrumbs of this request, oldest first
  List<Breadcrumb> breadcrumbsFor(SentryScrubber scrubber) {
    List<Breadcrumb> out = <Breadcrumb>[];
    for (CrumbRecord r in _crumbs ?? const <CrumbRecord>[]) {
      // a breadcrumb that the app added was cleaned when it came
      Breadcrumb? ready = r.ready;
      Breadcrumb? b =
          ready ?? ScrubGuard.breadcrumb(scrubber, r.toBreadcrumb());
      if (b != null) out.add(b);
    }
    return out;
  }

  /// A breadcrumb that the app gave to the scope of Sentry, inside this
  /// request (`Sentry.addBreadcrumb`, `scope.addBreadcrumb`): it belongs to
  /// the request. Not for app code.
  void keepCrumb(Breadcrumb breadcrumb) {
    // a copy: the object of the app is not changed by the scrubber, and
    // when the app adds the same object again, it is a new breadcrumb
    Breadcrumb? kept;
    try {
      kept = ScrubGuard.breadcrumb(scrubber, copyCrumb(breadcrumb));
    } catch (_) {
      // a public add never throws
      return;
    }
    if (kept != null) _add(CrumbRecord.ready(kept));
  }

  /// The request data of an event: the method and the URL, with the secret
  /// values of the query hidden. No header, no cookie, no body. After the
  /// request ended, only what was built before is left.
  SentryRequest? requestInfo(UrlMask mask) {
    SentryRequest? info = _requestInfo;
    if (info != null) return info;
    DoxRequest? req = _request;
    if (req != null) return _requestInfo = _requestOf(req, mask);
    String? method = _method;
    return method == null ? null : SentryRequest(method: method);
  }

  /// Lets go of the `DoxRequest`. With [keepInfo] the request data is built
  /// first, for the event that is on its way (the transaction).
  void releaseRequest(UrlMask mask, {required bool keepInfo}) {
    DoxRequest? req = _request;
    if (req == null) return;
    if (keepInfo) _requestInfo ??= _requestOf(req, mask);
    _request = null;
  }

  static SentryRequest _requestOf(DoxRequest req, UrlMask mask) {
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
      queryString: query.isEmpty ? null : mask.query(query),
    );
  }
}

/// Adds the scope of the request to every event and transaction that is
/// captured inside the request zone. Not for app code.
///
/// The Sentry hub applies the shared scope of the isolate first. This
/// processor then puts the data of the request over it: its breadcrumbs
/// come after the shared ones, its user and tags win, and its trace is the
/// trace of the event.
class RequestScopeProcessor implements EventProcessor {
  RequestScopeProcessor(this._urlMask, this._maxBreadcrumbs, this._scrubber);

  final UrlMask _urlMask;
  final int _maxBreadcrumbs;
  final SentryScrubber _scrubber;

  @override
  FutureOr<SentryEvent?> apply(SentryEvent event, Hint hint) {
    RequestScope? rs = RequestScope.current;
    if (rs == null) return event;
    bool transaction = event is SentryTransaction;
    // the hub scope put its shared (isolate-wide) trace here; a
    // transaction carries its own trace context, keep it
    if (!transaction) event.contexts.trace = null;
    event.request ??= rs.requestInfo(_urlMask);
    Scope scope = rs.scope;
    // `Scope.applyToEvent` keeps what the event has: take the shared data
    // away where the request has its own
    List<Breadcrumb>? shared = event.breadcrumbs;
    event.breadcrumbs = null;
    if (scope.user != null) event.user = null;
    Map<String, String>? tags = event.tags;
    if (tags != null && scope.tags.isNotEmpty) {
      event.tags = <String, String>{
        for (MapEntry<String, String> t in tags.entries)
          if (!scope.tags.containsKey(t.key)) t.key: t.value,
      };
    }
    // the same for a context of the request and one of the shared scope
    for (String key in scope.contexts.keys) {
      // the trace context is the business of the event itself
      if (key != SentryRuntime.listType && key != SentryTraceContext.type) {
        event.contexts.remove(key);
      }
    }
    return scope.applyToEvent(event, hint).then((SentryEvent? e) {
      if (e == null) return null;
      // a transaction is not a place for breadcrumbs
      e.breadcrumbs = transaction
          ? null
          : _merge(shared, rs.breadcrumbsFor(_scrubber));
      return e;
    });
  }

  /// the shared breadcrumbs, then the ones of the request; at most
  /// `maxBreadcrumbs`, the newest kept
  List<Breadcrumb>? _merge(List<Breadcrumb>? shared, List<Breadcrumb> own) {
    List<Breadcrumb> all = <Breadcrumb>[...?shared, ...own];
    if (all.isEmpty) return null;
    int extra = all.length - _maxBreadcrumbs;
    return extra > 0 ? all.sublist(extra) : all;
  }
}

/// Takes the breadcrumbs that code adds in a request to the scope of the
/// request (`beforeBreadcrumb` of the SDK). The static
/// `Sentry.addBreadcrumb` and `scope.addBreadcrumb` would put them on the
/// scope that all requests of the isolate share, and the next request that
/// has an error would show them. Outside a request the breadcrumb goes on
/// the shared scope, after the scrubber. Not for app code.
class BreadcrumbRouter {
  const BreadcrumbRouter(this._scrubber);

  final SentryScrubber _scrubber;

  /// the breadcrumbs that went on the shared scope. The hub makes a copy of
  /// that scope for each capture, and adds these to the copy: they must go
  /// on there, not into the request that makes the capture.
  ///
  /// The mark is on a copy that the shared scope keeps, never on the object
  /// of the app: the app can add the same object again, inside a request.
  static final Expando<bool> _shared = Expando<bool>('dox_sentry shared crumb');

  Breadcrumb? route(Breadcrumb? breadcrumb, Hint hint) {
    if (breadcrumb == null) return null;
    if (_shared[breadcrumb] == true) return breadcrumb;
    RequestScope? rs = RequestScope.current;
    if (rs != null) {
      // the request cleans it, and keeps a copy
      rs.keepCrumb(breadcrumb);
      return null;
    }
    Breadcrumb? kept = ScrubGuard.breadcrumb(_scrubber, copyCrumb(breadcrumb));
    if (kept == null) return null;
    _shared[kept] = true;
    return kept;
  }
}

/// Gives each Sentry log the trace of the request that wrote it. Without
/// it a log gets the trace of the isolate, which every request shares.
/// Not for app code.
class LogTraceProcessor {
  const LogTraceProcessor(this._scrubber);

  final SentryScrubber _scrubber;

  SentryLog? apply(SentryLog log, Hint hint) {
    RequestScope? rs = RequestScope.current;
    if (rs != null) {
      log.traceId = rs.traceId;
      log.spanId = rs.span?.context.spanId;
    }
    return _scrubber.log(log);
  }
}

/// The size of the scope fields of a request. These are on an extension
/// that the package does not export: they use types that are not public.
extension RequestScopeSizes on RequestScope {
  /// gives the scope the counter of the changes of contexts (the host made
  /// it); the constructor does not take it, as its type is not public
  void attachChanges(ScopeChanges changes) => _changes = changes;

  /// remembers a span that dox_sentry made
  void ownSpan(Object span) => (_ownSpans ??= Set<Object>.identity()).add(span);

  /// true when dox_sentry made [span] (the app did not start it)
  bool isOwnSpan(Object span) => _ownSpans?.contains(span) ?? false;

  /// How many bytes the scope fields of this request take in a
  /// transaction (user, contexts, extra, fingerprint) and its request data:
  /// the UTF-8 length of their JSON. The tags are counted with the event
  /// (`SizeEstimate.rootExtra`). It runs once, when a sampled transaction
  /// ends.
  int fieldBytes(UrlMask mask, ContextSizes sizes) {
    int sum = 0;
    Scope? scope = _scope;
    if (scope != null) {
      sum +=
          SizeEstimate.scopeFieldBytes(scope) +
          sizes.request(scope, _builtAt, SizeEstimate.contextBytes);
    }
    SentryRequest? info = requestInfo(mask);
    if (info != null) {
      sum +=
          SizeEstimate.jsonBytes(info.toJson()) ??
          SizeEstimate.unknownAttachment;
    }
    return sum;
  }
}
