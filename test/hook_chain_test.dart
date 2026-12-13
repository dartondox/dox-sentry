// Its own file: each hook keeps its wrapper once per isolate, so the old
// hook must be there before the first start.
import 'dart:async';
import 'dart:io';

import 'package:dox_cache/dox_cache.dart';
import 'package:dox_core/dox_core.dart';
import 'package:dox_core/testing/dox_test_client.dart';
import 'package:dox_sentry/dox_sentry.dart';
import 'package:dox_http_client/dox_http_client.dart';
import 'package:dox_inertia/dox_inertia.dart';
import 'package:dox_mailer/dox_mailer.dart';
import 'package:dox_scheduler/dox_scheduler.dart';
import 'package:dox_view/dox_view.dart';
import 'package:ioredis/ioredis.dart';
import 'package:sentry/sentry.dart';
import 'package:test/test.dart';

import 'support/app.dart';
import 'support/harness.dart';

void main() {
  test('every hook keeps the old one and calls it', () async {
    List<String> old = <String>[];
    List<bool> aroundInZone = <bool>[];
    Future<void> oldAround(DoxRequest r, RequestHandling h) async {
      old.add('around');
      aroundInZone.add(RequestScope.current != null);
      await h(r);
    }

    DoxRequest.around = oldAround;
    RedisConnection.commandListener = (List<Object> c, Duration t) =>
        old.add('redis');
    ViewEngine.renderListener = (String n, Map<String, Object?> d) =>
        old.add('view');
    Inertia.renderListener = (String c, List<String> p) => old.add('inertia');
    Notification.sentListener = (
      Object w,
      Notification n,
      NotificationChannel c,
      Object? e,
    ) => old.add('notification');
    Future<TaskOutcome> oldTask(ScheduledTask t, TaskRun run) {
      old.add('task');
      return run();
    }

    Scheduler.around = oldTask;
    DoxHttpClient.requestHeaders = (String m, Uri u, Map<String, String>? h) {
      old.add('headers');
      return <String, String>{...?h, 'x-old': '1'};
    };
    DoxHttpClient.requestListener = (
      String m,
      Uri u,
      Map<String, String> h,
      DoxHttpClientResponseHead? r,
      Duration t,
    ) => old.add('listener');

    Harness h = await Harness.start();
    // a real request goes through ours, and ours calls the old wrapper
    expect(DoxRequest.around, isNotNull);
    expect(identical(DoxRequest.around, oldAround), isFalse);
    DoxTestClient web = await DoxTestClient.start(
      AppConfig(appKey: 'k' * 32, routers: <Router>[TestRouter()]),
    );
    expect((await web.get('/ok/1')).status, 200);
    await web.close();
    expect(aroundInZone, <bool>[true], reason: 'the old wrapper ran, inside');
    RedisConnection.commandListener!(<Object>['GET', 'k'], Duration.zero);
    ViewEngine.renderListener!('v', <String, Object?>{});
    Inertia.renderListener!('i', <String>[]);
    Notification.sentListener!(Object(), _N(), _C(), null);
    Schedule s = Schedule();
    ScheduledTask task = s.call('t', () async {}).everyMinute();
    await Scheduler(
      tasks: s.tasks,
      store: CacheStore(MemoryDriver()),
    ).runTask(task, DateTime.now().toUtc(), force: true);
    HttpServer server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    Map<String, String> seen = <String, String>{};
    server.listen((HttpRequest req) async {
      req.headers.forEach((String k, List<String> v) => seen[k] = v.join(','));
      await req.response.close();
    });
    DoxHttpClient client = DoxHttpClient();
    await h.inRequest(
      () => client.get(Uri.parse('http://127.0.0.1:${server.port}/')),
    );
    client.close();
    await server.close(force: true);
    await h.stop();
    expect(
      h.transport.transactions.map((SentryTransaction x) => x.transaction),
      contains('GET /ok/{id}'),
    );
    expect(old.toSet(), <String>{
      'around',
      'redis',
      'view',
      'inertia',
      'notification',
      'task',
      'headers',
      'listener',
    });
    expect(seen['x-old'], '1');
    expect(seen.containsKey('sentry-trace'), isTrue);
    // after the shutdown the hooks only call the old ones
    old.clear();
    RedisConnection.commandListener!(<Object>['GET', 'k'], Duration.zero);
    expect(old, <String>['redis']);
  });
}

class _N extends Notification {
  @override
  List<NotificationChannel> via(Object notifiable) => <NotificationChannel>[];
}

class _C implements NotificationChannel {
  @override
  Future<void> send(Object notifiable, Notification notification) async {}
}
