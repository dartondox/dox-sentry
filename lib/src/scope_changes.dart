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
class ContextSizes {
  ContextSizes(this._changes);

  final ScopeChanges _changes;

  int _sharedVersion = -1;
  int _sharedBytes = 0;

  /// the size of a scope that no context was set on: the same for each one
  int? _freshBytes;

  /// the contexts of the shared scope of the isolate
  int shared(Scope scope, int Function(Scope) measure) {
    if (_sharedVersion == _changes.contexts) return _sharedBytes;
    _sharedBytes = measure(scope);
    _sharedVersion = _changes.contexts;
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

  /// the number now, for a scope that is made now
  int get version => _changes.contexts;
}
