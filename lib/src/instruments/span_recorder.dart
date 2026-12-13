import 'dart:async';

import 'package:sentry/sentry.dart';

import '../request_scope.dart';
import '../size_estimate.dart';

/// The data of a span. It runs only when the request is sampled, so a
/// request that is not sampled builds no map.
typedef SpanData = Map<String, Object> Function();

/// Records one finished call (a query, a cache call, ...) in the request
/// that runs now: a child span of its transaction when it is sampled, and
/// a breadcrumb always, so an error of the request shows what led to it.
/// The breadcrumb is a small record until an event needs it. Outside a
/// request it does nothing.
class SpanRecorder {
  const SpanRecorder();

  /// [elapsed] is the time the call took, so the span starts that long
  /// before now. [data] has no secret: the caller made it clean. The
  /// breadcrumb has the text and the category of the span, unless the
  /// `crumb...` arguments say else; its [crumbData] runs only when an event
  /// takes the breadcrumb.
  void record({
    required String operation,
    required String description,
    Duration elapsed = Duration.zero,
    bool failed = false,
    SpanData? data,
    String? crumbMessage,
    String? crumbCategory,
    String? crumbType,
    SpanData? crumbData,
  }) {
    RequestScope? rs = RequestScope.current;
    if (rs == null) return;
    ISentrySpan? parent = rs.span;
    if (parent != null) {
      DateTime now = DateTime.now();
      // a child that starts before its parent is dropped by the SDK: a
      // call that began before the request (a long one) starts with it
      DateTime start = now.subtract(elapsed);
      if (start.isBefore(parent.startTimestamp)) start = parent.startTimestamp;
      ISentrySpan child = parent.startChild(
        operation,
        description: description,
        startTimestamp: start,
      );
      Map<String, Object>? built = data?.call();
      rs.spanCount++;
      rs.ownSpan(child);
      rs.spanBytes +=
          SizeEstimate.spanFixed +
          SizeEstimate.jsonText(description) +
          SizeEstimate.spanData(built);
      built?.forEach(child.setData);
      unawaited(
        child.finish(
          status: failed ? SpanStatus.internalError() : SpanStatus.ok(),
          endTimestamp: now,
        ),
      );
    }
    rs.addCrumb(
      crumbMessage ?? description,
      crumbCategory ?? operation,
      failed ? SentryLevel.error : SentryLevel.info,
      type: crumbType,
      data: crumbData,
    );
  }
}
