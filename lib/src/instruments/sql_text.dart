/// The SQL dialect of a connection: it says which quoted names the query
/// builder writes.
enum SqlDialect { postgres, mysql, sqlite, other }

/// The SQL text of a query span, read with an allow-list: no quote or
/// comment state at all.
///
/// [clean] gives the text only when every token is on the list (names,
/// the quoted names of the query builder, placeholders, numbers, plain
/// punctuation); numbers become `?`. Anything else (a quote of a text, a
/// comment, a backslash, a `$` that is not a placeholder, ...) makes the
/// text unsafe: then no text is sent and no table is read from it.
class SqlText {
  const SqlText(this.operation, this.table);

  /// the first word in upper case, eg. `SELECT`; null for no word
  final String? operation;

  /// The one table of a simple query; null when there is none, or more
  /// than one (a join, a sub-query).
  final String? table;

  static final RegExp _word = RegExp(r'^\s*([A-Za-z]+)');

  /// a table after `from`, `into`, `update` or `table`, also with a
  /// schema (`"public"."users"`); not the `update` of an upsert
  /// (`DO UPDATE`, `KEY UPDATE`)
  static final RegExp _target = RegExp(
    r'''(?<!\b(?:do|key)\s+)\b(?:from|into|update|table)\s+((?:[`"]?\w+[`"]?\.)*[`"]?\w+[`"]?)''',
    caseSensitive: false,
  );
  static final RegExp _quotes = RegExp(r'[`"]');

  static final RegExp _many = RegExp(
    r'\bjoin\b|\(\s*select\b|\bunion\b|,\s*[`"]?\w+[`"]?\s+where\b',
    caseSensitive: false,
  );

  /// The operation and the table of a text that [clean] gave. Never read
  /// an unsafe text with it: use [verbOf].
  static SqlText parse(String safe) {
    Match? word = _word.firstMatch(safe);
    String? operation = word?.group(1)?.toUpperCase();
    if (operation == null) return const SqlText(null, null);
    Iterable<Match> targets = _target.allMatches(safe);
    if (targets.length != 1 || _many.hasMatch(safe)) {
      return SqlText(operation, null);
    }
    // the last dotted part: `"public"."users"` gives `users`
    String target = targets.first.group(1)!.replaceAll(_quotes, '');
    return SqlText(operation, target.substring(target.lastIndexOf('.') + 1));
  }

  /// the statements whose text and table may be sent (the ones the query
  /// builder writes); any other statement is withheld, as a bare word in
  /// it can be a value (`SET ROLE alice`)
  static const Set<String> sentStatements = <String>{
    'SELECT',
    'INSERT',
    'UPDATE',
    'DELETE',
    'WITH',
  };

  /// the statement verbs that an unsafe text may still name
  static const Set<String> verbs = <String>{
    'SELECT',
    'INSERT',
    'UPDATE',
    'DELETE',
    'WITH',
    'REPLACE',
    'MERGE',
    'CREATE',
    'ALTER',
    'DROP',
    'TRUNCATE',
    'BEGIN',
    'COMMIT',
    'ROLLBACK',
    'SAVEPOINT',
    'RELEASE',
    'SET',
    'SHOW',
    'EXPLAIN',
    'CALL',
    'PRAGMA',
  };

  /// The first word of [sql] in upper case when it is one of [verbs],
  /// else null. For an unsafe text: a verb is never a value.
  static String? verbOf(String sql) {
    int n = sql.length;
    int i = 0;
    while (i < n && _space(sql.codeUnitAt(i))) {
      i++;
    }
    int start = i;
    while (i < n && i - start < 10 && _letter(sql.codeUnitAt(i))) {
      i++;
    }
    if (i == start || (i < n && _nameChar(sql.codeUnitAt(i)))) return null;
    String word = sql.substring(start, i).toUpperCase();
    return verbs.contains(word) ? word : null;
  }

  /// [sql] with each number as `?` when every token is allowed for
  /// [dialect]; null when the text is unsafe. One pass, no backtracking,
  /// it never throws. A safe text with no number (the SQL of the query
  /// builder) is the same string, with no new object.
  static String? clean(String sql, {SqlDialect dialect = SqlDialect.other}) {
    int n = sql.length;
    StringBuffer? out;
    int copied = 0;
    int i = 0;
    while (i < n) {
      int c = sql.codeUnitAt(i);
      if (_space(c)) {
        i++;
      } else if (_nameStart(c)) {
        i++;
        while (i < n && _nameChar(sql.codeUnitAt(i))) {
          i++;
        }
      } else if (_digit(c)) {
        // a number: digits, letters (hex, an exponent), `.` and `_`
        int start = i;
        while (i < n &&
            (_nameChar(sql.codeUnitAt(i)) || sql.codeUnitAt(i) == 0x2E)) {
          i++;
        }
        StringBuffer b = out ??= StringBuffer();
        b.write(sql.substring(copied, start));
        b.write('?');
        copied = i;
      } else if (c == 0x22) {
        // "name": Postgres and SQLite
        if (dialect != SqlDialect.postgres && dialect != SqlDialect.sqlite) {
          return null;
        }
        i = _quotedName(sql, i, 0x22);
        if (i < 0) return null;
      } else if (c == 0x60) {
        // `name`: MySQL and SQLite
        if (dialect != SqlDialect.mysql && dialect != SqlDialect.sqlite) {
          return null;
        }
        i = _quotedName(sql, i, 0x60);
        if (i < 0) return null;
      } else if (c == 0x40 || c == 0x3A) {
        // @name or :name, or a plain `:` (eg. `::int`)
        if (i + 1 < n && _nameStart(sql.codeUnitAt(i + 1))) {
          i += 2;
          while (i < n && _nameChar(sql.codeUnitAt(i))) {
            i++;
          }
        } else if (c == 0x3A) {
          i++;
        } else {
          return null;
        }
      } else if (c == 0x24) {
        // $1 on Postgres
        if (dialect != SqlDialect.postgres) return null;
        if (i + 1 >= n || !_digit(sql.codeUnitAt(i + 1))) return null;
        i += 2;
        while (i < n && _digit(sql.codeUnitAt(i))) {
          i++;
        }
        if (i < n &&
            (_nameChar(sql.codeUnitAt(i)) || sql.codeUnitAt(i) == 0x24)) {
          return null;
        }
      } else if (c == 0x2D) {
        // `-`, not `--`
        if (i + 1 < n && sql.codeUnitAt(i + 1) == 0x2D) return null;
        i++;
      } else if (c == 0x2F) {
        // `/`, not `/*`
        if (i + 1 < n && sql.codeUnitAt(i + 1) == 0x2A) return null;
        i++;
      } else if (c == 0x2A && i + 1 < n && sql.codeUnitAt(i + 1) == 0x2F) {
        // `*/` with no `/*`: unsafe
        return null;
      } else if (c < 0x80 && _punct[c] == 1) {
        i++;
      } else {
        return null;
      }
    }
    if (out == null) return sql;
    if (copied < n) out.write(sql.substring(copied));
    return out.toString();
  }

  /// the end of a quoted name at [i] with plain-name content (a letter
  /// or `_` first, then letters, digits, `_` and `$`); -1 when it is not
  /// one
  static int _quotedName(String sql, int i, int quote) {
    int n = sql.length;
    int j = i + 1;
    if (j >= n || !_nameStart(sql.codeUnitAt(j))) return -1;
    j++;
    while (j < n) {
      int c = sql.codeUnitAt(j);
      if (c == quote) {
        // `""` inside is an escape: not a plain name
        if (j + 1 < n && sql.codeUnitAt(j + 1) == quote) return -1;
        return j + 1;
      }
      if (!_nameChar(c) && c != 0x24) return -1;
      j++;
    }
    return -1;
  }

  /// `( ) , * = < > ! + % ; . | & ^ ~ ?` (and `-`, `/`, `:` above)
  static final List<int> _punct = _punctTable();

  static List<int> _punctTable() {
    List<int> t = List<int>.filled(128, 0);
    for (int c in '(),*=<>!+%;.|&^~?'.codeUnits) {
      t[c] = 1;
    }
    return t;
  }

  static bool _space(int c) => c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D;

  static bool _digit(int c) => c >= 0x30 && c <= 0x39;

  static bool _letter(int c) =>
      (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A);

  /// a letter, `_` or a non-ASCII character
  static bool _nameStart(int c) => _letter(c) || c == 0x5F || c > 0x7F;

  static bool _nameChar(int c) => _nameStart(c) || _digit(c);
}
