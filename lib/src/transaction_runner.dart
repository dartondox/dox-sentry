import 'dart:math';

import 'package:dox_core/dox_core.dart' show DoxRequest;
import 'package:sentry/sentry.dart';

import 'incoming_trace.dart';
import 'pending_captures.dart';
import 'size_estimate.dart';
import 'request_scope.dart';
import 'sentry_internals.dart';
import 'sentry_host.dart';

/// Starts the scope and the transaction of a request, a job or a task, and
/// ends them. dox_sentry decides the sampling here, before Sentry builds
/// anything: a request that is not sampled builds no tracer.
class TransactionRunner {
  TransactionRunner(this._runtime, [this._internals = const SentryInternals()]);

  final SentryHost _runtime;
  final SentryInternals _internals;

  static final Random _random = Random();

  /// The scope of a new run. When it is sampled it has a transaction
  /// ([RequestScope.span]); else it has the trace only. Rate 0 never makes
  /// a transaction. [incoming] is the trace of the caller. The caller runs
  /// its work with [RequestScope.run] and calls [end].
  RequestScope begin({
    required String name,
    required String operation,
    required SentryTransactionNameSource source,
    IncomingTrace? incoming,
    DoxRequest? request,
  }) {
    SentryOptions options = _runtime.options;
    double rate = _runtime.config.tracesSampleRate;
    SentryTraceHeader? parent = incoming?.header;
    double rand = rate > 0 ? _random.nextDouble() : 0;
    // rate 0: no transaction, also under a sampled caller; the flag of the
    // caller still goes on in the headers of our calls
    bool sampled = rate > 0 && (parent?.sampled ?? rand < rate);
    // the scope itself is made when something needs it: with rate 0 a
    // request that has no error and no outgoing call never makes one
    RequestScope rs = RequestScope(
      options,
      request: request,
      incomingTraceId: parent?.traceId,
      sampled: rate > 0 ? sampled : parent?.sampled,
      sampleRand: rate > 0 ? rand : null,
      // an error of a request that is not sampled has this name too
      name: name,
      scrubber: _runtime.config.scrubber,
    )..attachChanges(_runtime.changes);
    rs.baggage = incoming?.baggage;
    if (!sampled) return rs;
    SentryTransactionContext context = parent == null
        ? SentryTransactionContext(
            name,
            operation,
            transactionNameSource: source,
          )
        : SentryTransactionContext.fromSentryTrace(
            name,
            operation,
            parent,
            baggage: incoming?.baggage,
            options: options,
            transactionNameSource: source,
          );
    context.samplingDecision = SentryTracesSamplingDecision(
      true,
      sampleRate: rate,
      sampleRand: rand,
    );
    rs.span = _internals.startTransaction(_runtime.hub, rs.scope, context);
    return rs;
  }

  /// The size of the transaction of [rs] that is known when it ends, in
  /// bytes. The root: what the options write (release, ..., the `sdk` field
  /// once, as the base has it, and once more, as the envelope has it twice),
  /// the name (also in the header of the envelope), and the trace context.
  /// Then the spans that were counted when they were made, the fields of
  /// the scopes and the request (measured now), and the attachments that a
  /// transaction sends.
  static int sizeOf(SentryHost host, RequestScope rs) {
    Scope shared = host.hub.scope;
    return host.envelopeBase() +
        host.sdkBytes +
        2 * SizeEstimate.jsonText(rs.name ?? '') +
        1024 +
        rs.spanBytes +
        rs.fieldBytes(host.urlMask, host.contextSizes) +
        SizeEstimate.scopeFieldBytes(shared) +
        host.contextSizes.shared(shared, SizeEstimate.contextBytes) +
        SizeEstimate.transactionAttachmentBytes(shared);
  }

  /// Ends the transaction of [rs]: the status, then the send. Call it
  /// inside the zone of [rs], so the transaction gets the scope of the
  /// request. An error that was captured in the run makes `internal_error`.
  void end(RequestScope rs, {int? httpStatus, SpanStatus? status}) {
    ISentrySpan? tx = rs.span;
    // the span stays on the scope: an error that is still being built
    // links to it
    if (rs.ended) return;
    rs.ended = true;
    // the request is not kept by a send that is still going; a sampled
    // request builds its data now, for its transaction
    rs.releaseRequest(_runtime.urlMask, keepInfo: tx != null);
    if (tx == null) return;
    // each capture holds its transaction until the upload ends: a limit.
    // The spans were counted when they were made; the fields of the scopes
    // (user, tags, contexts, extra, fingerprint) and the request are
    // measured now, once, with the attachments that a transaction sends.
    int bytes = sizeOf(_runtime, rs);
    if (!_runtime.pending.admit(CaptureKind.transaction, bytes: bytes)) return;
    if (httpStatus != null) tx.setData('http.response.status_code', httpStatus);
    SpanStatus finalStatus =
        status ??
        (rs.failed
            ? SpanStatus.internalError()
            : httpStatus == null
            ? SpanStatus.ok()
            : SpanStatus.fromHttpStatusCode(httpStatus));
    // the data, tags and measurements that the app put on the root are
    // counted when the event is built (`RequestScopeProcessor`), with this
    // ticket
    CaptureTicket ticket = CaptureTicket();
    transactionTickets[rs] = ticket;
    _runtime.pending.add(
      CaptureKind.transaction,
      tx.finish(status: finalStatus),
      bytes: bytes,
      ticket: ticket,
    );
  }
}
