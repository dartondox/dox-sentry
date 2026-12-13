// The ONE file of dox_sentry that uses `@internal` members of the sentry
// package. Nothing else in lib/ may import them. The weekly CI job and the
// concurrency test (test/concurrency_test.dart) show early when a new
// sentry version breaks one of them.
//
// Remaining `@internal` members:
// - `Scope.propagationContext`, the getter and the setter
// - `PropagationContext.traceId` (the setter and the getter)
// - `PropagationContext.sampleRand` (the setter)
// - `PropagationContext.applySamplingDecision()`
// - `Breadcrumb.unknown`, the getter and the constructor parameter, to
//   keep the fields that the SDK does not know when a breadcrumb is copied
// - `Sentry.currentHub`, to capture an error on the real hub. `HubAdapter`
//   sends through the static `Sentry.captureException`, which drops every
//   capture past `maxQueueSize` that is in flight, with no sign.
//
// (The spike also used `Hub.scope`, `Scope.clone` and
// `PropagationContext.baggage`. They are gone: `HubAdapter().scope` is
// public, and dox_sentry keeps its own baggage.)
//
// Why they are needed: the hub keeps ONE PropagationContext per isolate.
// `startTransactionWithContext` copies the trace ID and the `sampleRand`
// from it into each transaction, so every request of an isolate would get
// the same trace and the same sample decision, and an incoming trace ID
// would be lost. There is no public way to give a transaction its own trace.
// The type of a PropagationContext is not exported, so `var` is the only way.
// ignore_for_file: invalid_use_of_internal_member, always_specify_types

import 'package:sentry/sentry.dart';

/// Gives a request its own trace, and starts its transaction in it.
class SentryInternals {
  const SentryInternals();

  /// Puts the trace of a request in its fresh [scope]: the ID of the
  /// caller's trace when there is one, the sample random number and the
  /// sample decision. Gives the trace ID of the scope back. A new [Scope]
  /// has a new trace ID already, so a new trace costs no second ID.
  SentryId prepare(
    Scope scope, {
    SentryId? traceId,
    double? sampleRand,
    bool? sampled,
  }) {
    // the scope of a request, not the hub scope: its own trace
    var pc = scope.propagationContext;
    if (traceId != null) pc.traceId = traceId;
    if (sampleRand != null) pc.sampleRand = sampleRand;
    if (sampled != null) pc.applySamplingDecision(sampled);
    return pc.traceId;
  }

  /// Starts the transaction [context] in the trace of [requestScope].
  /// The hub takes the trace ID and the `sampleRand` of the PropagationContext
  /// of its own scope, one per isolate. So the context of the request is
  /// swapped in for this one synchronous call, and put back at once: no
  /// other request can see it.
  ISentrySpan startTransaction(
    HubAdapter hub,
    Scope requestScope,
    SentryTransactionContext context,
  ) {
    Scope hubScope = hub.scope;
    var saved = hubScope.propagationContext;
    hubScope.propagationContext = requestScope.propagationContext;
    try {
      return hub.startTransactionWithContext(context, bindToScope: false);
    } finally {
      hubScope.propagationContext = saved;
    }
  }

  /// Captures [error] on the real hub, not through `HubAdapter`: that one
  /// goes through the static task queue of the SDK, which drops a capture
  /// past `maxQueueSize` that is in flight. The capture runs with the trace
  /// and the transaction of [request]: the event and the envelope header
  /// both say the trace of the request, not the one of the isolate.
  Future<SentryId> captureException(
    Object error,
    StackTrace stackTrace,
    Scope? request,
    Hint hint,
  ) {
    return Sentry.currentHub.captureException(
      error,
      stackTrace: stackTrace,
      // the SDK gives this same object to each processor and to
      // `beforeSend`, also when one of them gives back a new event
      hint: hint,
      withScope: request == null
          ? null
          : (Scope scope) {
              // `scope` is a copy of the shared scope, only for this call
              scope.span = request.span;
              scope.propagationContext = request.propagationContext;
            },
    );
  }

  /// A copy of [b] that a scrubber can change without a change of the
  /// object of the app: the nested maps and lists of `data` and the fields
  /// that the SDK does not know are copied too. A cycle, or data that is
  /// deeper than 32 levels, becomes the text `<cycle>` or `<too deep>`. It
  /// never throws.
  Breadcrumb copyBreadcrumb(Breadcrumb b) {
    try {
      return Breadcrumb(
        message: b.message,
        timestamp: b.timestamp,
        category: b.category,
        data: b.data == null
            ? null
            : _deep(b.data, _Path()) as Map<String, dynamic>,
        level: b.level,
        type: b.type,
        unknown: b.unknown == null
            ? null
            : _deep(b.unknown, _Path()) as Map<String, dynamic>,
      );
    } catch (_) {
      // the data can not be copied: the breadcrumb goes without it
      return Breadcrumb(
        message: b.message,
        timestamp: b.timestamp,
        category: b.category,
        level: b.level,
        type: b.type,
      );
    }
  }

  static const int _maxDepth = 32;

  static Object? _deep(Object? v, _Path path) {
    if (v is! Map && v is! List) return v;
    if (!path.seen.add(v!)) return '<cycle>';
    try {
      if (path.depth >= _maxDepth) return '<too deep>';
      path.depth++;
      try {
        if (v is Map) {
          return <String, dynamic>{
            for (MapEntry<dynamic, dynamic> e in v.entries)
              '${e.key}': _deep(e.value, path),
          };
        }
        return <Object?>[for (Object? e in v as List) _deep(e, path)];
      } finally {
        path.depth--;
      }
    } finally {
      path.seen.remove(v);
    }
  }
}

/// the maps and lists that are being copied now (to find a cycle), and how
/// deep the copy is
class _Path {
  final Set<Object> seen = Set<Object>.identity();
  int depth = 0;
}
