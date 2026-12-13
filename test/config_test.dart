import 'dart:io';

import 'package:dox_core/dox_core.dart';
import 'package:dox_sentry/dox_sentry.dart';
import 'package:test/test.dart';

class Sink implements StringSink {
  final StringBuffer lines = StringBuffer();

  @override
  void write(Object? object) => lines.write(object);

  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) =>
      lines.writeAll(objects, separator);

  @override
  void writeCharCode(int charCode) => lines.writeCharCode(charCode);

  @override
  void writeln([Object? object = '']) => lines.writeln(object);
}

SentryConfig fromEnv(Map<String, String> env, [StringSink? warnings]) =>
    SentryConfig.fromEnv(
      env: EnvReader(environment: env, dotEnv: <String, String>{}),
      warnings: warnings ?? Sink(),
    );

void main() {
  test('the defaults', () {
    SentryConfig c = SentryConfig(dsn: 'https://k@o.invalid/1');
    expect(c.enabled, isTrue);
    expect(c.active, isTrue);
    expect(c.tracesSampleRate, 0);
    expect(c.sendDefaultPii, isFalse);
    expect(c.debug, isFalse);
    expect(c.propagateTraceparent, isTrue);
    expect(c.enableLogs, isTrue);
    expect(c.maxQueueSize, 1000);
    expect(c.captureQueryText, isTrue);
  });

  test('fromEnv reads every key', () {
    SentryConfig c = fromEnv(<String, String>{
      'SENTRY_DSN': 'https://k@o.invalid/1',
      'SENTRY_ENABLED': 'true',
      'SENTRY_ENVIRONMENT': 'staging',
      'SENTRY_RELEASE': 'app@1.2.3',
      'SENTRY_TRACES_SAMPLE_RATE': '0.25',
      'SENTRY_ENABLE_LOGS': 'false',
      'APP_ENV': 'production',
    });
    expect(c.dsn, 'https://k@o.invalid/1');
    expect(c.active, isTrue);
    expect(c.environment, 'staging');
    expect(c.release, 'app@1.2.3');
    expect(c.tracesSampleRate, 0.25);
    expect(c.enableLogs, isFalse);
  });

  test(
    'an empty key is the default; the environment falls back to APP_ENV',
    () {
      SentryConfig c = fromEnv(<String, String>{
        'SENTRY_DSN': 'https://k@o.invalid/1',
        'SENTRY_ENABLED': '',
        'SENTRY_ENVIRONMENT': '',
        'SENTRY_RELEASE': '',
        'SENTRY_TRACES_SAMPLE_RATE': '',
        'SENTRY_ENABLE_LOGS': '',
        'APP_ENV': 'production',
      });
      expect(c.enabled, isTrue);
      expect(c.environment, 'production');
      expect(c.release, isNull);
      expect(c.tracesSampleRate, 0);
      expect(c.enableLogs, isTrue);
    },
  );

  test('no DSN, or SENTRY_ENABLED false: not active', () {
    expect(fromEnv(<String, String>{}).active, isFalse);
    expect(fromEnv(<String, String>{'SENTRY_DSN': ''}).active, isFalse);
    expect(
      fromEnv(<String, String>{
        'SENTRY_DSN': 'https://k@o.invalid/1',
        'SENTRY_ENABLED': 'false',
      }).active,
      isFalse,
    );
    expect(
      fromEnv(<String, String>{
        'SENTRY_DSN': 'https://k@o.invalid/1',
        'SENTRY_ENABLED': 'off',
      }).active,
      isFalse,
    );
  });

  test('a value that is not valid is ignored with one line', () {
    Sink warnings = Sink();
    SentryConfig c = fromEnv(<String, String>{
      'SENTRY_DSN': 'https://k@o.invalid/1',
      'SENTRY_TRACES_SAMPLE_RATE': '2',
      'SENTRY_ENABLED': 'maybe',
    }, warnings);
    expect(c.tracesSampleRate, 0);
    expect(c.enabled, isTrue);
    expect('${warnings.lines}'.trim().split('\n'), hasLength(2));
    expect('${warnings.lines}', contains('SENTRY_TRACES_SAMPLE_RATE=2'));
  });

  test('fromEnv takes every field that has no env key', () {
    SentryConfig c = SentryConfig.fromEnv(
      env: EnvReader(
        environment: <String, String>{},
        dotEnv: <String, String>{},
      ),
      sendDefaultPii: true,
      debug: true,
      propagateTraceparent: false,
      ignorePaths: <String>['/health'],
      instruments: const SentryInstruments(redis: false),
      captureQueryText: false,
      hiddenQueryKeys: <String>['k'],
      hiddenKeyPrefixes: <String>['p:'],
      maxQueueSize: 5,
      maxBreadcrumbs: 6,
      sendTimeout: const Duration(seconds: 2),
      shutdownTimeout: const Duration(seconds: 3),
    );
    expect(c.sendDefaultPii, isTrue);
    expect(c.debug, isTrue);
    expect(c.propagateTraceparent, isFalse);
    expect(c.ignorePaths, <String>['/health']);
    expect(c.instruments.redis, isFalse);
    expect(c.captureQueryText, isFalse);
    expect(c.hiddenQueryKeys, <String>['k']);
    expect(c.hiddenKeyPrefixes, <String>['p:']);
    expect(c.maxQueueSize, 5);
    expect(c.maxBreadcrumbs, 6);
    expect(c.sendTimeout, const Duration(seconds: 2));
    expect(c.shutdownTimeout, const Duration(seconds: 3));
  });

  test('a setting that is not valid throws', () {
    expect(() => SentryConfig(tracesSampleRate: 1.5), throwsArgumentError);
    expect(() => SentryConfig(tracesSampleRate: -0.1), throwsArgumentError);
    expect(() => SentryConfig(maxQueueSize: 0), throwsArgumentError);
    expect(() => SentryConfig(sendTimeout: Duration.zero), throwsArgumentError);
  });

  test('KeyMask hides the secret part of a key', () {
    KeyMask mask = const KeyMask();
    expect(mask.mask('app:session:abc'), 'app:session:REDACTED');
    expect(mask.mask('rate_limit:1.2.3.4'), 'rate_limit:REDACTED');
    expect(mask.mask('users:1'), 'users:1');
  });

  test('the version in the code is the version in pubspec.yaml', () {
    // run from the package folder
    String pubspec = File('pubspec.yaml').readAsStringSync();
    RegExpMatch? m = RegExp(
      r'^version:\s*(\S+)',
      multiLine: true,
    ).firstMatch(pubspec);
    expect(m!.group(1), sentryVersion);
  });
}
