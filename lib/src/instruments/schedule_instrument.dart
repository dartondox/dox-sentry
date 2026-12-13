import 'package:dox_scheduler/dox_scheduler.dart';
import 'package:sentry/sentry.dart';

import '../error_bridge.dart';
import '../request_scope.dart';
import '../transaction_runner.dart';
import 'instrument.dart';

/// A transaction `schedule.run` for each run of a task of dox_scheduler,
/// named after the task, as the root of a new trace with its own sample
/// decision, so the queries of the task sit below it. A failed run is
/// `internal_error`, and an error that the task threw is an issue. A run
/// that a filter or a lock skipped sends nothing.
///
/// Uses `Scheduler.around` (one slot, kept as in `RedisInstrument`) and a
/// failure hook on each task.
class ScheduleInstrument extends Instrument {
  ScheduleInstrument(this._runner, this._errors);

  final TransactionRunner _runner;
  final ErrorBridge _errors;

  static ScheduleInstrument? _active;

  static bool _put = false;

  /// the tasks that have the failure hook
  static final Expando<bool> _hooked = Expando<bool>('dox_sentry task');

  @override
  void start() {
    _active = this;
    if (_put && Scheduler.around != null) return;
    _put = true;
    TaskAround? previous = Scheduler.around;
    Scheduler.around = (ScheduledTask task, TaskRun run) {
      TaskRun inner = previous == null ? run : () => previous(task, run);
      ScheduleInstrument? active = _active;
      return active == null ? inner() : active._around(task, inner);
    };
  }

  @override
  void stop() {
    if (identical(_active, this)) _active = null;
  }

  Future<TaskOutcome> _around(ScheduledTask task, TaskRun run) {
    if (_hooked[task] != true) {
      _hooked[task] = true;
      task.failureHooks.add(_failed);
    }
    RequestScope rs = _runner.begin(
      name: task.name,
      operation: 'schedule.run',
      source: SentryTransactionNameSource.task,
    );
    rs.setContext('task', <ContextField>[ContextField('name', task.name)]);
    return rs.run(() async {
      TaskOutcome? outcome;
      try {
        outcome = await run();
        return outcome;
      } catch (error, stack) {
        _errors.capture(error, stack);
        rethrow;
      } finally {
        // a skipped run is not sent: a transaction that is not finished
        // goes nowhere
        if (outcome != TaskOutcome.skipped) {
          TaskOutcome done = outcome ?? TaskOutcome.failed;
          try {
            rs.span?.setData('dox.schedule.outcome', done.name);
            if (done == TaskOutcome.failed) rs.failed = true;
          } finally {
            _runner.end(rs);
          }
        }
      }
    });
  }

  /// the failure hook of a task: it runs in the zone of the run
  static void _failed(Object error, StackTrace stack) {
    _active?._errors.capture(error, stack);
  }
}
