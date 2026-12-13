## 0.0.1

First version.

- New: `SentryProvider` and `SentryConfig`. `dox_sentry` sends the errors, logs, breadcrumbs and traces of a Dox app to Sentry. It is built on the `sentry` package, version 10.8.0 or later in 10.x.
- New: `dox_sentry` is off when there is no DSN or `SENTRY_ENABLED` is `false`. Then it adds no hook, no listener, no zone and no timer, and Sentry does not start.
- New: `SentryConfig.fromEnv()` reads `SENTRY_DSN`, `SENTRY_ENABLED`, `SENTRY_ENVIRONMENT` (default `APP_ENV`), `SENTRY_RELEASE`, `SENTRY_TRACES_SAMPLE_RATE` and `SENTRY_ENABLE_LOGS`. It has a parameter for each other field.
- New: each request has a Sentry scope of its own in a zone (`RequestScope`). An event gets the tags, user, breadcrumbs and trace of its request only. A test with 200 requests at the same time guards this.
- New: each error that Dox reports is a Sentry issue, with the method and the URL of its request. No body, cookie, session or header is sent.
- New: each log line of Dox is a Sentry log and a breadcrumb. The levels are mapped. Lines with the tag `error` are skipped. `SENTRY_ENABLE_LOGS=false` turns this off.
- New: a transaction for each request, named by the route pattern, with the status that was sent. An error makes it `internal_error`. The default `tracesSampleRate` is 0: errors and logs are sent, and no transaction. `dox_sentry` decides the sampling before Sentry builds a transaction.
- New: a span and a breadcrumb for each SQL query, cache call, Redis command, outgoing HTTP request, render, email and notification. A transaction for each job run of `dox_queue` and each task run of `dox_scheduler`, with their errors. `SentryInstruments` turns each source on or off.
- New: a request continues the trace of `sentry-trace` or `traceparent`. A call of `dox_http_client` sends `sentry-trace`, `baggage` and `traceparent`. Needs `dox_http_client` 0.0.8.
- New: the uploads use `DoxSentryHttpClient`, the native client of `dox_http_client`, in the root zone. The uploads make no span, no breadcrumb and carry no trace header.
- New: `dox_sentry` does not send its errors through the queue of the static `Sentry.captureException`, which drops a capture past `maxQueueSize` with no sign (default of the SDK: 30, here 1000). `maxPendingErrors` (default 1000) and `maxPendingTransactions` (default 200) limit the captures that wait for an upload, each with a limit of its own. `maxPendingErrorBytes` and `maxPendingTransactionBytes` (default 64 MiB each) limit their estimated size, each kind with a number of its own. Past a limit a capture is dropped, counted, and one line on stderr tells it, at most once a minute.
- New: secrets stay in the app. The SQL text is sent only for a `SELECT`, `INSERT`, `UPDATE`, `DELETE` or `WITH` statement, and only if each part is on a fixed list. Secret query values in URLs and the secret part of cache keys become `REDACTED`.
- New: at shutdown, `dox_sentry` waits for captures that are not sent, then closes Sentry and flushes the logs. The whole shutdown takes a maximum of `shutdownTimeout` (5 seconds).
- New: the data of a request comes after the shared scope of the isolate on each event: its breadcrumbs follow the shared ones (the newest `maxBreadcrumbs` are kept), and its user and tags win. The header of the error envelope has the trace of the request.
- New: the scope and the trace ID of a request are made when something needs them. A request with no error costs approximately 0.5 microseconds at rate 0. A breadcrumb is a small record until an event needs it. The scope lets go of the `DoxRequest` when the request ends. `RequestScope.setContext` takes a list of `ContextField` values.
- New: a trace header that is not valid is ignored (all-zero IDs, version `ff`, wrong length or characters).
- New: a job that hits the worker timeout ends its transaction with `deadline_exceeded` and is an issue.
- New: on SQLite, a double-quoted token is sent as a name only where a name stands. After an operator, in a list of values or as a function argument it may be a text, so the SQL text is not sent.
- New: an error has the URL of its request (secret query values hidden) also at rate 0 and when the request is not sampled.
- New: `SentryScrubber` and `SentryConfig.scrubber` clean events, transactions, logs and breadcrumbs. `SentryConfig.maxPendingErrors`, `maxPendingTransactions`, `maxPendingErrorBytes` and `maxPendingTransactionBytes` limit the captures that wait.
- New: inside a request, `Sentry.addBreadcrumb` and `scope.addBreadcrumb` go to the request. The contexts of a request win over shared ones. The breadcrumbs of HTTP calls have type `http` with `url`, `method` and `status_code`, and those of notifications have the names. The data is built only when an event takes the breadcrumb.
- New: a `sentry-trace` flag is `1` or `0`; any other value is no flag. The header is trimmed.
- New: on each dialect, a `;` is allowed only at the end of an SQL text. A text with a second statement (`SELECT 1; SET key = hunter2`) is withheld, because only the first word was read.
- New: on SQLite, more places are withheld: `IS DISTINCT FROM "x"`, a comparison with a number on the right, a name that is compared to itself (except `SET "a" = "a" + @n`), a quoted function name, `PARTITION BY "x"`, `CAST(... AS "x")` and a name qualified with a word that is not `excluded`. The places that look the same as the output of the query builder stay open; the README lists them.
- New: a breadcrumb object that your code adds more than once is routed each time by the place where it is added (inside a request, or outside). A scrubber that throws in `breadcrumb` drops only that breadcrumb. A breadcrumb that your code adds is cleaned once, on a copy.
- New: the size of an error is measured. When its event is complete, `dox_sentry` counts the UTF-8 length of the JSON of the event and the bytes of the attachments, against `maxPendingErrorBytes`. For a transaction, the scope fields and the request are measured, and its spans are counted from the length of their texts after the JSON escapes. A span that your code starts is not counted.
- New: an error whose `toString()` throws is still sent, with the type name. A job or a task always ends its transaction and always throws its own error.
- New: on SQLite, `datetime(...)` with a quoted argument is withheld. The list after `RETURNING` is a known limit, like the list after `SELECT`.
- Fix: the copy of a breadcrumb for the scrubber copies nested maps and lists and keeps the fields that the SDK does not know.
- Fix: a breadcrumb with data that points to itself (a cycle) or that is deeper than 32 levels does not throw. The cycle becomes the text `<cycle>`.
- Fix: an error with a `StackTrace` whose `toString()` throws, or with a `hashCode` or `==` that throws, is still sent, with a stand-in.
- Fix: a number with an exponent or a leading dot (`.5e-3`, `1E+10`) is one `?` in the SQL text of a span.
- New: the size of the contexts of a scope is kept and measured again only when a context is set or removed. This keeps the cost of a sampled transaction as before the exact measure. The runtimes that the SDK sets are added up from their texts.
