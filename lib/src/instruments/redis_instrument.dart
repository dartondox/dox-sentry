import 'package:ioredis/ioredis.dart';

import 'instrument.dart';
import 'span_recorder.dart';

/// A span `db.redis` for each Redis command of ioredis. Only the command
/// name is sent: no key, no value. Uses `RedisConnection.commandListener`,
/// which gives the time.
///
/// The listener has one slot. The wrapper goes in once per isolate and
/// always calls the listener that was there before; it stays after [stop]
/// and then only calls that one. A new wrapper goes in only when the slot
/// was emptied.
class RedisInstrument extends Instrument {
  RedisInstrument();

  static const SpanRecorder _recorder = SpanRecorder();

  /// the started instrument of this isolate
  static RedisInstrument? _active;

  static bool _put = false;

  @override
  void start() {
    _active = this;
    if (_put && RedisConnection.commandListener != null) return;
    _put = true;
    RedisCommandListener? previous = RedisConnection.commandListener;
    RedisConnection.commandListener = (List<Object> command, Duration time) {
      previous?.call(command, time);
      _active?._onCommand(command, time);
    };
  }

  @override
  void stop() {
    if (identical(_active, this)) _active = null;
  }

  void _onCommand(List<Object> command, Duration elapsed) {
    if (command.isEmpty) return;
    // as the app gave it, no change of case
    String name = '${command.first}';
    _recorder.record(
      operation: 'db.redis',
      description: name,
      elapsed: elapsed,
      data: () => <String, Object>{'db.system': 'redis', 'db.operation': name},
    );
  }
}
