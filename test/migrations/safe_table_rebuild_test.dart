import 'package:flutter_test/flutter_test.dart';
import 'package:growlog_app/database/migrations/safe_table_rebuild.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  test(
    'rebuild replaces a leftover temporary table and preserves source data',
    () async {
      final db = await databaseFactoryFfi.openDatabase(
        inMemoryDatabasePath,
        options: OpenDatabaseOptions(
          version: 1,
          onCreate: (db, version) async {
            await db.execute(
              'CREATE TABLE sample (id INTEGER PRIMARY KEY, value TEXT NOT NULL)',
            );
            await db.insert('sample', {'id': 1, 'value': 'source'});
            await db.execute(
              'CREATE TABLE sample_new (id INTEGER PRIMARY KEY, stale TEXT)',
            );
            await db.insert('sample_new', {'id': 2, 'stale': 'leftover'});
          },
        ),
      );

      try {
        await db.transaction(
          (txn) => SafeTableRebuild.rebuildTable(
            txn,
            tableName: 'sample',
            newTableDdl:
                'CREATE TABLE sample_new (id INTEGER PRIMARY KEY, value TEXT NOT NULL)',
            dataMigration:
                'INSERT INTO sample_new (id, value) SELECT id, value FROM sample',
          ),
        );

        expect(await db.query('sample'), [
          {'id': 1, 'value': 'source'},
        ]);
        expect(
          await db.rawQuery(
            "SELECT name FROM sqlite_master WHERE type='table' AND name='sample_new'",
          ),
          isEmpty,
        );
      } finally {
        await db.close();
      }
    },
  );

  test('row loss aborts the rebuild and rolls back the transaction', () async {
    final db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: 1,
        onCreate: (db, version) async {
          await db.execute(
            'CREATE TABLE sample (id INTEGER PRIMARY KEY, value TEXT NOT NULL)',
          );
          await db.insert('sample', {'id': 1, 'value': 'first'});
          await db.insert('sample', {'id': 2, 'value': 'second'});
        },
      ),
    );

    try {
      await expectLater(
        db.transaction(
          (txn) => SafeTableRebuild.rebuildTable(
            txn,
            tableName: 'sample',
            newTableDdl:
                'CREATE TABLE sample_new (id INTEGER PRIMARY KEY, value TEXT NOT NULL)',
            dataMigration:
                "INSERT INTO sample_new (id, value) SELECT id, value FROM sample WHERE id = 1",
          ),
        ),
        throwsA(isA<StateError>()),
      );

      expect(await db.query('sample'), [
        {'id': 1, 'value': 'first'},
        {'id': 2, 'value': 'second'},
      ]);
      expect(
        await db.rawQuery(
          "SELECT name FROM sqlite_master WHERE type='table' AND name='sample_new'",
        ),
        isEmpty,
      );
    } finally {
      await db.close();
    }
  });
}
