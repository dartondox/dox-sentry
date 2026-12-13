import 'package:dox_cache/dox_cache.dart';

import '../sentry_host.dart';
import 'instrument.dart';
import 'span_recorder.dart';

/// A span `cache.get`, `cache.put`, `cache.remove` or `cache.flush` for
/// each call of dox_cache, named after the key with the secret part of
/// session, rate limit and login throttle keys hidden. The value is never
/// sent. Uses `CacheStore.listen`.
class CacheInstrument extends Instrument {
  CacheInstrument(this._host);

  final SentryHost _host;
  static const SpanRecorder _recorder = SpanRecorder();

  @override
  void start() {
    CacheStore.removeListener(_onCache);
    CacheStore.listen(_onCache);
  }

  @override
  void stop() => CacheStore.removeListener(_onCache);

  void _onCache(CacheEvent e) {
    String operation = switch (e.action) {
      CacheAction.hit || CacheAction.missed => 'cache.get',
      CacheAction.set => 'cache.put',
      CacheAction.forget => 'cache.remove',
      CacheAction.flush => 'cache.flush',
    };
    String key = _host.keyMask.mask(e.key);
    _recorder.record(
      operation: operation,
      description: key,
      data: () => <String, Object>{
        'cache.key': key,
        if (e.action == CacheAction.hit || e.action == CacheAction.missed)
          'cache.hit': e.action == CacheAction.hit,
      },
    );
  }
}
