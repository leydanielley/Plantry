// =============================================
// GROWLOG - Migration v44 -> v45
// Schema & Index Hardening + Legacy Drift Healing
// =============================================

import 'package:growlog_app/database/migrations/migration.dart';
import 'package:growlog_app/database/migrations/safe_table_rebuild.dart';
import 'package:growlog_app/utils/app_logger.dart';

/// Migration v45:
/// 1. Ensures `rdwc_systems.archived_at` exists (heals DBs previously opened at v43).
/// 2. Heals legacy `photos.image_path` -> `photos.file_path` column drift if present.
/// 3. Ensures all 39 `hardware` columns exist before any table rebuilds/queries.
/// 4. Replaces any non-partial `idx_rooms_name_unique` with a partial unique index
///    (`WHERE archived = 0`) so archived room names can be reused.
/// 5. Adds missing FK lookup indexes on `fertilizer_set_items(set_id)` and
///    `fertilizer_set_items(fertilizer_id)`.
final Migration migrationV45 = Migration(
  version: 45,
  description:
      'Hardening: heal legacy schema drift, partial room unique index, fertilizer_set_items indexes',
  up: (db) async {
    AppLogger.info('Migration_v45', 'Starting schema & index hardening v45...');

    // 1. Ensure rdwc_systems.archived_at exists
    final rdwcCols = await db.rawQuery('PRAGMA table_info(rdwc_systems)');
    final rdwcColNames = rdwcCols.map((r) => r['name'] as String).toSet();
    if (rdwcColNames.isNotEmpty && !rdwcColNames.contains('archived_at')) {
      await db.execute('ALTER TABLE rdwc_systems ADD COLUMN archived_at TEXT');
    }

    // 2. Heal photos.image_path -> photos.file_path if drifted from v14/v17
    final photoCols = await db.rawQuery('PRAGMA table_info(photos)');
    final photoColNames = photoCols.map((r) => r['name'] as String).toSet();
    if (photoColNames.isNotEmpty &&
        !photoColNames.contains('file_path') &&
        photoColNames.contains('image_path')) {
      AppLogger.warning(
        'Migration_v45',
        'Healing photos.image_path -> photos.file_path',
      );
      await SafeTableRebuild.rebuildTable(
        db,
        tableName: 'photos',
        newTableDdl: '''
          CREATE TABLE photos_new (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            log_id INTEGER NOT NULL,
            file_path TEXT NOT NULL,
            created_at TEXT DEFAULT (datetime('now')),
            FOREIGN KEY (log_id) REFERENCES plant_logs(id) ON DELETE CASCADE
          )
        ''',
        dataMigration: '''
          INSERT INTO photos_new (id, log_id, file_path, created_at)
          SELECT id, log_id, image_path, COALESCE(created_at, datetime('now'))
          FROM photos
        ''',
        indexes: [
          'CREATE INDEX IF NOT EXISTS idx_photos_log ON photos(log_id)',
          'CREATE INDEX IF NOT EXISTS idx_photos_log_lookup ON photos(log_id, created_at DESC)',
        ],
      );
    }

    // 3. Ensure all hardware columns exist
    final hwCols = await db.rawQuery('PRAGMA table_info(hardware)');
    final hwColNames = hwCols.map((r) => r['name'] as String).toSet();
    if (hwColNames.isNotEmpty) {
      const hardwareExtraColumns = <String, String>{
        'brand': 'TEXT',
        'model': 'TEXT',
        'wattage': 'INTEGER',
        'quantity': 'INTEGER DEFAULT 1',
        'airflow': 'INTEGER',
        'spectrum': 'TEXT',
        'color_temperature': 'TEXT',
        'dimmable': 'INTEGER',
        'flange_size': 'TEXT',
        'controllable': 'INTEGER',
        'oscillating': 'INTEGER',
        'diameter': 'INTEGER',
        'cooling_power': 'INTEGER',
        'heating_power': 'INTEGER',
        'coverage': 'REAL',
        'has_thermostat': 'INTEGER',
        'humidification_rate': 'INTEGER',
        'pump_rate': 'INTEGER',
        'is_digital': 'INTEGER',
        'program_count': 'INTEGER',
        'dripper_count': 'INTEGER',
        'capacity': 'INTEGER',
        'material': 'TEXT',
        'has_chiller': 'INTEGER',
        'has_air_pump': 'INTEGER',
        'filter_diameter': 'TEXT',
        'filter_length': 'INTEGER',
        'controller_type': 'TEXT',
        'output_count': 'INTEGER',
        'controller_functions': 'TEXT',
        'specifications': 'TEXT',
        'purchase_date': 'TEXT',
        'purchase_price': 'REAL',
        'notes': 'TEXT',
        'active': 'INTEGER DEFAULT 1',
        'created_at': 'TEXT',
      };
      for (final entry in hardwareExtraColumns.entries) {
        if (!hwColNames.contains(entry.key)) {
          await db.execute(
            'ALTER TABLE hardware ADD COLUMN ${entry.key} ${entry.value}',
          );
        }
      }
    }

    // 4. Replace non-partial idx_rooms_name_unique with partial index (WHERE archived = 0)
    // Only create unique index if existing active rooms have no duplicate names;
    // otherwise create a non-unique lookup index so user data is never lost.
    await db.execute('DROP INDEX IF EXISTS idx_rooms_name_unique');
    final roomTable = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type='table' AND name='rooms'",
    );
    if (roomTable.isNotEmpty) {
      final dupRooms = await db.rawQuery('''
        SELECT name, COUNT(*) as cnt
        FROM rooms
        WHERE archived = 0
        GROUP BY name
        HAVING cnt > 1
      ''');
      if (dupRooms.isEmpty) {
        await db.execute(
          'CREATE UNIQUE INDEX IF NOT EXISTS idx_rooms_name_unique ON rooms(name) WHERE archived = 0',
        );
      } else {
        AppLogger.warning(
          'Migration_v45',
          'Active rooms contain duplicate names; creating non-unique index on rooms(name) to preserve user data',
        );
        await db.execute(
          'CREATE INDEX IF NOT EXISTS idx_rooms_name_unique ON rooms(name)',
        );
      }
    }

    // 5. Ensure fertilizer_set_items table & FK indexes exist
    final fsiTable = await db.rawQuery(
      "SELECT name FROM sqlite_master WHERE type='table' AND name='fertilizer_set_items'",
    );
    if (fsiTable.isNotEmpty) {
      await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_fertilizer_set_items_set ON fertilizer_set_items(set_id)',
      );
      await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_fertilizer_set_items_fertilizer ON fertilizer_set_items(fertilizer_id)',
      );
    }

    AppLogger.info('Migration_v45', 'Migration v45 completed');
  },
  down: (db) async {
    throw UnsupportedError(
      'migration_v45: downgrade not supported (use pre-migration backup)',
    );
  },
);
