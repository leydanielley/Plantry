import 'package:flutter_test/flutter_test.dart';
import 'package:growlog_app/database/migrations/scripts/migration_v40.dart';
import 'package:growlog_app/database/migrations/scripts/migration_v41.dart';
import 'package:growlog_app/database/migrations/scripts/migration_v42.dart';
import 'package:growlog_app/database/migrations/scripts/migration_v43.dart';
import 'package:growlog_app/database/migrations/scripts/migration_v44.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  test('migrations v40-v44 can be applied repeatedly', () async {
    final db = await databaseFactoryFfi.openDatabase(
      inMemoryDatabasePath,
      options: OpenDatabaseOptions(
        version: 1,
        onCreate: (db, version) async {
          await db.execute('CREATE TABLE fertilizers (id INTEGER PRIMARY KEY)');
          await db.execute('CREATE TABLE rooms (id INTEGER PRIMARY KEY)');
          await db.execute('CREATE TABLE rdwc_logs (id INTEGER PRIMARY KEY)');
          await db.execute(
            'CREATE TABLE rdwc_systems (id INTEGER PRIMARY KEY)',
          );
          await db.execute(
            'CREATE TABLE rdwc_recipes (id INTEGER PRIMARY KEY)',
          );
        },
      ),
    );

    try {
      final migrations = [
        migrationV40,
        migrationV41,
        migrationV42,
        migrationV43,
        migrationV44,
      ];

      for (final migration in migrations) {
        await migration.up(db);
      }
      for (final migration in migrations) {
        await migration.up(db);
      }

      Future<Set<String>> columnsFor(String table) async {
        final columns = await db.rawQuery('PRAGMA table_info($table)');
        return columns.map((column) => column['name'] as String).toSet();
      }

      expect(await columnsFor('rooms'), contains('light_watts'));
      expect(await columnsFor('rdwc_logs'), contains('log_status'));
      expect(
        await columnsFor('rdwc_systems'),
        containsAll(['ec_warning_min', 'ec_warning_max', 'archived_at']),
      );
      expect(await columnsFor('rdwc_recipes'), contains('phase'));
      expect(
        await db.rawQuery(
          "SELECT name FROM sqlite_master WHERE type='table' AND name IN "
          "('fertilizer_sets', 'fertilizer_set_items')",
        ),
        hasLength(2),
      );
    } finally {
      await db.close();
    }
  });
}
