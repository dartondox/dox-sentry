import 'package:dox_sentry/src/instruments/query_instrument.dart';
import 'package:dox_sentry/src/instruments/sql_text.dart';
import 'package:test/test.dart';

(String?, String?, String?, String) shape(
  String sql, [
  SqlDialect d = SqlDialect.postgres,
]) => QueryInstrument.shapeFor(sql, d, 'postgresql');

void main() {
  test('only SELECT, INSERT, UPDATE, DELETE and WITH send text', () {
    for (String sql in <String>[
      'SET app.tenant = acme_secret',
      'SET ROLE alice',
      'SET search_path TO tenant_bob',
    ]) {
      (String?, String?, String?, String) s = shape(sql);
      expect(s.$1, isNull, reason: sql);
      expect(s.$2, 'SET');
      expect(s.$3, isNull);
      expect(s.$4, 'SET');
    }
    // statements of migrations: withheld, named after their verb
    (String?, String?, String?, String) create = shape(
      'CREATE TABLE "users" ("id" serial)',
    );
    expect(create.$1, isNull);
    expect(create.$4, 'CREATE');
    expect(shape('ALTER TABLE "users" ADD COLUMN "a" text').$4, 'ALTER');
    // an unknown first word: named after the database system
    expect(shape('VACUUM').$4, 'postgresql');
    expect(shape('VACUUM').$2, isNull);
    // the five that send
    expect(shape('SELECT * FROM "users"').$1, 'SELECT * FROM "users"');
    expect(shape('WITH a AS (SELECT 1) SELECT * FROM a').$1, isNotNull);
  });

  test('upserts of the builder give the right table', () {
    String pg =
        'INSERT INTO "users" ("id","name") VALUES (@id_p0,@name_p1) ON CONFLICT ("id") DO UPDATE SET "name" = excluded."name"';
    String my =
        'INSERT INTO `users` (`id`,`name`) VALUES (@id_p0,@name_p1) ON DUPLICATE KEY UPDATE `name` = VALUES(`name`)';
    expect(shape(pg).$4, 'INSERT users');
    expect(shape(pg, SqlDialect.sqlite).$4, 'INSERT users');
    expect(shape(my, SqlDialect.mysql).$4, 'INSERT users');
  });

  test('a schema-qualified name gives the last part', () {
    expect(
      shape('SELECT * FROM "public"."users" WHERE "id" = @id_p0').$3,
      'users',
    );
    expect(shape('SELECT * FROM `db`.`users`', SqlDialect.mysql).$3, 'users');
    expect(shape('SELECT * FROM public.users').$3, 'users');
  });

  test('only a text that is sent unchanged is cached', () {
    // a number makes the clean text differ: it is sent, not cached
    expect(shape('SELECT * FROM "t" LIMIT 5').$1, 'SELECT * FROM "t" LIMIT ?');
  });
}
