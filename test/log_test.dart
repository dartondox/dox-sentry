import 'package:dox_sentry/src/log_bridge.dart';
import 'package:sentry/sentry.dart';
import 'package:test/test.dart';

import 'support/app.dart';
import 'support/fake_transport.dart';
import 'support/harness.dart';

void main() {
  test('Dox levels map to Sentry log levels', () {
    expect(LogBridge.logLevel('debug'), SentryLogLevel.debug);
    expect(LogBridge.logLevel('info'), SentryLogLevel.info);
    expect(LogBridge.logLevel('success'), SentryLogLevel.info);
    expect(LogBridge.logLevel('warn'), SentryLogLevel.warn);
    expect(LogBridge.logLevel('warning'), SentryLogLevel.warn);
    expect(LogBridge.logLevel('danger'), SentryLogLevel.error);
    expect(LogBridge.logLevel('error'), SentryLogLevel.error);
    expect(LogBridge.logLevel('whatever'), SentryLogLevel.info);
  });

  test('log lines are Sentry logs with the trace of their request', () async {
    FakeTransport t = FakeTransport();
    TestApp client = await TestApp.start(testConfig(t));
    await client.get('/logs');
    await client.close();
    Map<String, Map<String, Object?>> byBody = <String, Map<String, Object?>>{
      for (Map<String, Object?> l in t.logs) '${l['body']}': l,
    };
    expect(byBody['hello from request']!['level'], 'info');
    expect(byBody['careful']!['level'], 'warn');
    expect(byBody['app error line']!['level'], 'error');
    // the lines with the tag `error` are the issue already
    expect(byBody.containsKey('dox error line'), isFalse);
    expect(
      byBody['hello from request']!['trace_id'],
      t.transactions.single.contexts.trace!.traceId.toString(),
    );
    Map<String, Object?> attrs =
        byBody['hello from request']!['attributes'] as Map<String, Object?>;
    expect((attrs['dox.tag'] as Map<String, Object?>)['value'], 'app');
  });

  test('a log line is a breadcrumb of an error of its request', () async {
    FakeTransport t = FakeTransport();
    TestApp client = await TestApp.start(testConfig(t));
    await client.get('/logs-boom');
    await client.close();
    List<String?> crumbs = <String?>[
      for (Breadcrumb b in t.events.single.breadcrumbs!) b.message,
    ];
    expect(crumbs, contains('before the error'));
  });

  test('enableLogs false: no log, no breadcrumb', () async {
    FakeTransport t = FakeTransport();
    TestApp client = await TestApp.start(testConfig(t, enableLogs: false));
    await client.get('/logs-boom');
    await client.close();
    expect(t.logs, isEmpty);
    expect(
      (t.events.single.breadcrumbs ?? <Breadcrumb>[]).where(
        (Breadcrumb b) => b.message == 'before the error',
      ),
      isEmpty,
    );
  });
}
