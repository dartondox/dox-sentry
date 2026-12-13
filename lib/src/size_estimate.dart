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
  /// what the SDK adds after the check (the `sdk` field, timestamps)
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

  /// The exact UTF-8 length of [json] encoded as JSON; null when it can
  /// not be encoded (a cycle).
  static int? jsonBytes(Object? json) {
    try {
      return utf8Length(jsonEncode(json));
    } catch (_) {
      return null;
    }
  }

  /// the JSON of the contexts of [scope] that are set. The list of runtimes
  /// (set by the SDK) is added up from its texts. Reading the contexts
  /// copies them all, so callers cache this ([ContextSizes]).
  static int contextBytes(Scope scope) {
    // a scope starts with a key for each known context, and the value of
    // each is null: only the contexts that are set are encoded
    Map<String, Object?>? contexts;
    int runtimes = 0;
    for (MapEntry<String, dynamic> c in scope.contexts.entries) {
      Object? value = c.value;
      if (value == null) continue;
      if (value is List<SentryRuntime>) {
        runtimes += runtimeBytes(value);
      } else {
        (contexts ??= <String, Object?>{})[c.key] = value;
      }
    }
    if (contexts == null) return runtimes;
    return (jsonBytes(contexts) ?? unknownAttachment) + runtimes;
  }

  /// The JSON of the fields that [scope] adds, except its contexts: the
  /// user, the tags, the extra data and the fingerprint. Only the fields
  /// that are set are encoded.
  static int scopeFieldBytes(Scope scope) {
    // `extra` is deprecated, but an event still carries it
    // ignore: deprecated_member_use
    Map<String, Object?> extra = scope.extra;
    Map<String, String> tags = scope.tags;
    List<String> fingerprint = scope.fingerprint;
    SentryUser? user = scope.user;
    if (user == null && tags.isEmpty && extra.isEmpty && fingerprint.isEmpty) {
      return 0;
    }
    return jsonBytes(<String, Object?>{
          'user': ?user,
          if (tags.isNotEmpty) 'tags': tags,
          if (extra.isNotEmpty) 'extra': extra,
          if (fingerprint.isNotEmpty) 'fingerprint': fingerprint,
        }) ??
        unknownAttachment;
  }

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
      sum += content is Uint8List ? content.length + 512 : unknownAttachment;
    }
    return sum;
  }

  /// The exact size of [event] as it will be sent: the UTF-8 length of its
  /// JSON, the bytes of each attachment of [shared] and of [hint], and
  /// [envelopeFixed]. Null when the event can not be encoded.
  static Future<int?> eventBytes(
    SentryEvent event,
    Iterable<SentryAttachment> shared,
    Hint hint,
  ) async {
    int? json = jsonBytes(event.toJson());
    if (json == null) return null;
    int sum = json + envelopeFixed;
    for (SentryAttachment a in <SentryAttachment>[
      ...shared,
      ...hint.attachments,
    ]) {
      try {
        sum += (await a.bytes).length + 512;
      } catch (_) {
        sum += unknownAttachment;
      }
    }
    return sum;
  }
}
