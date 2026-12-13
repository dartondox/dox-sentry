import 'pending_captures.dart';
import 'request_scope.dart';
import 'sentry_host.dart';
import 'sentry_internals.dart';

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
  /// `maxPendingErrors` and `maxPendingBytes`; past them the error is
  /// dropped and counted.
  void capture(Object error, StackTrace stackTrace) {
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
  }

  /// About how many bytes the event of an error holds: a fixed part, the
  /// texts of the error and of its stack, and the breadcrumbs.
  static int estimate(Object error, StackTrace stackTrace, RequestScope? rs) {
    return 4096 +
        '$error'.length +
        '$stackTrace'.length +
        (rs == null ? 0 : rs.crumbCount * 256);
  }
}
