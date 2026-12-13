import 'package:dox_core/dox_core.dart';
import 'package:sentry/sentry.dart';

import 'request_scope.dart';

/// Sends the Dox log lines to Sentry Logs, and to the request as
/// breadcrumbs. It is the listener of `Logger.listen`.
///
/// A line with the tag `error` is skipped: Dox writes it for an error that
/// is an issue already. The `data` argument of the line is never sent.
class LogBridge {
  const LogBridge();

  /// the tag of the lines that Dox writes for each reported error
  static const String errorTag = 'error';

  void onLog(LogEvent event) {
    if (event.tag == errorTag) return;
    String message = '${event.message}';
    RequestScope? rs = RequestScope.current;
    rs?.addBreadcrumb(
      Breadcrumb(
        message: message,
        category: event.tag,
        level: breadcrumbLevel(event.level),
      ),
    );
    Map<String, SentryAttribute> attributes = <String, SentryAttribute>{
      'dox.tag': SentryAttribute.string(event.tag),
    };
    SentryLogger logger = Sentry.logger;
    switch (logLevel(event.level)) {
      case SentryLogLevel.trace:
        logger.trace(message, attributes: attributes);
      case SentryLogLevel.debug:
        logger.debug(message, attributes: attributes);
      case SentryLogLevel.info:
        logger.info(message, attributes: attributes);
      case SentryLogLevel.warn:
        logger.warn(message, attributes: attributes);
      case SentryLogLevel.error:
        logger.error(message, attributes: attributes);
      case SentryLogLevel.fatal:
        logger.fatal(message, attributes: attributes);
    }
  }

  /// The Sentry level of a Dox level (`debug`, `info`, `success`, `warn`,
  /// `warning`, `danger`, `error`). An unknown level is `info`.
  static SentryLogLevel logLevel(String level) => switch (level) {
    'debug' => SentryLogLevel.debug,
    'warn' || 'warning' => SentryLogLevel.warn,
    'danger' || 'error' => SentryLogLevel.error,
    _ => SentryLogLevel.info,
  };

  static SentryLevel breadcrumbLevel(String level) => switch (level) {
    'debug' => SentryLevel.debug,
    'warn' || 'warning' => SentryLevel.warning,
    'danger' || 'error' => SentryLevel.error,
    _ => SentryLevel.info,
  };
}
