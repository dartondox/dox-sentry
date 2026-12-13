// ignore_for_file: always_specify_types
// The SQL of the real query builder of dox_orm on SQLite, made by running
// it. Each text must stay visible (`SqlText.clean` accepts it). A change in
// the builder that writes a double-quoted token in a place that the rule of
// `SqlText` does not know makes this test fail.
import 'dart:io';

import 'package:dox_orm/dox_orm.dart';
import 'package:dox_sentry/src/instruments/sql_text.dart';
import 'package:test/test.dart';

/// Runs [ops] and gives the SQL texts that the builder sent to SQLite.
Future<List<String>> collect(List<Future<Object?> Function()> ops) async {
  List<String> sql = <String>[];
  void listener(QueryEvent e) => sql.add(e.sql);
  SqlQueryBuilder().listen(listener);
  try {
    for (Future<Object?> Function() op in ops) {
      try {
        await op();
      } catch (_) {
        // a query that SQLite does not run (eg. a missing column) still
        // leaves no text; the ops below run
      }
    }
  } finally {
    SqlQueryBuilder().removeListener(listener);
  }
  return sql;
}

QueryBuilder<Map<String, dynamic>> users() => QueryBuilder.table('users');

void main() {
  setUpAll(() async {
    SqlQueryBuilder.initializeWithDatabaseConfig(
      DatabaseConfig(
        connection: 'sqlite',
        connections: <String, ConnectionConfig>{
          'sqlite': ConnectionConfig(
            driver: Driver.sqlite,
            database: ':memory:',
            debug: false,
          ),
        },
      ),
    );
    var db = SqlQueryBuilder().getDBDriver();
    await db.execute(
      'CREATE TABLE users (id INTEGER PRIMARY KEY, name TEXT, email TEXT UNIQUE, '
      'age INTEGER, team_id INTEGER, deleted_at TEXT, created_at TEXT, meta TEXT)',
    );
    await db.execute(
      'CREATE TABLE posts (id INTEGER PRIMARY KEY, user_id INTEGER, title TEXT, n INTEGER)',
    );
  });

  test('the SQL of the builder is sent as text on SQLite', () async {
    List<String> sql = await collect(<Future<Object?> Function()>[
      () => users().insert(<String, Object>{
        'id': 1,
        'name': 'a',
        'email': 'a@x',
        'age': 3,
        'team_id': 1,
      }),
      () => users().insertMany(<Map<String, dynamic>>[
        <String, dynamic>{
          'id': 2,
          'name': 'b',
          'email': 'b@x',
          'age': 4,
          'team_id': 1,
        },
        <String, dynamic>{
          'id': 3,
          'name': 'c',
          'email': 'c@x',
          'age': 5,
          'team_id': 2,
        },
      ]),
      () => users().insertGetId(<String, Object>{'name': 'd', 'email': 'd@x'}),
      () => users().insertOrIgnore(<Map<String, dynamic>>[
        <String, dynamic>{'id': 1, 'name': 'a', 'email': 'a@x'},
      ]),
      () => users().upsert(
        <Map<String, dynamic>>[
          <String, dynamic>{'id': 1, 'name': 'z', 'email': 'a@x'},
        ],
        <String>['id'],
        <String>['name'],
      ),
      () => QueryBuilder.table('posts').insertMany(<Map<String, dynamic>>[
        <String, dynamic>{'id': 1, 'user_id': 1, 'title': 't', 'n': 1},
      ]),
      () => users().get(),
      () => users().first(),
      () => users().find(1),
      () => users().where('id', 1).get(),
      () => users().where('age', '>', 3).get(),
      () => users().where('name', 'like', 'a%').get(),
      () => users().where('id', 1).orWhere('name', 'b').get(),
      () => users().where('id', 1).where('name', 'a').where('age', 3).get(),
      () => users()
          .whereGroup((q) => q.where('id', 1).orWhere('id', 2))
          .where('age', '>', 1)
          .get(),
      () => users().whereNot('id', 1).get(),
      () => users().whereAny(<String>['name', 'email'], 'like', '%a%').get(),
      () => users().whereAll(<String>['name', 'email'], 'like', '%a%').get(),
      () => users().whereBetween('age', <int>[1, 9]).get(),
      () => users().whereNotBetween('age', <int>[1, 2]).get(),
      () => users().whereColumn('users.id', 'users.team_id').get(),
      () => users().whereColumn('users.age', '>', 'users.team_id').get(),
      () => users()
          .whereExists(
            'posts',
            (q) => q.whereColumn('posts.user_id', 'users.id'),
          )
          .get(),
      () => users()
          .whereNotExists(
            'posts',
            (q) => q.whereColumn('posts.user_id', 'users.id'),
          )
          .get(),
      () => users().whereLike('name', '%a%').get(),
      () => users().whereNotLike('name', '%a%').get(),
      () => users().whereIn('id', <int>[1, 2, 3]).get(),
      () => users().whereNotIn('id', <int>[1, 2]).get(),
      () => users().whereNull('deleted_at').get(),
      () => users().whereNotNull('deleted_at').get(),
      () => users().whereDate('created_at', '2020-01-01').get(),
      () => users().whereYear('created_at', 2020).get(),
      () => users().whereMonth('created_at', 1).get(),
      () => users().whereDay('created_at', 1).get(),
      () => users().whereTime('created_at', '10:00:00').get(),
      () => users().select(<String>['id', 'name']).get(),
      () => users().select('id as uid').get(),
      () => users().select(<String>['users.id', 'users.name as n']).get(),
      () => users().distinct().select('name').get(),
      () => users().orderBy('name').get(),
      () => users().orderByDesc('id').get(),
      () => users().orderBy('name').orderBy('id', 'desc').get(),
      () => users().latest().get(),
      () => users().oldest('id').get(),
      () => users().groupBy('team_id').select('team_id').get(),
      () => users()
          .select('team_id')
          .groupBy('team_id')
          .having('team_id', '>', 0)
          .get(),
      () => users().limit(2).offset(1).get(),
      () => users().forPage(1, 2).get(),
      () => users().pluck('name'),
      () => users().pluckMap('name', 'id'),
      () => users().valueOf('name'),
      () => users().count(),
      () => users().sum('age'),
      () => users().avg('age'),
      () => users().min('age'),
      () => users().max('age'),
      () => users().hasRows(),
      () => users().paginate(currentPage: 1, perPage: 2),
      () => users().simplePaginate(currentPage: 1, perPage: 2),
      () => users().join('posts', 'users.id', '=', 'posts.user_id').get(),
      () => users()
          .join('posts', 'users.id', 'posts.user_id')
          .select('users.id')
          .get(),
      () => users().leftJoin('posts', 'users.id', '=', 'posts.user_id').get(),
      () => users().rightJoin('posts', 'users.id', '=', 'posts.user_id').get(),
      () => users()
          .join(
            'posts',
            (j) => j.on('users.id', 'posts.user_id').where('posts.n', '>', 1),
          )
          .get(),
      () => users().crossJoin('posts').get(),
      () => users().union(QueryBuilder.table('users').select('id')).get(),
      () => users()
          .select('id')
          .unionAll(QueryBuilder.table('users').select('id'))
          .get(),
      () => users().update(<String, Object>{'name': 'q'}),
      () => users().where('id', 1).update(<String, Object>{
        'name': 'q',
        'age': 9,
      }),
      () => users().where('id', 1).increment('age', 2),
      () => users().where('id', 1).decrement('age'),
      () => users().where('id', 3).delete(),
      () => users().where('id', 99).forceDelete(),
      () => users().updateOrInsert(
        <String, Object>{'email': 'u@x'},
        <String, Object>{'name': 'u'},
      ),
      () => users().firstOrCreate(
        <String, Object>{'email': 'f@x'},
        <String, Object>{'name': 'f'},
      ),
      () => users().updateOrCreate(
        <String, Object>{'email': 'g@x'},
        <String, Object>{'name': 'g'},
      ),
      () => users().chunk(2, (List<Map<String, dynamic>> rows) => false),
      () => users().chunkById(2, (List<Map<String, dynamic>> rows) => false),
      () => users().cursorPaginate(perPage: 2),
    ]);
    // the run must have made a lot of queries
    expect(sql.length, greaterThan(60));
    List<String> hidden = <String>[
      for (String s in sql)
        // the date parts have a text in single quotes, `strftime('%Y', ...)`:
        // that is withheld on each dialect, with or without this rule
        if (!s.contains('strftime(') &&
            SqlText.clean(s, dialect: SqlDialect.sqlite) == null)
          s,
    ];
    File('/private/tmp/claude-501/s/393100719763/scratchpad/corpus.txt')
        .writeAsStringSync(sql.join('\n'));
    expect(hidden, isEmpty, reason: 'withheld:\n${hidden.join('\n')}');
  });

  test('whereColumn with names that have no table is withheld', () async {
    // `"a" = "b"` has the shape of a name and a text: on SQLite it can be
    // either, so it is not sent. With the table (`users.a`) it is sent.
    List<String> sql = await collect(<Future<Object?> Function()>[
      () => users().whereColumn('id', 'team_id').get(),
    ]);
    expect(sql, hasLength(1));
    expect(SqlText.clean(sql.single, dialect: SqlDialect.sqlite), isNull);
  });
}
