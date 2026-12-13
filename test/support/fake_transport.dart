import 'dart:convert';

import 'package:sentry/sentry.dart';

/// A transport that keeps what the SDK sends: events, transactions and
/// the items of the log envelopes.
class FakeTransport implements Transport {
  final List<SentryEvent> events = <SentryEvent>[];
  final List<SentryTransaction> transactions = <SentryTransaction>[];
  final List<Map<String, Object?>> logs = <Map<String, Object?>>[];
  int envelopes = 0;

  @override
  Future<SentryId?> send(SentryEnvelope envelope) async {
    envelopes++;
    for (SentryEnvelopeItem item in envelope.items) {
      List<int> data = await item.dataFactory();
      Object? o = item.originalObject;
      if (o is SentryTransaction) {
        transactions.add(o);
      } else if (o is SentryEvent) {
        events.add(o);
      } else if (item.header.type == 'log') {
        Map<String, Object?> m =
            json.decode(utf8.decode(data)) as Map<String, Object?>;
        for (Object? l in m['items'] as List<Object?>) {
          logs.add(l as Map<String, Object?>);
        }
      }
    }
    return SentryId.newId();
  }

  void clear() {
    events.clear();
    transactions.clear();
    logs.clear();
  }
}
