import 'package:sentry/sentry.dart';

import 'key_mask.dart';
import 'pending_captures.dart';
import 'scope_changes.dart';
import 'sentry_config.dart';
import 'size_estimate.dart';
import 'url_mask.dart';

/// What the parts of dox_sentry in one isolate share: the hub, the options
/// of the SDK, the config, the masks and the captures that wait. The
/// provider makes it in `setup()`; it is passed to each part (no global).
class SentryHost {
  SentryHost({
    required this.hub,
    required this.options,
    required this.config,
    ScopeChanges? changes,
  }) : changes = changes ?? ScopeChanges(),
       urlMask = UrlMask(config.hiddenQueryKeys),
       keyMask = KeyMask(config.hiddenKeyPrefixes);

  /// The bytes of the envelope that do not depend on the event: a fixed
  /// part, and the texts that the SDK writes from its options in the body
  /// and in the header of the envelope (release, environment, dist, server
  /// name, twice each), and its `sdk` field. Made again only when one of
  /// them changes.
  int envelopeBase() {
    SentryOptions o = options;
    if (!identical(o.release, _release) ||
        !identical(o.environment, _environment) ||
        !identical(o.dist, _dist) ||
        !identical(o.serverName, _serverName) ||
        o.sdk.packages.length != _packages) {
      _release = o.release;
      _environment = o.environment;
      _dist = o.dist;
      _serverName = o.serverName;
      _packages = o.sdk.packages.length;
      _base =
          SizeEstimate.envelopeFixed +
          (SizeEstimate.jsonBytes(o.sdk.toJson()) ??
              SizeEstimate.unknownAttachment) +
          2 *
              (SizeEstimate.jsonText(_release ?? '') +
                  SizeEstimate.jsonText(_environment ?? '') +
                  SizeEstimate.jsonText(_dist ?? '') +
                  SizeEstimate.jsonText(_serverName ?? ''));
    }
    return _base;
  }

  String? _release;
  String? _environment;
  String? _dist;
  String? _serverName;
  int _packages = -1;
  int _base = 0;

  final HubAdapter hub;
  final SentryOptions options;
  final SentryConfig config;
  final UrlMask urlMask;
  final KeyMask keyMask;
  final ScopeChanges changes;
  late final ContextSizes contextSizes = ContextSizes(changes);
  late final PendingCaptures pending = PendingCaptures(
    maxErrors: config.maxPendingErrors,
    maxTransactions: config.maxPendingTransactions,
    maxErrorBytes: config.maxPendingErrorBytes,
    maxTransactionBytes: config.maxPendingTransactionBytes,
  );
}
