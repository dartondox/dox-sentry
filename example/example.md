# Example

`main.dart` is a small Dox app with two routes, a config and the provider of dox_sentry.

## Get a DSN

Make a project in Sentry. Copy its DSN from the settings of the project, under Client Keys.

## Start the app

Run these commands in the root folder of the package. Put your own DSN in the first command.

```bash
SENTRY_DSN=https://key@o0.ingest.sentry.io/0 dart run example/main.dart
curl http://127.0.0.1:3000/users/7
curl http://127.0.0.1:3000/boom
```

## See the data

Open the project in Sentry. After a short time you see:

- An issue `Bad state: example error`, with the request, the tags and the trace.
- A transaction `GET /users/{id}`, with the tag `user_id` set to 7.
- The Dox log lines of the app, in Sentry Logs.

## In your app

An app that uses the generated container has the config in `lib/config/sentry.dart`:

```dart
import 'package:dox_sentry/dox_sentry.dart';

SentryConfig sentryConfig = SentryConfig.fromEnv(
  ignorePaths: <String>['/health'],
);
```

Add the provider in `lib/`. Dox finds it.

```dart
import 'package:dox_sentry/dox_sentry.dart';
import 'package:my_app/config/sentry.dart';

class AppSentryProvider extends SentryProvider {
  AppSentryProvider() : super(sentryConfig);
}
```

Set the keys in `.env`:

```bash
SENTRY_DSN=https://key@o0.ingest.sentry.io/0
SENTRY_TRACES_SAMPLE_RATE=0.1
```
