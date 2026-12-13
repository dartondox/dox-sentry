import 'dart:convert';
import 'dart:typed_data';

import 'package:sentry/sentry.dart';

/// The size, in bytes, of what an event or a transaction sends. It is for
/// the limit of the captures that wait for an upload.
///
/// Where dox_sentry can measure, it measures: an error is measured at the
/// end, when its JSON is complete ([eventBytes]); the scope fields of a
/// transaction are encoded once at its end ([scopeFieldBytes]). Where it
/// would cost too much, it counts: the spans of a transaction are counted
/// when they are made, with the UTF-8 length of their texts after the
/// escapes of JSON ([jsonText]). Not for app code.
class SizeEstimate {
  const SizeEstimate._();

  /// a fixed part for the headers of the envelope and its items, and for
  /// what the SDK adds after the check (timestamps, ids). The texts that
  /// the SDK writes from its options are counted apart (`envelopeBase`).
  static const int envelopeFixed = 2048;

  /// a fixed part for each span (its IDs, times and status)
  static const int spanFixed = 512;

  /// what an attachment counts when its content can not be read at once
  static const int unknownAttachment = 1024 * 1024;

  /// `'$o'`, or a text with the type when `toString()` throws
  static String safeText(Object? o) {
    try {
      return '$o';
    } catch (_) {
      return '<toString failed: ${o.runtimeType}>';
    }
  }

  /// The UTF-8 length of an encoded JSON text: 1 byte for ASCII, 2 for
  /// U+0080 to U+07FF, 3 for the rest of the BMP and 4 for a surrogate pair
  /// (2 for each half).
  static int utf8Length(String s) {
    int n = 0;
    for (int i = 0; i < s.length; i++) {
      int c = s.codeUnitAt(i);
      if (c < 0x80) {
        n += 1;
      } else if (c < 0x800) {
        n += 2;
      } else if (c >= 0xD800 && c <= 0xDFFF) {
        n += 2;
      } else {
        n += 3;
      }
    }
    return n;
  }

  /// The UTF-8 length of the text [s] as JSON writes it, with its quotes:
  /// a quote, a backslash and the controls with a short escape (`\n`) take
  /// 2 bytes, the other controls take 6 (`\u0001`), and a non-ASCII
  /// character takes its UTF-8 length. This is an upper bound of what the
  /// encoder writes.
  static int jsonText(String s) {
    int n = 2;
    for (int i = 0; i < s.length; i++) {
      int c = s.codeUnitAt(i);
      if (c < 0x20) {
        n += (c == 0x08 || c == 0x09 || c == 0x0A || c == 0x0C || c == 0x0D)
            ? 2
            : 6;
      } else if (c == 0x22 || c == 0x5C) {
        n += 2;
      } else if (c < 0x80) {
        n += 1;
      } else if (c < 0x800) {
        n += 2;
      } else if (c >= 0xD800 && c <= 0xDFFF) {
        n += 2;
      } else {
        n += 3;
      }
    }
    return n;
  }

  /// The JSON length of a flat map of the data of a span: the keys and
  /// the values (texts by [jsonText], other values 32 bytes each).
  static int spanData(Map<String, Object>? data) {
    if (data == null) return 0;
    int sum = 0;
    for (MapEntry<String, Object> e in data.entries) {
      Object v = e.value;
      sum += jsonText(e.key) + 2 + (v is String ? jsonText(v) : 32);
    }
    return sum;
  }

  /// The encoder of the SDK: a value that JSON can not write (a `Money`
  /// object) becomes its `toString()`.
  static final JsonUtf8Encoder _encoder = JsonUtf8Encoder(null, _fallback);

  /// What the encoder writes for an object that it can not write: its
  /// `toString()`, as the SDK does (`jsonSerializationFallback`). The SDK
  /// never calls `toJson()` here: it converts its own types before it
  /// encodes, so callers convert them too (`toJson()` of the event, the
  /// user, the contexts).
  static Object? _fallback(Object? o) => o == null ? null : safeText(o);

  /// The exact UTF-8 length of [json] as the SDK writes it, counted while
  /// the encoder writes, with no copy of the bytes. Null when it can not be
  /// encoded (a cycle); callers then count a safe upper bound and send.
  static int? jsonBytes(Object? json) {
    try {
      return _count(json);
    } catch (_) {
      return null;
    }
  }

  static int _count(Object? json) {
    _CountingSink sink = _CountingSink();
    Sink<Object?> input = _encoder.startChunkedConversion(sink);
    input.add(json);
    input.close();
    return sink.length;
  }

  /// the JSON of the contexts of [scope] that are set. The list of runtimes
  /// (set by the SDK) is added up from its texts. Reading the contexts
  /// copies them all, so callers cache this ([ContextSizes]).
  static int contextBytes(Scope scope) {
    // a scope starts with a key for each known context, and the value of
    // each is null: only the contexts that are set are encoded
    // `Contexts.toJson()` is what the SDK writes: it converts its own types
    // and writes the other contexts as they are
    Contexts? contexts;
    int runtimes = 0;
    for (MapEntry<String, dynamic> c in scope.contexts.entries) {
      Object? value = c.value;
      if (value == null) continue;
      if (value is List<SentryRuntime>) {
        runtimes += runtimeBytes(value);
      } else {
        (contexts ??= Contexts())[c.key] = value;
      }
    }
    if (contexts == null) return runtimes;
    return (jsonBytes(contexts.toJson()) ?? unknownAttachment) + runtimes;
  }

  /// The JSON of the fields that [scope] adds, except its contexts and its
  /// tags (the tags are counted once, from the event: `rootExtra`): the
  /// user, the extra data and the fingerprint. Only the fields
  /// that are set are encoded.
  static int scopeFieldBytes(Scope scope) {
    // `extra` is deprecated, but an event still carries it
    // ignore: deprecated_member_use
    Map<String, Object?> extra = scope.extra;
    List<String> fingerprint = scope.fingerprint;
    SentryUser? user = scope.user;
    if (user == null && extra.isEmpty && fingerprint.isEmpty) {
      return 0;
    }
    return jsonBytes(<String, Object?>{
          'user': ?user?.toJson(),
          if (extra.isNotEmpty) 'extra': extra,
          if (fingerprint.isNotEmpty) 'fingerprint': fingerprint,
        }) ??
        unknownAttachment;
  }

  /// What an app put on the root of a transaction: its tags, its data and
  /// its measurements (read from the event, as the root is not open to
  /// read). The texts count by [jsonText]; it is cheap when there is none.
  static int rootExtra(SentryTransaction tx) {
    int sum = 0;
    Map<String, String>? tags = tx.tags;
    if (tags != null) {
      for (MapEntry<String, String> t in tags.entries) {
        sum += 8 + jsonText(t.key) + jsonText(t.value);
      }
    }
    // the data is written twice: in the trace context and in `extra`
    Map<String, dynamic>? data = tx.contexts.trace?.data;
    if (data != null) {
      for (MapEntry<String, dynamic> d in data.entries) {
        Object? v = d.value;
        int one = 8 + jsonText(d.key);
        one += v is String
            ? jsonText(v)
            : (v == null || v is num || v is bool)
            ? 32
            : (jsonBytes(v) ?? unknownAttachment);
        sum += 2 * one;
      }
    }
    for (MapEntry<String, SentryMeasurement> m in tx.measurements.entries) {
      sum += 96 + jsonText(m.key) + jsonText(m.value.unit?.name ?? '');
    }
    return sum;
  }

  /// The size of the spans of [tx] that [isOwn] does not know: the spans
  /// that the app started. It adds up the texts of each (the description,
  /// the operation, the data and the tags, after the JSON escapes) and a
  /// fixed part for the ids, the times and the status, which is cheaper
  /// than an encode of each span and is not less than it.
  static int appSpansBytes(SentryTransaction tx, bool Function(Object) isOwn) {
    int sum = 0;
    for (SentrySpan span in tx.spans) {
      if (isOwn(span)) continue;
      sum +=
          spanFixed +
          jsonText(span.context.description ?? '') +
          jsonText(span.context.operation) +
          mapBytes(span.data) +
          mapBytes(span.tags);
    }
    return sum;
  }

  /// The JSON length of the texts of a map: a text by [jsonText], a number
  /// or a boolean 32 bytes, other values by their encoding.
  static int mapBytes(Map<String, dynamic> map) {
    int sum = 0;
    for (MapEntry<String, dynamic> e in map.entries) {
      Object? v = e.value;
      sum += 8 + jsonText(e.key);
      sum += v is String
          ? jsonText(v)
          : (v == null || v is num || v is bool)
          ? 32
          : (jsonBytes(v) ?? unknownAttachment);
    }
    return sum;
  }

  /// The header of the envelope item of an attachment: the file name, the
  /// content type and the type are written in it, and a fixed part is for
  /// the keys and the length.
  static int attachmentHeader(SentryAttachment a) =>
      256 +
      jsonText(a.filename) +
      jsonText(a.contentType ?? '') +
      jsonText(a.attachmentType);

  /// An upper bound of the JSON of a list of runtimes: the length of each
  /// text, and a fixed part for the keys and the separators.
  static int runtimeBytes(List<SentryRuntime> list) {
    int sum = 64;
    for (SentryRuntime r in list) {
      sum +=
          256 +
          jsonText(r.name ?? '') +
          jsonText(r.version ?? '') +
          jsonText(r.rawDescription ?? '') +
          jsonText(r.build ?? '') +
          jsonText(r.compiler ?? '') +
          jsonText(r.key ?? '');
    }
    return sum;
  }

  /// the bytes of the attachments of [scope] that a transaction sends
  /// (those with `addToTransactions`); an attachment that loads later
  /// counts [unknownAttachment]
  static int transactionAttachmentBytes(Scope scope) {
    int sum = 0;
    for (SentryAttachment a in scope.attachments) {
      if (!a.addToTransactions) continue;
      Object content = a.bytes;
      sum += content is Uint8List
          ? content.length + attachmentHeader(a)
          : unknownAttachment;
    }
    return sum;
  }

  /// The exact size of [event] as it will be sent: the UTF-8 length of its
  /// JSON, the bytes of each attachment of [shared] and of [hint], and
  /// [envelopeFixed]. An event that can not be encoded (the SDK will not
  /// send it either) counts [unknownAttachment] for its JSON: measuring
  /// never makes an event drop. An attachment with a loader that is not
  /// ready (async) is read once to count it.
  static Future<int> eventBytes(
    SentryEvent event,
    Iterable<SentryAttachment> shared,
    Hint hint,
    int base,
  ) async {
    int sum = (jsonBytes(event.toJson()) ?? unknownAttachment) + base;
    for (SentryAttachment a in <SentryAttachment>[
      ...shared,
      ...hint.attachments,
    ]) {
      try {
        // a loader that is ready gives its bytes at once
        sum += (await a.bytes).length + attachmentHeader(a);
      } catch (_) {
        sum += unknownAttachment;
      }
    }
    return sum;
  }
}

/// counts the bytes that an encoder writes
class _CountingSink extends ByteConversionSinkBase {
  int length = 0;

  @override
  void add(List<int> chunk) => length += chunk.length;

  @override
  void close() {}
}
