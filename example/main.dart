import 'package:dox_core/dox_core.dart';
import 'package:dox_sentry/dox_sentry.dart';

/// Two routes. `GET /users/{id}` is a transaction named
/// `GET /users/{id}`. `GET /boom` throws: Sentry gets an issue.
class UserRouter extends Router {
  @override
  void register() {
    Route.get('users/{id}', show);
    Route.get('boom', boom);
  }

  Map<String, String> show(DoxRequest req, String id) {
    // data of this request only
    RequestScope.current?.setTag('user_id', id);
    return <String, String>{'id': id};
  }

  String boom(DoxRequest req) {
    throw StateError('example error');
  }
}

/// The config of dox_sentry. In an app, this is `lib/config/sentry.dart`.
/// `SentryConfig.fromEnv()` reads the same values from `.env`.
class SentrySettings {
  const SentrySettings(this.dsn);

  final String dsn;

  SentryConfig build() {
    return SentryConfig(
      dsn: dsn,
      environment: 'example',
      tracesSampleRate: 1,
      ignorePaths: <String>['/health'],
    );
  }
}

/// The provider. In an app that uses the generated container, put it in
/// `lib/`. Dox finds it.
class AppSentryProvider extends SentryProvider {
  AppSentryProvider(SentrySettings settings) : super(settings.build());
}

/// Set your DSN: `SENTRY_DSN=... dart run example/main.dart`. Then
/// `curl http://127.0.0.1:3000/users/7` and `curl http://127.0.0.1:3000/boom`.
void main() async {
  String dsn = Env.get<String?>('SENTRY_DSN') ?? '';
  Dox().initialize(
    AppConfig(
      appKey: 'change-this-key-to-32-characters',
      routers: <Router>[UserRouter()],
      providers: <DoxProvider>[AppSentryProvider(SentrySettings(dsn))],
    ),
  );
  await Dox().startServer();
}
