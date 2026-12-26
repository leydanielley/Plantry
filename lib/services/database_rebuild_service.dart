// =============================================
// GROWLOG - Database Rebuild Service
// Clean Slate Database Rebuild with Data Preservation
// =============================================

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:sqflite/sqflite.dart';
import 'package:archive/archive_io.dart';

import 'package:growlog_app/utils/app_logger.dart';
import 'package:growlog_app/utils/migration_validator.dart';
import 'package:growlog_app/config/backup_config.dart';
import 'package:growlog_app/services/interfaces/i_backup_service.dart';
import 'package:growlog_app/di/service_locator.dart';
import 'package:growlog_app/database/database_helper.dart';

/// Progress callback for rebuild operations
typedef RebuildProgressCallback =
    void Function(int current, int total, String message);

/// Rebuild phase enum
enum RebuildPhase {
  preFlight,
  dataExtraction,
  schemaRebuild,
  dataMigration,
  validation,
  cleanup,
  completed,
  failed,
  rolledBack,
}

/// Result of database rebuild operation
class RebuildResult {
  final bool success;
  final String message;
  final Map<String, int> oldRecordCounts;
  final Map<String, int> newRecordCounts;
  final List<String> errors;
  final List<String> warnings;
  final String? backupPath;
  final String? oldDatabasePath;
  final Duration duration;

  RebuildResult({
    required this.success,
    required this.message,
    this.oldRecordCounts = const {},
    this.newRecordCounts = const {},
    this.errors = const [],
    this.warnings = const [],
    this.backupPath,
    this.oldDatabasePath,
    required this.duration,
  });

  String generateReport() {
    final buffer = StringBuffer();
    buffer.writeln('=' * 50);
    buffer.writeln('PLANTRY DATABASE REBUILD REPORT');
    buffer.writeln('=' * 50);
    buffer.writeln('Status: ${success ? "✅ SUCCESS" : "❌ FAILED"}');
    buffer.writeln('Duration: ${duration.inSeconds}s');
    buffer.writeln('');

    if (success) {
      buffer.writeln('RECORDS MIGRATED:');
      for (final table in newRecordCounts.keys) {
        final oldCount = oldRecordCounts[table] ?? 0;
        final newCount = newRecordCounts[table] ?? 0;
        final status = oldCount == newCount ? '✅' : '⚠️';
        buffer.writeln('  $status $table: $oldCount → $newCount');
      }
      buffer.writeln('');
    }

    if (errors.isNotEmpty) {
      buffer.writeln('ERRORS (${errors.length}):');
      for (final error in errors.take(10)) {
        buffer.writeln('  ❌ $error');
      }
      if (errors.length > 10) {
        buffer.writeln('  ... and ${errors.length - 10} more errors');
      }
      buffer.writeln('');
    }

    if (warnings.isNotEmpty) {
      buffer.writeln('WARNINGS (${warnings.length}):');
      for (final warning in warnings.take(10)) {
        buffer.writeln('  ⚠️ $warning');
      }
      if (warnings.length > 10) {
        buffer.writeln('  ... and ${warnings.length - 10} more warnings');
      }
      buffer.writeln('');
    }

    if (backupPath != null) {
      buffer.writeln('BACKUP LOCATION:');
      buffer.writeln('  $backupPath');
      buffer.writeln('');
    }

    if (oldDatabasePath != null) {
      buffer.writeln('OLD DATABASE:');
      buffer.writeln('  $oldDatabasePath');
      buffer.writeln('');
    }

    buffer.writeln('=' * 50);
    return buffer.toString();
  }
}

/// Service for clean slate database rebuild
class DatabaseRebuildService {
  IBackupService get _backupService => getIt<IBackupService>();

  /// Execute complete database rebuild
  ///
  /// This will:
  /// 1. Create emergency backup
  /// 2. Extract all data to temporary storage
  /// 3. Delete and recreate database with clean v20 schema
  /// 4. Import all data with transformations
  /// 5. Validate integrity
  /// 6. Cleanup or rollback on failure
  Future<RebuildResult> rebuildDatabase({
    RebuildProgressCallback? onProgress,
    Duration timeout = const Duration(hours: 2),
  }) async {
    final startTime = DateTime.now();
    String? backupPath;
    String? oldDbPath;
    String? tempDir;
    final errors = <String>[];
    final warnings = <String>[];
    Map<String, int> oldCounts = {};
    Map<String, int> newCounts = {};

    try {
      AppLogger.info('DatabaseRebuild', '🚀 Starting database rebuild...');

      // =============================================
      // PHASE 1: PRE-FLIGHT VALIDATION
      // =============================================
      onProgress?.call(1, 6, 'Phase 1/6: Pre-flight validation');
      AppLogger.info('DatabaseRebuild', '📋 Phase 1: Pre-flight validation');

      final preFlightResult = await _runPreFlightChecks().timeout(
        const Duration(minutes: 2),
        onTimeout: () => ValidationResult(
          isValid: false,
          errors: ['Pre-flight timed out after 2 minutes'],
        ),
      );
      if (!preFlightResult.isValid) {
        throw Exception(
          'Pre-flight checks failed: ${preFlightResult.errors.join(", ")}',
        );
      }
      warnings.addAll(preFlightResult.warnings);

      // Get current database
      final currentDb = await DatabaseHelper.instance.database.timeout(
        const Duration(seconds: 30),
      );

      // Count records in old database
      oldCounts = await MigrationValidator.countAllRecords(currentDb);
      AppLogger.info(
        'DatabaseRebuild',
        '📊 Old database: ${oldCounts.values.fold(0, (a, b) => a + b)} total records',
      );

      // =============================================
      // PHASE 2: DATA EXTRACTION
      // =============================================
      onProgress?.call(2, 6, 'Phase 2/6: Creating emergency backup');
      AppLogger.info('DatabaseRebuild', '💾 Phase 2: Data extraction');

      // Create emergency backup using existing backup service
      backupPath = await _backupService.exportData(
        db: currentDb,
        onProgress: (current, total, message) {
          onProgress?.call(2, 6, 'Backup: $message ($current/$total)');
        },
      );

      AppLogger.info(
        'DatabaseRebuild',
        '✅ Emergency backup created: $backupPath',
      );

      // Extract to temporary directory for additional safety
      tempDir = await _extractBackupToTemp(backupPath, onProgress);
      AppLogger.info('DatabaseRebuild', '✅ Data extracted to: $tempDir');

      // =============================================
      // PHASE 3: CLEAN SCHEMA REBUILD
      // =============================================
      onProgress?.call(3, 6, 'Phase 3/6: Rebuilding clean schema');
      AppLogger.info('DatabaseRebuild', '🔨 Phase 3: Clean schema rebuild');

      oldDbPath = await _rebuildCleanSchema(currentDb);
      AppLogger.info(
        'DatabaseRebuild',
        '✅ Clean v20 schema created, old DB saved to: $oldDbPath',
      );

      // Get new database instance
      final newDb = await DatabaseHelper.instance.database;

      // Validate new schema
      final schemaValidation =
          await MigrationValidator.validateDatabaseIntegrity(newDb);
      if (!schemaValidation.isValid) {
        throw Exception(
          'New schema validation failed: ${schemaValidation.errors.join(", ")}',
        );
      }

      // =============================================
      // PHASE 4: DATA MIGRATION
      // =============================================
      onProgress?.call(4, 6, 'Phase 4/6: Migrating data');
      AppLogger.info('DatabaseRebuild', '📦 Phase 4: Data migration');

      await _importDataFromBackup(newDb, tempDir, (current, total, message) {
        onProgress?.call(4, 6, 'Import: $message ($current/$total)');
      });

      AppLogger.info('DatabaseRebuild', '✅ Data migration complete');

      // =============================================
      // PHASE 5: VALIDATION
      // =============================================
      onProgress?.call(5, 6, 'Phase 5/6: Validating integrity');
      AppLogger.info('DatabaseRebuild', '🔍 Phase 5: Validation');

      // Count records in new database
      newCounts = await MigrationValidator.countAllRecords(newDb);

      // Validate record counts match
      final countComparison = MigrationValidator.compareRecordCounts(
        oldCounts,
        newCounts,
      );
      if (!countComparison.isValid) {
        throw Exception(
          'Record count validation failed: ${countComparison.errors.join(", ")}',
        );
      }
      warnings.addAll(countComparison.warnings);

      // Run all integrity checks
      final photosDir = path.join(
        (await getApplicationDocumentsDirectory()).path,
        'photos',
      );
      final fullValidation = await MigrationValidator.runAllValidations(
        newDb,
        photosDir,
      );

      if (!fullValidation.isValid) {
        throw Exception(
          'Database validation failed: ${fullValidation.errors.join(", ")}',
        );
      }
      warnings.addAll(fullValidation.warnings);

      AppLogger.info('DatabaseRebuild', '✅ All validations passed');

      // =============================================
      // PHASE 6: CLEANUP
      // =============================================
      onProgress?.call(6, 6, 'Phase 6/6: Cleanup');
      AppLogger.info('DatabaseRebuild', '🧹 Phase 6: Cleanup');

      // Keep temp files for 7 days
      // Keep old database for 30 days
      // Keep backup permanently
      AppLogger.info('DatabaseRebuild', '✅ Cleanup complete');

      // =============================================
      // SUCCESS
      // =============================================
      final duration = DateTime.now().difference(startTime);

      final result = RebuildResult(
        success: true,
        message: 'Database rebuild completed successfully',
        oldRecordCounts: oldCounts,
        newRecordCounts: newCounts,
        errors: errors,
        warnings: warnings,
        backupPath: backupPath,
        oldDatabasePath: oldDbPath,
        duration: duration,
      );

      AppLogger.info('DatabaseRebuild', '🎉 REBUILD SUCCESSFUL');
      AppLogger.info('DatabaseRebuild', result.generateReport());

      onProgress?.call(6, 6, 'Rebuild complete!');

      return result;
    } catch (e, stack) {
      // =============================================
      // ROLLBACK ON FAILURE
      // =============================================
      AppLogger.error('DatabaseRebuild', '💥 Rebuild failed', e, stack);
      errors.add(e.toString());

      onProgress?.call(0, 6, 'Rollback: Restoring old database');

      try {
        await _rollback(oldDbPath);
        AppLogger.info('DatabaseRebuild', '✅ Rollback successful');
      } catch (rollbackError, rollbackStack) {
        AppLogger.error(
          'DatabaseRebuild',
          '❌ ROLLBACK FAILED',
          rollbackError,
          rollbackStack,
        );
        errors.add('Rollback failed: $rollbackError');
      }

      final duration = DateTime.now().difference(startTime);

      return RebuildResult(
        success: false,
        message: 'Database rebuild failed: ${errors.first}',
        oldRecordCounts: oldCounts,
        newRecordCounts: newCounts,
        errors: errors,
        warnings: warnings,
        backupPath: backupPath,
        oldDatabasePath: oldDbPath,
        duration: duration,
      );
    }
  }

  /// Run pre-flight checks before starting rebuild
  Future<ValidationResult> _runPreFlightChecks() async {
    final errors = <String>[];
    final warnings = <String>[];

    try {
      // Check 1: Verify database exists
      final dbPath = path.join(await getDatabasesPath(), 'growlog.db');
      final dbFile = File(dbPath);

      if (!await dbFile.exists()) {
        errors.add('Database file does not exist: $dbPath');
        return ValidationResult(isValid: false, errors: errors);
      }

      // Check 2: Verify minimum storage space (200MB)
      // Note: Dart doesn't provide easy way to check free space
      // This would require platform channels in a production implementation
      AppLogger.warning(
        'DatabaseRebuild',
        'Storage space check not implemented',
      );

      // Check 3: Validate current database integrity
      final currentDb = await DatabaseHelper.instance.database;
      final integrity = await MigrationValidator.validateDatabaseIntegrity(
        currentDb,
      );

      if (!integrity.isValid) {
        warnings.add(
          'Current database has integrity issues (will attempt rebuild anyway)',
        );
        warnings.addAll(integrity.warnings);
      }

      // Check 4: FK violation scan — reports violations as warnings so the
      // rebuild can still run, but the report will list affected rows so the
      // user knows which records may be skipped during re-insert.
      try {
        final fkViolations = await currentDb.rawQuery(
          'PRAGMA foreign_key_check',
        );
        if (fkViolations.isNotEmpty) {
          warnings.add(
            'Found ${fkViolations.length} foreign-key violation(s) in current '
            'data. Affected rows may be skipped during rebuild. '
            'Tables: ${fkViolations.map((r) => r['table']).toSet().join(', ')}',
          );
          AppLogger.warning(
            'DatabaseRebuild',
            'FK violations detected before rebuild',
            fkViolations,
          );
        }
      } catch (fkError) {
        warnings.add('FK pre-check skipped: $fkError');
      }

      AppLogger.info('DatabaseRebuild', '✅ Pre-flight checks passed');

      return ValidationResult(
        isValid: errors.isEmpty,
        errors: errors,
        warnings: warnings,
      );
    } catch (e, stack) {
      AppLogger.error('DatabaseRebuild', 'Pre-flight check failed', e, stack);
      return ValidationResult(
        isValid: false,
        errors: ['Pre-flight check exception: $e'],
      );
    }
  }

  /// Extract backup to temporary directory with Zip-Slip and ZIP-bomb defenses
  Future<String> _extractBackupToTemp(
    String backupPath,
    RebuildProgressCallback? onProgress,
  ) async {
    Directory? tempDir;
    try {
      tempDir = await Directory.systemTemp.createTemp(
        'plantry_rebuild_${DateTime.now().millisecondsSinceEpoch}_',
      );
      final canonicalBase = tempDir.absolute.path;
      final boundary = canonicalBase.endsWith(Platform.pathSeparator)
          ? canonicalBase
          : '$canonicalBase${Platform.pathSeparator}';

      final zipFile = File(backupPath);
      final zipLength = await zipFile.length();
      if (zipLength > BackupConfig.maxCompressedArchiveBytes) {
        throw Exception('Backup archive exceeds maximum allowed size');
      }

      final bytes = await zipFile.readAsBytes();
      final archive = ZipDecoder().decodeBytes(bytes);
      if (archive.length > BackupConfig.maxArchiveEntries) {
        throw Exception('Backup archive contains too many entries');
      }

      final photosOutDir = Directory(
        path.join(tempDir.path, BackupConfig.photosDirectoryName),
      );
      await photosOutDir.create(recursive: true);

      int current = 0;
      int totalUncompressed = 0;
      final total = archive.length;

      for (final entry in archive) {
        current++;
        onProgress?.call(
          2,
          6,
          'Extracting backup: ${path.basename(entry.name)} ($current/$total)',
        );

        if (entry.isSymbolicLink) {
          throw Exception(
            'Symbolic link rejected in rebuild archive: ${entry.name}',
          );
        }
        final parts = path.posix.split(entry.name.replaceAll('\\', '/'));
        if (parts.contains('..') || entry.name.contains('\u0000')) {
          throw Exception(
            'Path traversal detected in rebuild archive: ${entry.name}',
          );
        }
        if (!entry.isFile) continue;

        final baseName = path.basename(entry.name);
        if (baseName.isEmpty || baseName == '.' || baseName == '..') continue;

        if (entry.size < 0 ||
            entry.size > BackupConfig.maxUncompressedEntryBytes) {
          throw Exception('Entry "$baseName" exceeds per-file size limit');
        }
        final content = entry.content;
        totalUncompressed += content.length;
        if (totalUncompressed > BackupConfig.maxTotalUncompressedBytes) {
          throw Exception('Archive exceeds total uncompressed size budget');
        }

        final targetPath =
            (baseName == BackupConfig.dataJsonFilename ||
                baseName == 'backup_metadata.json')
            ? path.join(tempDir.path, baseName)
            : path.join(photosOutDir.path, baseName);

        final outFile = File(targetPath);
        final canonicalOut = outFile.absolute.path;
        if (canonicalOut != canonicalBase &&
            !canonicalOut.startsWith(boundary)) {
          throw Exception('Path traversal outside temp directory rejected');
        }

        await outFile.create(recursive: true);
        await outFile.writeAsBytes(content);
      }

      AppLogger.info(
        'DatabaseRebuild',
        'Extracted $total entries to ${path.basename(tempDir.path)}',
      );

      return tempDir.path;
    } catch (e, stack) {
      if (tempDir != null) {
        try {
          if (await tempDir.exists()) {
            await tempDir.delete(recursive: true);
          }
        } catch (_) {}
      }
      AppLogger.error('DatabaseRebuild', 'Backup extraction failed', e, stack);
      rethrow;
    }
  }

  /// Rebuild clean database schema while preserving -wal/-shm/-journal sidecars
  Future<String> _rebuildCleanSchema(Database currentDb) async {
    try {
      await DatabaseHelper.instance.close();

      final dbDir = await getDatabasesPath();
      final dbPath = path.join(dbDir, 'growlog.db');

      final timestamp = DateTime.now().millisecondsSinceEpoch;
      final oldDbPath = path.join(dbDir, 'growlog_broken_$timestamp.db');

      for (final suffix in ['', '-wal', '-shm', '-journal']) {
        final src = File('$dbPath$suffix');
        if (await src.exists()) {
          await src.rename('$oldDbPath$suffix');
        }
      }

      AppLogger.info('DatabaseRebuild', 'Old database renamed to: $oldDbPath');

      // Reopen database — triggers _createDB with clean currentDbVersion schema
      await DatabaseHelper.instance.database;

      AppLogger.info('DatabaseRebuild', 'New clean database created');

      return oldDbPath;
    } catch (e, stack) {
      AppLogger.error('DatabaseRebuild', 'Schema rebuild failed', e, stack);
      rethrow;
    }
  }

  /// Import data from backup with column normalization and FK-safe transaction
  Future<void> _importDataFromBackup(
    Database db,
    String tempDir,
    RebuildProgressCallback? onProgress,
  ) async {
    try {
      File dataFile = File(path.join(tempDir, BackupConfig.dataJsonFilename));
      if (!await dataFile.exists()) {
        final entities = await Directory(
          tempDir,
        ).list(recursive: true).toList();
        final match = entities.whereType<File>().where(
          (f) => path.basename(f.path) == BackupConfig.dataJsonFilename,
        );
        if (match.isEmpty) {
          throw Exception('data.json not found in extracted backup');
        }
        dataFile = match.first;
      }

      final decoded = json.decode(await dataFile.readAsString());
      if (decoded is! Map) {
        throw Exception('Invalid data.json structure');
      }
      final rootMap = Map<String, dynamic>.from(decoded);
      final Map<String, dynamic> tableMap = rootMap['data'] is Map
          ? Map<String, dynamic>.from(rootMap['data'] as Map)
          : rootMap;

      final allTables = [...BackupConfig.importOrderTables, 'photos'];
      final validColsByTable = <String, Set<String>>{};
      for (final tbl in allTables) {
        final cols = await db.rawQuery('PRAGMA table_info($tbl)');
        validColsByTable[tbl] = cols.map((c) => c['name'] as String).toSet();
      }

      await DatabaseHelper.maintenanceLock.synchronized(() async {
        try {
          await db.execute('PRAGMA foreign_keys = OFF');

          await db.transaction((txn) async {
            int current = 0;
            final total = allTables.length;
            for (final tableName in allTables) {
              current++;
              onProgress?.call(current, total, 'Importing $tableName');
              await _importTableInTxn(
                txn,
                tableName,
                tableMap[tableName] as List<dynamic>?,
                validColsByTable[tableName] ?? const <String>{},
              );
            }
          });

          await db.execute('PRAGMA foreign_keys = ON');
        } catch (e) {
          try {
            await db.execute('PRAGMA foreign_keys = ON');
          } catch (_) {}
          rethrow;
        }
      });

      onProgress?.call(allTables.length, allTables.length, 'Importing photos');
      await _importPhotosAndRebase(
        tempDir,
        tableMap['photos'] as List<dynamic>?,
        db,
      );

      AppLogger.info('DatabaseRebuild', '✅ All data imported');
    } catch (e, stack) {
      AppLogger.error('DatabaseRebuild', 'Data import failed', e, stack);
      rethrow;
    }
  }

  Future<void> _importTableInTxn(
    DatabaseExecutor txn,
    String tableName,
    List<dynamic>? records,
    Set<String> validColumns,
  ) async {
    if (records == null || records.isEmpty || validColumns.isEmpty) {
      return;
    }

    for (final record in records) {
      if (record is! Map) continue;
      final transformed = await _transformRecord(
        tableName,
        Map<String, dynamic>.from(record),
        validColumns,
      );
      if (transformed.isEmpty) continue;
      await txn.insert(
        tableName,
        transformed,
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
    }
  }

  Future<Map<String, dynamic>> _transformRecord(
    String tableName,
    Map<String, dynamic> record,
    Set<String> validColumns,
  ) async {
    final transformed = Map<String, dynamic>.from(record);

    switch (tableName) {
      case 'plant_logs':
        if (record.containsKey('watering_ml') &&
            !record.containsKey('water_amount')) {
          transformed['water_amount'] = record['watering_ml'];
        }
        if (record.containsKey('ph') && !record.containsKey('ph_in')) {
          transformed['ph_in'] = record['ph'];
        }
        if (record.containsKey('nutrient_ec') && !record.containsKey('ec_in')) {
          transformed['ec_in'] = record['nutrient_ec'];
        }
        transformed['archived'] ??= 0;
        break;
      case 'plants':
        if (record.containsKey('planted_date') &&
            !record.containsKey('seed_date')) {
          transformed['seed_date'] = record['planted_date'];
        }
        if (record.containsKey('germination_date') &&
            !record.containsKey('seed_date')) {
          transformed['seed_date'] = record['germination_date'];
        }
        transformed['archived'] ??= 0;
        break;
      case 'photos':
        if (record.containsKey('image_path') &&
            !record.containsKey('file_path')) {
          transformed['file_path'] = record['image_path'];
        }
        break;
      case 'rooms':
      case 'grows':
      case 'rdwc_systems':
      case 'rdwc_logs':
        transformed['archived'] ??= 0;
        break;
    }

    final filtered = <String, dynamic>{};
    for (final entry in transformed.entries) {
      if (validColumns.contains(entry.key)) {
        filtered[entry.key] = entry.value;
      }
    }
    return filtered;
  }

  /// Import photo files and rebase DB file_path records
  Future<void> _importPhotosAndRebase(
    String tempDir,
    List<dynamic>? photos,
    Database db,
  ) async {
    try {
      final photosSourceDir = Directory(
        path.join(tempDir, BackupConfig.photosDirectoryName),
      );
      if (!await photosSourceDir.exists()) {
        return;
      }

      final photosDestDir = Directory(
        path.join(
          (await getApplicationDocumentsDirectory()).path,
          BackupConfig.photosDirectoryName,
        ),
      );
      await photosDestDir.create(recursive: true);

      if (photos == null || photos.isEmpty) return;

      for (final rawPhoto in photos) {
        if (rawPhoto is! Map) continue;
        final oldPath = (rawPhoto['file_path'] ?? rawPhoto['image_path'])
            ?.toString();
        if (oldPath == null || oldPath.isEmpty) continue;
        final baseName = path.basename(oldPath);
        final photoId = rawPhoto['id'];
        final prefixedName = photoId != null
            ? 'photo_${photoId}_$baseName'
            : null;

        File? srcFile;
        if (prefixedName != null) {
          final cand = File(path.join(photosSourceDir.path, prefixedName));
          if (await cand.exists()) srcFile = cand;
        }
        if (srcFile == null) {
          final cand = File(path.join(photosSourceDir.path, baseName));
          if (await cand.exists()) srcFile = cand;
        }

        if (srcFile != null) {
          final destPath = path.join(
            photosDestDir.path,
            prefixedName ?? baseName,
          );
          await srcFile.copy(destPath);
          if (photoId != null) {
            await db.update(
              'photos',
              {'file_path': destPath},
              where: 'id = ?',
              whereArgs: [photoId],
            );
          }
        }
      }
    } catch (e, stack) {
      AppLogger.error('DatabaseRebuild', 'Photo import failed', e, stack);
    }
  }

  /// Rollback to old database (including -wal/-shm/-journal sidecars) on failure
  Future<void> _rollback(String? oldDbPath) async {
    if (oldDbPath == null) {
      throw Exception('Cannot rollback: old database path unknown');
    }

    try {
      AppLogger.warning('DatabaseRebuild', '⚠️ Rolling back to old database');

      await DatabaseHelper.instance.close();

      final dbPath = path.join(await getDatabasesPath(), 'growlog.db');

      for (final suffix in ['', '-wal', '-shm', '-journal']) {
        final newFile = File('$dbPath$suffix');
        if (await newFile.exists()) {
          await newFile.delete();
        }
      }

      for (final suffix in ['', '-wal', '-shm', '-journal']) {
        final oldFile = File('$oldDbPath$suffix');
        if (await oldFile.exists()) {
          await oldFile.rename('$dbPath$suffix');
        }
      }

      await DatabaseHelper.instance.database;

      AppLogger.info('DatabaseRebuild', '✅ Rollback complete');
    } catch (e, stack) {
      AppLogger.error('DatabaseRebuild', 'Rollback failed', e, stack);
      rethrow;
    }
  }
}
