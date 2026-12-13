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
      _inner.send(request).then(done.complete, onError: done.completeError);
    });
    return done.future;
  }

  @override
  void close() => _inner.close();
}
