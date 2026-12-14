import 'dart:async';

import 'package:dox_http_client/dox_http_client.dart';
import 'package:dox_http_client/http.dart';
import 'package:http/http.dart' as http;

/// The HTTP client that dox_sentry gives to the Sentry SDK
/// (`SentryOptions.httpClient`): `DoxHttpPackageClient` of dox_http_client,
/// so the uploads use the native client, run in the root zone.
///
/// The hooks of `DoxHttpClient` run in the zone of the caller. An upload
/// often starts inside a request (an error is captured there). In the root
/// zone the hooks find no request, so Sentry's own uploads get no trace
/// header and make no span and no breadcrumb.
class DoxSentryHttpClient extends http.BaseClient {
  DoxSentryHttpClient({Duration timeout = const Duration(seconds: 10)})
    : _inner = DoxHttpPackageClient(client: DoxHttpClient(timeout: timeout));

  final DoxHttpPackageClient _inner;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    // The call runs in the root zone, and its answer goes through a
    // completer of the caller's zone: a future of the root zone must not
    // reach a listener in an error zone (Dox runs each request in one).
    Completer<http.StreamedResponse> done = Completer<http.StreamedResponse>();
    Zone.root.run(() {
      _sized(request)
          .then(_inner.send)
          .then(done.complete, onError: done.completeError);
    });
    return done.future;
  }

  /// The SDK sends each envelope as a stream with no length, which goes out
  /// with `Transfer-Encoding: chunked`. The Sentry ingest rejects a chunked
  /// body (HTTP 400: "Invalid gzip header", or "invalid envelope header"
  /// without gzip). So the body is read into memory first, and the request
  /// is sent with its `Content-Length`. An envelope is small and is held in
  /// memory anyway, within the limits of `maxPendingErrorBytes` and
  /// `maxPendingTransactionBytes`.
  static Future<http.BaseRequest> _sized(http.BaseRequest request) async {
    if (request.contentLength != null) return request;
    List<int> body = await request.finalize().toBytes();
    return http.Request(request.method, request.url)
      ..headers.addAll(request.headers)
      ..followRedirects = request.followRedirects
      ..maxRedirects = request.maxRedirects
      ..persistentConnection = request.persistentConnection
      ..bodyBytes = body;
  }

  @override
  void close() => _inner.close();
}
