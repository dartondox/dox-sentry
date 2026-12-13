import 'package:dox_orm/dox_orm.dart';

import '../sentry_host.dart';
import 'instrument.dart';
import 'span_recorder.dart';
import 'sql_text.dart';

/// A span `db.sql.query` and a breadcrumb for each SQL query of dox_orm.
/// Uses `SqlQueryBuilder().listen`, which gives the time of the query; a
/// failed query is not told, so it has no span.
///
/// The values of a query are never sent. The SQL text (the description) and
/// the table are sent only for a text that [SqlText.clean] accepts (names,
/// placeholders, numbers as `?`, plain punctuation): the SQL of the query
/// builder. A raw text with a quote, a comment or anything else sends only
/// its verb and `dox.db.query.text_withheld`. With `captureQueryText` off no
/// SQL text is sent.
class QueryInstrument extends Instrument {
  QueryInstrument(this._host);

  final SentryHost _host;
  static const SpanRecorder _recorder = SpanRecorder();

  @override
  void start() {
    SqlQueryBuilder().removeListener(_onQuery);
    SqlQueryBuilder().listen(_onQuery);
  }

  @override
  void stop() => SqlQueryBuilder().removeListener(_onQuery);

  static SqlDialect _dialectOf(Driver? driver) => switch (driver) {
    Driver.postgres => SqlDialect.postgres,
    Driver.mysql => SqlDialect.mysql,
    Driver.sqlite => SqlDialect.sqlite,
    null => SqlDialect.other,
  };

  /// The driver kind of the connection that ran the query: the default
  /// driver for the default connection (also one set with
  /// `SqlQueryBuilder.initialize(driver: ...)`), else the config of the
  /// named connection. Null when it is not known.
  static Driver? _driverOf(SqlQueryBuilder orm, String connection) {
    DatabaseConfig? config = orm.databaseConfig;
    if (config == null || connection == config.connection) {
      try {
        return orm.dbDriver.getName();
      } catch (_) {
        return config?.connections[connection]?.driver;
      }
    }
    return config.connections[connection]?.driver;
  }

  void _onQuery(QueryEvent e) {
    SqlQueryBuilder orm = SqlQueryBuilder();
    ConnectionConfig? connection =
        orm.databaseConfig?.connections[e.connection];
    Driver? driver = _driverOf(orm, e.connection);
    String system = switch (driver) {
      Driver.postgres => 'postgresql',
      Driver.mysql => 'mysql',
      Driver.sqlite => 'sqlite',
      null => 'other_sql',
    };
    _QueryShape shape = _shapeOf(e.sql, _dialectOf(driver), system);
    String? sql = shape.text;
    String? database = connection?.database;
    bool send = sql != null && _host.config.captureQueryText;
    _recorder.record(
      operation: 'db.sql.query',
      description: send ? _cut(sql) : shape.name,
      elapsed: e.time,
      data: () => <String, Object>{
        'db.system': system,
        if (database != null && database.isNotEmpty) 'db.name': database,
        if (shape.operation != null) 'db.operation': shape.operation!,
        if (shape.table != null) 'db.collection.name': shape.table!,
        if (sql == null) 'dox.db.query.text_withheld': true,
      },
    );
  }

  /// the most characters of the SQL text of a span; the rest is cut
  static const int _maxText = 8 * 1024;

  static String _cut(String text) =>
      text.length <= _maxText ? text : text.substring(0, _maxText);

  /// The shapes of the safe SQL texts seen last, one map per dialect: the
  /// query builder sends the same few texts again and again, and reading
  /// one costs a scan and three regular expressions. Only a text of at
  /// most [_maxCachedLength] characters that is sent unchanged is kept: a
  /// safe text with no number.
  final List<Map<String, _QueryShape>> _shapes = <Map<String, _QueryShape>>[
    for (SqlDialect _ in SqlDialect.values) <String, _QueryShape>{},
  ];

  /// the most texts kept per dialect
  static const int _maxShapes = 512;

  /// what a span sends for [raw]: text, operation, table, name. For tests.
  static (String?, String?, String?, String) shapeFor(
    String raw,
    SqlDialect dialect,
    String system,
  ) {
    _QueryShape s = _QueryShape.read(raw, dialect, system);
    return (s.text, s.operation, s.table, s.name);
  }

  /// how many texts are kept for [dialect], for tests
  int keptShapes(SqlDialect dialect) => _shapes[dialect.index].length;

  /// the longest text that is kept (eg. not a huge `whereIn`)
  static const int _maxCachedLength = 2048;

  _QueryShape _shapeOf(String raw, SqlDialect dialect, String system) {
    Map<String, _QueryShape> known = _shapes[dialect.index];
    _QueryShape? shape = known[raw];
    if (shape != null) return shape;
    shape = _QueryShape.read(raw, dialect, system);
    // only a text that is sent as it is (no number in it), so the key
    // holds no value and a text with values does not churn the map
    if (identical(shape.text, raw) && raw.length <= _maxCachedLength) {
      if (known.length >= _maxShapes) known.clear();
      known[raw] = shape;
    }
    return shape;
  }
}

/// what a query span takes from one SQL text
class _QueryShape {
  _QueryShape(this.text, this.operation, this.table, this.name);

  /// An unsafe text, or a statement that is not SELECT, INSERT, UPDATE,
  /// DELETE or WITH (eg. `SET ROLE alice`: a bare word can be a value),
  /// gives no text and no table, only a known statement verb. An error
  /// here must not lose the span: then the same.
  factory _QueryShape.read(String raw, SqlDialect dialect, String system) {
    try {
      String? clean = SqlText.clean(raw, dialect: dialect);
      SqlText? parts = clean == null ? null : SqlText.parse(clean);
      if (clean == null || !SqlText.sentStatements.contains(parts!.operation)) {
        String? verb = SqlText.verbOf(raw);
        return _QueryShape(null, verb, null, verb ?? system);
      }
      String? operation = parts.operation;
      String? table = parts.table;
      String name = operation == null
          ? system
          : table == null
          ? operation
          : '$operation $table';
      return _QueryShape(clean, operation, table, name);
    } catch (_) {
      return _QueryShape(null, null, null, system);
    }
  }

  final String? text;
  final String? operation;
  final String? table;
  final String name;
}
