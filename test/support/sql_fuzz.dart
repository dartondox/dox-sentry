import 'dart:math';

import 'package:dox_sentry/src/instruments/sql_text.dart';

/// What a query span would send for [sql]: the clean text (or null when
/// it is withheld), the span name and the table.
/// a cleaner of SQL text: [SqlText.clean], or a test mutant
typedef SqlCleaner = String? Function(String sql, SqlDialect dialect);

String? realCleaner(String sql, SqlDialect dialect) =>
    SqlText.clean(sql, dialect: dialect);

/// A wrong cleaner for the tests of the tests: it accepts everything and
/// only turns digit runs into `?`. A property test must catch it.
String? acceptAllMutant(String sql, SqlDialect dialect) =>
    sql.replaceAll(RegExp(r'[0-9][0-9A-Za-z_.]*'), '?');

class SqlOut {
  SqlOut(String sql, SqlDialect dialect, [SqlCleaner cleaner = realCleaner]) {
    String? clean = cleaner(sql, dialect);
    text = clean;
    if (clean == null) {
      name = SqlText.verbOf(sql) ?? 'db';
      table = null;
    } else {
      SqlText parts = SqlText.parse(clean);
      name = '${parts.operation} ${parts.table}';
      table = parts.table;
    }
  }

  late final String? text;
  late final String name;
  late final String? table;

  /// true when [mark] is in anything that would be sent
  bool shows(String mark) =>
      (text?.contains(mark) ?? false) ||
      name.contains(mark) ||
      (table?.contains(mark) ?? false);
}

/// A token-grammar fuzz of SQL texts with a model of each dialect: every
/// text literal and every comment holds the mark `SECRET`. A number has
/// no mark (a number is always `?`). Names and the rest never do. It makes the forms that fooled
/// the earlier cleaners: `--` with no space, nested comments on every
/// dialect, `#`, `@` and `:` before a literal, backslashes, every string
/// prefix and dollar quotes.
class SqlFuzz {
  SqlFuzz(int seed, this.dialect) : _r = Random(seed);

  final Random _r;
  final SqlDialect dialect;

  static const String _nasty = "'\"`\\\$-/*#[]{}\n\r\té\u{1F600}?:@();,x0 ";

  T _pick<T>(List<T> list) => list[_r.nextInt(list.length)];

  String _junk(int max) {
    StringBuffer b = StringBuffer();
    int count = _r.nextInt(max);
    for (int i = 0; i < count; i++) {
      b.write(_nasty[_r.nextInt(_nasty.length)]);
    }
    return b.toString();
  }

  bool get _my => dialect == SqlDialect.mysql;

  String literal() {
    String body = '${_junk(6)}SECRET${_junk(6)}';
    String plain = body.replaceAll("'", "''");
    String escaped = body.replaceAll(r'\', r'\\').replaceAll("'", r"\'");
    return _pick(<String Function()>[
      () => "'${_my ? escaped : plain}'",
      () =>
          "${_pick(<String>['E', 'e', 'N', 'n', 'X', 'x', 'B', 'b', 'U&', '_utf8'])}'$escaped'",
      () =>
          '\$${_pick(<String>['', 'a', 'tag_1', 'é'])}\$${body.replaceAll(r'$', '')}\$${_pick(<String>['', 'a'])}\$',
      // "..." is a text on MySQL; on SQLite one that is not a plain name
      // (a word-like one is the known limit); a name on Postgres
      () => dialect == SqlDialect.postgres
          ? "'x'"
          : '"${body.replaceAll('"', '""')} @"',
      () => '@\$\$${body.replaceAll(r'$', '')}\$\$',
      () => _pick(<String>[
        '73190',
        '0x7319AB',
        '7319.5',
        '.7319',
        '7319e-3',
        '7319e+e',
      ]),
      () => '${_pick(<String>['@', ':', 'a--', '5--', '@7', ''])}\'$plain\'',
    ])();
  }

  String name() {
    if (_my) return '`${_pick(<String>['users', 'a_1', 'n\$x'])}`';
    return _pick(<String>['"users"', '"a_1"', 'users', 't.col']);
  }

  String comment() {
    String body = '${_junk(4)}SECRET${_junk(4)}';
    return _pick(<String>[
      '-- ${body.replaceAll('\n', '')}\n',
      '--${body.replaceAll('\n', '')}\n',
      '/* ${body.replaceAll('*/', '')} */',
      '/* a /* ${body.replaceAll('*/', '').replaceAll('/*', '')} */ b */',
      '# ${body.replaceAll('\n', '')}\n',
    ]);
  }

  /// A double-quoted word where SQLite reads a text if no column has that
  /// name: after an operator, in a list of values, as an argument.
  String sqliteText() {
    String t = '"SECRET${_pick(<String>['', '_a1', 'x'])}"';
    return _pick(<String>[
      ' = $t',
      ' != $t',
      ' < $t',
      ' LIKE $t',
      ' IN ($t, $t)',
      ' IN (@a, $t)',
      ' BETWEEN 1 AND $t',
      ' BETWEEN $t AND 9',
      ' VALUES ($t)',
      ' VALUES (@a, $t)',
      ' = lower($t)',
      ' = (($t))',
      ' + $t',
      ' LIMIT $t',
      ' = ANY($t)',
      ' = coalesce(@a, $t)',
    ]);
  }

  String query() {
    StringBuffer b = StringBuffer(
      _pick(<String>['SELECT ', 'UPDATE t SET a = ', 'DELETE FROM t WHERE ']),
    );
    int count = 1 + _r.nextInt(6);
    for (int i = 0; i < count; i++) {
      switch (_r.nextInt(5)) {
        case 0:
        case 4:
          b.write(literal());
        case 1:
          b.write(name());
          // the text of SQLite comes after a name: `"a" = "SECRET"`
          if (dialect == SqlDialect.sqlite && _r.nextBool()) {
            b.write(sqliteText());
          }
        case 2:
          b.write(comment());
        default:
          b.write(
            _pick(<String>[
              ' , ',
              ' = ',
              ' AND ',
              '(',
              ')',
              ' ? ',
              r' $1 ',
              ' @p0 ',
              '::int ',
            ]),
          );
      }
      b.write(_pick(<String>[' ', '\n']));
    }
    return b.toString();
  }
}

/// Random byte soup around the mark `mark!zz` inside every quote and
/// comment form. The mark has `!` and no digit, so it is never a plain
/// name and never a number: in any dialect it may never show.
class SqlSoup {
  SqlSoup(int seed) : _r = Random(seed);

  final Random _r;

  static const String mark = 'mark!zz';

  static const String _chars =
      "abcSELECT \t\n'\"`\\\$-/*#[]{}()@:;,.=<>?0123456789é\u{1F600}eEnNxXbB_";

  /// (open, close) of each form; `@` and `:` come only in front of a
  /// quote, where they are placeholder starts and not a name of the mark
  static const List<(String, String)> _forms = <(String, String)>[
    ("'", "'"),
    ('"', '"'),
    ('`', '`'),
    ('[', ']'),
    ('{', '}'),
    (r'$$', r'$$'),
    (r'$t$', r'$t$'),
    ('/*', '*/'),
    ('/* /*', '*/ */'),
    ('--', '\n'),
    ('-- ', '\n'),
    ('#', '\n'),
    ("E'", "'"),
    ("N'", "'"),
    ("X'", "'"),
    (r"'\", "'"),
    ("@'", "'"),
    (":'", "'"),
    (r'@$$', r'$$'),
  ];

  String _soup(int max, [String except = '']) {
    StringBuffer b = StringBuffer();
    int count = _r.nextInt(max);
    for (int i = 0; i < count; i++) {
      String c = _chars[_r.nextInt(_chars.length)];
      if (except.contains(c)) continue;
      b.write(c);
    }
    return b.toString();
  }

  String text() {
    (String, String) form = _forms[_r.nextInt(_forms.length)];
    // the closing characters stay out of the soup inside the form, so
    // the mark is really inside it
    String inner = '${form.$2}${form.$1}';
    return '${_soup(12)}${form.$1}${_soup(4, inner)}$mark${_soup(4, inner)}${form.$2}${_soup(12)}';
  }
}

/// how many of [cases] soup texts per seed show the mark through [cleaner]
int soupLeaks(SqlCleaner cleaner, List<int> seeds, int cases) {
  int leaks = 0;
  for (int seed in seeds) {
    SqlSoup soup = SqlSoup(seed);
    for (int k = 0; k < cases; k++) {
      String sql = soup.text();
      for (SqlDialect d in SqlDialect.values) {
        if (SqlOut(sql, d, cleaner).shows(SqlSoup.mark)) leaks++;
      }
    }
  }
  return leaks;
}

/// how many model-fuzz texts show `SECRET` through [cleaner]
int fuzzLeaks(
  SqlCleaner cleaner,
  SqlDialect dialect,
  List<int> seeds,
  int cases,
) {
  int leaks = 0;
  for (int seed in seeds) {
    SqlFuzz fuzz = SqlFuzz(seed * 31 + dialect.index, dialect);
    for (int k = 0; k < cases; k++) {
      if (SqlOut(fuzz.query(), dialect, cleaner).shows('SECRET')) leaks++;
    }
  }
  return leaks;
}
