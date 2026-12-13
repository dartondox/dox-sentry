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
