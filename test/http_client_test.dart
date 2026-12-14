import 'dart:async';
import 'dart:io';

import 'package:dox_sentry/dox_sentry.dart';
import 'package:http/http.dart' as http;
import 'package:test/test.dart';

void main() {
  test(
    'a failed upload in an error zone is an error of the caller only',
    () async {
      // Dox runs each request in a zone with an error handler. The upload
      // runs in the root zone; its error must not become an uncaught error
      // of the request zone (that stopped the process).
      ServerSocket free = await ServerSocket.bind('127.0.0.1', 0);
      int closed = free.port;
      await free.close();
      http.Client client = DoxSentryHttpClient();
      List<Object> uncaught = <Object>[];
      Object? caught;
      Completer<void> done = Completer<void>();
      unawaited(
        runZonedGuarded(() async {
          try {
            await client.post(
              Uri.parse('http://127.0.0.1:$closed/x'),
              body: 'a',
            );
          } catch (error) {
            caught = error;
          }
          done.complete();
        }, (Object error, StackTrace stack) => uncaught.add(error)),
      );
      await done.future;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      client.close();
      expect(caught, isA<http.ClientException>());
      expect(uncaught, isEmpty);
    },
  );

  test(
    'a streamed body goes out with its Content-Length, not chunked',
    () async {
      // The SDK sends each envelope as a StreamedRequest with no length. The
      // Sentry ingest rejects a chunked body, so the client must send it with
      // a Content-Length.
      HttpServer server = await HttpServer.bind('127.0.0.1', 0);
      String? length;
      String? chunked;
      String? type;
      List<int> got = <int>[];
      server.listen((HttpRequest req) async {
        length = req.headers.value(HttpHeaders.contentLengthHeader);
        chunked = req.headers.value(HttpHeaders.transferEncodingHeader);
        type = req.headers.value(HttpHeaders.contentTypeHeader);
        await req.forEach(got.addAll);
        req.response.write('{}');
        await req.response.close();
      });
      http.Client client = DoxSentryHttpClient();
      http.StreamedRequest req = http.StreamedRequest(
        'POST',
        Uri.parse('http://127.0.0.1:${server.port}/api/1/envelope/'),
      )..headers['Content-Type'] = 'application/x-sentry-envelope';
      req.sink.add(<int>[1, 2, 3]);
      req.sink.add(<int>[4, 5]);
      unawaited(req.sink.close());
      http.StreamedResponse res = await client.send(req);
      await res.stream.drain<void>();
      client.close();
      await server.close(force: true);
      expect(res.statusCode, 200);
      expect(got, <int>[1, 2, 3, 4, 5]);
      expect(length, '5');
      expect(chunked, isNull);
      expect(type, 'application/x-sentry-envelope');
    },
  );

  test('an answer comes back through the caller zone', () async {
    HttpServer server = await HttpServer.bind('127.0.0.1', 0);
    server.listen((HttpRequest req) async {
      await req.drain<void>();
      req.response.write('pong');
      await req.response.close();
    });
    http.Client client = DoxSentryHttpClient();
    Zone? answered;
    http.Response res = await runZoned(() async {
      http.Response r = await client.get(
        Uri.parse('http://127.0.0.1:${server.port}/'),
      );
      answered = Zone.current;
      return r;
    });
    client.close();
    await server.close(force: true);
    expect(res.body, 'pong');
    expect(answered, isNot(same(Zone.root)));
  });
}
