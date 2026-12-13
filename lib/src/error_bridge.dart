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
  /// `maxPendingCaptures`; past it the error is dropped and counted.
  void capture(Object error, StackTrace stackTrace) {
    RequestScope? rs = RequestScope.current;
    if (rs != null) {
      rs.failed = true;
      // the request data now: the request may end before the event is built
      rs.requestInfo(_host.urlMask);
    }
    // each capture holds its event until the upload ends: a limit
    if (!_host.pending.admit()) return;
    _host.pending.add(
      _internals.captureException(error, stackTrace, rs?.scope),
    );
  }
}
