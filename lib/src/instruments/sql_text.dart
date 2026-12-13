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
///
/// On SQLite a double-quoted token can also be a text, so each one must
/// stand where the query builder writes a name (see the rule at the end of
/// this file); else the text is unsafe too.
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
    // SQLite reads a double-quoted token as a text when no column has
    // that name: where the token stands decides if it is a name
    _SqliteNames? lite = dialect == SqlDialect.sqlite ? _SqliteNames() : null;
    while (i < n) {
      int c = sql.codeUnitAt(i);
      if (_space(c)) {
        i++;
      } else if (_nameStart(c)) {
        int wordStart = i;
        i++;
        while (i < n && _nameChar(sql.codeUnitAt(i))) {
          i++;
        }
        lite?.word(sql.substring(wordStart, i));
      } else if (_digit(c) || _dotNumber(sql, i)) {
        // a number: digits, letters (hex, an exponent), `.` and `_`, and
        // the sign of an exponent (`1e-3`, `.5E+2`)
        int start = i;
        bool hex =
            c == 0x30 &&
            i + 1 < n &&
            (sql.codeUnitAt(i + 1) | 0x20) == 0x78; // 0x...
        while (i < n) {
          int d = sql.codeUnitAt(i);
          if (_nameChar(d) || d == 0x2E) {
            i++;
          } else if (!hex &&
              (d == 0x2B || d == 0x2D) &&
              i > start &&
              (sql.codeUnitAt(i - 1) | 0x20) == 0x65 &&
              i + 1 < n &&
              _digit(sql.codeUnitAt(i + 1))) {
            // the sign of an exponent
            i++;
          } else {
            break;
          }
        }
        StringBuffer b = out ??= StringBuffer();
        b.write(sql.substring(copied, start));
        b.write('?');
        copied = i;
        lite?.number();
      } else if (c == 0x22) {
        // "name": Postgres and SQLite
        if (dialect != SqlDialect.postgres && dialect != SqlDialect.sqlite) {
          return null;
        }
        int end = _quotedName(sql, i, 0x22);
        if (end < 0) return null;
        lite?.quoted(sql.substring(i, end));
        i = end;
      } else if (c == 0x60) {
        // `name`: MySQL and SQLite (always a name)
        if (dialect != SqlDialect.mysql && dialect != SqlDialect.sqlite) {
          return null;
        }
        i = _quotedName(sql, i, 0x60);
        if (i < 0) return null;
        // a name always, never a text
        lite?.other(name: true);
      } else if (c == 0x40 || c == 0x3A) {
        // @name or :name, or a plain `:` (eg. `::int`)
        if (i + 1 < n && _nameStart(sql.codeUnitAt(i + 1))) {
          i += 2;
          while (i < n && _nameChar(sql.codeUnitAt(i))) {
            i++;
          }
          lite?.other();
        } else if (c == 0x3A) {
          i++;
          lite?.punct(c);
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
        lite?.punct(c);
      } else if (c == 0x2F) {
        // `/`, not `/*`
        if (i + 1 < n && sql.codeUnitAt(i + 1) == 0x2A) return null;
        i++;
        lite?.punct(c);
      } else if (c == 0x2A && i + 1 < n && sql.codeUnitAt(i + 1) == 0x2F) {
        // `*/` with no `/*`: unsafe
        return null;
      } else if (c < 0x80 && _punct[c] == 1) {
        i++;
        // a `;` may only end the text: a second statement (eg. `SET key =
        // hunter2`) is not read by the check of the first word
        if (c == 0x3B) {
          while (i < n && _space(sql.codeUnitAt(i))) {
            i++;
          }
          if (i < n) return null;
        }
        lite?.punct(c);
      } else {
        return null;
      }
    }
    if (lite != null && !lite.valid) return null;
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

  /// true when a number that starts with `.` (`.5e-3`) starts at [i]: a
  /// digit follows, and the `.` does not belong to a name (`t.5`)
  static bool _dotNumber(String sql, int i) {
    if (sql.codeUnitAt(i) != 0x2E || i + 1 >= sql.length) return false;
    if (!_digit(sql.codeUnitAt(i + 1))) return false;
    if (i == 0) return true;
    int p = sql.codeUnitAt(i - 1);
    return !(_nameChar(p) || p == 0x22 || p == 0x60 || p == 0x29);
  }

  static bool _digit(int c) => c >= 0x30 && c <= 0x39;

  static bool _letter(int c) =>
      (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A);

  /// a letter, `_` or a non-ASCII character
  static bool _nameStart(int c) => _letter(c) || c == 0x5F || c > 0x7F;

  static bool _nameChar(int c) => _nameStart(c) || _digit(c);
}

/// The tokens of an SQLite text, and the rule for its double-quoted tokens.
///
/// SQLite reads `"abc"` as a text when no column has that name. So a
/// double-quoted token can be a value (`WHERE email = "abc"`). The query
/// builder of dox_orm writes a double-quoted token only as a name, and
/// writes each value as a placeholder. So the text is sent only when each
/// double-quoted token stands in a place where the query builder writes a
/// name, and the words around it have the shape that the builder writes.
/// Else the whole text is withheld. These are the places:
/// - a table, after `FROM`, `JOIN`, `INTO`, `UPDATE` or `TABLE`
/// - an alias, after `AS`
/// - a list of columns, after the table of an `INSERT` or after `CONFLICT`
/// - the list after `SELECT` (or `DISTINCT`), when `FROM` follows it
/// - the list after `RETURNING`
/// - the list after `ORDER BY` or `GROUP BY`
/// - the only argument of `sum`, `avg`, `min`, `max`, `date` or `time`
/// - the left side of a comparison (after `WHERE`, `AND`, `OR`, `ON`,
///   `HAVING`, `SET`, `NOT`, `WHEN` or `(`) when the right side has the
///   shape of the builder: a placeholder (not a number), `NULL`, a list in
///   `IN`, `date(...)`, `time(...)`, or a name
/// - the right side of a comparison, when it is a name: both sides have a
///   table (`"a"."id" = "b"."a_id"`), or it is `excluded."col"`, or it is
///   the increment of a `SET` (`SET "age" = "age" + @n`), and only there
///
/// Known limits, because the query builder writes the same and a name and
/// a text look the same: the left side of a comparison with a placeholder
/// (`WHERE "abc" = @p0`) or with `NULL`; the only argument of `sum`, `avg`,
/// `min`, `max`, `date` or `time`; the list after `SELECT`; the list after
/// `RETURNING`; the list after `ORDER BY` or `GROUP BY`; and the name after
/// `AS`. The unqualified `whereColumn('a', 'b')` is withheld.
class _SqliteNames {
  final List<_Tok> _t = <_Tok>[];

  void word(String text) => _t.add(_Tok(_word, text.toLowerCase()));

  void quoted(String text) => _t.add(_Tok(_dq, text));

  void other({bool name = false}) =>
      _t.add(_Tok(name ? _word : _val, name ? '`' : '#'));

  void number() => _t.add(const _Tok(_num, '#'));

  void punct(int c) => _t.add(
    // `?` is a placeholder of the number of a value
    c == 0x3F ? const _Tok(_val, '#') : _Tok(_punct, String.fromCharCode(c)),
  );

  static const int _word = 0;
  static const int _dq = 1;
  static const int _val = 2;
  static const int _punct = 3;
  static const int _num = 4;

  static const Set<String> _before = <String>{
    'where',
    'and',
    'or',
    'on',
    'having',
    'set',
    'not',
    'when',
  };

  static const Set<String> _tables = <String>{
    'from',
    'join',
    'into',
    'update',
    'table',
  };

  static const Set<String> _calls = <String>{
    'sum',
    'avg',
    'min',
    'max',
    'date',
    'time',
  };

  static const String _ops = '=<>!';

  bool _is(int i, int kind, [String? text]) =>
      i >= 0 &&
      i < _t.length &&
      _t[i].kind == kind &&
      (text == null || _t[i].text == text);

  bool _isOp(int i) => i >= 0 && i < _t.length && _isOpTok(_t[i]);

  bool _isOpTok(_Tok t) => t.kind == _punct && _ops.contains(t.text);

  /// true when each double-quoted token stands where a name stands
  bool get valid {
    // one frame for each open `(`: its kind and what it saw last
    List<_Frame> frames = <_Frame>[_Frame('group')];
    for (int i = 0; i < _t.length; i++) {
      _Tok t = _t[i];
      _Frame f = frames.last;
      if (t.kind == _word) {
        String w = t.text;
        // `IS DISTINCT FROM` is an operator, not the FROM clause
        bool clause = !(w == 'from' && _is(i - 1, _word, 'distinct'));
        if (w == 'from' && clause) f.needFrom = false;
        if ((w == 'union' || w == 'intersect' || w == 'except') && f.needFrom) {
          return false;
        }
        if (w == 'by') {
          bool listBy =
              _is(i - 1, _word, 'order') || _is(i - 1, _word, 'group');
          f.last = listBy ? 'by' : 'other by';
        } else if (w == 'select' ||
            (w == 'from' && clause) ||
            w == 'where' ||
            w == 'set' ||
            w == 'having' ||
            w == 'returning' ||
            w == 'on' ||
            w == 'limit' ||
            w == 'values') {
          f.last = w;
        }
      } else if (t.kind == _punct && t.text == '(') {
        frames.add(_Frame(_openKind(i, f)));
      } else if (t.kind == _punct && t.text == ')') {
        if (f.needFrom) return false;
        if (frames.length > 1) frames.removeLast();
      } else if (t.kind == _dq) {
        // a chain `"a"."b"`, with a word in front (`excluded."b"`)
        if (_is(i - 1, _punct, '.') && _is(i - 2, _dq)) continue;
        int end = i;
        while (_is(end + 1, _punct, '.') && _is(end + 2, _dq)) {
          end += 2;
        }
        // `"t".*`
        bool star = _is(end + 1, _punct, '.') && _is(end + 2, _punct, '*');
        if (!_name(i, end, f, star: star)) return false;
        i = star ? end + 2 : end;
      }
    }
    return !frames.any((_Frame f) => f.needFrom);
  }

  String _openKind(int i, _Frame f) {
    if (i == 0) return 'group';
    _Tok p = _t[i - 1];
    if (p.kind == _dq) return 'cols';
    if (p.kind == _word) {
      if (p.text == 'conflict') return 'cols';
      if (_calls.contains(p.text) || p.text == 'count' || p.text == 'cast') {
        return 'call:${p.text}';
      }
      if (p.text == 'in' ||
          p.text == 'values' ||
          p.text == 'any' ||
          p.text == 'all' ||
          p.text == 'some' ||
          p.text == 'row') {
        return 'value';
      }
      if (_before.contains(p.text) ||
          p.text == 'exists' ||
          p.text == 'select' ||
          p.text == 'from' ||
          p.text == 'join' ||
          p.text == 'as') {
        return f.kind == 'value' ? 'value' : 'group';
      }
      // the table of an INSERT without quotes, or a function
      if (i >= 2 && _t[i - 2].kind == _word && _t[i - 2].text == 'into') {
        return 'cols';
      }
      return 'value';
    }
    if (p.kind == _punct && (p.text == '(' || p.text == ',')) {
      return f.kind == 'value' ? 'value' : 'group';
    }
    return 'value';
  }

  /// true when the name in tokens [s] to [e] stands where a name stands
  bool _name(int s, int e, _Frame f, {bool star = false}) {
    // `excluded."col"`: the word in front is part of the name
    bool qualified = e > s || star;
    int start = s;
    if (_is(s - 1, _punct, '.') && _is(s - 2, _word)) {
      qualified = true;
      start = s - 2;
    }
    _Tok? prev = start > 0 ? _t[start - 1] : null;
    int after = star ? e + 3 : e + 1;
    _Tok? next = after < _t.length ? _t[after] : null;
    bool prevWord(Set<String> words) =>
        prev != null && prev.kind == _word && words.contains(prev.text);
    bool prevPunct(String c) =>
        prev != null && prev.kind == _punct && prev.text == c;
    bool nextWord(Set<String> words) =>
        next != null && next.kind == _word && words.contains(next.text);
    bool nextPunct(String c) =>
        next != null && next.kind == _punct && next.text == c;

    // a word in front of the name can only be `excluded` (the upsert)
    if (start != s && _t[start].text != 'excluded') return false;
    // a quoted function name, `"json_each"("x")`; only the table of an
    // INSERT has a `(` after it
    if (nextPunct('(') && !prevWord(const <String>{'into', 'table'})) {
      return false;
    }
    bool isDistinctFrom =
        prevWord(const <String>{'from'}) &&
        start >= 2 &&
        _is(start - 2, _word, 'distinct');
    // an alias (not the type of a CAST), a table
    if (prevWord(const <String>{'as'}) && !f.kind.startsWith('call:')) {
      return true;
    }
    if (prevWord(_tables) && !isDistinctFrom) return true;
    if (prevPunct(',') && f.last == 'from') return true;
    // the only argument of a call
    if (f.kind.startsWith('call:') &&
        _calls.contains(f.kind.substring(5)) &&
        prevPunct('(') &&
        nextPunct(')')) {
      return true;
    }
    // a list of columns
    if (f.kind == 'cols' &&
        (prevPunct('(') || prevPunct(',')) &&
        (nextPunct(',') || nextPunct(')'))) {
      return true;
    }
    // the list after SELECT: a FROM must follow
    if ((prevWord(const <String>{'select', 'distinct'}) ||
            (prevPunct(',') && f.last == 'select')) &&
        (nextPunct(',') || nextWord(const <String>{'from', 'as'}))) {
      f.needFrom = true;
      return true;
    }
    // RETURNING
    if ((prevWord(const <String>{'returning'}) ||
            (prevPunct(',') && f.last == 'returning')) &&
        (next == null || nextPunct(','))) {
      return true;
    }
    // ORDER BY, GROUP BY
    if (((prevWord(const <String>{'by'}) &&
                (_is(start - 2, _word, 'order') ||
                    _is(start - 2, _word, 'group'))) ||
            (prevPunct(',') && f.last == 'by')) &&
        !_isOpTok(next ?? _Tok(_val, '#'))) {
      return true;
    }
    // the right side of a comparison, when it is a name
    if (prev != null && _isOpTok(prev)) {
      int o = start - 1;
      while (_isOp(o - 1)) {
        o--;
      }
      // the left side must be a name too
      if (!_is(o - 1, _dq)) return false;
      int lEnd = o - 1;
      int lStart = lEnd;
      while (_is(lStart - 1, _punct, '.') && _is(lStart - 2, _dq)) {
        lStart -= 2;
      }
      bool leftQualified = lEnd > lStart || _is(lStart - 1, _punct, '.');
      if (qualified && leftQualified) return true;
      // `excluded."col"` (the upsert of the builder)
      if (_t[start].kind == _word && _t[start].text == 'excluded') return true;
      // `SET "age" = "age" + @n`
      return !qualified &&
          f.last == 'set' &&
          _t[lEnd].text == _t[s].text &&
          lStart == lEnd &&
          (_is(after, _punct, '+') || _is(after, _punct, '-')) &&
          _is(after + 1, _val);
    }
    // the left side of a comparison
    bool leftSide =
        prevWord(_before) ||
        (prevPunct('(') && f.kind != 'value' && !f.kind.startsWith('call:')) ||
        (prevPunct(',') && f.last == 'set');
    if (!leftSide || next == null) return false;
    return _right(after);
  }

  /// true when the right side that starts at token [i] has the shape that
  /// the query builder writes
  bool _right(int i) {
    _Tok t = _t[i];
    if (t.kind == _word) {
      switch (t.text) {
        case 'like' || 'glob' || 'regexp' || 'match':
          return _is(i + 1, _val);
        case 'between':
          return _is(i + 1, _val);
        case 'in':
          return _is(i + 1, _punct, '(');
        case 'is':
          int j = i + 1;
          if (_is(j, _word, 'not')) j++;
          return _is(j, _word, 'null');
        case 'not':
          if (i + 1 >= _t.length) return false;
          return _t[i + 1].kind == _word &&
              const <String>{
                'like',
                'glob',
                'in',
                'between',
                'regexp',
                'match',
              }.contains(_t[i + 1].text) &&
              _right(i + 1);
      }
      return false;
    }
    if (!_isOpTok(t)) return false;
    int j = i;
    while (_isOp(j)) {
      j++;
    }
    if (j >= _t.length) return false;
    _Tok r = _t[j];
    // a placeholder, or a name (which checks itself); never a number
    if (r.kind == _val || r.kind == _dq) return true;
    if (r.kind == _word) {
      if (r.text == 'null') return true;
      if (r.text == 'date' || r.text == 'time') {
        return _is(j + 1, _punct, '(');
      }
      // `excluded."col"` of an upsert; a backtick name is never a text
      return r.text == '`' || (r.text == 'excluded' && _is(j + 1, _punct, '.'));
    }
    return false;
  }
}

class _Tok {
  const _Tok(this.kind, this.text);

  final int kind;
  final String text;
}

class _Frame {
  _Frame(this.kind);

  /// `group`, `cols`, `value` or `call:<name>`
  final String kind;

  /// the last word that starts a part of the statement in this frame
  String last = '';

  /// a name in a SELECT list was seen, and no FROM yet
  bool needFrom = false;
}
