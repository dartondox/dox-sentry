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

  static SentryTraceHeader? _parent(String? Function(String name) header) {
    try {
      String? s = header('sentry-trace');
      if (s != null && s.isNotEmpty) {
        return SentryTraceHeader.fromTraceHeader(s);
      }
    } catch (_) {
      // not valid: try traceparent
    }
    try {
      String? w = header('traceparent');
      if (w == null) return null;
      List<String> p = w.split('-');
      if (p.length != 4 || p[1].length != 32 || p[2].length != 16) return null;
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
