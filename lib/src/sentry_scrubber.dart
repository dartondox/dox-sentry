import 'package:sentry/sentry.dart';

/// Your own cleaning of what dox_sentry sends. Extend it and give it to
/// `SentryConfig(scrubber: ...)`. Each method gets one item and gives back
/// the item to send (the same object, changed, is fine), or null to drop
/// it. The default of each method sends the item as it is.
/// ```
/// class AppScrubber extends SentryScrubber {
///   const AppScrubber();
///
///   @override
///   SentryEvent? event(SentryEvent event) {
///     event.user = null;
///     return event;
///   }
///
///   @override
///   Breadcrumb? breadcrumb(Breadcrumb breadcrumb) =>
///       breadcrumb.category == 'cache.get' ? null : breadcrumb;
/// }
/// ```
/// It runs on each event (an error), each transaction, each Sentry log and
/// each breadcrumb: the ones that the sources of dox_sentry make, and the
/// ones that your code adds, also with `Sentry.addBreadcrumb`.
class SentryScrubber {
  const SentryScrubber();

  /// an error, just before it is sent
  SentryEvent? event(SentryEvent event) => event;

  /// a transaction, with its spans, just before it is sent
  SentryTransaction? transaction(SentryTransaction transaction) => transaction;

  /// a Sentry log, just before it is sent
  SentryLog? log(SentryLog log) => log;

  /// a breadcrumb, when an event or a request takes it
  Breadcrumb? breadcrumb(Breadcrumb breadcrumb) => breadcrumb;
}
