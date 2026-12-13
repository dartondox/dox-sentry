// The size of the contexts of a transaction is cached; a change of a
// context must still be counted.
import 'dart:async';
import 'dart:convert';

import 'package:dox_sentry/dox_sentry.dart';
import 'package:dox_sentry/src/sentry_provider.dart' show SentryProviderHost;
import 'package:dox_sentry/src/pending_captures.dart';
import 'package:dox_sentry/src/transaction_runner.dart';
import 'package:sentry/sentry.dart';
import 'package:test/test.dart';

import 'review2_test.dart' show HangTransport;
import 'support/harness.dart';

int utf8Json(Object? json) => utf8.encode(jsonEncode(json)).length;

/// the bytes that [count] transactions of a provider count, one after the
/// other, with the change that [change] makes before each one ends
Future<List<(int, int)>> run(
  List<FutureOr<void> Function(SentryProvider, RequestScope)> changes,
) async {
  HangTransport t = HangTransport();
  SentryProvider p = SentryProvider(testConfig(t));
  await p.setup();
  TransactionRunner runner = TransactionRunner(p.host!);
  List<int> counted = <int>[];
  int before = 0;
  for (FutureOr<void> Function(SentryProvider, RequestScope) change
      in changes) {
    RequestScope rs = runner.begin(
      name: 'GET /x',
      operation: 'http.server',
      source: SentryTransactionNameSource.route,
    );
    await rs.run(() async {
      await change(p, rs);
      runner.end(rs, httpStatus: 200);
    });
    int now = p.host!.pending.bytesOf(CaptureKind.transaction);
    counted.add(now - before);
    before = now;
  }
  await Future<void>.delayed(const Duration(milliseconds: 30));
  t.gate.complete();
  await p.shutdown();
  await Sentry.configureScope((Scope s) async {
    await s.removeContexts('big');
  });
  expect(t.transactions, hasLength(changes.length));
  // the transactions come in the order that they ended
  return <(int, int)>[
    for (int i = 0; i < changes.length; i++)
      (counted[i], utf8Json(t.transactions[i].toJson())),
  ];
}

void main() {
  test(
    'a context set on the request scope in the middle of the request',
    () async {
      List<(int, int)> results = await run(
        <FutureOr<void> Function(SentryProvider, RequestScope)>[
          (SentryProvider p, RequestScope rs) {},
          (SentryProvider p, RequestScope rs) {
            rs.setContext('big', <ContextField>[
              ContextField('a', 'x' * 500000),
            ]);
          },
          (SentryProvider p, RequestScope rs) async {
            // set on the scope itself, and told to the observer later
            await rs.scope.setContexts('big', <String, String>{
              'a': 'é' * 300000,
            });
          },
          (SentryProvider p, RequestScope rs) {},
        ],
      );
      for (var (int counted, int real) in results) {
        expect(counted, greaterThanOrEqualTo(real));
      }
      // the later one has no big context any more: the count went down again
      expect(results[3].$1, lessThan(100000));
      expect(results[1].$1, greaterThan(500000));
    },
  );

  test('a context set on the shared scope between two transactions', () async {
    List<(int, int)> results = await run(
      <FutureOr<void> Function(SentryProvider, RequestScope)>[
        (SentryProvider p, RequestScope rs) {},
        (SentryProvider p, RequestScope rs) async {
          await Sentry.configureScope(
            (Scope s) =>
                s.setContexts('big', <String, String>{'a': 'x' * 700000}),
          );
        },
        (SentryProvider p, RequestScope rs) {},
        (SentryProvider p, RequestScope rs) async {
          await Sentry.configureScope((Scope s) => s.removeContexts('big'));
        },
      ],
    );
    for (var (int counted, int real) in results) {
      expect(counted, greaterThanOrEqualTo(real));
    }
    expect(results[1].$1, greaterThan(700000));
    expect(results[2].$1, greaterThan(700000), reason: 'still set');
    expect(results[3].$1, lessThan(100000), reason: 'removed');
  });

  test(
    'a request with no change does not pay for the contexts again',
    () async {
      HangTransport t = HangTransport();
      SentryProvider p = SentryProvider(testConfig(t));
      await p.setup();
      TransactionRunner runner = TransactionRunner(p.host!);
      int versionBefore = p.host!.changes.contexts;
      for (int i = 0; i < 5; i++) {
        RequestScope rs = runner.begin(
          name: 'GET /x',
          operation: 'http.server',
          source: SentryTransactionNameSource.route,
        );
        rs.run(() => runner.end(rs, httpStatus: 200));
      }
      // the counter does not move without a change of a context
      expect(p.host!.changes.contexts, versionBefore);
      t.gate.complete();
      await p.shutdown();
    },
  );
}
