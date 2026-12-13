import 'package:sentry/sentry.dart' show Scope;

import 'pending_captures.dart';
import 'request_scope.dart';
import 'sentry_host.dart';
import 'sentry_internals.dart';
import 'size_estimate.dart';

/// Sends an error to Sentry as an issue. It is the listener of
/// `ExceptionHandler.listen`, and jobs and tasks use it too. The event gets
/// the data of the request that runs now (zone), from
/// `RequestScopeProcessor`. The exception message is sent: that is what
/// Sentry shows. No request body is ever sent.
class ErrorBridge {
  ErrorBridge(this._host);

  final SentryHost _host;
  static const SentryInternals _internals = SentryInternals();

  void onError(Object error, StackTrace stackTrace) {
    capture(error, stackTrace);
  }

  /// Captures [error] and marks the request that runs now as failed (its
  /// transaction gets `internal_error`). The capture does not use the queue
  /// of the SDK, which drops a capture past `maxQueueSize` with no sign.
  /// The number of captures that wait for an upload is limited by
  /// `maxPendingErrors` and `maxPendingErrorBytes`; past them the error is
  /// dropped and counted.
  void capture(Object error, StackTrace stackTrace) {
    // this never throws: it runs in the catch block of a job, in a hook of
    // Dox, and an error of ours would hide the real one
    try {
      // the SDK writes `toString()` of the error: one that throws would
      // lose the event, so a stand-in with the type takes its place
      error = _printable(error);
      RequestScope? rs = RequestScope.current;
      if (rs != null) {
        rs.failed = true;
        // the request data now: the request may end before the event is built
        rs.requestInfo(_host.urlMask);
      }
      // each capture holds its event until the upload ends: a limit
      int bytes = estimate(error, stackTrace, rs);
      if (!_host.pending.admit(CaptureKind.error, bytes: bytes)) return;
      _host.pending.add(
        CaptureKind.error,
        _internals.captureException(error, stackTrace, rs?.scope),
        bytes: bytes,
      );
    } catch (_) {
      // the error is lost, not the app
    }
  }

  static Object _printable(Object error) {
    try {
      '$error';
      return error;
    } catch (_) {
      return UnprintableError('${error.runtimeType}');
    }
  }

  /// About how many bytes the event of an error holds: a fixed part, the
  /// texts of the error and of its stack, the breadcrumbs that it takes
  /// (the shared ones of the isolate and the ones of the request), the
  /// tags, the contexts and the URL; doubled for the JSON escapes and the
  /// copy of the encoding. A `toString()` that throws counts a short text.
  int estimate(Object error, StackTrace stackTrace, RequestScope? rs) {
    Scope shared = _host.hub.scope;
    int sum =
        4096 +
        SizeEstimate.safeText(error).length +
        SizeEstimate.safeText(stackTrace).length +
        SizeEstimate.crumbs(shared.breadcrumbs) +
        SizeEstimate.map(shared.tags) +
        SizeEstimate.map(shared.contexts);
    if (rs != null) sum += rs.estimateBytes(_host.urlMask);
    return sum * SizeEstimate.factor;
  }
}

/// What Sentry gets for an error whose `toString()` throws.
class UnprintableError implements Exception {
  UnprintableError(this.type);

  /// the type of the error
  final String type;

  @override
  String toString() => '<toString of $type failed>';
}
