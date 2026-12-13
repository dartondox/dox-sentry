// The server of test/isolates_test.dart: 3 isolates, dox_sentry on, sending
// to a local fake ingest. Env: APP_PORT, APP_ISOLATE_GROUPS, SENTRY_DSN,
// ECHO_URL (the url that /call/{id} sends to).
import 'dart:io';

import 'package:dox_core/dox_core.dart';
import 'package:dox_http_client/dox_http_client.dart';
import 'package:dox_sentry/dox_sentry.dart';
import 'package:sentry/sentry.dart';

Map<String, String> get env => Platform.environment;

class Routes extends Router {
  static final DoxHttpClient client = DoxHttpClient();

  @override
  void register() {
    Route.get('boom/{id}', boom);
    Route.get('call/{id}', call);
  }

  Future<String> boom(DoxRequest req, String id) async {
    RequestScope scope = RequestScope.current!;
    scope.setTag('req', id);
    scope.setTag('isolate', '${Dox().isolateId}');
    scope.setUser(SentryUser(id: 'user-$id'));
    Logger.info('handling boom $id', null, 'test');
    await Future<void>.delayed(const Duration(milliseconds: 2));
    throw StateError('test boom $id');
  }

  Future<String> call(DoxRequest req, String id) async {
    DoxHttpClientResponse r = await client.get(
      Uri.parse('${env['ECHO_URL']}?req=$id'),
    );
    return '${r.statusCode}';
  }
}

/// runs the provider of dox_sentry and says that it is set up in this
/// isolate
class ReadyProvider extends DoxProvider {
  ReadyProvider(this._inner);

  final SentryProvider _inner;

  @override
  Future<void> setup() async {
    await _inner.setup();
    stdout.writeln('sentry ready in isolate ${Dox().isolateId}');
  }

  @override
  void boot() => _inner.boot();

  @override
  Future<void> shutdown() => _inner.shutdown();
}

void main() async {
  Dox().initialize(
    AppConfig(
      appKey: 'k' * 32,
      serverPort: int.parse(env['APP_PORT']!),
      totalIsolate: 3,
      flags: CoreFlags(isolateGroups: env['APP_ISOLATE_GROUPS'] == 'true'),
      logger: const LoggerConfig(enabled: true),
      routers: <Router>[Routes()],
      providers: <DoxProvider>[
        ReadyProvider(
          SentryProvider(
            SentryConfig(
              dsn: env['SENTRY_DSN'],
              tracesSampleRate: 1,
              environment: 'test',
            ),
          ),
        ),
      ],
    ),
  );
  await Dox().startServer();
}
