import 'package:dox_queue/dox_queue.dart';
import 'package:sentry/sentry.dart';

import '../error_bridge.dart';
import '../request_scope.dart';
import '../transaction_runner.dart';
import 'instrument.dart';

/// A transaction `queue.process` for each run of a job of dox_queue, as
/// the root of a new trace with its own sample decision, so the queries of
/// the job sit below it. It is named after the job. A job that throws is
/// an issue (with the job as context) and the transaction is
/// `internal_error`; the error goes on as it was. Uses
/// `JobMiddleware.global` and `QueueEvent` of the `processing` step (for
/// the queue, the id and the try). A job run with `dispatchSync()` has no
/// such step: it gets the queue of its class and try 1.
class JobInstrument extends Instrument {
  JobInstrument(TransactionRunner runner, ErrorBridge errors)
    : _middleware = _JobTransactions(runner, errors);

  final _JobTransactions _middleware;

  @override
  void start() {
    if (!JobMiddleware.global.contains(_middleware)) {
      JobMiddleware.global.add(_middleware);
    }
    QueueEvent.removeListener(QueueEventType.processing, _onProcessing);
    QueueEvent.listen(QueueEventType.processing, _onProcessing);
  }

  @override
  void stop() {
    JobMiddleware.global.remove(_middleware);
    QueueEvent.removeListener(QueueEventType.processing, _onProcessing);
  }

  static void _onProcessing(QueueEvent e) {
    DoxJob? job = e.job;
    if (job != null) _JobTransactions.info[job] = e;
  }
}

class _JobTransactions extends JobMiddleware {
  _JobTransactions(this._runner, this._errors);

  final TransactionRunner _runner;
  final ErrorBridge _errors;

  /// the `processing` event of each job that a worker runs now
  static final Expando<QueueEvent> info = Expando<QueueEvent>('dox_sentry job');

  @override
  Future<void> handle(DoxJob job, JobNext next) {
    QueueEvent? event = info[job];
    info[job] = null;
    String queue = event?.queue ?? job.queue;
    String name = event?.name ?? '${job.runtimeType}';
    int attempt = event == null ? 1 : event.attempts;
    RequestScope rs = _runner.begin(
      name: name,
      operation: 'queue.process',
      source: SentryTransactionNameSource.task,
    );
    rs.setContext('job', <String, String>{
      'name': name,
      'queue': queue,
      'attempt': '$attempt',
    });
    return rs.run(() async {
      try {
        await next();
      } catch (error, stack) {
        _errors.capture(error, stack);
        rethrow;
      } finally {
        ISentrySpan? span = rs.span;
        if (span != null) {
          span.setData('messaging.system', 'dox_queue');
          span.setData('messaging.destination.name', queue);
          String? id = event?.id;
          if (id != null) span.setData('messaging.message.id', id);
          span.setData('dox.job.attempt', attempt);
        }
        _runner.end(rs);
      }
    });
  }
}
