import 'dart:async';
import 'dart:io';

/// The captures that are not sent yet. The shutdown waits for them (a
/// limited time) before it closes Sentry, which closes the HTTP client.
///
/// Each one holds its event in memory until the upload ends. So there is
/// a limit: [admit] says no past [max], counts the drop and writes one
/// line to [warnings], at most once for each [warnEvery].
class PendingCaptures {
  PendingCaptures(
    this.max, {
    StringSink? warnings,
    this.warnEvery = const Duration(minutes: 1),
  }) : _warnings = warnings ?? stderr;

  final int max;
  final Duration warnEvery;
  final StringSink _warnings;
  final Set<Future<Object?>> _set = <Future<Object?>>{};

  /// how many captures were dropped, in all
  int dropped = 0;

  int _notTold = 0;
  Stopwatch? _sinceWarning;

  int get length => _set.length;

  /// true when one more capture can start. Else the drop is counted.
  bool admit() {
    if (_set.length < max) return true;
    dropped++;
    _notTold++;
    Stopwatch? since = _sinceWarning;
    if (since == null || since.elapsed >= warnEvery) {
      _sinceWarning = Stopwatch()..start();
      try {
        _warnings.writeln(
          '[dox_sentry] $max captures wait for Sentry: $_notTold dropped '
          '($dropped in all). Is Sentry reachable?',
        );
      } catch (_) {
        // stderr closed
      }
      _notTold = 0;
    }
    return false;
  }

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
