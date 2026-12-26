// =============================================
// GROWLOG - SchemaRegistry, Migration v45, SafeTableRebuild & Recovery Tests
// =============================================

import 'dart:convert';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:growlog_app/database/database_helper.dart';
import 'package:growlog_app/database/database_recovery.dart';
import 'package:growlog_app/database/schema_registry.dart';
import 'package:growlog_app/database/migrations/safe_table_rebuild.dart';
import 'package:growlog_app/database/migrations/scripts/migration_v45.dart';
import 'package:growlog_app/models/backup_result.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('SchemaRegistry & Fresh v45 Schema Parity', () {
    test(
      'SchemaRegistry initializes all schemas v13..v45 without null crash',
      () {
        final schemas = SchemaRegistry.schemas;
        expect(schemas.containsKey(43), isTrue);
        expect(schemas.containsKey(44), isTrue);
        expect(schemas.containsKey(45), isTrue);
        for (final version in [13, 14, 20, 35, 36, 40, 41, 42, 43, 44, 45]) {
          final schema = SchemaRegistry.getSchema(version);
          expect(schema, isNotNull, reason: 'Schema v$version must exist');
        }
        final v45 = SchemaRegistry.getSchema(45)!;
        expect(v45.requiredTables.length, equals(19));
        expect(v45.requiredTables.containsKey('rdwc_recipes'), isTrue);
        expect(v45.requiredTables.containsKey('fertilizer_sets'), isTrue);
        expect(v45.requiredTables.containsKey('app_settings'), isTrue);
      },
    );

    test(
      'Fresh DatabaseHelper v45 schema passes SchemaRegistry.validateSchema(45)',
      () async {
        final tempDir = await Directory.systemTemp.createTemp(
          'plantry_v45_fresh_',
        );
        addTearDown(() async {
          await DatabaseHelper.instance.close();
          DatabaseHelper.setTestDatabase(null);
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });

        await databaseFactoryFfi.setDatabasesPath(tempDir.path);
        await DatabaseHelper.instance.close();
        DatabaseHelper.setTestDatabase(null);

        final db = await DatabaseHelper.instance.database;
        final version = await db.getVersion();
        expect(version, equals(DatabaseHelper.currentDbVersion));
        expect(version, equals(45));

        final isValid = await SchemaRegistry.validateSchema(db, 45);
        expect(isValid, isTrue, reason: 'Fresh v45 DB failed validation');
      },
    );
  });

  group('Migration v45 Healing & Partial Unique Index', () {
    test(
      'migrationV45 heals missing rdwc_systems.archived_at, photos.image_path -> file_path, '
      'missing hardware columns, and converts idx_rooms_name_unique to partial index',
      () async {
        final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
        addTearDown(() => db.close());

        // Simulate a v43/legacy drifted DB
        await db.execute('''
          CREATE TABLE rooms (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            name TEXT NOT NULL,
            archived INTEGER DEFAULT 0
          )
        ''');
        await db.execute(
          'CREATE UNIQUE INDEX idx_rooms_name_unique ON rooms(name)',
        );

        await db.execute('''
          CREATE TABLE rdwc_systems (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            name TEXT NOT NULL,
            max_capacity REAL NOT NULL,
            current_level REAL DEFAULT 0,
            bucket_count INTEGER DEFAULT 4,
            archived INTEGER DEFAULT 0
          )
        ''');

        await db.execute('''
          CREATE TABLE plant_logs (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            plant_id INTEGER NOT NULL,
            day_number INTEGER NOT NULL,
            action_type TEXT NOT NULL
          )
        ''');

        // Legacy photos schema with image_path instead of file_path
        await db.execute('''
          CREATE TABLE photos (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            log_id INTEGER NOT NULL,
            image_path TEXT NOT NULL,
            created_at TEXT DEFAULT (datetime('now'))
          )
        ''');
        await db.insert('plant_logs', {
          'id': 1,
          'plant_id': 1,
          'day_number': 1,
          'action_type': 'NOTE',
        });
        await db.insert('photos', {
          'id': 10,
          'log_id': 1,
          'image_path': '/tmp/legacy_photo.jpg',
        });

        // Legacy minimal hardware table missing extended columns
        await db.execute('''
          CREATE TABLE hardware (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            room_id INTEGER NOT NULL,
            name TEXT NOT NULL,
            type TEXT NOT NULL,
            active INTEGER DEFAULT 1
          )
        ''');

        await db.execute('''
          CREATE TABLE fertilizer_sets (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            name TEXT NOT NULL
          )
        ''');
        await db.execute('''
          CREATE TABLE fertilizer_set_items (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            set_id INTEGER NOT NULL,
            fertilizer_id INTEGER NOT NULL,
            amount REAL NOT NULL
          )
        ''');

        // Run Migration v45 inside transaction with foreign_keys = OFF (matching DatabaseHelper._onConfigure)
        await db.execute('PRAGMA foreign_keys = OFF');
        await db.transaction((txn) async {
          await migrationV45.up(txn);
        });
        await db.execute('PRAGMA foreign_keys = ON');

        // 1. rdwc_systems.archived_at exists
        final rdwcCols = await db.rawQuery('PRAGMA table_info(rdwc_systems)');
        expect(rdwcCols.map((c) => c['name']).contains('archived_at'), isTrue);

        // 2. photos.image_path migrated to file_path with row preserved
        final photoCols = await db.rawQuery('PRAGMA table_info(photos)');
        expect(photoCols.map((c) => c['name']).contains('file_path'), isTrue);
        expect(photoCols.map((c) => c['name']).contains('image_path'), isFalse);
        final photos = await db.query('photos');
        expect(photos.length, equals(1));
        expect(photos.first['file_path'], equals('/tmp/legacy_photo.jpg'));

        // 3. All production v45 hardware columns present
        final hwCols = await db.rawQuery('PRAGMA table_info(hardware)');
        final expectedHwCols = SchemaRegistry.getSchema(
          45,
        )!.requiredTables['hardware']!;
        expect(hwCols.length, equals(expectedHwCols.length));

        // 4. Partial unique index allows reusing archived room name
        await db.insert('rooms', {'name': 'Zelt 1', 'archived': 1});
        final newActiveId = await db.insert('rooms', {
          'name': 'Zelt 1',
          'archived': 0,
        });
        expect(newActiveId, greaterThan(0));

        // Duplicate ACTIVE room name is still rejected
        await expectLater(
          db.insert('rooms', {'name': 'Zelt 1', 'archived': 0}),
          throwsA(isA<DatabaseException>()),
        );
      },
    );
  });

  group('SafeTableRebuild Child-Cascade Protection & DatabaseRecovery', () {
    test(
      'SafeTableRebuild aborts and rolls back when foreign_keys = ON triggers ON DELETE CASCADE on child rows',
      () async {
        final db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
        addTearDown(() => db.close());

        await db.execute('PRAGMA foreign_keys = ON');
        await db.execute('''
          CREATE TABLE parent_items (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            title TEXT NOT NULL
          )
        ''');
        await db.execute('''
          CREATE TABLE child_items (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            parent_id INTEGER NOT NULL,
            FOREIGN KEY (parent_id) REFERENCES parent_items(id) ON DELETE CASCADE
          )
        ''');

        await db.insert('parent_items', {'id': 1, 'title': 'Parent'});
        await db.insert('child_items', {'id': 1, 'parent_id': 1});

        await expectLater(
          db.transaction((txn) async {
            await SafeTableRebuild.rebuildTable(
              txn,
              tableName: 'parent_items',
              newTableDdl: '''
                CREATE TABLE parent_items_new (
                  id INTEGER PRIMARY KEY AUTOINCREMENT,
                  title TEXT NOT NULL
                )
              ''',
              dataMigration: '''
                INSERT INTO parent_items_new (id, title)
                SELECT id, title FROM parent_items
              ''',
            );
          }),
          throwsA(isA<Exception>()),
        );

        // Transaction rolled back — child row is still intact!
        final childrenAfter = await db.query('child_items');
        expect(childrenAfter.length, equals(1));
      },
    );

    test(
      'DatabaseRecovery.isDatabaseCorrupted detects corrupted bytes and exportToJSON exports typed Map<String, dynamic>',
      () async {
        final tempDir = await Directory.systemTemp.createTemp('plantry_rec_');
        const channel = MethodChannel('plugins.flutter.io/path_provider');
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (_) async => tempDir.path);
        addTearDown(() async {
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
              .setMockMethodCallHandler(channel, null);
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        });

        final validDbPath = p.join(tempDir.path, 'valid.db');
        final validDb = await databaseFactoryFfi.openDatabase(
          validDbPath,
          options: OpenDatabaseOptions(
            version: 1,
            onCreate: (db, _) async {
              await db.execute(
                'CREATE TABLE rooms (id INTEGER PRIMARY KEY, name TEXT)',
              );
              await db.insert('rooms', {'id': 1, 'name': 'Bloom Tent'});
            },
          ),
        );

        final exportRes = await DatabaseRecovery.exportToJSON(validDb);
        await validDb.close();

        expect(exportRes, isA<BackupSuccess>());
        final success = exportRes as BackupSuccess;
        final decoded =
            jsonDecode(await File(success.path).readAsString())
                as Map<String, dynamic>;
        final dataSection = decoded['data'] as Map<String, dynamic>;
        expect((dataSection['rooms'] as List).length, equals(1));

        expect(
          await DatabaseRecovery.isDatabaseCorrupted(validDbPath),
          isFalse,
        );

        final corruptPath = p.join(tempDir.path, 'corrupt.db');
        await File(
          corruptPath,
        ).writeAsBytes(List<int>.generate(4096, (i) => (i * 37) % 256));
        expect(await DatabaseRecovery.isDatabaseCorrupted(corruptPath), isTrue);
      },
    );
  });
}
