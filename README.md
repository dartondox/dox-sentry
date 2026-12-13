# dox_sentry

Sentry errors, logs, breadcrumbs and traces for [Dox](https://dartondox.dev) apps. `dox_sentry` is built on the official [`sentry`](https://pub.dev/packages/sentry) package. Sentry keeps the protocol. `dox_sentry` is the glue between Dox and Sentry.

You set one key, `SENTRY_DSN`. Then:

- Each error that Dox reports is a Sentry issue, with the data of its request.
- Each log line of Dox is a Sentry log and a breadcrumb.
- Each request, job run and task run can be a transaction, with spans for queries, cache calls, Redis commands, HTTP calls, renders and emails.
- A trace continues across services. It uses `sentry-trace`, `baggage` and `traceparent`.

## Why

An OpenTelemetry trace does not make a Sentry issue. Use [`dox_otel`](https://pub.dev/packages/dox_otel) to send traces to Grafana, Datadog or Honeycomb. Use `dox_sentry` to get issues, logs and traces in Sentry.

The `sentry` package keeps one scope for each isolate, but an isolate serves many requests at the same time. Without care, the tags, user and breadcrumbs of one request land on the error of another request. `dox_sentry` gives each request its own scope. A test of 200 requests at the same time guards this.

## Install

```bash
dart pub add dox_sentry
```

`dox_sentry` is off until you set a DSN. Thus the steps below change nothing in the app before that.

Add a config file, `lib/config/sentry.dart`. `SentryConfig.fromEnv()` reads the `.env` keys of the table below.

```dart
import 'package:dox_sentry/dox_sentry.dart';

SentryConfig sentryConfig = SentryConfig.fromEnv(
  ignorePaths: <String>['/health'],
);
```

Add a provider in `lib/`. Dox finds it. Run `dart run build_runner build` after you add it.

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
SENTRY_ENVIRONMENT=production
SENTRY_RELEASE=my-app@1.0.0
SENTRY_TRACES_SAMPLE_RATE=0.1
```

The provider runs `Sentry.init` in each isolate of the web server. At shutdown it sends what waits and closes Sentry, which also flushes the logs. The whole shutdown takes a maximum of `shutdownTimeout` (5 seconds). What is not sent by then is lost.

### The `.env` keys

`SentryConfig.fromEnv()` reads these keys. A key that is not set, or is empty, gives the default. A value that is not valid writes one line to stderr, and `dox_sentry` uses the default.

| Key | Default | What it does |
| --- | --- | --- |
| `SENTRY_DSN` | not set | The DSN of the Sentry project. Without a DSN, `dox_sentry` is off. |
| `SENTRY_ENABLED` | `true` | `false` turns `dox_sentry` off, also with a DSN. |
| `SENTRY_ENVIRONMENT` | `APP_ENV` | The Sentry `environment`. |
| `SENTRY_RELEASE` | not set | The Sentry `release`. |
| `SENTRY_TRACES_SAMPLE_RATE` | `0` | The part of the requests, jobs and tasks that make a transaction, from 0 to 1. With 0, `dox_sentry` sends errors and logs only. |
| `SENTRY_ENABLE_LOGS` | `true` | `false` stops the log lines of Dox. They are then not sent as Sentry logs and not kept as breadcrumbs. |

`SentryConfig.fromEnv()` also has a parameter for each field that has no `.env` key, for example `ignorePaths`, `instruments` and `maxPendingErrors`. Each parameter has the same default as in the `SentryConfig()` constructor.

## On and off

`dox_sentry` is active only when a DSN is set and `enabled` is true. Else it adds nothing to the app: no hook, no listener, no zone, no timer. Sentry does not start.

## Config

| Field | Type | Default | What it does |
| --- | --- | --- | --- |
| `dsn` | `String?` | `null` | The DSN. |
| `enabled` | `bool` | `true` | `false` turns `dox_sentry` off. |
| `environment` | `String?` | `APP_ENV` | The Sentry `environment`. |
| `release` | `String?` | `null` | The Sentry `release`. |
| `tracesSampleRate` | `double` | `0` | The part of the runs that make a transaction, from 0 to 1. A caller that is sampled does not change a rate of 0. |
| `enableLogs` | `bool` | `true` | Sends the log lines of Dox as Sentry logs and breadcrumbs. |
| `sendDefaultPii` | `bool` | `false` | The switch of Sentry for IP addresses and user data. |
| `debug` | `bool` | `false` | The debug log of the Sentry SDK. |
| `propagateTraceparent` | `bool` | `true` | Sends `traceparent` with `sentry-trace` and `baggage` on calls of `dox_http_client`. |
| `ignorePaths` | `List<String>` | none | Requests to these paths, and to the paths below them, get no scope and no transaction. |
| `instruments` | `SentryInstruments` | all on | The sources of data. |
| `captureQueryText` | `bool` | `true` | Sends the SQL text of each query, if the text is safe. Refer to [What is never sent](#what-is-never-sent). |
| `hiddenQueryKeys` | `List<String>` | `UrlMask.defaultHiddenKeys` | The query fields of a URL whose values are sent as `REDACTED`. |
| `hiddenKeyPrefixes` | `List<String>` | `session:`, `rate_limit:`, `auth:throttle:` | A cache key with one of these parts is sent up to the end of the part, then `REDACTED`. |
| `maxQueueSize` | `int` | `1000` | The length of the queue of `Sentry.captureException`, `captureEvent` and `captureMessage`, which your own code can call. The SDK drops a capture of these past this number that are in flight, with no sign. The default of the SDK is 30. `dox_sentry` does not use this queue for its own errors. |
| `maxPendingErrors` | `int` | `1000` | The most errors that `dox_sentry` sends and that are not sent yet in one isolate. Each holds its event in memory. Past the limit an error is dropped and counted, and one line on stderr tells it, at most once a minute. |
| `maxPendingTransactions` | `int` | `200` | The same for transactions. They have their own limit, so a flood of transactions never makes an error drop. A transaction can hold many spans, so the number is lower. |
| `maxPendingErrorBytes` | `int` | `67108864` (64 MiB) | The most bytes of the errors that wait in one isolate. When the event of an error is complete, `dox_sentry` counts: the UTF-8 length of the JSON of the event as the SDK writes it (it has the release, the environment, the dist, the server name and the `sdk` field once); the bytes of the attachments (those of the shared scope and those of the capture), each with the real length of its header; a base with a fixed part, the `sdk` field once and the release, the environment, the dist and the server name twice, for the header of the envelope and for what the event may add; and, for an error in a request, the name of the transaction once more, for the header of the envelope. A scrubber or a processor that replaces the event does not change the count: the capture is found by its `Hint`. An object that JSON can not write is counted as its `toString()`, and the event is sent. An attachment with an async loader is read once more to count it. Past the limit the event is dropped and counted. An error that your own code sends with `Sentry.captureException`, and an event that a processor sends during a capture, are not counted. |
| `maxPendingTransactionBytes` | `int` | `67108864` (64 MiB) | The same for the transactions that wait. It is a separate number, so transactions never make an error drop. A transaction counts: the same base as an error, plus the `sdk` field once more (it is in the body and in the header), the name of the transaction twice (body and header) and 1 KB for the trace context; the scope fields (user, contexts, extra, fingerprint) and the request, measured as the UTF-8 length of their JSON, with the attachments that go with transactions; and the spans that `dox_sentry` makes, counted when they are made, from the length of their texts after the JSON escapes. When the event is final (after the processors and the `SentryScrubber`), it counts the tags (once), the data (twice, as the SDK writes it in two places) and the measurements that the app put on the root, and the spans that the app started with `startChild`. The spans of the app are measured by the length of their texts (the description, the operation, the data and the tags, after the JSON escapes) and a fixed part, and the spans that `dox_sentry` made are not counted a second time. If these do not fit, the transaction is dropped and counted. Only the transaction of the request itself is counted; a transaction that your code starts and finishes in the zone of the request is not. If your code finishes the transaction of the request itself before `dox_sentry` ends it, the transaction is checked against the limits when it is sent, and dropped if it does not fit; its bytes are then not held, because nothing tells when its upload ends. The size of the contexts of a scope is kept, because the Sentry package copies all contexts at each read. It is measured again when a context is set or removed on any scope. The shared scope keeps a context object by reference, so an edit of that object in place is not told to anyone: the size of the shared contexts is also measured again when it is older than 1 second. |
| `scrubber` | `SentryScrubber` | sends all | Your own cleaning of events, transactions, logs and breadcrumbs. Refer to [Your own cleaning](#your-own-cleaning). |
| `maxBreadcrumbs` | `int` | `100` | The maximum number of breadcrumbs of one request. |
| `sendTimeout` | `Duration` | 10 seconds | The time limit of one upload to Sentry. |
| `shutdownTimeout` | `Duration` | 5 seconds | The maximum time of the whole shutdown: the wait for captures that are not sent, and the flush of the logs. |
| `transport` | `Transport?` | `null` | Replaces the upload of the SDK, for example in tests. |

### `SentryInstruments`

Each field turns one source on or off. All are `bool`, and the default of each is `true`.

| Field | What it turns on |
| --- | --- |
| `requests` | The scope, the trace and the transaction of each request. If it is off, the other sources have no request to use. |
| `errors` | An issue for each error that Dox reports. |
| `queries` | A span and a breadcrumb for each SQL query of `dox_orm`. |
| `cache` | A span and a breadcrumb for each call of `dox_cache`. |
| `redis` | A span and a breadcrumb for each Redis command of `ioredis`. |
| `httpClient` | A span and a breadcrumb for each request of `dox_http_client`, and the trace headers on it. |
| `jobs` | A transaction for each job run of `dox_queue`, and its errors. |
| `schedule` | A transaction for each task run of `dox_scheduler`, and its errors. |
| `views` | A span and a breadcrumb for each render of `dox_view` and `dox_inertia`. |
| `mail` | A span and a breadcrumb for each email and notification of `dox_mailer`. |

## What is sent

| Source | What Sentry gets |
| --- | --- |
| An error | An issue with the exception type, the message and the stack trace. It has the method, the URL (secret query values hidden), the tags, the user, the breadcrumbs and the trace of its request. |
| A log line | A Sentry log with the level, the message, the tag (`dox.tag`) and the trace of its request. It is also a breadcrumb. Lines with the tag `error` are skipped, because the issue has them. |
| A request | A transaction named `{method} /{route pattern}`, for example `GET /users/{id}`. It has the status that was sent. An error makes it `internal_error`. |
| A query | A span `db.sql.query` with the SQL text (numbers as `?`), the table and the time. |
| A cache call | A span `cache.get`, `cache.put`, `cache.remove` or `cache.flush`, named after the key. |
| A Redis command | A span `db.redis` named after the command. |
| An outgoing request | A span `http.client` with the method, the URL and the status. |
| A render | A span `view.render` named after the template or the component. |
| An email | A span `mail.send`. A notification is a span `notification.send` with the class names. |
| A job or a task | A transaction of its own, with its queries below it. A job or a task that throws is also an issue. |

A request continues the trace of a `sentry-trace` header, or of a `traceparent` header if there is no `sentry-trace`. A call of `dox_http_client` sends `sentry-trace`, `baggage` and `traceparent`.

## What is never sent

- No request body, no cookie, no session data and no header value.
- No SQL value. The SQL text is sent only for a `SELECT`, `INSERT`, `UPDATE`, `DELETE` or `WITH` statement. Each part of the text must be on a fixed list: names, the quoted names of the query builder, placeholders, numbers (as `?`) and plain operators. Else only the verb of the statement is sent, and `dox.db.query.text_withheld` is true.
- On SQLite, a double-quoted token can be a text: SQLite reads `"abc"` as a text when no column has that name. So the text is sent only when each double-quoted token stands where the query builder of `dox_orm` writes a name: a table, an alias, a list of columns, the left side of a comparison with a placeholder, `NULL` or a list of values on the right, `"a"."id" = "b"."a_id"`, and so on. Everything else is withheld, for example `WHERE "secret" = email`, `WHERE "secret" = 1`, `IN ("abc")`, `max("a", b)`, `PARTITION BY "x"`, `CAST(? AS "x")`, a quoted function name and `IS DISTINCT FROM "x"`. The unqualified `whereColumn('a', 'b')` is withheld. These places stay open, because the query builder writes the same thing and a name and a text look the same: the left side of a comparison with a placeholder (`WHERE "abc" = @p0`) or with `NULL`, the only argument of `sum`, `avg`, `min`, `max`, `date` or `time` (`datetime` is withheld), the list after `SELECT`, the list after `RETURNING` of an `INSERT`, `UPDATE` or `DELETE`, the list after `ORDER BY` or `GROUP BY`, and the name after `AS`.
- A `;` is allowed only at the very end of an SQL text, on each dialect. A text with a second statement (for example `SELECT 1; SET key = hunter2`) is withheld, because only the first word is read.
- No secret query value in a URL. The values of `hiddenQueryKeys` become `REDACTED`. User info and fragments of a URL are taken out.
- No secret part of a cache key. A key with one of `hiddenKeyPrefixes` ends in `REDACTED`. A Redis span has no key and no value.
- No data of a view, a mail (address, subject, body) or a log line (`data`).
- No IP address and no user data, unless you set `sendDefaultPii`.

The message of an exception is sent. Sentry shows it, and it is the main use of an issue. The text of a database error can contain the values of a row. If this is a risk for your app, do not put values in the messages of your errors.

## Sampling

With the default rate of 0, `dox_sentry` sends errors and logs, and no transaction. This costs almost nothing.

A transaction costs time and memory for each request. `tool/bench.dart` measures one request with 3 recorded calls (queries or cache calls), in one process, with no network and no encoding of the envelope. On a laptop, with AOT, it gave these numbers:

| Rate | Time for each request | More than no `dox_sentry` |
| --- | --- | --- |
| off (the body only) | 0.37 µs | none |
| 0 (errors only) | 0.85 µs | 0.5 µs |
| 0.1 (the average of all requests) | 2.8 µs | 2.4 µs |
| 1 | 19 µs | 19 µs |

At rate 0.1, the 10 percent of requests that are sampled pay most of the cost. Sending the envelope, which is encoding and the network, is not in these numbers. For a busy app, set `SENTRY_TRACES_SAMPLE_RATE` to a value from 0.01 to 0.1. Measure your own app.

`dox_sentry` decides the sampling before Sentry builds a transaction. A request that is not sampled builds no tracer. A caller that sends `sentry-trace` or `traceparent` with the sampled flag keeps its decision, if the rate is more than 0.

## Cost

- Sentry bills for events, transactions, spans and logs. Each log line of Dox is a Sentry log. Set `SENTRY_ENABLE_LOGS=false` if you do not want them.
- A request with errors only (rate 0) makes a zone and a small object. The Sentry scope and the trace ID are made only when an error, a tag, a log line or an outgoing call needs them. Each query, cache call and Redis command keeps a small record for the breadcrumbs, at most `maxBreadcrumbs`. Turn a source off with `SentryInstruments` if you do not need it.
- Each isolate has its own Sentry client. `dox_sentry` sends with the native HTTP client of `dox_http_client`. The captures that wait for an upload in an isolate have limits (`maxPendingErrors`, `maxPendingTransactions`, `maxPendingErrorBytes` and `maxPendingTransactionBytes`). Its uploads make no span and carry no trace header.

## Your own data

In a request, use `RequestScope.current` to add data to the events of that request only:

```dart
RequestScope.current?.setTag('plan', 'pro');
RequestScope.current?.setUser(SentryUser(id: '42'));
RequestScope.current?.addBreadcrumb(Breadcrumb(message: 'coupon applied'));
```

Do not use `Sentry.configureScope` for data of one request. The scope of Sentry is shared by all requests of an isolate. If you set data there anyway, for example a breadcrumb at start-up, each event gets it first. The data of the request comes after it, and the user, the tags and the contexts of the request win.

Inside a request, `Sentry.addBreadcrumb` and `scope.addBreadcrumb` put the breadcrumb on the request, not on the shared scope. A breadcrumb that you add outside a request is shared: each later error shows it. A tag, a user or a context that you set with `Sentry.configureScope` inside a request is also shared. Use `RequestScope.current` for it.

`setContext` takes a list of `ContextField` values:

```dart
RequestScope.current?.setContext('order', <ContextField>[
  ContextField('id', '42'),
]);
```

After the response is sent, the scope lets go of the request. An event that comes later (for example from work after the response) has the method of the request, and no URL.

## A change in the `sentry` package

`dox_sentry` uses a small number of members that the `sentry` package marks as internal. They are all in `lib/src/sentry_internals.dart`, and its header lists them. A test of 200 requests at the same time and a weekly CI job with the newest `sentry` show early when a new version of `sentry` breaks one of them.

## Your own cleaning

To remove or change data before it leaves the app, extend `SentryScrubber` and give it to the config:

```dart
class AppScrubber extends SentryScrubber {
  const AppScrubber();

  @override
  SentryEvent? event(SentryEvent event) {
    event.user = null;
    return event;
  }

  @override
  Breadcrumb? breadcrumb(Breadcrumb breadcrumb) =>
      breadcrumb.category == 'cache.get' ? null : breadcrumb;
}

SentryConfig sentryConfig = SentryConfig.fromEnv(scrubber: const AppScrubber());
```

Each method gets one item and gives back the item to send, or `null` to drop it. The methods are `event` (an error), `transaction`, `log` and `breadcrumb`. The breadcrumbs of the sources of `dox_sentry` and the ones that your code adds are all cleaned. A breadcrumb that your code adds is cleaned once, when it is added, on a copy.

If `breadcrumb` throws, only that breadcrumb is dropped, and one line on stderr tells it, at most once a minute. If `event`, `transaction` or `log` throws, the item is dropped, because the SDK fails on the safe side.
