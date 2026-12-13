import 'package:meta/meta.dart';
import 'package:dox_mailer/dox_mailer.dart'
    show
        Mail,
        Notification,
        NotificationChannel,
        NotificationListener,
        SentMessage;

import 'instrument.dart';
import 'span_recorder.dart';

/// A span `mail.send` for each email of dox_mailer, and
/// `notification.send` for each notification on each channel. No address,
/// subject or body is sent; a notification has the class names of the
/// notification and the channel. A failed notification is an error span.
///
/// Uses `Mail.onSent` and `Notification.sentListener`. `Mail.onSent` can
/// not be removed and a mail provider may clear it in its own `setup()`, so
/// it is added in [start] and again in [boot]; each email makes one span.
/// `Notification.sentListener` has one slot, kept as in `RedisInstrument`.
class MailInstrument extends Instrument {
  MailInstrument();

  static const SpanRecorder _recorder = SpanRecorder();

  static MailInstrument? _active;

  static bool _notificationPut = false;

  /// the emails that have a span already
  static final Expando<bool> _seen = Expando<bool>('dox_sentry mail');

  /// the hook of `start()` and the hook of `boot()` go into the list of
  /// `Mail` once for each isolate, not once for each `setup()`: the list
  /// has no remove
  static bool _startHooked = false;
  static bool _bootHooked = false;

  /// how often `Mail` called the hook, for tests
  @visibleForTesting
  static int hookCalls = 0;

  /// Forgets that the hooks are in `Mail`, for a test that calls
  /// `Mail.clearHooks()`.
  @visibleForTesting
  static void forgetHooks() {
    _startHooked = false;
    _bootHooked = false;
  }

  @override
  void start() {
    _active = this;
    if (!_startHooked) {
      _startHooked = true;
      Mail.onSent(_onSent);
    }
    if (!_notificationPut || Notification.sentListener == null) {
      _notificationPut = true;
      NotificationListener? previous = Notification.sentListener;
      Notification.sentListener =
          (Object who, Notification n, NotificationChannel c, Object? error) {
            previous?.call(who, n, c, error);
            _active?._onNotification(n, c, error);
          };
    }
  }

  @override
  void boot() {
    if (_bootHooked) return;
    _bootHooked = true;
    Mail.onSent(_onSent);
  }

  @override
  void stop() {
    if (identical(_active, this)) _active = null;
  }

  static void _onSent(SentMessage sent) {
    hookCalls++;
    if (_active == null || _seen[sent] == true) return;
    _seen[sent] = true;
    _recorder.record(operation: 'mail.send', description: 'mail send');
  }

  void _onNotification(
    Notification notification,
    NotificationChannel channel,
    Object? error,
  ) {
    String name = '${notification.runtimeType}';
    String channelName = '${channel.runtimeType}';
    _recorder.record(
      operation: 'notification.send',
      description: '$name via $channelName',
      failed: error != null,
      crumbData: () => <String, Object>{
        'notification': name,
        'channel': channelName,
      },
      data: () => <String, Object>{
        'dox.notification.name': name,
        'dox.notification.channel': channelName,
        if (error != null) 'error.type': '${error.runtimeType}',
      },
    );
  }
}
