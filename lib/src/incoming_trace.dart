import 'package:sentry/sentry.dart';

/// The trace of the caller of a request: the `sentry-trace` header, else
/// the W3C `traceparent` header, and `baggage`. A header that is not valid
/// is ignored.
class IncomingTrace {
  const IncomingTrace(this.header, this.baggage);

  /// trace ID, span ID of the caller and its sample flag
  final SentryTraceHeader header;

  final SentryBaggage? baggage;

  /// the trace in the headers, or null when there is none. [header] gives
  /// the value of a header, or null.
  static IncomingTrace? read(String? Function(String name) header) {
    SentryTraceHeader? parent = _parent(header);
    if (parent == null) return null;
    String? text = header('baggage');
    SentryBaggage? baggage;
    if (text != null && text.isNotEmpty) {
      try {
        baggage = SentryBaggage.fromHeader(text);
      } catch (_) {
        baggage = null;
      }
    }
    return IncomingTrace(parent, baggage);
  }

  static final RegExp _hex32 = RegExp(r'^[0-9a-f]{32}$');
  static final RegExp _hex16 = RegExp(r'^[0-9a-f]{16}$');
  static final RegExp _hex2 = RegExp(r'^[0-9a-f]{2}$');
  static const String _zeroTrace = '00000000000000000000000000000000';
  static const String _zeroSpan = '0000000000000000';

  /// true for a trace ID of 32 hex digits and a span ID of 16 hex digits,
  /// none of them all zeros (the W3C rule, also used for `sentry-trace`)
  static bool validIds(String trace, String span) =>
      _hex32.hasMatch(trace) &&
      _hex16.hasMatch(span) &&
      trace != _zeroTrace &&
      span != _zeroSpan;

  static SentryTraceHeader? _parent(String? Function(String name) header) {
    try {
      String? s = header('sentry-trace')?.trim().toLowerCase();
      if (s != null && s.isNotEmpty) {
        List<String> p = s.split('-');
        if (p.length >= 2 && validIds(p[0], p[1])) {
          // the flag is `1` or `0`; anything else is no flag (not `false`)
          bool? sampled = p.length == 3 && (p[2] == '1' || p[2] == '0')
              ? p[2] == '1'
              : null;
          return SentryTraceHeader(
            SentryId.fromId(p[0]),
            SpanId.fromId(p[1]),
            sampled: sampled,
          );
        }
      }
    } catch (_) {
      // not valid: try traceparent
    }
    try {
      String? w = header('traceparent')?.trim().toLowerCase();
      if (w == null) return null;
      List<String> p = w.split('-');
      // version 00 has 4 parts; a later version may have more, but never
      // `ff`
      if (p.length < 4 ||
          !_hex2.hasMatch(p[0]) ||
          p[0] == 'ff' ||
          (p[0] == '00' && p.length != 4) ||
          !validIds(p[1], p[2]) ||
          !_hex2.hasMatch(p[3])) {
        return null;
      }
      return SentryTraceHeader(
        SentryId.fromId(p[1]),
        SpanId.fromId(p[2]),
        sampled: (int.parse(p[3], radix: 16) & 1) == 1,
      );
    } catch (_) {
      return null;
    }
  }
}
