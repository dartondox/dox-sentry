// Tests of the seventh QA round (a few of its checks follow the ticket and
// the size in the eighth round: see review9_test.dart).
import 'dart:async';
import 'dart:convert';

import 'package:dox_http_client/dox_http_client.dart';
import 'package:dox_sentry/dox_sentry.dart';
import 'package:dox_sentry/src/sentry_provider.dart' show SentryProviderHost;
import 'package:dox_sentry/src/error_bridge.dart';
import 'package:dox_sentry/src/instruments/http_client_instrument.dart';
import 'package:dox_sentry/src/pending_captures.dart';
import 'package:dox_sentry/src/sentry_host.dart';
import 'package:dox_sentry/src/size_estimate.dart';
import 'package:dox_sentry/src/transaction_runner.dart';
import 'package:sentry/sentry.dart';
import 'package:test/test.dart';

import 'review2_test.dart' show HangTransport;
import 'support/fake_transport.dart';
import 'support/harness.dart';

/// a small `toJson()` and a long `toString()`: the SDK writes `toString()`
class Order {
  Map<String, Object> toJson() => <String, Object>{'id': 1};

  @override
  String toString() => 'Order(${'x' * 200000})';
}

/// what the SDK writes: an object that JSON can not write is its toString()
int sdkBytes(Object? json) =>
    utf8.encode(jsonEncode(json, toEncodable: (Object? o) => '$o')).length;

/// holds the events of errors; a message goes at once
class HangErrors extends FakeTransport {
  final Completer<void> gate = Completer<void>();

  @override
  Future<SentryId?> send(SentryEnvelope envelope) async {
    bool error = envelope.items.any(
      (SentryEnvelopeItem i) =>
          i.originalObject is SentryEvent &&
          (i.originalObject as SentryEvent).throwable != null,
    );
    if (error) await gate.future;
    return super.send(envelope);
  }
}

class AwaitingInner implements EventProcessor {
  bool once = false;

  @override
  Future<SentryEvent?> apply(SentryEvent event, Hint hint) async {
    if (!once) {
      once = true;
      await Sentry.captureMessage('inner');
    }
    return event;
  }
}

class CountingMask extends UrlMask {
  int calls = 0;

  @override
  String url(String text) {
    calls++;
    return super.url(text);
  }
}

class CountingHost extends SentryHost {
  CountingHost(SentryHost real)
    : super(hub: real.hub, options: real.options, config: real.config);

  final CountingMask counting = CountingMask();

  @override
  UrlMask get urlMask => counting;
}

Future<void> cleanShared() async {
  await Sentry.configureScope((Scope s) async {
    await s.clearBreadcrumbs();
    await s.setUser(null);
    await s.removeContexts('big');
    // ignore: deprecated_member_use
    await s.removeExtra('o');
  });
}

void main() {
  group('the size is what the SDK writes: toString(), never toJson()', () {
    test('unit', () {
      Map<String, Object?> json = <String, Object?>{
        'extra': <String, Object?>{'o': Order()},
      };
      expect(SizeEstimate.jsonBytes(json)!, sdkBytes(json));
      expect(SizeEstimate.jsonBytes(json)!, greaterThan(200000));
    });

    Future<void> errorCase(FutureOr<void> Function() setUp) async {
      HangTransport t = HangTransport();
      SentryProvider p = SentryProvider(testConfig(t, rate: 0));
      await p.setup();
      await setUp();
      ErrorBridge(p.host!).capture(StateError('x'), StackTrace.current);
      await Future<void>.delayed(const Duration(milliseconds: 150));
      int counted = p.host!.pending.bytesOf(CaptureKind.error);
      t.gate.complete();
      await p.shutdown();
      await cleanShared();
      expect(t.events, hasLength(1));
      int real = sdkBytes(t.events.single.toJson());
      expect(counted, greaterThanOrEqualTo(real));
      expect(counted, lessThan(real + 10000));
    }

    test('an error with an Order in the shared extra', () async {
      await errorCase(
        // ignore: deprecated_member_use
        () => Sentry.configureScope((Scope s) => s.setExtra('o', Order())),
      );
    });

    test('an error with an Order in a shared breadcrumb', () async {
      await errorCase(
        () => Sentry.addBreadcrumb(
          Breadcrumb(message: 'b', data: <String, dynamic>{'o': Order()}),
        ),
      );
    });

    test('an error with an Order in the data of the shared user', () async {
      await errorCase(
        () => Sentry.configureScope(
          (Scope s) => s.setUser(
            SentryUser(id: '1', data: <String, dynamic>{'o': Order()}),
          ),
        ),
      );
    });

    test('an error with an Order in a shared context', () async {
      await errorCase(
        () => Sentry.configureScope(
          (Scope s) => s.setContexts('big', <String, Object>{'o': Order()}),
        ),
      );
    });

    Future<void> transactionCase(
      Future<void> Function(RequestScope rs) change,
    ) async {
      HangTransport t = HangTransport();
      SentryProvider p = SentryProvider(testConfig(t));
      await p.setup();
      TransactionRunner runner = TransactionRunner(p.host!);
      RequestScope rs = runner.begin(
        name: 'GET /x',
        operation: 'http.server',
        source: SentryTransactionNameSource.route,
      );
      await rs.run(() async {
        await change(rs);
        runner.end(rs, httpStatus: 200);
      });
      int counted = p.host!.pending.bytesOf(CaptureKind.transaction);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      t.gate.complete();
      await p.shutdown();
      await cleanShared();
      int real = sdkBytes(t.transactions.single.toJson());
      expect(counted, greaterThanOrEqualTo(real));
      expect(counted, lessThan(real + 10000));
    }

    test('a transaction with an Order in a shared extra', () async {
      await transactionCase((RequestScope rs) async {
        // ignore: deprecated_member_use
        await Sentry.configureScope((Scope s) => s.setExtra('o', Order()));
      });
    });

    test('a transaction with an Order in the user of the request', () async {
      await transactionCase((RequestScope rs) async {
        rs.setUser(SentryUser(id: '1', data: <String, dynamic>{'o': Order()}));
      });
    });

    test('a transaction with an Order in a context of the request', () async {
      await transactionCase((RequestScope rs) async {
        await rs.scope.setContexts('big', <String, Object>{'o': Order()});
      });
    });
  });

  test(
    'an awaited inner capture does not take the ticket of the outer',
    () async {
      HangErrors t = HangErrors();
      SentryProvider p = SentryProvider(testConfig(t, rate: 0));
      await p.setup();
      await Sentry.configureScope(
        (Scope s) => s.addEventProcessor(AwaitingInner()),
      );
      ErrorBridge(p.host!)
          .capture(StateError('outer ${'y' * 300000}'), StackTrace.current);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      int counted = p.host!.pending.bytesOf(CaptureKind.error);
      t.gate.complete();
      await p.shutdown();
      expect(
        counted,
        greaterThan(300000),
        reason: 'the outer error is counted',
      );
      expect(t.events, hasLength(2));
      expect(p.host?.pending.bytes ?? 0, 0);
    },
  );

  group('the masked URL of an outgoing call is made once', () {
    Future<int> calls({required bool sampled}) async {
      FakeTransport t = FakeTransport();
      SentryProvider p = SentryProvider(testConfig(t, rate: sampled ? 1 : 0));
      await p.setup();
      CountingHost host = CountingHost(p.host!);
      HttpClientInstrument instrument = HttpClientInstrument(host)..start();
      TransactionRunner runner = TransactionRunner(host);
      RequestScope rs = runner.begin(
        name: 'GET /x',
        operation: 'http.server',
        source: SentryTransactionNameSource.route,
      );
      Uri url = Uri.parse('http://127.0.0.1:1/x?token=abc&page=1');
      rs.run(() {
        Map<String, String>? headers = DoxHttpClient.requestHeaders!(
          'GET',
          url,
          null,
        );
        DoxHttpClient.requestListener!(
          'GET',
          url,
          headers ?? <String, String>{},
          null,
          Duration.zero,
        );
      });
      instrument.stop();
      await p.shutdown();
      return host.counting.calls;
    }

    test('a request that is not sampled', () async {
      expect(await calls(sampled: false), 1);
    });

    test('a sampled request', () async {
      expect(await calls(sampled: true), 1);
    });
  });
}
