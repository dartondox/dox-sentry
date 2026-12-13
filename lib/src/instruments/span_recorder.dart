import 'dart:async';

import 'package:sentry/sentry.dart';

import '../request_scope.dart';

/// Records one finished call (a query, a cache call, ...) in the request
/// that runs now: a child span of its transaction when it is sampled, and
/// a breadcrumb always, so an error of the request shows what led to it.
/// Outside a request it does nothing.
class SpanRecorder {
  const SpanRecorder();

  /// [elapsed] is the time the call took, so the span starts that long
  /// before now. [data] has no secret: the caller made it clean.
  void record({
    required String operation,
    required String description,
    Duration elapsed = Duration.zero,
    bool failed = false,
    Map<String, Object> data = const <String, Object>{},
  }) {
    RequestScope? rs = RequestScope.current;
    if (rs == null) return;
    DateTime now = DateTime.now();
    ISentrySpan? parent = rs.span;
    if (parent != null) {
      // a child that starts before its parent is dropped by the SDK: a
      // call that began before the request (a long one) starts with it
      DateTime start = now.subtract(elapsed);
      if (start.isBefore(parent.startTimestamp)) start = parent.startTimestamp;
      ISentrySpan child = parent.startChild(
        operation,
        description: description,
        startTimestamp: start,
      );
      data.forEach(child.setData);
      unawaited(
        child.finish(
          status: failed ? SpanStatus.internalError() : SpanStatus.ok(),
          endTimestamp: now,
        ),
      );
    }
    rs.addBreadcrumb(
      Breadcrumb(
        message: description,
        category: operation,
        data: data.isEmpty ? null : data,
        level: failed ? SentryLevel.error : SentryLevel.info,
        timestamp: now,
      ),
    );
  }
}
