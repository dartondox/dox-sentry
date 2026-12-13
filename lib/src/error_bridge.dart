import 'dart:async';

import 'package:sentry/sentry.dart' show Hint;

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
  /// `maxPendingErrors`. The size of each event is measured when it is
  /// built, and `maxPendingErrorBytes` limits the total (see
  /// `SentryProvider`); past a limit the error is dropped and counted.
  ///
  /// This never throws: it runs in the catch block of a job and in a hook
  /// of Dox, and an error of ours would hide the real one.
  void capture(Object error, StackTrace stackTrace) {
    try {
      // the SDK writes `toString()` of the error and of the stack, and may
      // use the error as a key: one that throws would lose the event, so a
      // stand-in takes its place
      error = _printable(error);
      stackTrace = _printableStack(stackTrace);
      RequestScope? rs = RequestScope.current;
      if (rs != null) {
        rs.failed = true;
        // the request data now: the request may end before the event is built
        rs.requestInfo(_host.urlMask);
      }
      // each capture holds its event until the upload ends: a limit
      if (!_host.pending.admit(CaptureKind.error)) return;
      Hint hint = Hint();
      CaptureTicket ticket = CaptureTicket()..hint = hint;
      // `beforeSend` of the provider finds the ticket in the zone and
      // counts the real size of the event
      Future<Object?> sent = runZoned(
        () => _internals.captureException(error, stackTrace, rs?.scope, hint),
        zoneValues: <Object, Object>{CaptureTicket.key: ticket},
      );
      _host.pending.add(CaptureKind.error, sent, ticket: ticket);
    } catch (_) {
      // the error is lost, not the app
    }
  }

  static Object _printable(Object error) {
    try {
      '$error';
      // the SDK may keep the error in a map or compare it
      error.hashCode;
      if (error != error) return error;
      return error;
    } catch (_) {
      return UnprintableError('${error.runtimeType}');
    }
  }

  static StackTrace _printableStack(StackTrace stack) {
    try {
      '$stack';
      return stack;
    } catch (_) {
      return StackTrace.fromString('<toString of the stack trace failed>');
    }
  }
}

/// What Sentry gets for an error whose `toString()`, `hashCode` or `==`
/// throws.
class UnprintableError implements Exception {
  UnprintableError(this.type);

  /// the type of the error
  final String type;

  @override
  String toString() => '<toString, hashCode or == of $type failed>';
}
