import 'dart:async';

import 'package:dox_http_client/dox_http_client.dart';
import 'package:sentry/sentry.dart';

import '../request_scope.dart';
import '../sentry_host.dart';
import '../size_estimate.dart';
import 'instrument.dart';
import 'span_recorder.dart';

/// A span `http.client` and a breadcrumb for each request of
/// dox_http_client, named after the method and the URL (user info,
/// fragment and secret query values taken out), with
/// `http.response.status_code`. A 4xx, a 5xx or no answer is an error span.
/// Uses `DoxHttpClient.requestListener`, which runs in the zone of the
/// caller and gives the time.
///
/// It also passes the trace on, with `DoxHttpClient.requestHeaders`: the
/// call gets `sentry-trace`, `baggage` and (with `propagateTraceparent`)
/// `traceparent`. In a sampled request the child span is made here, so its
/// span ID is the parent ID that the other service sees. A header that the
/// app set itself (`sentry-trace`) is kept. Outside a request nothing is
/// added.
///
/// The uploads of dox_sentry run in the root zone, so they make no span and
/// get no header. Both hooks have one slot; see `RedisInstrument` for how
/// the old one is kept.
class HttpClientInstrument extends Instrument {
  HttpClientInstrument(this._host);

  final SentryHost _host;
  static const SpanRecorder _recorder = SpanRecorder();

  static HttpClientInstrument? _active;

  static bool _put = false;
  static bool _headersPut = false;

  /// the description that [_addHeaders] made for a header map
  static final Expando<String> _described = Expando<String>(
    'dox_sentry description',
  );

  /// the span that [_addHeaders] made for a header map
  static final Expando<ISentrySpan> _children = Expando<ISentrySpan>(
    'dox_sentry span',
  );

  @override
  void start() {
    _active = this;
    _putHeaders();
    if (_put && DoxHttpClient.requestListener != null) return;
    _put = true;
    DoxHttpRequestListener? previous = DoxHttpClient.requestListener;
    DoxHttpClient.requestListener =
        (
          String method,
          Uri url,
          Map<String, String> headers,
          DoxHttpClientResponseHead? response,
          Duration time,
        ) {
          previous?.call(method, url, headers, response, time);
          _active?._onRequest(method, url, headers, response, time);
        };
  }

  void _putHeaders() {
    if (_headersPut && DoxHttpClient.requestHeaders != null) return;
    _headersPut = true;
    DoxHttpRequestHeaders? previous = DoxHttpClient.requestHeaders;
    DoxHttpClient.requestHeaders =
        (String method, Uri url, Map<String, String>? headers) {
          Map<String, String>? given = previous?.call(method, url, headers);
          Map<String, String>? ours = _active?._addHeaders(
            method,
            url,
            given ?? headers,
          );
          return ours ?? given;
        };
  }

  @override
  void stop() {
    if (identical(_active, this)) _active = null;
  }

  /// [headers] with the trace headers, or null to keep them
  Map<String, String>? _addHeaders(
    String method,
    Uri url,
    Map<String, String>? headers,
  ) {
    RequestScope? rs = RequestScope.current;
    if (rs == null) return null;
    if (headers != null) {
      for (String name in headers.keys) {
        if (name.toLowerCase() == 'sentry-trace') return null;
      }
    }
    ISentrySpan? tx = rs.span;
    // The description holds the masked URL, which can be longer than the
    // URL (`token` becomes `token=REDACTED`): count the text that is sent.
    // Only a sampled request makes it here; the other one makes it when the
    // call ends. It is made once.
    String? description;
    ISentrySpan? child;
    if (tx != null) {
      description = '$method ${_host.urlMask.url(url.toString())}';
      rs.spanCount++;
      rs.spanBytes +=
          SizeEstimate.spanFixed + SizeEstimate.jsonText(description) + 256;
      child = tx.startChild('http.client', description: description);
      rs.ownSpan(child);
    }
    SentryTraceHeader trace =
        child?.toSentryTrace() ??
        generateSentryTraceHeader(traceId: rs.traceId, sampled: rs.sampled);
    SentryBaggage? known = rs.baggage;
    SentryBaggageHeader? baggage =
        tx?.toBaggageHeader() ??
        (known == null ? null : SentryBaggageHeader.fromBaggage(known));
    Map<String, String> out = <String, String>{
      ...?headers,
      'sentry-trace': trace.value,
      if (baggage != null && !_has(headers, 'baggage'))
        'baggage': baggage.value,
      if (_host.options.propagateTraceparent && !_has(headers, 'traceparent'))
        'traceparent': formatAsW3CHeader(trace),
    };
    if (child != null) {
      _children[out] = child;
      _described[out] = description;
    }
    return out;
  }

  static bool _has(Map<String, String>? headers, String name) {
    if (headers == null) return false;
    for (String key in headers.keys) {
      if (key.toLowerCase() == name) return true;
    }
    return false;
  }

  void _onRequest(
    String method,
    Uri url,
    Map<String, String> headers,
    DoxHttpClientResponseHead? response,
    Duration elapsed,
  ) {
    RequestScope? rs = RequestScope.current;
    if (rs == null) return;
    int? status = response?.statusCode;
    bool failed = status == null || status >= 400;
    // made already when the request is sampled
    String description =
        _described[headers] ?? '$method ${_host.urlMask.url(url.toString())}';
    ISentrySpan? child = _children[headers];
    if (child == null) {
      // no span of ours for this map (not sampled, or a later hook copied
      // the map): a span after the fact, when the request is sampled
      _recorder.record(
        operation: 'http.client',
        description: description,
        elapsed: elapsed,
        failed: failed,
        data: () => _data(method, url, status),
        crumbCategory: 'http',
        crumbType: 'http',
        crumbData: () => _crumbData(method, description, status),
      );
      return;
    }
    _children[headers] = null;
    _data(method, url, status).forEach(child.setData);
    unawaited(
      child.finish(
        status: status == null
            ? SpanStatus.internalError()
            : SpanStatus.fromHttpStatusCode(status),
      ),
    );
    rs.addCrumb(
      description,
      'http',
      failed ? SentryLevel.error : SentryLevel.info,
      type: 'http',
      data: () => _crumbData(method, description, status),
    );
  }

  /// the data of a breadcrumb of type `http`: the URL is the masked one
  Map<String, Object> _crumbData(
    String method,
    String description,
    int? status,
  ) {
    return <String, Object>{
      'url': description.substring(method.length + 1),
      'method': method,
      'status_code': ?status,
    };
  }

  Map<String, Object> _data(String method, Uri url, int? status) {
    return <String, Object>{
      'http.request.method': method,
      'server.address': url.host,
      'server.port': url.port,
      'http.response.status_code': ?status,
    };
  }
}
