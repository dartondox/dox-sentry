import 'dart:async';
import 'dart:io';

import 'package:sentry/sentry.dart' show Hint;

/// What a capture is, for its own limit.
enum CaptureKind { error, transaction }

/// The bytes of one capture that are known only when its event is built.
/// The capture runs in a zone that holds the ticket; `beforeSend` measures
/// the event and writes the bytes here; the capture gives them back when it
/// is done. Not for app code.
class CaptureTicket {
  static final Object key = Object();

  int bytes = 0;

  /// The `Hint` of this capture. The SDK gives this same object to
  /// `beforeSend` for the event of this capture, also when a scrubber or a
  /// processor replaced the event with a new one. An event that an app
  /// processor sends during the capture has a hint of its own, and is not
  /// counted.
  Hint? hint;

  /// true when the event took the ticket: it counts for one event only
  bool claimed = false;

  PendingCaptures? _owner;
  CaptureKind? _kind;

  /// true when the capture is done and its bytes went back
  bool done = false;

  /// Counts [more] bytes that are known after the capture started (the data
  /// that an app put on the root of a transaction, and its own spans, known
  /// when the event is built). The bytes go back with the others when the
  /// capture is done. False when they do not fit in the limit of the kind:
  /// the drop is counted, and the caller drops the event. After the capture
  /// is done it does nothing and gives true: nothing holds the bytes.
  bool grow(int more) {
    PendingCaptures? owner = _owner;
    CaptureKind? kind = _kind;
    if (done || owner == null || kind == null || more <= 0) return true;
    if (!owner._grow(kind, more)) return false;
    bytes += more;
    return true;
  }
}

/// The ticket of the capture of the transaction of each request, for the
/// data that the app puts on its root. Not for app code.
final Expando<CaptureTicket> transactionTickets = Expando<CaptureTicket>(
  'dox_sentry transaction ticket',
);

/// The captures that are not sent yet. The shutdown waits for them (a
/// limited time) before it closes Sentry, which closes the HTTP client.
///
/// Each one holds its event in memory until the upload ends. So there are
/// limits: errors and transactions each have a count of their own, so a
/// flood of transactions never makes an error drop. Each kind has a limit
/// of bytes too (an estimate: a transaction with many long spans is big).
/// [admit] says no past a limit, counts the drop and writes one line to
/// [warnings], at most once for each [warnEvery].
class PendingCaptures {
  PendingCaptures({
    required this.maxErrors,
    required this.maxTransactions,
    required this.maxErrorBytes,
    required this.maxTransactionBytes,
    StringSink? warnings,
    this.warnEvery = const Duration(minutes: 1),
  }) : _warnings = warnings ?? stderr;

  final int maxErrors;
  final int maxTransactions;
  final int maxErrorBytes;
  final int maxTransactionBytes;
  final Duration warnEvery;
  final StringSink _warnings;
  final Set<Future<Object?>> _set = <Future<Object?>>{};

  int _errors = 0;
  int _transactions = 0;

  int _errorBytes = 0;
  int _transactionBytes = 0;

  /// the estimated bytes of the captures that wait, of both kinds
  int get bytes => _errorBytes + _transactionBytes;

  int bytesOf(CaptureKind kind) =>
      kind == CaptureKind.error ? _errorBytes : _transactionBytes;

  /// how many captures were dropped, in all
  int get dropped => droppedErrors + droppedTransactions;

  int droppedErrors = 0;
  int droppedTransactions = 0;

  int _notTold = 0;
  Stopwatch? _sinceWarning;

  /// the captures that wait, of both kinds
  int get length => _set.length;

  int lengthOf(CaptureKind kind) =>
      kind == CaptureKind.error ? _errors : _transactions;

  /// true when one more capture of [kind], of about [bytes] bytes, can
  /// start. Else the drop is counted.
  bool admit(CaptureKind kind, {int bytes = 0}) {
    int max = kind == CaptureKind.error ? maxErrors : maxTransactions;
    int maxBytes = kind == CaptureKind.error
        ? maxErrorBytes
        : maxTransactionBytes;
    if (lengthOf(kind) < max && bytesOf(kind) + bytes <= maxBytes) return true;
    _drop(kind);
    return false;
  }

  /// Counts [bytes] of the event of [ticket] (its real size, known when it
  /// is built). False, and a counted drop, when they do not fit.
  bool reserve(CaptureKind kind, CaptureTicket ticket, int bytes) {
    int maxBytes = kind == CaptureKind.error
        ? maxErrorBytes
        : maxTransactionBytes;
    if (bytesOf(kind) + bytes > maxBytes) {
      _drop(kind);
      return false;
    }
    if (kind == CaptureKind.error) {
      _errorBytes += bytes;
    } else {
      _transactionBytes += bytes;
    }
    ticket.bytes = bytes;
    return true;
  }

  bool _grow(CaptureKind kind, int more) {
    int maxBytes = kind == CaptureKind.error
        ? maxErrorBytes
        : maxTransactionBytes;
    if (bytesOf(kind) + more > maxBytes) {
      _drop(kind);
      return false;
    }
    if (kind == CaptureKind.error) {
      _errorBytes += more;
    } else {
      _transactionBytes += more;
    }
    return true;
  }

  void _drop(CaptureKind kind) {
    if (kind == CaptureKind.error) {
      droppedErrors++;
    } else {
      droppedTransactions++;
    }
    _notTold++;
    Stopwatch? since = _sinceWarning;
    if (since == null || since.elapsed >= warnEvery) {
      _sinceWarning = Stopwatch()..start();
      try {
        _warnings.writeln(
          '[dox_sentry] captures wait for Sentry ($_errors errors, '
          '$_transactions transactions, about $bytes bytes): '
          '$_notTold dropped ($droppedErrors errors and '
          '$droppedTransactions transactions in all). Is Sentry reachable?',
        );
      } catch (_) {
        // stderr closed
      }
      _notTold = 0;
    }
  }

  /// remember [capture] of [kind] and [bytes] until it is done; it never
  /// throws here
  void add(
    CaptureKind kind,
    Future<Object?> capture, {
    int bytes = 0,
    CaptureTicket? ticket,
  }) {
    _set.add(capture);
    if (ticket != null) {
      ticket._owner = this;
      ticket._kind = kind;
    }
    if (kind == CaptureKind.error) {
      _errors++;
      _errorBytes += bytes;
    } else {
      _transactions++;
      _transactionBytes += bytes;
    }
    void done() {
      if (!_set.remove(capture)) return;
      ticket?.done = true;
      int held = bytes + (ticket?.bytes ?? 0);
      if (kind == CaptureKind.error) {
        _errors--;
        _errorBytes -= held;
      } else {
        _transactions--;
        _transactionBytes -= held;
      }
    }

    unawaited(
      capture.then<void>((Object? _) => done(), onError: (Object _) => done()),
    );
  }

  /// wait for the captures, at most [timeout]
  Future<void> drain(Duration timeout) {
    if (_set.isEmpty) return Future<void>.value();
    return Future.wait(
      _set.toList().map(
        (Future<Object?> f) =>
            f.then<void>((Object? _) {}, onError: (Object _) {}),
      ),
    ).then<void>((List<void> _) {}).timeout(timeout, onTimeout: () {});
  }
}
