import 'dart:async';
import 'dart:math';

import 'package:dox_core/dox_core.dart';
import 'package:dox_core/testing/dox_test_client.dart';
import 'package:dox_core/testing/test_response.dart';
import 'package:dox_sentry/dox_sentry.dart';
import 'package:sentry/sentry.dart';

final Random _random = Random(1);

Future<void> pause() =>
    Future<void>.delayed(Duration(milliseconds: _random.nextInt(5)));

/// The routes of the request tests.
class TestRouter extends Router {
  @override
  void register() {
    Route.get('work/{id}', work);
    Route.get('ok/{id}', ok);
    Route.get('boom', boom);
    Route.get('missing', missing);
    Route.get('health', health);
    Route.get('logs', logs);
    Route.get('info', info);
    Route.post('submit', submit);
    Route.post('fail', fail);
    Route.get('logs-boom', logsBoom);
    Route.get('log/{id}', logId);
    Route.get('stash', stash);
  }

  /// sets its own data, makes 3 child spans, then throws
  Future<String> work(DoxRequest req, String id) async {
    RequestScope rs = RequestScope.current!;
    await pause();
    rs.setTag('req', id);
    rs.setUser(SentryUser(id: id));
    rs.addBreadcrumb(Breadcrumb(message: 'crumb $id'));
    rs.setContext('req', <ContextField>[ContextField('i', id)]);
    for (int k = 0; k < 3; k++) {
      ISentrySpan? c = rs.span?.startChild(
        'work',
        description: 'step $k of $id',
      );
      await pause();
      await c?.finish();
    }
    await pause();
    throw StateError('boom $id');
  }

  Future<String> ok(DoxRequest req, String id) async {
    await pause();
    return id;
  }

  Future<String> boom(DoxRequest req) async {
    await pause();
    throw StateError('boom here');
  }

  DoxResponse missing(DoxRequest req) => response('nothing').statusCode(404);

  String health(DoxRequest req) =>
      RequestScope.current == null ? 'no zone' : 'zone';

  /// a trace ID that this request sees
  String info(DoxRequest req) => '${RequestScope.current?.traceId}';

  String logs(DoxRequest req) {
    Logger.info('hello from request');
    Logger.warn('careful');
    Logger.danger('app error line');
    Logger.log('error', 'dox error line', null, 'error');
    return 'ok';
  }

  String submit(DoxRequest req) => 'posted';

  /// the scope of the last request that came to `/stash`
  static RequestScope? stashed;

  String stash(DoxRequest req) {
    stashed = RequestScope.current;
    return 'stashed';
  }

  /// writes a log line of its own after a wait
  Future<String> logId(DoxRequest req, String id) async {
    RequestScope.current!.setTag('req', id);
    await pause();
    Logger.info('log $id');
    await pause();
    return id;
  }

  Future<String> fail(DoxRequest req) async {
    await pause();
    throw StateError('fail here');
  }

  Future<String> logsBoom(DoxRequest req) async {
    Logger.info('before the error');
    await pause();
    throw StateError('after logs');
  }
}

/// The test client keeps the providers of every app that it started, and
/// runs their `setup()` again with the next app. So the container gets this
/// one, which gives each call to the provider of the test that runs now.
class SwitchProvider extends DoxProvider {
  static SentryProvider? current;

  @override
  Future<void> setup() async => current?.setup();

  @override
  void boot() => current?.boot();

  @override
  Future<void> shutdown() async => current?.shutdown();
}

/// A test server with dox_sentry on. [close] also runs the shutdown of the
/// provider (the test client does not), so the next test starts clean.
class TestApp {
  TestApp._(this.client, this.provider);

  final DoxTestClient client;
  final SentryProvider provider;

  static Future<TestApp> start(SentryConfig config) async {
    SentryProvider provider = SentryProvider(config);
    SwitchProvider.current = provider;
    DoxTestClient client = await DoxTestClient.start(
      AppConfig(
        appKey: 'k' * 32,
        routers: <Router>[TestRouter()],
        providers: <DoxProvider>[SwitchProvider()],
      ),
    );
    return TestApp._(client, provider);
  }

  Future<TestResponse> get(String path, {Map<String, String>? headers}) =>
      client.get(path, headers: headers);

  Future<TestResponse> post(
    String path, {
    Object? body,
    Map<String, String>? headers,
  }) => client.post(path, body: body, headers: headers);

  Uri get baseUri => client.baseUri;

  Future<void> close() async {
    await client.close();
    await provider.shutdown();
  }
}
