import 'dart:async';

import 'package:sentry/sentry.dart';

/// Counts the changes of the contexts of any scope (the shared scope of the
/// isolate and the scope of each request). The size of the contexts of a
/// scope is measured again only when this number changed, because the
/// Sentry package copies all contexts at each read. The other fields of a
/// scope are cheap to read and are measured each time. Not for app code.
class ScopeChanges implements ScopeObserver {
  /// how many times a context was set or removed, on any scope
  int contexts = 0;

  @override
  FutureOr<void> setContexts(String key, dynamic value) => contexts++;

  @override
  FutureOr<void> removeContexts(String key) => contexts++;

  @override
  FutureOr<void> setUser(SentryUser? user) {}

  @override
  FutureOr<void> addBreadcrumb(Breadcrumb breadcrumb) {}

  @override
  FutureOr<void> clearBreadcrumbs() {}

  @override
  Future<void> setExtra(String key, dynamic value) async {}

  @override
  Future<void> removeExtra(String key) async {}

  @override
  Future<void> setTag(String key, String value) async {}

  @override
  Future<void> removeTag(String key) async {}
}

/// The measured size of the contexts of scopes, with a cache that follows
/// [ScopeChanges]. Not for app code.
///
/// `setContexts` keeps the object of the app by reference (a map, a
/// `SentryApp`), and a change of that object later never reaches the
/// observer. So the size of the contexts of the shared scope is measured
/// again when the counter moves, and also when the kept value is older than
/// [maxAge]: an edit in place is seen within that time. The scope of a
/// request is measured at its end when any context was set since it was
/// made.
class ContextSizes {
  ContextSizes(this._changes, {Duration Function()? clock})
    : clock = clock ?? _defaultClock();

  /// how long the size of the shared contexts is kept
  static const Duration maxAge = Duration(seconds: 1);

  final ScopeChanges _changes;

  /// the time now, for the age of the kept size; a test gives its own
  Duration Function() clock;

  static Duration Function() _defaultClock() {
    Stopwatch watch = Stopwatch()..start();
    return () => watch.elapsed;
  }

  int _sharedVersion = -1;
  int _sharedBytes = 0;
  Duration _sharedAt = Duration.zero;

  /// the size of a scope that no context was set on: the same for each one
  int? _freshBytes;

  /// the contexts of the shared scope of the isolate
  int shared(Scope scope, int Function(Scope) measure) {
    Duration now = clock();
    if (_sharedVersion == _changes.contexts && now - _sharedAt < maxAge) {
      return _sharedBytes;
    }
    _sharedBytes = measure(scope);
    _sharedVersion = _changes.contexts;
    _sharedAt = now;
    return _sharedBytes;
  }

  /// The contexts of the scope of a request that was made when the counter
  /// was [builtAt]. If no context was set anywhere since, it still has the
  /// contexts of a new scope.
  int request(Scope scope, int builtAt, int Function(Scope) measure) {
    if (builtAt == _changes.contexts) {
      return _freshBytes ??= measure(scope);
    }
    return measure(scope);
  }
}
