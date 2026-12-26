// =============================================
// GROWLOG - Database Helper
// =============================================
import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:synchronized/synchronized.dart';

import 'package:sqflite/sqflite.dart';
import 'package:path/path.dart';
import 'package:growlog_app/utils/app_logger.dart';
import 'package:growlog_app/database/migrations/migration_manager.dart';
import 'package:growlog_app/database/database_recovery.dart';

/// Callback invoked when the database enters an unrecoverable state.
///
/// The UI layer (SplashScreen) registers this callback to show the
/// recovery dialog. Called on the isolate that called [DatabaseHelper.database].
///
/// [result] is the [RecoveryFailed] result from [MigrationManagerRecovery.attemptRecovery].
///          May be null when the unrecoverable state was detected without a
///          recovery attempt (e.g. diagnosis directly returned unrecoverable).
typedef RecoveryDialogCallback = Future<void> Function(RecoveryFailed? result);

class DatabaseHelper {
  /// Single source of truth for the production SQLite schema version.
  static const int currentDbVersion = 45;

  static final DatabaseHelper instance = DatabaseHelper._init();
  static Database? _database;
  static final _lock =
      Lock(); // Mutex prevents race condition on concurrent initialization

  /// Global maintenance mutex serializing full-DB operations (backup import,
  /// database rebuild, full data reset) that temporarily toggle PRAGMA foreign_keys.
  static final Lock maintenanceLock = Lock();

  /// True while database initialization or migration is actively running.
  static bool get isInitializing => _lock.locked;

  /// Registered by the UI layer (SplashScreen) before the first [database]
  /// access. Called when MigrationManager recovery fails completely and the DB
  /// enters read-only / unrecoverable state.
  ///
  /// If null, the error is logged but the app continues (useful in tests).
  static RecoveryDialogCallback? onRecoveryRequired;

  DatabaseHelper._init();

  /// Allows test database injection (only for testing!)
  /// This method should only be called from test code
  @visibleForTesting
  static void setTestDatabase(Database? db) {
    _database = db;
  }

  // Thread-safe database initialization with mutex lock.
  // Prevents multiple threads from initializing database simultaneously.
  Future<Database> get database async {
    // Fast path: If already initialized, return immediately
    if (_database != null) return _database!;

    // Slow path: Use lock to ensure only one thread initializes
    return await _lock.synchronized(() async {
      // Double-check pattern: Another thread may have initialized while we waited
      if (_database != null) return _database!;

      try {
        AppLogger.info(
          'DatabaseHelper',
          'Initializing database with mutex lock...',
        );
        _database = await _initDB('growlog.db');
        AppLogger.info('DatabaseHelper', '✅ Database initialized successfully');
        return _database!;
      } catch (e, stackTrace) {
        AppLogger.error(
          'DatabaseHelper',
          'Database initialization failed',
          e,
          stackTrace,
        );
        _database = null; // Reset on failure to allow retry
        rethrow;
      }
    });
  }

  Future<Database> _initDB(String filePath) async {
    final dbPath = await getDatabasesPath();
    final path = join(dbPath, filePath);

    AppLogger.info('DatabaseHelper', 'Opening database at: $path');

    try {
      final db = await openDatabase(
        path,
        version: currentDbVersion,
        onCreate: _createDB,
        onUpgrade: _upgradeDB,
        onDowngrade: _onDowngradeError,
        onConfigure: _onConfigure,
        onOpen: _onOpen,
      );

      // Post-open: diagnose stuck-state and attempt recovery if needed.
      // This runs AFTER sqflite's onUpgrade callback, so user_version is set.
      await _runStartupDiagnosis(db);

      return db;
    } catch (e) {
      AppLogger.error(
        'DatabaseHelper',
        'Database open failed, attempting recovery...',
        e,
      );

      // Attempt database recovery
      final recoveryResult = await DatabaseRecovery.performRecovery(path);

      if (recoveryResult.isSuccess) {
        // Database was repaired (data preserved)
        AppLogger.info(
          'DatabaseHelper',
          '✅ Recovery successful (data preserved), reopening database...',
        );

        // Try opening again
        return await openDatabase(
          path,
          version: currentDbVersion,
          onCreate: _createDB,
          onUpgrade: _upgradeDB,
          onDowngrade: _onDowngradeError,
          onConfigure: _onConfigure,
          onOpen: _onOpen,
        );
      } else if (recoveryResult.wasRecreated) {
        // ⚠️ CRITICAL: Database was deleted and recreated (DATA LOSS!)
        AppLogger.error(
          'DatabaseHelper',
          '⚠️⚠️⚠️ CRITICAL: Database was corrupted and had to be recreated.',
        );
        AppLogger.error('DatabaseHelper', '❌ ALL DATA HAS BEEN LOST!');
        AppLogger.error(
          'DatabaseHelper',
          'Recovery message: ${recoveryResult.message}',
        );

        // Check if emergency backup exists using the typed field
        // (previously used string-match on the message, which was fragile).
        if (recoveryResult.hasEmergencyBackup) {
          AppLogger.warning(
            'DatabaseHelper',
            '💾 Emergency backup available at:\n${recoveryResult.emergencyBackupPath}',
          );
          AppLogger.warning(
            'DatabaseHelper',
            'You may be able to recover data from this JSON file.',
          );
        } else {
          AppLogger.error(
            'DatabaseHelper',
            '⚠️ No emergency backup was created (database was too corrupted).',
          );
          AppLogger.error(
            'DatabaseHelper',
            'Check for manual backups in Settings > Backup if available.',
          );
        }

        // Create fresh database (required for app to continue)
        AppLogger.info(
          'DatabaseHelper',
          'Creating fresh database (app needs to function)...',
        );
        return await openDatabase(
          path,
          version: currentDbVersion,
          onCreate: _createDB,
          onUpgrade: _upgradeDB,
          onDowngrade: _onDowngradeError,
          onConfigure: _onConfigure,
          onOpen: _onOpen,
        );
      } else {
        // Recovery failed completely - cannot open database
        AppLogger.error(
          'DatabaseHelper',
          '❌ Database recovery failed completely - cannot open database',
        );
        AppLogger.error(
          'DatabaseHelper',
          'Failure reason: ${recoveryResult.message}',
        );
        rethrow;
      }
    }
  }

  /// Runs stuck-DB diagnosis after openDatabase() completes.
  ///
  /// Called from [_initDB] after the normal open succeeded.
  /// On stuckInProgress or schemaDrift: attempts recovery.
  /// On unrecoverable: calls [onRecoveryRequired] callback (UI shows dialog).
  Future<void> _runStartupDiagnosis(Database db) async {
    try {
      final manager = MigrationManager();
      final diagnosis = await manager.diagnoseStartupState(
        db,
        currentDbVersion,
      );

      AppLogger.info(
        'DatabaseHelper',
        'Startup diagnosis: ${diagnosis.state} '
            '(actual=${diagnosis.actualVersion} expected=${diagnosis.expectedVersion})',
      );

      switch (diagnosis.state) {
        case DbStartupState.healthy:
        case DbStartupState.migrationNeeded:
          // Normal paths — sqflite's onUpgrade handles migrationNeeded.
          return;

        case DbStartupState.stuckInProgress:
        case DbStartupState.schemaDrift:
          final result = await manager.attemptRecovery(db, diagnosis);
          if (result is RecoveryFailed) {
            AppLogger.error(
              'DatabaseHelper',
              '❌ Recovery failed: ${result.reason}',
            );
            await _triggerRecoveryDialog(result);
          } else if (result is RecoverySuccess) {
            AppLogger.info(
              'DatabaseHelper',
              '✅ Recovery succeeded, DB now at v${result.recoveredToVersion}',
            );
          }

        case DbStartupState.unrecoverable:
          AppLogger.error(
            'DatabaseHelper',
            '❌ DB in unrecoverable state: ${diagnosis.details}',
          );
          await _triggerRecoveryDialog(null);
      }
    } catch (e, stack) {
      // Diagnosis must never crash the startup path — log and continue.
      AppLogger.error(
        'DatabaseHelper',
        '⚠️ Startup diagnosis error (non-fatal)',
        e,
        stack,
      );
    }
  }

  /// Invokes the registered [onRecoveryRequired] callback.
  /// If no callback is registered, only logs.
  Future<void> _triggerRecoveryDialog(RecoveryFailed? result) async {
    final callback = onRecoveryRequired;
    if (callback == null) {
      AppLogger.warning(
        'DatabaseHelper',
        '⚠️ onRecoveryRequired not registered — dialog skipped',
      );
      return;
    }
    try {
      await callback(result);
    } catch (e, stack) {
      AppLogger.error(
        'DatabaseHelper',
        '⚠️ onRecoveryRequired callback threw',
        e,
        stack,
      );
    }
  }

  /// Runs BEFORE sqflite opens its onCreate/onUpgrade transaction.
  /// Per SQLite's official 12-step schema-change specification, foreign_keys
  /// MUST remain OFF during table-rebuild migrations so DROP TABLE does not
  /// trigger ON DELETE CASCADE child data loss (verified after migration via
  /// PRAGMA foreign_key_check, then enabled in [_onOpen]).
  Future<void> _onConfigure(Database db) async {
    await db.rawQuery('PRAGMA busy_timeout = 5000');
    await db.execute('PRAGMA foreign_keys = OFF');
  }

  /// Runs AFTER onCreate/onUpgrade commits and BEFORE openDatabase returns.
  Future<void> _onOpen(Database db) async {
    await db.execute('PRAGMA foreign_keys = ON');
    try {
      if (db.path != inMemoryDatabasePath && !db.path.contains(':memory:')) {
        await db.rawQuery('PRAGMA journal_mode = WAL');
      }
    } catch (e) {
      AppLogger.warning('DatabaseHelper', 'Could not enable WAL mode', e);
    }
  }

  /// Prevent data loss from app downgrades.
  /// If user installs an older version, refuse to open the DB rather than corrupt it.
  Future<void> _onDowngradeError(
    Database db,
    int oldVersion,
    int newVersion,
  ) async {
    AppLogger.error(
      'DatabaseHelper',
      '❌ DOWNGRADE BLOCKED: Database v$oldVersion cannot be downgraded to v$newVersion',
    );

    throw Exception(
      'Cannot downgrade database from version $oldVersion to $newVersion.\n\n'
      'This would cause data loss!\n\n'
      'Please reinstall the latest version of the app.\n\n'
      'If you intentionally want to downgrade, you must first:\n'
      '1. Export your data via Settings > Backup\n'
      '2. Uninstall the app\n'
      '3. Install the older version\n'
      '4. Import your backup',
    );
  }

  Future<void> _upgradeDB(Database db, int oldVersion, int newVersion) async {
    AppLogger.info(
      'DatabaseHelper',
      'Upgrading database',
      'from v$oldVersion to v$newVersion',
    );

    // Handle legacy migration v1 → v2 (already released)
    if (oldVersion < 2) {
      // v1 → v2: Phase-Tracking in plant_logs
      AppLogger.info(
        'DatabaseHelper',
        'Migration 1→2: Adding phase & phase_day_number to plant_logs...',
      );

      await db.execute('''
        ALTER TABLE plant_logs ADD COLUMN phase TEXT
      ''');

      await db.execute('''
        ALTER TABLE plant_logs ADD COLUMN phase_day_number INTEGER
      ''');

      AppLogger.info('DatabaseHelper', '✅ Migration 1→2 complete!');
    }

    // v2 → v3: RDWC System Management
    if (oldVersion < 3 && newVersion >= 3) {
      AppLogger.info(
        'DatabaseHelper',
        'Migration 2→3: Adding RDWC System tables...',
      );

      // RDWC Systems Table
      await db.execute('''
        CREATE TABLE IF NOT EXISTS rdwc_systems (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          name TEXT NOT NULL,
          room_id INTEGER,
          grow_id INTEGER,
          max_capacity REAL NOT NULL,
          current_level REAL DEFAULT 0,
          description TEXT,
          created_at TEXT DEFAULT (datetime('now')),
          archived INTEGER DEFAULT 0,
          FOREIGN KEY (room_id) REFERENCES rooms(id) ON DELETE SET NULL,
          FOREIGN KEY (grow_id) REFERENCES grows(id) ON DELETE SET NULL
        )
      ''');
      await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_rdwc_systems_room ON rdwc_systems(room_id)',
      );
      await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_rdwc_systems_grow ON rdwc_systems(grow_id)',
      );
      await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_rdwc_systems_archived ON rdwc_systems(archived)',
      );

      // RDWC Logs Table (Water Addback Tracking)
      await db.execute('''
        CREATE TABLE IF NOT EXISTS rdwc_logs (
          id INTEGER PRIMARY KEY AUTOINCREMENT,
          system_id INTEGER NOT NULL,
          log_date TEXT DEFAULT (datetime('now')),
          log_type TEXT NOT NULL CHECK(log_type IN ('ADDBACK', 'FULLCHANGE', 'MAINTENANCE', 'MEASUREMENT')),
          level_before REAL,
          water_added REAL,
          level_after REAL,
          water_consumed REAL,
          ph_before REAL,
          ph_after REAL,
          ec_before REAL,
          ec_after REAL,
          note TEXT,
          logged_by TEXT,
          created_at TEXT DEFAULT (datetime('now')),
          FOREIGN KEY (system_id) REFERENCES rdwc_systems(id) ON DELETE RESTRICT
        )
      ''');
      await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_rdwc_logs_system ON rdwc_logs(system_id)',
      );
      await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_rdwc_logs_date ON rdwc_logs(log_date)',
      );
      await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_rdwc_logs_type ON rdwc_logs(log_type)',
      );

      AppLogger.info('DatabaseHelper', '✅ Migration 2→3 complete!');
    }

    // v3 → v4: RDWC bucket tracking & plant linking
    if (oldVersion < 4 && newVersion >= 4) {
      AppLogger.info(
        'DatabaseHelper',
        'Migration 3→4: Adding bucket tracking and plant-to-RDWC linking...',
      );

      // Add bucket_count to rdwc_systems
      await db.execute('''
        ALTER TABLE rdwc_systems ADD COLUMN bucket_count INTEGER DEFAULT 4
      ''');

      // Add rdwc_system_id and bucket_number to plants
      await db.execute('''
        ALTER TABLE plants ADD COLUMN rdwc_system_id INTEGER
      ''');
      await db.execute('''
        ALTER TABLE plants ADD COLUMN bucket_number INTEGER
      ''');

      // Create index for plant-to-system lookup
      await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_plants_rdwc_system ON plants(rdwc_system_id)',
      );

      AppLogger.info('DatabaseHelper', '✅ Migration 3→4 complete!');
    }

    // v4 → v5: Room-RDWC system linking
    if (oldVersion < 5 && newVersion >= 5) {
      AppLogger.info(
        'DatabaseHelper',
        'Migration 4→5: Adding Room-RDWC system linking...',
      );

      // Add rdwc_system_id to rooms
      await db.execute('''
        ALTER TABLE rooms ADD COLUMN rdwc_system_id INTEGER
      ''');

      // Create index for room-to-system lookup
      await db.execute(
        'CREATE INDEX IF NOT EXISTS idx_rooms_rdwc_system ON rooms(rdwc_system_id)',
      );

      AppLogger.info('DatabaseHelper', '✅ Migration 4→5 complete!');
    }

    // v5 → v6: RDWC System hardware specifications
    if (oldVersion < 6 && newVersion >= 6) {
      AppLogger.info(
        'DatabaseHelper',
        'Migration 5→6: Adding RDWC System hardware specs...',
      );

      // Add hardware columns to rdwc_systems
      await db.execute('ALTER TABLE rdwc_systems ADD COLUMN pump_brand TEXT');
      await db.execute('ALTER TABLE rdwc_systems ADD COLUMN pump_model TEXT');
      await db.execute(
        'ALTER TABLE rdwc_systems ADD COLUMN pump_wattage INTEGER',
      );
      await db.execute(
        'ALTER TABLE rdwc_systems ADD COLUMN pump_flow_rate REAL',
      );
      await db.execute('ALTER TABLE rdwc_systems ADD COLUMN accessories TEXT');

      AppLogger.info('DatabaseHelper', '✅ Migration 5→6 complete!');
    }

    // v6 → v7: RDWC System Air Pump & Chiller specifications
    if (oldVersion < 7 && newVersion >= 7) {
      AppLogger.info(
        'DatabaseHelper',
        'Migration 6→7: Adding RDWC System Air Pump & Chiller specs...',
      );

      // Add Air Pump columns to rdwc_systems
      await db.execute(
        'ALTER TABLE rdwc_systems ADD COLUMN air_pump_brand TEXT',
      );
      await db.execute(
        'ALTER TABLE rdwc_systems ADD COLUMN air_pump_model TEXT',
      );
      await db.execute(
        'ALTER TABLE rdwc_systems ADD COLUMN air_pump_wattage INTEGER',
      );
      await db.execute(
        'ALTER TABLE rdwc_systems ADD COLUMN air_pump_flow_rate REAL',
      );

      // Add Chiller columns to rdwc_systems
      await db.execute(
        'ALTER TABLE rdwc_systems ADD COLUMN chiller_brand TEXT',
      );
      await db.execute(
        'ALTER TABLE rdwc_systems ADD COLUMN chiller_model TEXT',
      );
      await db.execute(
        'ALTER TABLE rdwc_systems ADD COLUMN chiller_wattage INTEGER',
      );
      await db.execute(
        'ALTER TABLE rdwc_systems ADD COLUMN chiller_cooling_power INTEGER',
      );

      AppLogger.info('DatabaseHelper', '✅ Migration 6→7 complete!');
    }

    // Use MigrationManager for v7+ migrations
    // Run for any upgrade beyond v7 (MigrationManager handles version detection)
    if (newVersion > 7) {
      final migrationManager = MigrationManager();
      await migrationManager.migrate(db, oldVersion, newVersion);

      // Verify database integrity after migration
      final isValid = await migrationManager.verifyDatabase(db);
      if (!isValid) {
        throw Exception('Database integrity check failed after migration');
      }
    }

    AppLogger.info(
      'DatabaseHelper',
      '✅ Database upgrade completed successfully',
      'v$newVersion',
    );
  }

  Future<void> _createDB(Database db, int version) async {
    AppLogger.info('DatabaseHelper', 'Creating database schema v$version...');

    // Rooms Table (v14: added archived column for soft-delete, v41: added light_watts)
    await db.execute('''
      CREATE TABLE IF NOT EXISTS rooms (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL,
        description TEXT,
        grow_type TEXT CHECK(grow_type IN ('INDOOR', 'OUTDOOR', 'GREENHOUSE')),
        watering_system TEXT CHECK(watering_system IN ('MANUAL', 'DRIP', 'AUTOPOT', 'RDWC', 'FLOOD_DRAIN')),
        rdwc_system_id INTEGER,
        width REAL DEFAULT 0,
        depth REAL DEFAULT 0,
        height REAL DEFAULT 0,
        light_watts INTEGER,
        archived INTEGER DEFAULT 0,
        created_at TEXT DEFAULT (datetime('now')),
        updated_at TEXT DEFAULT (datetime('now')),
        FOREIGN KEY (rdwc_system_id) REFERENCES rdwc_systems(id) ON DELETE SET NULL
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_rooms_rdwc_system ON rooms(rdwc_system_id)',
    );
    await db.execute(
      'CREATE UNIQUE INDEX IF NOT EXISTS idx_rooms_name_unique ON rooms(name) WHERE archived = 0',
    );

    // Grows Table
    await db.execute('''
      CREATE TABLE IF NOT EXISTS grows (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL,
        description TEXT,
        start_date TEXT NOT NULL,
        end_date TEXT,
        room_id INTEGER,
        archived INTEGER DEFAULT 0,
        created_at TEXT DEFAULT (datetime('now')),
        FOREIGN KEY (room_id) REFERENCES rooms(id) ON DELETE SET NULL
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_grows_archived ON grows(archived)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_grows_room ON grows(room_id)',
    );

    // Plants Table (v10: phase history — veg_date, bloom_date, harvest_date)
    await db.execute('''
      CREATE TABLE IF NOT EXISTS plants (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL,
        breeder TEXT,
        strain TEXT,
        feminized INTEGER DEFAULT 0,
        seed_type TEXT NOT NULL CHECK(seed_type IN ('PHOTO', 'AUTO')),
        medium TEXT NOT NULL CHECK(medium IN ('ERDE', 'COCO', 'HYDRO', 'AERO', 'DWC', 'RDWC')),
        phase TEXT DEFAULT 'SEEDLING' CHECK(phase IN ('SEEDLING', 'VEG', 'BLOOM', 'HARVEST', 'ARCHIVED')),
        room_id INTEGER,
        grow_id INTEGER,
        rdwc_system_id INTEGER,
        bucket_number INTEGER,
        seed_date TEXT,
        phase_start_date TEXT,
        veg_date TEXT,
        bloom_date TEXT,
        harvest_date TEXT,
        created_at TEXT DEFAULT (datetime('now')),
        created_by TEXT,
        log_profile_name TEXT DEFAULT 'standard',
        archived INTEGER DEFAULT 0,
        current_container_size REAL,
        current_system_size REAL,
        FOREIGN KEY (room_id) REFERENCES rooms(id) ON DELETE RESTRICT,
        FOREIGN KEY (grow_id) REFERENCES grows(id) ON DELETE RESTRICT,
        FOREIGN KEY (rdwc_system_id) REFERENCES rdwc_systems(id) ON DELETE RESTRICT
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_plants_room ON plants(room_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_plants_grow ON plants(grow_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_plants_rdwc_system ON plants(rdwc_system_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_plants_phase ON plants(phase)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_plants_archived ON plants(archived)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_plants_veg_date ON plants(veg_date)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_plants_bloom_date ON plants(bloom_date)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_plants_harvest_date ON plants(harvest_date)',
    );

    // Plant Logs Table (v15: NOT NULL constraints, UNIQUE index)
    await db.execute('''
      CREATE TABLE IF NOT EXISTS plant_logs (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        plant_id INTEGER NOT NULL,
        day_number INTEGER NOT NULL,
        log_date TEXT NOT NULL DEFAULT (datetime('now')),
        logged_by TEXT,
        action_type TEXT NOT NULL CHECK(action_type IN ('WATER', 'FEED', 'NOTE', 'PHASE_CHANGE', 'TRANSPLANT', 'HARVEST', 'TRAINING', 'TRIM', 'OTHER')),
        phase TEXT CHECK(phase IN ('SEEDLING', 'VEG', 'BLOOM', 'HARVEST', 'ARCHIVED')),
        phase_day_number INTEGER,
        water_amount REAL,
        ph_in REAL,
        ec_in REAL,
        ph_out REAL,
        ec_out REAL,
        temperature REAL,
        humidity REAL,
        runoff INTEGER DEFAULT 0,
        cleanse INTEGER DEFAULT 0,
        note TEXT,
        container_size REAL,
        container_medium_amount REAL,
        container_drainage INTEGER DEFAULT 0,
        container_drainage_material TEXT,
        system_reservoir_size REAL,
        system_bucket_count INTEGER,
        system_bucket_size REAL,
        archived INTEGER DEFAULT 0,
        created_at TEXT DEFAULT (datetime('now')),
        FOREIGN KEY (plant_id) REFERENCES plants(id) ON DELETE RESTRICT
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_logs_plant ON plant_logs(plant_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_logs_date ON plant_logs(log_date)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_logs_action ON plant_logs(action_type)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_plant_logs_lookup ON plant_logs(plant_id, log_date DESC)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_plant_logs_action_date ON plant_logs(action_type, log_date DESC)',
    );
    // v38: UNIQUE constraint on plant_id + day_number + action_type (multiple actions per day allowed)
    await db.execute(
      'CREATE UNIQUE INDEX IF NOT EXISTS idx_plant_logs_unique_per_action ON plant_logs(plant_id, day_number, action_type) WHERE archived = 0',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_plant_logs_plant_archived ON plant_logs(plant_id, archived)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_plant_logs_archived_date ON plant_logs(archived, log_date DESC)',
    );

    // Fertilizers Table (v8: ec_value, ppm_value for RDWC; v11 fields included to prevent schema mismatch on fresh installs)
    await db.execute('''
      CREATE TABLE IF NOT EXISTS fertilizers (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL,
        brand TEXT,
        npk TEXT,
        type TEXT,
        description TEXT,
        is_custom INTEGER DEFAULT 0,
        ec_value REAL,
        ppm_value REAL,
        formula TEXT,
        source TEXT,
        purity REAL,
        is_liquid INTEGER DEFAULT 1,
        density REAL,
        n REAL,
        n_no3 REAL,
        n_nh4 REAL,
        p REAL,
        k REAL,
        mg REAL,
        ca REAL,
        s REAL,
        b REAL,
        fe REAL,
        zn REAL,
        cu REAL,
        mn REAL,
        mo REAL,
        na REAL,
        si REAL,
        cl REAL,
        created_at TEXT DEFAULT (datetime('now'))
      )
    ''');
    // v37: Add fertilizers.name index for ORDER BY optimization
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_fertilizers_name ON fertilizers(name)',
    );

    // Log Fertilizers Table
    await db.execute('''
      CREATE TABLE IF NOT EXISTS log_fertilizers (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        log_id INTEGER NOT NULL,
        fertilizer_id INTEGER NOT NULL,
        amount REAL,
        unit TEXT DEFAULT 'ml',
        FOREIGN KEY (log_id) REFERENCES plant_logs(id) ON DELETE CASCADE,
        FOREIGN KEY (fertilizer_id) REFERENCES fertilizers(id) ON DELETE RESTRICT
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_log_fertilizers_lookup ON log_fertilizers(log_id, fertilizer_id)',
    );

    // App Settings Table
    await db.execute('''
      CREATE TABLE IF NOT EXISTS app_settings (
        key TEXT PRIMARY KEY,
        value TEXT,
        updated_at TEXT DEFAULT (datetime('now'))
      )
    ''');

    // Hardware Table
    await db.execute('''
      CREATE TABLE IF NOT EXISTS hardware (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        room_id INTEGER NOT NULL,
        name TEXT NOT NULL,
        type TEXT NOT NULL,
        brand TEXT,
        model TEXT,
        wattage INTEGER,
        quantity INTEGER DEFAULT 1,
        airflow INTEGER,
        spectrum TEXT,
        color_temperature TEXT,
        dimmable INTEGER,
        flange_size TEXT,
        controllable INTEGER,
        oscillating INTEGER,
        diameter INTEGER,
        cooling_power INTEGER,
        heating_power INTEGER,
        coverage REAL,
        has_thermostat INTEGER,
        humidification_rate INTEGER,
        pump_rate INTEGER,
        is_digital INTEGER,
        program_count INTEGER,
        dripper_count INTEGER,
        capacity INTEGER,
        material TEXT,
        has_chiller INTEGER,
        has_air_pump INTEGER,
        filter_diameter TEXT,
        filter_length INTEGER,
        controller_type TEXT,
        output_count INTEGER,
        controller_functions TEXT,
        specifications TEXT,
        purchase_date TEXT,
        purchase_price REAL,
        notes TEXT,
        active INTEGER DEFAULT 1,
        created_at TEXT DEFAULT (datetime('now')),
        FOREIGN KEY (room_id) REFERENCES rooms(id) ON DELETE RESTRICT
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_hardware_room ON hardware(room_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_hardware_type ON hardware(type)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_hardware_active ON hardware(active)',
    );

    // Photos Table
    await db.execute('''
      CREATE TABLE IF NOT EXISTS photos (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        log_id INTEGER NOT NULL,
        file_path TEXT NOT NULL,
        created_at TEXT DEFAULT (datetime('now')),
        FOREIGN KEY (log_id) REFERENCES plant_logs(id) ON DELETE CASCADE
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_photos_log ON photos(log_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_photos_log_lookup ON photos(log_id, created_at DESC)',
    );

    // Log Templates Table
    await db.execute('''
      CREATE TABLE IF NOT EXISTS log_templates (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL,
        description TEXT,
        action_type TEXT NOT NULL CHECK(action_type IN ('WATER', 'FEED', 'NOTE', 'PHASE_CHANGE', 'TRANSPLANT', 'HARVEST', 'TRAINING', 'TRIM', 'OTHER')),
        water_amount REAL,
        ph_in REAL,
        ec_in REAL,
        temperature REAL,
        humidity REAL,
        runoff INTEGER DEFAULT 0,
        cleanse INTEGER DEFAULT 0,
        note TEXT,
        created_at TEXT DEFAULT (datetime('now'))
      )
    ''');

    // Template Fertilizers Table
    await db.execute('''
      CREATE TABLE IF NOT EXISTS template_fertilizers (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        template_id INTEGER NOT NULL,
        fertilizer_id INTEGER NOT NULL,
        amount REAL NOT NULL,
        unit TEXT DEFAULT 'ml',
        FOREIGN KEY (template_id) REFERENCES log_templates(id) ON DELETE CASCADE,
        FOREIGN KEY (fertilizer_id) REFERENCES fertilizers(id) ON DELETE RESTRICT
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_template_fertilizers_template ON template_fertilizers(template_id)',
    );

    // Harvests Table
    await db.execute('''
      CREATE TABLE IF NOT EXISTS harvests (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        plant_id INTEGER NOT NULL,
        harvest_date TEXT NOT NULL,
        wet_weight REAL,
        dry_weight REAL,
        drying_start_date TEXT,
        drying_end_date TEXT,
        drying_days INTEGER,
        drying_method TEXT,
        drying_temperature REAL,
        drying_humidity REAL,
        curing_start_date TEXT,
        curing_end_date TEXT,
        curing_days INTEGER,
        curing_method TEXT,
        curing_notes TEXT,
        thc_percentage REAL,
        cbd_percentage REAL,
        terpene_profile TEXT,
        rating INTEGER CHECK(rating >= 1 AND rating <= 5),
        taste_notes TEXT,
        effect_notes TEXT,
        overall_notes TEXT,
        created_at TEXT DEFAULT (datetime('now')),
        updated_at TEXT,
        FOREIGN KEY (plant_id) REFERENCES plants(id) ON DELETE RESTRICT
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_harvests_plant ON harvests(plant_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_harvests_date ON harvests(harvest_date)',
    );

    // RDWC Systems Table
    await db.execute('''
      CREATE TABLE IF NOT EXISTS rdwc_systems (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL,
        room_id INTEGER,
        grow_id INTEGER,
        max_capacity REAL NOT NULL,
        current_level REAL DEFAULT 0,
        bucket_count INTEGER DEFAULT 4,
        description TEXT,
        pump_brand TEXT,
        pump_model TEXT,
        pump_wattage INTEGER,
        pump_flow_rate REAL,
        air_pump_brand TEXT,
        air_pump_model TEXT,
        air_pump_wattage INTEGER,
        air_pump_flow_rate REAL,
        chiller_brand TEXT,
        chiller_model TEXT,
        chiller_wattage INTEGER,
        chiller_cooling_power INTEGER,
        accessories TEXT,
        ec_warning_min REAL,
        ec_warning_max REAL,
        created_at TEXT DEFAULT (datetime('now')),
        archived INTEGER DEFAULT 0,
        archived_at TEXT,
        FOREIGN KEY (room_id) REFERENCES rooms(id) ON DELETE SET NULL,
        FOREIGN KEY (grow_id) REFERENCES grows(id) ON DELETE SET NULL
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_rdwc_systems_room ON rdwc_systems(room_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_rdwc_systems_grow ON rdwc_systems(grow_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_rdwc_systems_archived ON rdwc_systems(archived)',
    );

    // RDWC Logs Table (Water Addback Tracking, v15: NOT NULL archived, v42: log_status)
    await db.execute('''
      CREATE TABLE IF NOT EXISTS rdwc_logs (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        system_id INTEGER NOT NULL,
        log_date TEXT DEFAULT (datetime('now')),
        log_type TEXT NOT NULL CHECK(log_type IN ('ADDBACK', 'FULLCHANGE', 'MAINTENANCE', 'MEASUREMENT')),
        level_before REAL,
        water_added REAL,
        level_after REAL,
        water_consumed REAL,
        ph_before REAL,
        ph_after REAL,
        ec_before REAL,
        ec_after REAL,
        note TEXT,
        logged_by TEXT,
        log_status TEXT NOT NULL DEFAULT 'complete',
        archived INTEGER NOT NULL DEFAULT 0,
        created_at TEXT DEFAULT (datetime('now')),
        FOREIGN KEY (system_id) REFERENCES rdwc_systems(id) ON DELETE RESTRICT
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_rdwc_logs_system ON rdwc_logs(system_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_rdwc_logs_date ON rdwc_logs(log_date)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_rdwc_logs_type ON rdwc_logs(log_type)',
    );

    // RDWC Log Fertilizers Table (v8: Expert Mode nutrient tracking)
    await db.execute('''
      CREATE TABLE IF NOT EXISTS rdwc_log_fertilizers (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        rdwc_log_id INTEGER NOT NULL,
        fertilizer_id INTEGER NOT NULL,
        amount REAL NOT NULL,
        amount_type TEXT NOT NULL CHECK(amount_type IN ('PER_LITER', 'TOTAL')),
        created_at TEXT DEFAULT (datetime('now')),
        FOREIGN KEY (rdwc_log_id) REFERENCES rdwc_logs(id) ON DELETE CASCADE,
        FOREIGN KEY (fertilizer_id) REFERENCES fertilizers(id) ON DELETE RESTRICT
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_rdwc_log_fertilizers_log ON rdwc_log_fertilizers(rdwc_log_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_rdwc_log_fertilizers_fertilizer ON rdwc_log_fertilizers(fertilizer_id)',
    );

    // RDWC Recipes Table (v8: Reusable fertilizer combinations)
    await db.execute('''
      CREATE TABLE IF NOT EXISTS rdwc_recipes (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL,
        description TEXT,
        target_ec REAL,
        target_ph REAL,
        phase TEXT,
        created_at TEXT DEFAULT (datetime('now'))
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_rdwc_recipes_name ON rdwc_recipes(name)',
    );

    // RDWC Recipe Fertilizers Table (v8: Recipe → Fertilizer mapping)
    await db.execute('''
      CREATE TABLE IF NOT EXISTS rdwc_recipe_fertilizers (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        recipe_id INTEGER NOT NULL,
        fertilizer_id INTEGER NOT NULL,
        ml_per_liter REAL NOT NULL,
        FOREIGN KEY (recipe_id) REFERENCES rdwc_recipes(id) ON DELETE CASCADE,
        FOREIGN KEY (fertilizer_id) REFERENCES fertilizers(id) ON DELETE RESTRICT
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_rdwc_recipe_fertilizers_recipe ON rdwc_recipe_fertilizers(recipe_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_rdwc_recipe_fertilizers_fertilizer ON rdwc_recipe_fertilizers(fertilizer_id)',
    );

    // Fertilizer Sets Table (v40: Global reusable fertilizer combinations)
    await db.execute('''
      CREATE TABLE IF NOT EXISTS fertilizer_sets (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        name TEXT NOT NULL,
        created_at TEXT DEFAULT (datetime('now'))
      )
    ''');

    // Fertilizer Set Items Table (v40: Items belonging to a fertilizer set)
    await db.execute('''
      CREATE TABLE IF NOT EXISTS fertilizer_set_items (
        id INTEGER PRIMARY KEY AUTOINCREMENT,
        set_id INTEGER NOT NULL,
        fertilizer_id INTEGER NOT NULL,
        amount REAL NOT NULL,
        FOREIGN KEY (set_id) REFERENCES fertilizer_sets(id) ON DELETE CASCADE,
        FOREIGN KEY (fertilizer_id) REFERENCES fertilizers(id) ON DELETE CASCADE
      )
    ''');
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_fertilizer_set_items_set ON fertilizer_set_items(set_id)',
    );
    await db.execute(
      'CREATE INDEX IF NOT EXISTS idx_fertilizer_set_items_fertilizer ON fertilizer_set_items(fertilizer_id)',
    );

    AppLogger.info(
      'DatabaseHelper',
      'Schema v$version created successfully! ✅',
    );
  }

  Future<void> analyze() async {
    final db = await database;
    AppLogger.info(
      'DatabaseHelper',
      '🔍 Running ANALYZE for query optimization...',
    );
    await db.execute('ANALYZE');
    AppLogger.info('DatabaseHelper', '✅ Database analyzed!');
  }

  /// Close the database and reset the instance
  /// Used when creating a fresh database or during recovery
  Future<void> close() async {
    return _lock.synchronized(() async {
      if (_database != null) {
        AppLogger.info('DatabaseHelper', 'Closing database...');
        await _database!.close();
        _database = null;
        AppLogger.info('DatabaseHelper', '✅ Database closed and reset');
      }
    });
  }
}
