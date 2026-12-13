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
  /// part, the `sdk` field once ([sdkBytes]), and the texts that the SDK
  /// writes from its options (release, environment, dist, server name),
  /// each twice: once in the body and once in the header of the envelope.
  /// Made again when one of them changes: the options are compared by
  /// identity, and the `sdk` by its object and the counts of its packages
  /// and integrations.
  int envelopeBase() {
    SentryOptions o = options;
    SdkVersion sdk = o.sdk;
    if (!identical(o.release, _release) ||
        !identical(o.environment, _environment) ||
        !identical(o.dist, _dist) ||
        !identical(o.serverName, _serverName) ||
        !identical(sdk, _sdk) ||
        !identical(sdk.name, _sdkName) ||
        !identical(sdk.version, _sdkVersion) ||
        sdk.packages.length != _packages ||
        sdk.integrations.length != _integrations) {
      _release = o.release;
      _environment = o.environment;
      _dist = o.dist;
      _serverName = o.serverName;
      _sdk = sdk;
      _sdkName = sdk.name;
      _sdkVersion = sdk.version;
      _packages = sdk.packages.length;
      _integrations = sdk.integrations.length;
      _sdkBytes =
          SizeEstimate.jsonBytes(sdk.toJson()) ??
          SizeEstimate.unknownAttachment;
      _base =
          SizeEstimate.envelopeFixed +
          _sdkBytes +
          2 *
              (SizeEstimate.jsonText(_release ?? '') +
                  SizeEstimate.jsonText(_environment ?? '') +
                  SizeEstimate.jsonText(_dist ?? '') +
                  SizeEstimate.jsonText(_serverName ?? ''));
    }
    return _base;
  }

  /// the bytes of the `sdk` field (valid after [envelopeBase])
  int get sdkBytes => _sdkBytes;

  String? _release;
  String? _environment;
  String? _dist;
  String? _serverName;
  SdkVersion? _sdk;
  String? _sdkName;
  String? _sdkVersion;
  int _packages = -1;
  int _integrations = -1;
  int _sdkBytes = 0;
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
