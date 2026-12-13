/// Hides the secret part of cache keys: a key with one of the
/// [prefixes] is sent as the text up to the end of that part, then
/// `REDACTED`.
class KeyMask {
  const KeyMask([this.prefixes = defaultPrefixes]);

  final List<String> prefixes;

  /// the sessions of the `cache` session driver, the counters of
  /// `RateLimit` and the login throttle of dox_auth
  static const List<String> defaultPrefixes = <String>[
    'session:',
    'rate_limit:',
    'auth:throttle:',
  ];

  static const String hidden = 'REDACTED';

  /// [key] with its secret part hidden, or [key] as it is
  String mask(String key) {
    for (String prefix in prefixes) {
      int at = key.indexOf(prefix);
      if (at >= 0) return '${key.substring(0, at + prefix.length)}$hidden';
    }
    return key;
  }
}
