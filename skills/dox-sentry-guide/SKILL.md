---
name: dox-sentry-guide
description: Use when you add or set up dox_sentry, the Sentry errors, logs, breadcrumbs and traces of a Dox (Dart) app, its config, .env keys, instruments, trace sample rate, hidden values or the Sentry DSN.
---

# Dox sentry

`dox_sentry` sends the events of a Dox app to Sentry. It uses the official `sentry` package. It sends errors as issues, log lines as Sentry logs and breadcrumbs, and requests, jobs and tasks as transactions. Queries, cache calls, Redis commands, HTTP calls, renders and emails are spans and breadcrumbs.

## Set up

```bash
dart pub add dox_sentry
```

Add the config in `lib/config/sentry.dart`:

```dart
SentryConfig sentryConfig = SentryConfig.fromEnv(
  ignorePaths: <String>['/health'],
);
```

Add a provider in `lib/`, then run `dart run build_runner build`:

```dart
class AppSentryProvider extends SentryProvider {
  AppSentryProvider() : super(sentryConfig);
}
```

Set the keys in `.env`:

```bash
SENTRY_DSN=https://key@o0.ingest.sentry.io/0
SENTRY_TRACES_SAMPLE_RATE=0.1
```

## Rules

- `dox_sentry` is off when there is no DSN, or `SENTRY_ENABLED` is `false`. Then it adds nothing: no hook, no listener, no zone, no timer.
- `SentryConfig.fromEnv()` reads `SENTRY_DSN`, `SENTRY_ENABLED`, `SENTRY_ENVIRONMENT` (default `APP_ENV`), `SENTRY_RELEASE`, `SENTRY_TRACES_SAMPLE_RATE` and `SENTRY_ENABLE_LOGS`. An empty key gives the default.
- `fromEnv()` has a parameter for each field that has no `.env` key, with the same default as the `SentryConfig()` constructor.
- `tracesSampleRate` is 0 by default: errors and logs are sent, and no transaction. For a busy app use 0.01 to 0.1.
- `SENTRY_ENABLE_LOGS=false` stops the Dox log lines going to Sentry. It does not change the Sentry SDK. Lines with the tag `error` are never sent as logs, because the issue has them.
- Do not write your own hooks for the instrumented packages. The provider connects all sources. Turn one off with `SentryInstruments`, for example `SentryInstruments(redis: false)`. If `requests` is off, the other sources have no request to use.
- Each request has its own Sentry scope. Use `RequestScope.current?.setTag(...)`, `setUser(...)` and `addBreadcrumb(...)` for data of one request. Do not use `Sentry.configureScope` for it: that scope is shared by all requests of an isolate.
- The transaction of a request is named by the route pattern, for example `GET /users/{id}`.
- `dox_sentry` sends no body, no cookie, no session data, no header value and no SQL value. Only `SELECT`, `INSERT`, `UPDATE`, `DELETE` and `WITH` statements send text, and only when each part is on the fixed list. Else `dox.db.query.text_withheld` is true. A list that you give to `hiddenQueryKeys` or `hiddenKeyPrefixes` replaces the default list. To add a name, give `<String>[...UrlMask.defaultHiddenKeys, 'my_key']` or `<String>[...KeyMask.defaultPrefixes, 'my_part:']`.
- The message of an exception is sent. Do not put secret values in the messages of errors.
- Sentry bills for each log line. Set `SENTRY_ENABLE_LOGS=false` if you do not want them.
- The uploads use `DoxSentryHttpClient` in the root zone. They make no span and carry no trace header.
- `maxQueueSize` is 1000 by default, because the Sentry SDK drops a capture past 30 with no sign.
- `dox_sentry` needs `dox_http_client` 0.0.8 or later, and the `dox_core` version that has `DoxRequest.around`.
- All use of internal members of the `sentry` package is in `lib/src/sentry_internals.dart`. Keep it in that file.
