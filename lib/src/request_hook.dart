import 'dart:async';
import 'dart:io';

import 'package:dox_core/dox_core.dart';
import 'package:dox_core/router/route_data.dart';
import 'package:dox_core/server/dox_server.dart';
import 'package:dox_core/utils/utils.dart' show requestPath;
import 'package:sentry/sentry.dart';

import 'incoming_trace.dart';
import 'path_filter.dart';
import 'request_scope.dart';
import 'transaction_runner.dart';

/// The request wrapper of dox_sentry (`DoxRequest.around`). `SentryProvider`
/// puts it in when dox_sentry is on and `instruments.requests` is true.
/// Not for app code.
///
/// It continues the trace of a `sentry-trace` (else `traceparent`) header,
/// or starts a new one, and runs the handling of the request in a zone with
/// its own Sentry scope ([RequestScope]). A sampled request is a
/// transaction `{method} {route pattern}` (`http.server`) with the status
/// that was sent. A request to an ignored path gets no zone at all.
///
/// It never sends a body, a cookie, a session or a header value.
class SentryRequestHook {
  SentryRequestHook(this._runner, List<String> ignorePaths)
    : _filter = PathFilter(ignorePaths);

  final TransactionRunner _runner;
  final PathFilter _filter;

  /// the transaction name of each route, for the method it was made for
  static final Expando<(String, String, String)> _names =
      Expando<(String, String, String)>('dox_sentry name');

  FutureOr<void> around(DoxRequest req, RequestHandling handle) {
    if (!_filter.isEmpty && _filter.ignores(requestPath(req.httpRequest))) {
      return handle(req);
    }
    RequestScope rs = _runner.begin(
      name: nameOf(req.route, req.method),
      operation: 'http.server',
      source: SentryTransactionNameSource.route,
      incoming: IncomingTrace.read(req.header),
      request: req,
    );
    return rs.run(() => _handle(rs, req, handle));
  }

  /// The handling runs in the zone of [rs], so the transaction is sent
  /// there too. A sync request stays sync.
  FutureOr<void> _handle(
    RequestScope rs,
    DoxRequest req,
    RequestHandling handle,
  ) {
    FutureOr<void> result;
    try {
      result = handle(req);
    } catch (_) {
      _runner.end(rs, httpStatus: _status(req, failed: true));
      rethrow;
    }
    if (result is Future<void>) {
      return result.then(
        (void _) => _runner.end(rs, httpStatus: _status(req)),
        onError: (Object error, StackTrace stackTrace) {
          _runner.end(rs, httpStatus: _status(req, failed: true));
          Error.throwWithStackTrace(error, stackTrace);
        },
      );
    }
    _runner.end(rs, httpStatus: _status(req));
    return null;
  }

  /// The status that was sent. When the handling threw (only a wrapper that
  /// runs inside this one can do that), and no answer started, it is 500.
  static int _status(DoxRequest req, {bool failed = false}) {
    HttpResponse res = req.httpRequest.response;
    if (failed && !DoxServer.adapter.answerStarted(res)) return 500;
    return res.statusCode;
  }

  /// `{method} /{route pattern}`, made once per route and method. A route
  /// with no pattern is the method only.
  static String nameOf(RouteData route, String method) {
    (String, String, String)? kept = _names[route];
    // the path of a route can change: the name is used only for the
    // same path object
    if (kept != null && kept.$1 == method && identical(kept.$2, route.path)) {
      return kept.$3;
    }
    String path = route.path;
    String name = path.isEmpty
        ? method
        : '$method ${path.startsWith('/') ? path : '/$path'}';
    _names[route] = (method, path, name);
    return name;
  }
}
