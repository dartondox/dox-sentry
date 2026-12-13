import 'package:sentry/sentry.dart';

import 'key_mask.dart';
import 'pending_captures.dart';
import 'sentry_config.dart';
import 'url_mask.dart';

/// What the parts of dox_sentry in one isolate share: the hub, the options
/// of the SDK, the config, the masks and the captures that wait. The
/// provider makes it in `setup()`; it is passed to each part (no global).
class SentryHost {
  SentryHost({required this.hub, required this.options, required this.config})
    : urlMask = UrlMask(config.hiddenQueryKeys),
      keyMask = KeyMask(config.hiddenKeyPrefixes);

  final HubAdapter hub;
  final SentryOptions options;
  final SentryConfig config;
  final UrlMask urlMask;
  final KeyMask keyMask;
  late final PendingCaptures pending = PendingCaptures(
    maxErrors: config.maxPendingErrors,
    maxTransactions: config.maxPendingTransactions,
    maxErrorBytes: config.maxPendingErrorBytes,
    maxTransactionBytes: config.maxPendingTransactionBytes,
  );
}
