import 'package:dox_core/dox_core.dart';
import 'package:dox_core/testing/dox_test_client.dart';
import 'package:dox_http_client/dox_http_client.dart';
import 'package:dox_mailer/dox_mailer.dart';
import 'package:dox_queue/dox_queue.dart';
import 'package:dox_scheduler/dox_scheduler.dart';
import 'package:dox_view/dox_view.dart';
import 'package:ioredis/ioredis.dart';
import 'package:dox_sentry/dox_sentry.dart';
import 'package:dox_sentry/src/sentry_provider.dart' show SentryProviderHost;
import 'package:sentry/sentry.dart';
import 'package:test/test.dart';

import 'support/app.dart';
import 'support/fake_transport.dart';
import 'support/harness.dart';

void main() {
  for (SentryConfig Function(FakeTransport) make
      in <SentryConfig Function(FakeTransport)>[
        (FakeTransport t) => SentryConfig(transport: t),
        (FakeTransport t) => SentryConfig(dsn: '', transport: t),
        (FakeTransport t) =>
            SentryConfig(dsn: testDsn, enabled: false, transport: t),
      ]) {
    test('off: no hook, no listener, no zone, no Sentry', () async {
      FakeTransport t = FakeTransport();
      SentryProvider provider = SentryProvider(make(t));
      SwitchProvider.current = provider;
      DoxTestClient client = await DoxTestClient.start(
        AppConfig(
          appKey: 'k' * 32,
          routers: <Router>[TestRouter()],
          providers: <DoxProvider>[SwitchProvider()],
        ),
      );
      expect(provider.config.active, isFalse);
      expect(provider.host, isNull);
      expect(Sentry.isEnabled, isFalse);
      expect(DoxRequest.around, isNull);
      expect(GlobalMiddleware.items, isEmpty);
      expect(DoxHttpClient.requestHeaders, isNull);
      expect(DoxHttpClient.requestListener, isNull);
      expect(Scheduler.around, isNull);
      expect(JobMiddleware.global, isEmpty);
      expect(RedisConnection.commandListener, isNull);
      expect(ViewEngine.renderListener, isNull);
      expect(Notification.sentListener, isNull);
      // a request has no zone, and an error and a log go nowhere
      expect((await client.get('/health')).body, 'no zone');
      expect((await client.get('/boom')).status, 500);
      Logger.info('a line');
      await client.close();
      await provider.shutdown();
      expect(t.envelopes, 0);
    });
  }
}
