import 'dart:async';

/// The captures that are not sent yet. The shutdown waits for them (a
/// limited time) before it closes Sentry, which closes the HTTP client.
class PendingCaptures {
  final Set<Future<Object?>> _set = <Future<Object?>>{};

  int get length => _set.length;

  /// remember [capture] until it is done; it never throws here
  void add(Future<Object?> capture) {
    _set.add(capture);
    unawaited(
      capture.then<void>(
        (Object? _) => _set.remove(capture),
        onError: (Object _) => _set.remove(capture),
      ),
    );
  }

  /// wait for the captures, at most [timeout]
  Future<void> drain(Duration timeout) {
    if (_set.isEmpty) return Future<void>.value();
    return Future.wait(
      _set.toList().map(
        (Future<Object?> f) =>
            f.then<void>((Object? _) {}, onError: (Object _) {}),
      ),
    ).then<void>((List<void> _) {}).timeout(timeout, onTimeout: () {});
  }
}
