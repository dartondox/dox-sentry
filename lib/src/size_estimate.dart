import 'package:sentry/sentry.dart';

/// A rough size, in bytes, of what an event or a transaction holds. It is
/// for the limit of the captures that wait for an upload, so it must not be
/// less than the real size: it counts the length of each text (also the
/// breadcrumbs of the shared scope that the event will take, the tags, the
/// contexts and the URL), a fixed part for each item, and [factor] for the
/// JSON escapes and the copy that is made when the envelope is encoded.
/// It runs only when an error is captured or a transaction ends, never on
/// the path of a request that has no error. Not for app code.
class SizeEstimate {
  const SizeEstimate._();

  /// the JSON escapes and the encoded copy
  static const int factor = 2;

  /// a fixed part for each breadcrumb
  static const int crumbFixed = 128;

  /// the data of a breadcrumb that is not built yet (it is small)
  static const int lazyData = 512;

  static int text(String? s) => s?.length ?? 0;

  /// `'$o'`, or a text with the type when `toString()` throws
  static String safeText(Object? o) {
    try {
      return '$o';
    } catch (_) {
      return '<toString failed: ${o.runtimeType}>';
    }
  }

  /// the length of a value as it is written: a text, a number, a list or a
  /// map (nested ones to a depth of 4)
  static int value(Object? v, [int depth = 0]) {
    if (v == null) return 4;
    if (v is String) return v.length;
    if (v is num || v is bool) return 8;
    if (depth >= 4) return 64;
    if (v is Map) return map(v, depth + 1);
    if (v is Iterable) {
      int sum = 0;
      for (Object? e in v) {
        sum += value(e, depth + 1);
      }
      return sum;
    }
    return safeText(v).length;
  }

  static int map(Map<dynamic, dynamic>? m, [int depth = 0]) {
    if (m == null) return 0;
    int sum = 0;
    for (MapEntry<dynamic, dynamic> e in m.entries) {
      sum += 16 + safeText(e.key).length + value(e.value, depth);
    }
    return sum;
  }

  static int crumb(Breadcrumb b) =>
      crumbFixed +
      text(b.message) +
      text(b.category) +
      text(b.type) +
      map(b.data);

  static int crumbs(Iterable<Breadcrumb> list) {
    int sum = 0;
    for (Breadcrumb b in list) {
      sum += crumb(b);
    }
    return sum;
  }
}
