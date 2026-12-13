import 'package:dox_sentry/src/instruments/sql_text.dart';
import 'package:test/test.dart';

import 'support/sql_fuzz.dart';

const SqlDialect pg = SqlDialect.postgres;
const SqlDialect my = SqlDialect.mysql;
const SqlDialect lite = SqlDialect.sqlite;
const SqlDialect other = SqlDialect.other;

String? clean(String sql, [SqlDialect dialect = pg]) =>
    SqlText.clean(sql, dialect: dialect);

void main() {
  group('the SQL of the query builder stays the same string', () {
    Map<SqlDialect, List<String>> builder = <SqlDialect, List<String>>{
      pg: <String>[
        r'SELECT * FROM "users" WHERE "email" = @email_p0 AND "id" = ANY(@id_p1) ORDER BY "id" desc LIMIT @dox_limit',
        r'SELECT count(*) as total FROM "users" WHERE "id" > @id_p0',
        r'SELECT "id","users"."email" as "mail" FROM "users" WHERE "name" like @name_p0 LIMIT @dox_limit',
        r'UPDATE "users" SET "name" = @name_p1 WHERE "id" = @id_p0',
        r'DELETE FROM "users" WHERE "id" = @id_p0',
      ],
      my: <String>[
        'SELECT * FROM `users` WHERE `email` = @email_p0 AND `id` IN (@id_p1,@id_p2) ORDER BY `id` desc LIMIT @dox_limit',
        'SELECT count(*) as total FROM `users` WHERE `id` > @id_p0',
        'SELECT `id`,`users`.`email` as `mail` FROM `users` WHERE `name` like @name_p0 LIMIT @dox_limit',
        'UPDATE `users` SET `name` = @name_p1 WHERE `id` = @id_p0',
        'DELETE FROM `users` WHERE `id` = @id_p0',
      ],
      lite: <String>[
        'SELECT * FROM "users" WHERE "email" = @email_p0 AND "id" IN (@id_p1,@id_p2) ORDER BY "id" desc LIMIT @dox_limit',
        'SELECT count(*) as total FROM "users" WHERE "id" > @id_p0',
        'SELECT "id","users"."email" as "mail" FROM "users" WHERE "name" like @name_p0 LIMIT @dox_limit',
        'UPDATE "users" SET "name" = @name_p1 WHERE "id" = @id_p0',
        'DELETE FROM "users" WHERE "id" = @id_p0',
      ],
    };
    for (MapEntry<SqlDialect, List<String>> e in builder.entries) {
      test(e.key.name, () {
        for (String sql in e.value) {
          expect(identical(clean(sql, e.key), sql), isTrue, reason: sql);
        }
        expect(SqlText.parse(clean(e.value.first, e.key)!).table, 'users');
      });
    }
  });

  test('the inputs that leaked from the earlier cleaners are withheld', () {
    expect(
      clean(
        "UPDATE t SET a = a--'line1\nline2', note = 'hunter2' WHERE id = 1",
        my,
      ),
      isNull,
    );
    for (SqlDialect d in SqlDialect.values) {
      expect(clean("/* old /* */ SELECT 'x */ hunter2 '", d), isNull);
      expect(clean("SELECT a #'\n', 'hunter2', 'x'", d), isNull);
      expect(clean(r'SELECT @$$hunter2$$::int', d), isNull);
      expect(
        clean(r"SELECT * FROM t WHERE path = 'C:\' AND t = 'abc'", d),
        isNull,
      );
    }
  });

  test('SQLite: a double-quoted token where a value stands is withheld', () {
    // SQLite reads "abc" as a text when no column has that name
    for (String sql in <String>[
      'UPDATE users SET api_token = "sk_live_abcDEF123" WHERE id = 1',
      'SELECT * FROM users WHERE email = "alice_secret_token"',
      'SELECT * FROM users WHERE "email" = "alice_secret_token"',
      'SELECT * FROM users WHERE id IN ("a1", "b2")',
      'INSERT INTO "users" ("email") VALUES ("alice_secret")',
      'SELECT * FROM "users" WHERE "name" LIKE "abc"',
      'SELECT * FROM "users" WHERE "id" BETWEEN 1 AND "abc"',
      'SELECT * FROM "users" WHERE "a" = lower("abc")',
      'SELECT * FROM "users" WHERE "a" = (("abc"))',
      'SELECT * FROM "users" WHERE "a" = ANY("abc")',
      'SELECT * FROM "users" LIMIT "abc"',
    ]) {
      expect(clean(sql, lite), isNull, reason: sql);
    }
    // Postgres reads "abc" as a name only
    expect(
      clean('UPDATE users SET api_token = "abc" WHERE id = 1'),
      'UPDATE users SET api_token = "abc" WHERE id = ?',
    );
  });

  test('SQLite: more places where a double-quoted token can be a text', () {
    for (String sql in <String>[
      'SELECT * FROM users WHERE "secret" = email',
      'SELECT * FROM users WHERE ("secret" = email)',
      'SELECT * FROM users WHERE x = (SELECT "secret")',
      'SELECT * FROM users WHERE x IN (SELECT "secret")',
      'SELECT * FROM users WHERE x IS NOT "secret"',
      'SELECT * FROM users WHERE NOT "secret"',
      'SELECT CASE "secret" WHEN 1 THEN 2 END FROM t',
      'SELECT CASE WHEN "secret" = name THEN 1 END FROM t',
      'SELECT max("secret", name) FROM t',
      'SELECT count("secret") FROM t',
      'SELECT * FROM t WHERE a = 1 AND "secret"',
      'SELECT * FROM t WHERE a = "secret" AND b = @b',
      'SELECT * FROM t WHERE "secret" = @a OR "x" = "secret"',
      'SELECT * FROM t WHERE "id" = (SELECT "secret" FROM t)',
      'SELECT * FROM t WHERE "a" = "b"',
      'SELECT * FROM t WHERE "a" = "t"."b"',
    ]) {
      expect(clean(sql, lite), isNull, reason: sql);
    }
    // the places where a name and a text look the same stay open
    for (String sql in <String>[
      'SELECT "a" FROM "t" ORDER BY "b"',
      'SELECT "a" as "b" FROM "t"',
    ]) {
      expect(clean(sql, lite), sql);
    }
  });

  test('a second statement after a `;` is withheld, on each dialect', () {
    expect(clean(r'SELECT 1; SET app.api_key = sk_live_abc'), isNull);
    expect(clean('SELECT 1; PRAGMA key = hunter2', lite), isNull);
    expect(clean('SELECT 1; SET PASSWORD = hunter2', my), isNull);
    expect(clean('SELECT 1;; SELECT 2'), isNull);
    expect(clean('SELECT 1 ;  SELECT 2'), isNull);
    // a `;` at the very end is fine, also with white space after it
    expect(clean('SELECT 1;'), 'SELECT ?;');
    expect(clean('SELECT 1; \n\t', my), 'SELECT ?; \n\t');
    expect(clean('SELECT 1', lite), 'SELECT ?');
  });

  test('SQLite: IS DISTINCT FROM is an operator, not a table position', () {
    for (String sql in <String>[
      'SELECT * FROM t WHERE a IS DISTINCT FROM "hunter2"',
      'SELECT * FROM t WHERE a IS NOT DISTINCT FROM "hunter2"',
      'SELECT "hunter2", 1 IS DISTINCT FROM 2',
      'SELECT "hunter2" WHERE a IS DISTINCT FROM b',
    ]) {
      expect(clean(sql, lite), isNull, reason: sql);
    }
    expect(
      clean('SELECT DISTINCT "a" FROM "t" WHERE "x" = @x', lite),
      isNotNull,
    );
  });

  test('SQLite: places that the query builder never writes are withheld', () {
    for (String sql in <String>[
      'SELECT * FROM t WHERE "hunter2" = 1',
      'SELECT * FROM t WHERE ("hunter2" = 1)',
      'SELECT * FROM t GROUP BY a HAVING "hunter2" = 1',
      'SELECT * FROM t WHERE "sk_live" = "sk_live"',
      'SELECT * FROM t WHERE "a"."b" = x."hunter2"',
      'UPDATE "t" SET "k" = "k"',
      'UPDATE "t" SET "k" = "sk_live" + @n',
      'SELECT * FROM "json_each"("hunter2")',
      'SELECT * FROM t WHERE "a" = datetime("hunter2")',
      'SELECT datetime("hunter2") FROM t',
      'SELECT * FROM t ORDER BY "coalesce"("a", "hunter2")',
      'SELECT * FROM t WINDOW w AS (PARTITION BY "hunter2")',
      'SELECT * FROM t ORDER BY a, "x" OVER (PARTITION BY "hunter2")',
      'SELECT CAST(@a AS "hunter2")',
      'SELECT ("x", 1 FROM t)',
    ]) {
      expect(clean(sql, lite), isNull, reason: sql);
    }
    // the self-compare of an increment of the builder stays
    expect(
      clean('UPDATE "t" SET "age" = "age" + @age_p1 WHERE "id" = @id_p0', lite),
      isNotNull,
    );
  });

  test('SQLite: the known limits send the text, as the builder does', () {
    // each of these is also what the query builder writes
    for (String sql in <String>[
      'SELECT * FROM t WHERE "hunter2" = @p0',
      'SELECT * FROM t WHERE "hunter2" IS NULL',
      'SELECT sum("hunter2") FROM t',
      'SELECT * FROM t WHERE "a" = date("hunter2")',
      'SELECT "hunter2" FROM t',
      'INSERT INTO "t" ("a") VALUES (@a) RETURNING "hunter2"',
      'UPDATE "t" SET "a" = @a RETURNING "hunter2"',
      'DELETE FROM "t" WHERE "id" = @id RETURNING "hunter2"',
      'SELECT * FROM t ORDER BY "hunter2"',
      'SELECT a as "hunter2" FROM t',
    ]) {
      expect(clean(sql, lite), isNotNull, reason: sql);
    }
  });

  test('SQLite: the names of the query builder stay visible', () {
    for (String sql in <String>[
      'SELECT "id","users"."email" as "mail" FROM "users" WHERE "name" like @name_p0 LIMIT @dox_limit',
      'SELECT count(*) as total, max("price") FROM "users" WHERE "id" > @id_p0 GROUP BY "team" HAVING sum("n") > @n',
      'UPDATE "users" SET "name" = @name_p1, "age" = @age_p2 WHERE "id" = @id_p0',
      'INSERT INTO "users" ("id","name") VALUES (@id_p0,@name_p1) ON CONFLICT ("id") DO UPDATE SET "name" = excluded."name"',
      'SELECT * FROM "a" INNER JOIN "b" ON "a"."id" = "b"."a_id" WHERE ("x" = @x OR "y" = @y) ORDER BY "a"."id" desc',
      'SELECT * FROM "users" WHERE "id" IN (SELECT "user_id" FROM "posts" WHERE "n" > @n)',
      'SELECT CASE WHEN "a" > @a THEN @b ELSE @c END FROM "t"',
      'SELECT DISTINCT "name" FROM "users" WHERE "x" BETWEEN @a AND @b',
    ]) {
      expect(clean(sql, lite), sql, reason: sql);
    }
  });

  test('a number with an exponent or a leading dot is one ?', () {
    expect(
      clean(
        'SELECT a FROM t WHERE a = .5e-3 AND b = 5.e3 AND c = 1E+10 '
        'AND d = 1e-3 AND e = .5 AND f = 2.5E-10',
      ),
      'SELECT a FROM t WHERE a = ? AND b = ? AND c = ? AND d = ? AND e = ? '
      'AND f = ?',
    );
    // a hex number does not take the sign after its E: `0x1E + 5`
    expect(clean('SELECT 0x1E+5'), 'SELECT ?+?');
    // a name with a dot and a digit is not a number
    expect(
      clean('SELECT t.a FROM t WHERE x = 1-2'),
      'SELECT t.a FROM t WHERE x = ?-?',
    );
  });

  test('numbers become ? and placeholders stay', () {
    expect(
      clean('SELECT a FROM t WHERE x = 1e10 AND y = 0xFF AND z = 2.5'),
      'SELECT a FROM t WHERE x = ? AND y = ? AND z = ?',
    );
    expect(
      clean(r'SELECT a FROM t WHERE b = $1 AND c = $2'),
      r'SELECT a FROM t WHERE b = $1 AND c = $2',
    );
    expect(
      clean('SELECT col1 FROM t2 WHERE a = :a1 AND b = @b2 AND c = ?', my),
      'SELECT col1 FROM t2 WHERE a = :a1 AND b = @b2 AND c = ?',
    );
    expect(clean('SELECT a::int FROM t'), 'SELECT a::int FROM t');
  });

  test('quoted forms by dialect', () {
    expect(clean('SELECT "a" FROM t'), isNotNull);
    expect(clean('SELECT "a" FROM t', lite), isNotNull);
    expect(clean('SELECT "a" FROM t', my), isNull);
    expect(clean('SELECT "a" FROM t', other), isNull);
    expect(clean('SELECT `a` FROM t', my), isNotNull);
    expect(clean('SELECT `a` FROM t', lite), isNotNull);
    expect(clean('SELECT `a` FROM t'), isNull);
    expect(clean('SELECT `a` FROM t', other), isNull);
    // only plain-name content, no doubled quote
    expect(clean('SELECT "a b" FROM t'), isNull);
    expect(clean('SELECT "a""b" FROM t'), isNull);
    expect(clean('SELECT "1a" FROM t'), isNull);
    // SQLite: a word-like "value" after an operator is withheld
    expect(clean('SELECT * FROM t WHERE pw = "hunter2"', lite), isNull);
    // the known limit: in the list of columns a text and a name look the same
    expect(clean('SELECT "hunter2" FROM t', lite), isNotNull);
    expect(clean('SELECT * FROM t WHERE e = "ann@x.com"', lite), isNull);
  });

  test('anything not on the list makes the text unsafe', () {
    for (String sql in <String>[
      "SELECT 'x'",
      'SELECT a -- c',
      'SELECT a /* c */',
      'SELECT a # c',
      r'SELECT a\b',
      'SELECT a[1]',
      'SELECT {a}',
      r'SELECT $x',
      r'SELECT $1a',
      'SELECT @7',
      'SELECT @',
      'SELECT a */',
      'SELECT \u0000',
    ]) {
      expect(clean(sql), isNull, reason: sql);
    }
  });

  test('verbOf gives a known first verb only', () {
    expect(SqlText.verbOf("  select 'x'"), 'SELECT');
    expect(SqlText.verbOf("insert'x'"), 'INSERT');
    expect(SqlText.verbOf("hunter2 'x'"), isNull);
    expect(SqlText.verbOf('SELECTED'), isNull);
    expect(SqlText.verbOf(''), isNull);
  });

  test('a long text is read in one pass; a long unsafe one stops early', () {
    String safe =
        'SELECT a FROM t WHERE ${List<String>.generate(3000, (int i) => 'c$i = @p$i').join(' AND ')}';
    expect(identical(clean(safe), safe), isTrue);
    expect(clean("SELECT 'x' ${'a' * 100000}"), isNull);
  });

  group('fuzz: withheld, or no literal or comment in any output', () {
    for (SqlDialect d in SqlDialect.values) {
      test(d.name, () {
        expect(fuzzLeaks(realCleaner, d, <int>[1, 2, 3], 4000), 0);
      });
    }
  });

  test('soup: the mark in any quote or comment never shows', () {
    expect(soupLeaks(realCleaner, <int>[11, 12, 13], 5000), 0);
  });

  test('the property tests catch a cleaner that accepts everything', () {
    expect(soupLeaks(acceptAllMutant, <int>[11], 2000), greaterThan(100));
    for (SqlDialect d in SqlDialect.values) {
      expect(fuzzLeaks(acceptAllMutant, d, <int>[1], 1000), greaterThan(100));
    }
  });
}
