// =============================================
// GROWLOG - Database Recovery
// Handles database corruption and recovery
// =============================================

import 'dart:io';
import 'dart:convert';
import 'package:sqflite/sqflite.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart' as path;
import 'package:growlog_app/utils/app_logger.dart';
import 'package:growlog_app/utils/app_version.dart';
import 'package:growlog_app/config/backup_config.dart';
import 'package:growlog_app/models/backup_result.dart';

class DatabaseRecovery {
  /// Check if database is corrupted
  static Future<bool> isDatabaseCorrupted(String dbPath) async {
    Database? db;
    try {
      db = await openDatabase(dbPath, readOnly: true);

      // Evaluate PRAGMA integrity_check — SQLite returns error rows instead of throwing!
      final result = await db.rawQuery('PRAGMA integrity_check');
      final ok =
          result.isNotEmpty &&
          result.first.values.first?.toString().toLowerCase() == 'ok';
      if (!ok) {
        AppLogger.error(
          'DatabaseRecovery',
          'integrity_check detected corruption',
          result,
        );
      }
      return !ok;
    } catch (e) {
      AppLogger.error('DatabaseRecovery', 'Database appears corrupted', e);
      return true;
    } finally {
      try {
        await db?.close();
      } catch (_) {}
    }
  }

  /// Attempt to repair database
  static Future<bool> attemptRepair(String dbPath) async {
    Database? db;
    try {
      AppLogger.info('DatabaseRecovery', 'Attempting database repair...');

      db = await openDatabase(dbPath);

      // Evaluate integrity_check result. `execute` discards rows, so a
      // corrupt database would previously still report repair success.
      final result = await db.rawQuery('PRAGMA integrity_check');
      final ok =
          result.isNotEmpty &&
          result.first.values.first?.toString().toLowerCase() == 'ok';
      if (!ok) {
        AppLogger.error(
          'DatabaseRecovery',
          'integrity_check reported errors',
          result,
        );
        return false;
      }

      // VACUUM/REINDEX can take minutes on large DBs — guard with a timeout
      // so a stuck repair does not wedge the startup path.
      const repairTimeout = Duration(minutes: 5);
      await db.execute('VACUUM').timeout(repairTimeout);
      await db.execute('REINDEX').timeout(repairTimeout);

      AppLogger.info('DatabaseRecovery', '✅ Database repaired successfully');
      return true;
    } catch (e) {
      AppLogger.error('DatabaseRecovery', 'Database repair failed', e);
      return false;
    } finally {
      try {
        await db?.close();
      } catch (_) {}
    }
  }

  /// Create backup of corrupted database
  static Future<bool> backupCorruptedDatabase(String dbPath) async {
    try {
      final file = File(dbPath);
      if (!await file.exists()) {
        return false;
      }

      final timestamp = DateTime.now().millisecondsSinceEpoch;
      final backupPath = '$dbPath.corrupted.$timestamp';

      await file.copy(backupPath);

      AppLogger.info(
        'DatabaseRecovery',
        'Corrupted database backed up to: $backupPath',
      );
      return true;
    } catch (e) {
      AppLogger.error(
        'DatabaseRecovery',
        'Failed to backup corrupted database',
        e,
      );
      return false;
    }
  }

  /// Delete corrupted database and start fresh
  static Future<bool> deleteCorruptedDatabase(String dbPath) async {
    try {
      // ✅ CRITICAL FIX: Verify backup exists before deleting original
      final backupCreated = await backupCorruptedDatabase(dbPath);

      if (!backupCreated) {
        AppLogger.error(
          'DatabaseRecovery',
          '❌ Backup creation failed - REFUSING to delete original DB!',
        );
        return false; // Do NOT delete if backup failed
      }

      for (final suffix in ['', '-wal', '-shm', '-journal']) {
        final f = File('$dbPath$suffix');
        if (await f.exists()) {
          await f.delete();
        }
      }
      AppLogger.info(
        'DatabaseRecovery',
        'Corrupted database and sidecar files deleted (backup exists)',
      );

      return true;
    } catch (e) {
      AppLogger.error(
        'DatabaseRecovery',
        'Failed to delete corrupted database',
        e,
      );
      return false;
    }
  }

  /// Full recovery process
  static Future<DatabaseRecoveryResult> performRecovery(String dbPath) async {
    AppLogger.warning(
      'DatabaseRecovery',
      '🔧 Starting database recovery process...',
    );

    // Step 1: Check if database is actually corrupted
    final isCorrupted = await isDatabaseCorrupted(dbPath);
    if (!isCorrupted) {
      AppLogger.info('DatabaseRecovery', '✅ Database is healthy');
      return DatabaseRecoveryResult.success('Database is healthy');
    }

    // Step 2: Try to repair
    AppLogger.info('DatabaseRecovery', 'Step 1: Attempting repair...');
    final repaired = await attemptRepair(dbPath);
    if (repaired) {
      // Verify repair worked
      final stillCorrupted = await isDatabaseCorrupted(dbPath);
      if (!stillCorrupted) {
        AppLogger.info('DatabaseRecovery', '✅ Database repaired successfully');
        return DatabaseRecoveryResult.success('Database repaired');
      }
    }

    // Step 3: Emergency JSON export (last resort before deletion)
    AppLogger.warning(
      'DatabaseRecovery',
      'Step 2: Repair failed, attempting emergency data export...',
    );
    String? emergencyBackupPath;

    try {
      // Try to open the corrupted database and export what we can
      final corruptedDb = await openDatabase(dbPath, readOnly: true);
      final jsonResult = await exportToJSON(corruptedDb);
      await corruptedDb.close();

      // QA-002: pattern-match on structured result instead of nullable path.
      // Only BackupSuccess sets emergencyBackupPath — Skipped/Failure fall
      // through to the filesystem-backup attempt below.
      switch (jsonResult) {
        case BackupSuccess(:final path):
          emergencyBackupPath = path;
        case BackupSkipped(:final reason):
          AppLogger.warning(
            'DatabaseRecovery',
            'Emergency JSON export skipped: $reason',
          );
        case BackupFailure(:final error):
          AppLogger.error(
            'DatabaseRecovery',
            'Emergency JSON export reported failure',
            error,
          );
      }

      // If JSON export did not yield a path, fall through to filesystem backup.
      if (emergencyBackupPath == null) {
        throw StateError(
          'Emergency JSON export produced no artifact (status=$jsonResult)',
        );
      }
    } catch (e) {
      AppLogger.error(
        'DatabaseRecovery',
        'Emergency export failed - DB cannot be opened',
        e,
      );
      // ✅ CRITICAL FIX: Do NOT delete without backup!
      // If we can't even open the DB, try filesystem backup
      try {
        final dbFile = File(dbPath);
        if (await dbFile.exists()) {
          // Platform-aware path. The previous hard-coded Android Downloads
          // directory would throw on iOS/desktop/web.
          final documentsDir = await getApplicationDocumentsDirectory();
          final backupDir = Directory(
            path.join(documentsDir.path, 'Plantry Backups', 'Emergency'),
          );
          if (!await backupDir.exists()) {
            await backupDir.create(recursive: true);
          }
          final timestamp = DateTime.now().toIso8601String().replaceAll(
            ':',
            '-',
          );
          final backupPath = path.join(
            backupDir.path,
            'corrupted_db_$timestamp.db',
          );
          await dbFile.copy(backupPath);
          emergencyBackupPath = backupPath;
          AppLogger.info(
            'DatabaseRecovery',
            '✅ Filesystem backup created: $backupPath',
          );

          // On Android, additionally mirror to the user-visible Downloads
          // directory. The sandbox copy above is guaranteed but is wiped on
          // uninstall and unreachable via a standard file manager, which
          // defeats the purpose of a last-resort emergency backup. The mirror
          // is best-effort; any failure leaves the sandbox copy in place.
          if (Platform.isAndroid) {
            try {
              // path_provider statt hardcoded /storage/emulated/0/...
              // Hardcoded path bricht auf Samsung One UI (anderer Mount),
              // Multi-User-Tablets und scoped storage ab Android 11.
              // getExternalStorageDirectory() liefert den korrekten
              // app-spezifischen Ordner unter /Android/data/<pkg>/files (H10).
              final externalDir = await getExternalStorageDirectory();
              if (externalDir == null) {
                throw const FileSystemException(
                  'getExternalStorageDirectory() returned null',
                );
              }
              final androidDownloadsDir = Directory(
                path.join(externalDir.path, 'Plantry Backups', 'Emergency'),
              );
              if (!await androidDownloadsDir.exists()) {
                await androidDownloadsDir.create(recursive: true);
              }
              final mirrorPath = path.join(
                androidDownloadsDir.path,
                'corrupted_db_$timestamp.db',
              );
              await dbFile.copy(mirrorPath);
              emergencyBackupPath = mirrorPath;
              AppLogger.info(
                'DatabaseRecovery',
                '✅ Emergency backup mirrored to external storage',
                path.basename(mirrorPath),
              );
            } catch (mirrorError) {
              AppLogger.warning(
                'DatabaseRecovery',
                'External storage mirror failed; sandbox copy remains available',
                mirrorError,
              );
            }
          }
        }
      } catch (backupError) {
        AppLogger.error(
          'DatabaseRecovery',
          '❌ Filesystem backup also failed',
          backupError,
        );
        // REFUSE to delete without any backup!
        return DatabaseRecoveryResult.failed(
          'Cannot create emergency backup. Database cannot be safely deleted.\n\n'
          'Your data is preserved but the app cannot start.\n'
          'Please contact support or manually backup the database file.',
        );
      }
    }

    // Step 4: Backup and delete corrupted database
    AppLogger.warning('DatabaseRecovery', 'Step 3: Creating fresh database...');

    // ✅ SAFETY CHECK: Verify we have a backup before deletion
    if (emergencyBackupPath == null) {
      AppLogger.error(
        'DatabaseRecovery',
        '🛑 REFUSING to delete database without emergency backup',
      );
      return DatabaseRecoveryResult.failed(
        'Emergency backup failed. Cannot safely delete database.\n\n'
        'Your data is preserved. Please check storage permissions.',
      );
    }

    final deleted = await deleteCorruptedDatabase(dbPath);

    if (deleted) {
      // We know emergencyBackupPath is not null due to safety check above
      final message =
          'Corrupted database removed. A fresh database will be created.'
          '\n\nEmergency backup saved to:\n$emergencyBackupPath\n\n'
          'You can manually recover data from this JSON file if needed.';

      AppLogger.info(
        'DatabaseRecovery',
        '✅ Emergency backup available at: $emergencyBackupPath',
      );
      AppLogger.info('DatabaseRecovery', '✅ Fresh database will be created');
      return DatabaseRecoveryResult.recreated(
        message,
        emergencyBackupPath: emergencyBackupPath,
      );
    } else {
      AppLogger.error('DatabaseRecovery', '❌ Recovery failed completely');
      return DatabaseRecoveryResult.failed('Could not recover database');
    }
  }

  /// Export database to JSON (emergency backup before deletion)
  ///
  /// This is the "last resort" emergency backup that saves data from a corrupted
  /// database to a JSON file before it gets deleted. This gives users a chance
  /// to manually recover data if the corruption only affects structure, not content.
  ///
  /// QA-002: returns a structured [BackupResult] so callers can pattern-match
  /// on the outcome instead of branching on a nullable path or string-matching
  /// log messages.
  ///   - [BackupSuccess]: JSON file written; safe to proceed with deletion.
  ///   - [BackupSkipped]: no tables exported (e.g. empty/unreadable DB) — the
  ///     file was not written and recovery must NOT delete the DB.
  ///   - [BackupFailure]: I/O or serialization failure — recovery must NOT
  ///     delete the DB.
  static Future<BackupResult> exportToJSON(Database db) async {
    try {
      AppLogger.warning(
        'DatabaseRecovery',
        '🚨 Attempting emergency JSON export...',
      );

      // Create emergency backup directory
      final documentsDir = await getApplicationDocumentsDirectory();
      final timestamp = DateTime.now().millisecondsSinceEpoch;
      final emergencyDir = Directory(
        path.join(documentsDir.path, 'growlog_emergency_backups'),
      );

      if (!await emergencyDir.exists()) {
        await emergencyDir.create(recursive: true);
      }

      // Build JSON backup structure
      final Map<String, dynamic> emergencyBackup = {
        'version': BackupConfig.backupVersion,
        'exportDate': DateTime.now().toIso8601String(),
        'appVersion': AppVersion.version,
        'exportType': 'emergency_recovery',
        'reason': 'Database corruption detected',
        'data': <String, dynamic>{},
      };

      // Try to export each table (even from corrupted DB)
      const tables = BackupConfig.exportTables;
      int successfulTables = 0;
      int failedTables = 0;

      for (final table in tables) {
        try {
          final data = await db.query(table);
          // ✅ CRITICAL FIX: Cast to avoid dynamic call error
          (emergencyBackup['data'] as Map<String, dynamic>)[table] = data;
          successfulTables++;
          AppLogger.debug(
            'DatabaseRecovery',
            'Emergency export: $table (${data.length} rows)',
          );
        } catch (e) {
          // Table might be corrupted or inaccessible
          failedTables++;
          // ✅ CRITICAL FIX: Cast to avoid dynamic call error
          (emergencyBackup['data'] as Map<String, dynamic>)[table] = [];
          AppLogger.warning(
            'DatabaseRecovery',
            'Emergency export failed for table: $table',
            e,
          );
        }
      }

      // QA-002: if every table failed we have an empty shell — refuse to
      // report success. Callers rely on a real artifact to gate deletion.
      if (successfulTables == 0) {
        AppLogger.warning(
          'DatabaseRecovery',
          '⚠️ Emergency JSON export produced no readable tables — skipping artifact',
        );
        return const BackupSkipped(
          'No tables could be read from the corrupted database',
        );
      }

      // Save JSON file
      final jsonFile = File(
        path.join(emergencyDir.path, 'emergency_backup_$timestamp.json'),
      );
      await jsonFile.writeAsString(
        const JsonEncoder.withIndent('  ').convert(emergencyBackup),
      );

      AppLogger.info(
        'DatabaseRecovery',
        '✅ Emergency JSON export complete: $successfulTables/${tables.length} tables saved, $failedTables failed',
      );
      AppLogger.info(
        'DatabaseRecovery',
        'Emergency backup saved to: ${jsonFile.path}',
      );

      return BackupSuccess(jsonFile.path);
    } catch (e, stackTrace) {
      AppLogger.error(
        'DatabaseRecovery',
        'Emergency JSON export failed',
        e,
        stackTrace,
      );
      return BackupFailure(e, stackTrace);
    }
  }
}

/// Result of database recovery operation
class DatabaseRecoveryResult {
  final DatabaseRecoveryStatus status;
  final String message;

  /// Path to the emergency backup file, when one was created.
  /// Non-null only when [status] == [DatabaseRecoveryStatus.recreated] and
  /// a JSON backup was successfully written before the database was deleted.
  final String? emergencyBackupPath;

  const DatabaseRecoveryResult._(
    this.status,
    this.message, {
    this.emergencyBackupPath,
  });

  factory DatabaseRecoveryResult.success(String message) =>
      DatabaseRecoveryResult._(DatabaseRecoveryStatus.success, message);

  factory DatabaseRecoveryResult.recreated(
    String message, {
    String? emergencyBackupPath,
  }) => DatabaseRecoveryResult._(
    DatabaseRecoveryStatus.recreated,
    message,
    emergencyBackupPath: emergencyBackupPath,
  );

  factory DatabaseRecoveryResult.failed(String message) =>
      DatabaseRecoveryResult._(DatabaseRecoveryStatus.failed, message);

  bool get isSuccess => status == DatabaseRecoveryStatus.success;
  bool get wasRecreated => status == DatabaseRecoveryStatus.recreated;
  bool get hasFailed => status == DatabaseRecoveryStatus.failed;

  /// Whether an emergency backup is available for manual data recovery.
  bool get hasEmergencyBackup => emergencyBackupPath != null;
}

enum DatabaseRecoveryStatus { success, recreated, failed }
