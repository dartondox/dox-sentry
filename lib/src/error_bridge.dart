import 'request_scope.dart';
import 'sentry_host.dart';

/// Sends an error to Sentry as an issue. It is the listener of
/// `ExceptionHandler.listen`, and jobs and tasks use it too. The event gets
/// the data of the request that runs now (zone), from
/// `RequestScopeProcessor`. The exception message is sent: that is what
/// Sentry shows. No request body is ever sent.
class ErrorBridge {
  ErrorBridge(this._host);

  final SentryHost _host;

  void onError(Object error, StackTrace stackTrace) {
    capture(error, stackTrace);
  }

  /// Captures [error] and marks the request that runs now as failed (its
  /// transaction gets `internal_error`).
  void capture(Object error, StackTrace stackTrace) {
    RequestScope? rs = RequestScope.current;
    if (rs != null) rs.failed = true;
    // the hub, not `Sentry.captureException`: the static one drops the
    // captures past `maxQueueSize` that are in flight, with no sign
    _host.pending.add(
      _host.hub.captureException(error, stackTrace: stackTrace),
    );
  }
}
