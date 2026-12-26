// =============================================
// GROWLOG - Plant Repository
// =============================================

import 'dart:async';
import 'dart:io';
import 'package:sqflite/sqflite.dart';
import 'package:growlog_app/database/database_helper.dart';
import 'package:growlog_app/models/plant.dart';
import 'package:growlog_app/utils/validators.dart';
import 'package:growlog_app/utils/app_logger.dart';
import 'package:growlog_app/utils/safe_parsers.dart';
import 'package:growlog_app/repositories/interfaces/i_plant_repository.dart';
import 'package:growlog_app/repositories/repository_error_handler.dart';
import 'package:growlog_app/config/database_config.dart';

// ✅ AUDIT FIX: Error handling standardized with RepositoryErrorHandler mixin
class PlantRepository with RepositoryErrorHandler implements IPlantRepository {
  final DatabaseHelper _dbHelper = DatabaseHelper.instance;

  @override
  String get repositoryName => 'PlantRepository';

  /// Alle Pflanzen laden (nicht archiviert) mit Pagination
  @override
  Future<List<Plant>> findAll({int? limit, int? offset}) async {
    try {
      final db = await _dbHelper.database;
      final maps = await db.query(
        'plants',
        where: 'archived = ?',
        whereArgs: [0],
        orderBy: 'id DESC',
        limit: limit,
        offset: offset,
      );

      return maps.map((map) => Plant.fromMap(map)).toList();
    } catch (e, stackTrace) {
      AppLogger.error(
        'PlantRepository',
        'Failed to load plants',
        e,
        stackTrace,
      );
      return []; // Return empty list on error
    }
  }

  /// Pflanze nach ID laden
  @override
  Future<Plant?> findById(int id) async {
    try {
      final db = await _dbHelper.database;
      final maps = await db.query(
        'plants',
        where: 'id = ?',
        whereArgs: [id],
        limit: 1,
      );

      if (maps.isEmpty) return null;
      return Plant.fromMap(maps.first);
    } catch (e, stackTrace) {
      AppLogger.error(
        'PlantRepository',
        'Failed to load plant by id',
        e,
        stackTrace,
      );
      return null;
    }
  }

  /// Pflanzen nach Room laden (direkt via room_id ODER indirekt via grow.room_id)
  @override
  Future<List<Plant>> findByRoom(int roomId) async {
    try {
      final db = await _dbHelper.database;
      final maps = await db.rawQuery(
        '''
        SELECT DISTINCT p.*
        FROM plants p
        LEFT JOIN grows g ON p.grow_id = g.id
        WHERE (p.room_id = ? OR (p.grow_id IS NOT NULL AND g.room_id = ?))
          AND p.archived = 0
        ORDER BY p.id DESC
        ''',
        [roomId, roomId],
      );

      return maps.map((map) => Plant.fromMap(map)).toList();
    } catch (e, stackTrace) {
      AppLogger.error(
        'PlantRepository',
        'Failed to load plants by room',
        e,
        stackTrace,
      );
      return [];
    }
  }

  /// ✅ FIX: Added method to load plants by grow
  @override
  Future<List<Plant>> findByGrow(int growId) async {
    try {
      final db = await _dbHelper.database;
      final maps = await db.query(
        'plants',
        where: 'grow_id = ? AND archived = ?',
        whereArgs: [growId, 0],
        orderBy: 'id DESC',
      );

      return maps.map((map) => Plant.fromMap(map)).toList();
    } catch (e, stackTrace) {
      AppLogger.error(
        'PlantRepository',
        'Failed to load plants by grow',
        e,
        stackTrace,
      );
      return [];
    }
  }

  /// Pflanze speichern (INSERT oder UPDATE)
  /// ✅ FIX: Recalculates log day_numbers wenn seed_date ändert
  @override
  Future<Plant> save(Plant plant, {bool allowLogDeletion = false}) async {
    try {
      // ✅ FIX #5: Validate bucket uniqueness for RDWC plants
      if (plant.rdwcSystemId != null && plant.bucketNumber != null) {
        final bucketOccupied = await isBucketOccupied(
          plant.rdwcSystemId!,
          plant.bucketNumber!,
          excludePlantId: plant.id, // Exclude self for UPDATE
        );

        if (bucketOccupied) {
          throw RepositoryException.conflict(
            'Bucket ${plant.bucketNumber} im RDWC-System ist bereits belegt. '
            'Bitte wählen Sie einen anderen Bucket.',
          );
        }
      }

      final db = await _dbHelper.database;

      if (plant.id == null) {
        // INSERT
        final id = await db.insert('plants', plant.toMap());
        return plant.copyWith(id: id);
      } else {
        // UPDATE — Read-Modify-Write atomar in einer Transaction.
        final purgedPhotoPaths = <String>[];
        final transactionResult = await db
            .transaction<bool>((txn) async {
              // 1. Read inside TX
              final oldRows = await txn.query(
                'plants',
                where: 'id = ?',
                whereArgs: [plant.id],
                limit: 1,
              );
              if (oldRows.isEmpty) return false; // signal: not found

              final oldPlant = Plant.fromMap(oldRows.first);

              final seedDateChanged = oldPlant.seedDate != plant.seedDate;
              final phaseStartChanged =
                  oldPlant.phaseStartDate != plant.phaseStartDate;
              final vegDateChanged = oldPlant.vegDate != plant.vegDate;
              final bloomDateChanged = oldPlant.bloomDate != plant.bloomDate;
              final harvestDateChanged =
                  oldPlant.harvestDate != plant.harvestDate;
              final anyPhaseDateChanged =
                  vegDateChanged || bloomDateChanged || harvestDateChanged;
              final anyDateChanged =
                  seedDateChanged || anyPhaseDateChanged || phaseStartChanged;

              // 2. Warn-on-data-loss check inside TX (unless explicitly confirmed)
              if (seedDateChanged && plant.seedDate != null) {
                final seedDay = DateTime(
                  plant.seedDate!.year,
                  plant.seedDate!.month,
                  plant.seedDate!.day,
                );
                final cntRes = await txn.rawQuery(
                  'SELECT COUNT(*) as count FROM plant_logs '
                  'WHERE plant_id = ? AND DATE(log_date) < DATE(?)',
                  [plant.id, seedDay.toIso8601String()],
                );
                final logsToDelete = Sqflite.firstIntValue(cntRes) ?? 0;
                if (logsToDelete > 0 && !allowLogDeletion) {
                  AppLogger.warning(
                    'PlantRepository',
                    'Seed date change will delete $logsToDelete logs',
                    'plantId=${plant.id}, oldDate=${oldPlant.seedDate}, newDate=${plant.seedDate}',
                  );
                  throw Exception(
                    'SEED_DATE_CHANGE_WARNING: Changing seed date will delete $logsToDelete log(s). '
                    'This action cannot be undone. Please confirm in the UI before proceeding.',
                  );
                }
              }

              // 3. Write inside TX
              await txn.update(
                'plants',
                plant.toMap(),
                where: 'id = ?',
                whereArgs: [plant.id],
              );

              if (anyDateChanged && plant.seedDate != null) {
                final deletedPaths = await _recalculateAllLogDataInTransaction(
                  txn,
                  plant.id!,
                  plant,
                );
                purgedPhotoPaths.addAll(deletedPaths);
              }
              return true; // signal: updated
            })
            .timeout(
              DatabaseConfig.complexTransactionTimeout,
              onTimeout: () => throw TimeoutException(
                'Plant update transaction timeout after ${DatabaseConfig.complexTransactionTimeout.inSeconds}s',
              ),
            );

        // Post-commit physical photo file cleanup (only if no other DB row shares path)
        for (final filePath in purgedPhotoPaths.toSet()) {
          try {
            final refCnt =
                Sqflite.firstIntValue(
                  await db.rawQuery(
                    'SELECT COUNT(*) FROM photos WHERE file_path = ?',
                    [filePath],
                  ),
                ) ??
                0;
            if (refCnt == 0) {
              final f = File(filePath);
              if (await f.exists()) {
                await f.delete();
              }
            }
          } catch (cleanupErr) {
            AppLogger.warning(
              'PlantRepository',
              'Could not clean up purged seed-date photo file',
              cleanupErr,
            );
          }
        }

        if (!transactionResult) {
          AppLogger.warning(
            'PlantRepository',
            'Old plant not found for update (ID: ${plant.id}). Updating without recalculation.',
          );
          await db.update(
            'plants',
            plant.toMap(),
            where: 'id = ?',
            whereArgs: [plant.id],
          );
        }

        return plant;
      }
    } catch (e, stackTrace) {
      AppLogger.error('PlantRepository', 'Failed to save plant', e, stackTrace);
      rethrow;
    }
  }

  /// 🔒 SOFT DELETE: Archive plant instead of deleting
  /// After migration v14, this method archives the plant and its logs
  /// Use deletePermanently() for actual deletion
  @override
  Future<int> delete(int id) async {
    try {
      final db = await _dbHelper.database;

      // Archive plant and all its logs
      return await db.transaction((txn) async {
        AppLogger.info(
          'PlantRepo',
          'Archiving plant (soft delete)',
          'plantId=$id',
        );

        // Archive all plant logs
        await txn.update(
          'plant_logs',
          {'archived': 1},
          where: 'plant_id = ?',
          whereArgs: [id],
        );

        // Archive the plant itself
        final result = await txn.update(
          'plants',
          {'archived': 1},
          where: 'id = ?',
          whereArgs: [id],
        );

        AppLogger.info('PlantRepo', '✅ Plant archived (soft delete completed)');
        return result;
      });
    } catch (e, stackTrace) {
      AppLogger.error(
        'PlantRepository',
        'Failed to archive plant',
        e,
        stackTrace,
      );
      rethrow;
    }
  }

  /// ✅ RESTORE: Restores archived plant and non-conflicting logs safely
  Future<int> restore(int id) async {
    try {
      final db = await _dbHelper.database;

      return await db.transaction((txn) async {
        AppLogger.info(
          'PlantRepo',
          'Restoring plant from archive',
          'plantId=$id',
        );

        // Check RDWC bucket occupancy so restoring doesn't place two active
        // plants into the same bucket.
        final plantRows = await txn.query(
          'plants',
          where: 'id = ?',
          whereArgs: [id],
          limit: 1,
        );
        final plantUpdate = <String, dynamic>{'archived': 0};
        if (plantRows.isNotEmpty) {
          final sysId = plantRows.first['rdwc_system_id'] as int?;
          final bucket = plantRows.first['bucket_number'] as int?;
          if (sysId != null && bucket != null) {
            final occupiedRes = await txn.rawQuery(
              'SELECT COUNT(*) FROM plants '
              'WHERE rdwc_system_id = ? AND bucket_number = ? AND id != ? AND archived = 0',
              [sysId, bucket, id],
            );
            if ((Sqflite.firstIntValue(occupiedRes) ?? 0) > 0) {
              AppLogger.warning(
                'PlantRepo',
                'Bucket $bucket in system $sysId already occupied; clearing bucket_number on restore',
              );
              plantUpdate['bucket_number'] = null;
            }
          }
        }

        // Only unarchive the latest log per (day_number, action_type) that does
        // not conflict with an already-active log on idx_plant_logs_unique_per_action.
        await txn.rawUpdate(
          '''
          UPDATE plant_logs
          SET archived = 0
          WHERE plant_id = ?
            AND archived = 1
            AND id IN (
              SELECT MAX(id)
              FROM plant_logs
              WHERE plant_id = ? AND archived = 1
              GROUP BY day_number, action_type
            )
            AND NOT EXISTS (
              SELECT 1 FROM plant_logs active_pl
              WHERE active_pl.plant_id = plant_logs.plant_id
                AND active_pl.day_number = plant_logs.day_number
                AND active_pl.action_type = plant_logs.action_type
                AND active_pl.archived = 0
            )
          ''',
          [id, id],
        );

        final result = await txn.update(
          'plants',
          plantUpdate,
          where: 'id = ?',
          whereArgs: [id],
        );

        AppLogger.info('PlantRepo', '✅ Plant restored from archive');
        return result;
      });
    } catch (e, stackTrace) {
      AppLogger.error(
        'PlantRepository',
        'Failed to restore plant',
        e,
        stackTrace,
      );
      rethrow;
    }
  }

  /// Get all archived plants
  Future<List<Plant>> findArchived({int? limit, int? offset}) async {
    try {
      final db = await _dbHelper.database;
      final maps = await db.query(
        'plants',
        where: 'archived = ?',
        whereArgs: [1],
        orderBy: 'id DESC',
        limit: limit,
        offset: offset,
      );

      return maps.map((map) => Plant.fromMap(map)).toList();
    } catch (e, stackTrace) {
      AppLogger.error(
        'PlantRepository',
        'Failed to load archived plants',
        e,
        stackTrace,
      );
      return [];
    }
  }

  /// ⚠️ PERMANENT DELETE: Deletes plant and ALL related data
  /// This is irreversible! Use with caution.
  ///
  /// After migration v14, you must manually delete related data first
  /// due to RESTRICT constraints. This method handles that.
  ///
  /// Deletion order (to respect foreign key constraints):
  /// 1. Log fertilizers
  /// 2. Photos
  /// 3. Plant logs
  /// 4. Harvests
  /// 5. Plant itself
  Future<int> deletePermanently(int id) async {
    try {
      final db = await _dbHelper.database;

      // Phase 1: Collect file paths AND delete DB records in a single transaction.
      // File deletion happens AFTER commit — filesystem is not transactional, so
      // deleting files inside the TX risks losing real photos when a later step
      // fails and the TX rolls back.
      final txResult = await db
          .transaction((txn) async {
            AppLogger.warning(
              'PlantRepo',
              '⚠️ PERMANENT DELETE: Starting cascading delete',
              'plantId=$id',
            );

            final logs = await txn.query(
              'plant_logs',
              columns: ['id'],
              where: 'plant_id = ?',
              whereArgs: [id],
            );
            final logIds = logs.map((log) => log['id'] as int).toList();

            final List<String> photoFilePaths = [];
            int deletedLogFertilizers = 0;
            int deletedPhotos = 0;

            if (logIds.isNotEmpty) {
              final placeholders = List.filled(logIds.length, '?').join(',');

              // Snapshot file paths inside the TX for a consistent view
              final photos = await txn.query(
                'photos',
                columns: ['file_path'],
                where: 'log_id IN ($placeholders)',
                whereArgs: logIds,
              );
              photoFilePaths.addAll(
                photos.map((p) => p['file_path'] as String),
              );

              for (final logId in logIds) {
                final fertCount = await txn.delete(
                  'log_fertilizers',
                  where: 'log_id = ?',
                  whereArgs: [logId],
                );
                deletedLogFertilizers += fertCount;

                final photoCount = await txn.delete(
                  'photos',
                  where: 'log_id = ?',
                  whereArgs: [logId],
                );
                deletedPhotos += photoCount;
              }
            }

            final deletedLogs = await txn.delete(
              'plant_logs',
              where: 'plant_id = ?',
              whereArgs: [id],
            );

            final deletedHarvests = await txn.delete(
              'harvests',
              where: 'plant_id = ?',
              whereArgs: [id],
            );

            final deletedPlant = await txn.delete(
              'plants',
              where: 'id = ?',
              whereArgs: [id],
            );

            AppLogger.warning(
              'PlantRepo',
              '⚠️ PERMANENT DELETE: DB records purged',
              'plant=$deletedPlant, logs=$deletedLogs, harvests=$deletedHarvests, '
                  'photos=$deletedPhotos, fertilizers=$deletedLogFertilizers',
            );

            return (deletedPlant: deletedPlant, photoFilePaths: photoFilePaths);
          })
          .timeout(
            DatabaseConfig.heavyOperationTimeout,
            onTimeout: () => throw TimeoutException(
              'Permanent delete transaction timeout after ${DatabaseConfig.heavyOperationTimeout.inSeconds}s',
            ),
          );

      // Phase 2: Delete physical photo files AFTER successful TX commit.
      // Failures leave orphan files on disk — logged for cleanup, but DB is
      // already consistent so we never lose real plant data on file errors.
      int deletedPhotoFiles = 0;
      final List<String> failedPhotoDeletes = [];
      for (final filePath in txResult.photoFilePaths) {
        try {
          final file = File(filePath);
          if (await file.exists()) {
            await file.delete();
            deletedPhotoFiles++;
          } else {
            AppLogger.warning(
              'PlantRepo',
              'Photo file not found (already deleted?): $filePath',
            );
          }
        } catch (e) {
          failedPhotoDeletes.add(filePath);
          AppLogger.error(
            'PlantRepo',
            'Failed to delete photo file (orphan on disk): $filePath',
            e,
          );
        }
      }

      if (failedPhotoDeletes.isNotEmpty) {
        AppLogger.warning(
          'PlantRepo',
          '⚠️ PERMANENT DELETE: ${failedPhotoDeletes.length} photo files left as orphans',
          failedPhotoDeletes.take(5).join('\n'),
        );
      }

      AppLogger.warning(
        'PlantRepo',
        '⚠️ PERMANENT DELETE completed',
        'plant=${txResult.deletedPlant}, photoFiles=$deletedPhotoFiles, orphans=${failedPhotoDeletes.length}',
      );

      return txResult.deletedPlant;
    } catch (e, stackTrace) {
      AppLogger.error(
        'PlantRepository',
        'Failed to permanently delete plant',
        e,
        stackTrace,
      );
      rethrow;
    }
  }

  /// Get count of related data for a plant (for delete warning dialog)
  @override
  Future<Map<String, int>> getRelatedDataCounts(int plantId) async {
    try {
      final db = await _dbHelper.database;

      // Count logs
      final logsResult = await db.rawQuery(
        'SELECT COUNT(*) as count FROM plant_logs WHERE plant_id = ?',
        [plantId],
      );
      final logsCount = Sqflite.firstIntValue(logsResult) ?? 0;

      // Count photos (via logs)
      final photosResult = await db.rawQuery(
        '''
        SELECT COUNT(*) as count FROM photos
        WHERE log_id IN (SELECT id FROM plant_logs WHERE plant_id = ?)
      ''',
        [plantId],
      );
      final photosCount = Sqflite.firstIntValue(photosResult) ?? 0;

      // Count harvests
      final harvestsResult = await db.rawQuery(
        'SELECT COUNT(*) as count FROM harvests WHERE plant_id = ?',
        [plantId],
      );
      final harvestsCount = Sqflite.firstIntValue(harvestsResult) ?? 0;

      return {
        'logs': logsCount,
        'photos': photosCount,
        'harvests': harvestsCount,
      };
    } catch (e, stackTrace) {
      AppLogger.error(
        'PlantRepository',
        'Failed to count related data',
        e,
        stackTrace,
      );
      return {'logs': 0, 'photos': 0, 'harvests': 0};
    }
  }

  /// Pflanze archivieren
  @override
  Future<int> archive(int id) async {
    final db = await _dbHelper.database;
    return await db.update(
      'plants',
      {'archived': 1},
      where: 'id = ?',
      whereArgs: [id],
    );
  }

  /// Pflanze aktualisieren (UPDATE only)
  @override
  Future<int> update(Plant plant) async {
    if (plant.id == null) {
      throw Exception('Plant ID cannot be null for update');
    }
    final db = await _dbHelper.database;
    return await db.update(
      'plants',
      plant.toMap(),
      where: 'id = ?',
      whereArgs: [plant.id],
    );
  }

  /// Anzahl Pflanzen
  @override
  Future<int> count() async {
    try {
      final db = await _dbHelper.database;
      final result = await db.rawQuery(
        'SELECT COUNT(*) as count FROM plants WHERE archived = 0',
      );
      return Sqflite.firstIntValue(result) ?? 0;
    } catch (e, stackTrace) {
      AppLogger.error(
        'PlantRepository',
        'Failed to count plants',
        e,
        stackTrace,
      );
      return 0;
    }
  }

  /// ✅ NEW: Count how many logs would be deleted if seedDate changes
  /// This allows UI to warn user before data loss
  @override
  Future<int> countLogsToBeDeleted(int plantId, DateTime newSeedDate) async {
    try {
      final db = await _dbHelper.database;
      final seedDay = DateTime(
        newSeedDate.year,
        newSeedDate.month,
        newSeedDate.day,
      );

      final result = await db.rawQuery(
        '''
        SELECT COUNT(*) as count
        FROM plant_logs
        WHERE plant_id = ?
          AND DATE(log_date) < DATE(?)
      ''',
        [plantId, seedDay.toIso8601String()],
      );

      return Sqflite.firstIntValue(result) ?? 0;
    } catch (e) {
      AppLogger.error('PlantRepository', 'Error counting logs to delete', e);
      return 0;
    }
  }

  /// ✅ REFACTOR: Extract phase determination logic for better maintainability
  /// Determines which phase a log falls into based on plant's phase dates
  /// Returns Map with 'phase' (String) and 'phaseDayNumber' (int)
  Map<String, dynamic> _determinePhaseForLog(DateTime logDate, Plant plant) {
    final logDay = DateTime(logDate.year, logDate.month, logDate.day);

    // Check phases in reverse chronological order (harvest → bloom → veg → seedling)

    // Check harvest phase
    if (plant.harvestDate != null) {
      final harvestDay = DateTime(
        plant.harvestDate!.year,
        plant.harvestDate!.month,
        plant.harvestDate!.day,
      );
      if (!logDay.isBefore(harvestDay)) {
        return {
          'phase': 'HARVEST',
          'phaseDayNumber': Validators.calculateDayNumber(
            logDate,
            plant.harvestDate!,
          ),
        };
      }
    }

    // Check bloom phase
    if (plant.bloomDate != null) {
      final bloomDay = DateTime(
        plant.bloomDate!.year,
        plant.bloomDate!.month,
        plant.bloomDate!.day,
      );
      if (!logDay.isBefore(bloomDay)) {
        return {
          'phase': 'BLOOM',
          'phaseDayNumber': Validators.calculateDayNumber(
            logDate,
            plant.bloomDate!,
          ),
        };
      }
    }

    // Check veg phase
    if (plant.vegDate != null) {
      final vegDay = DateTime(
        plant.vegDate!.year,
        plant.vegDate!.month,
        plant.vegDate!.day,
      );
      if (!logDay.isBefore(vegDay)) {
        return {
          'phase': 'VEG',
          'phaseDayNumber': Validators.calculateDayNumber(
            logDate,
            plant.vegDate!,
          ),
        };
      }
    }

    // Default to seedling phase
    // ✅ BUG FIX: Handle missing seedDate gracefully (return 0 instead of null)
    if (plant.seedDate == null) {
      return {'phase': 'SEEDLING', 'phaseDayNumber': 0};
    }
    return {
      'phase': 'SEEDLING',
      'phaseDayNumber': Validators.calculateDayNumber(logDate, plant.seedDate!),
    };
  }

  /// ✅ FIX v11: Comprehensive log recalculation with transaction
  /// This method handles ALL log recalculations in a single transaction:
  /// 1. Deletes logs before seedDate
  /// 2. Recalculates day_number for all remaining logs
  /// 3. Recalculates phase and phase_day_number based on phase dates
  ///
  /// Called when ANY date changes (seedDate, vegDate, bloomDate, harvestDate, phaseStartDate)
  Future<void> recalculateAllLogData(int plantId, Plant plant) async {
    final db = await _dbHelper.database;

    // Use transaction for data integrity
    await db.transaction((txn) async {
      await _recalculateAllLogDataInTransaction(txn, plantId, plant);
    });
  }

  /// Internal helper: Recalculate log data within an existing transaction
  /// This allows safe use when already inside a transaction (called from save())
  ///
  /// ⚠️ CRITICAL TRANSACTION SAFETY (BUG #1.2):
  /// This method MUST receive a DatabaseExecutor (transaction) parameter
  /// to avoid nested transactions. SQLite does NOT support nested transactions.
  ///
  /// ALWAYS pass the `txn` parameter from the parent transaction.
  Future<List<String>> _recalculateAllLogDataInTransaction(
    DatabaseExecutor txn,
    int plantId,
    Plant plant,
  ) async {
    AppLogger.debug(
      'PlantRepo',
      'Starting comprehensive log recalculation',
      'plantId=$plantId',
    );

    final purgedPhotoPaths = <String>[];

    if (plant.seedDate == null) {
      AppLogger.error(
        'PlantRepo',
        'Plant has no seedDate, skipping log recalculation',
        Exception('Missing seedDate'),
      );
      return purgedPhotoPaths;
    }

    final seedDay = DateTime(
      plant.seedDate!.year,
      plant.seedDate!.month,
      plant.seedDate!.day,
    );

    final logs = await txn.query(
      'plant_logs',
      where: 'plant_id = ?',
      whereArgs: [plantId],
      orderBy: 'log_date ASC, id ASC',
    );

    final survivingLogs = <Map<String, dynamic>>[];
    int deleted = 0;

    // Phase 1: Purge logs before seedDate (collecting photo paths first)
    for (final log in logs) {
      final logDateStr = log['log_date'] as String;
      final logDate = SafeParsers.parseDateTime(
        logDateStr,
        fallback: DateTime.now(),
        context: 'PlantRepository.recalculateDayNumbers',
      );
      final logDay = DateTime(logDate.year, logDate.month, logDate.day);

      if (logDay.isBefore(seedDay)) {
        final photoRows = await txn.query(
          'photos',
          columns: ['file_path'],
          where: 'log_id = ?',
          whereArgs: [log['id']],
        );
        for (final pr in photoRows) {
          final fp = pr['file_path'] as String?;
          if (fp != null && fp.isNotEmpty) {
            purgedPhotoPaths.add(fp);
          }
        }
        await txn.delete('photos', where: 'log_id = ?', whereArgs: [log['id']]);
        await txn.delete(
          'log_fertilizers',
          where: 'log_id = ?',
          whereArgs: [log['id']],
        );
        await txn.delete('plant_logs', where: 'id = ?', whereArgs: [log['id']]);
        deleted++;
      } else {
        survivingLogs.add(log);
      }
    }

    // Phase 2: Move surviving logs to collision-free negative day_numbers (-id)
    // so shifting day_number upward/downward NEVER hits idx_plant_logs_unique_per_action!
    if (survivingLogs.isNotEmpty) {
      await txn.rawUpdate(
        'UPDATE plant_logs SET day_number = -id WHERE plant_id = ?',
        [plantId],
      );
    }

    // Phase 3: Assign recalculated positive day_number, phase, and phase_day_number
    int updated = 0;
    final assignedActiveKeys = <String>{};
    for (final log in survivingLogs) {
      final logDateStr = log['log_date'] as String;
      final logDate = SafeParsers.parseDateTime(
        logDateStr,
        fallback: DateTime.now(),
        context: 'PlantRepository.recalculateDayNumbers',
      );

      final newDayNumber = Validators.calculateDayNumber(
        logDate,
        plant.seedDate!,
      );
      final phaseInfo = _determinePhaseForLog(logDate, plant);
      final newPhase = phaseInfo['phase'] as String;
      final newPhaseDayNumber = phaseInfo['phaseDayNumber'] as int? ?? 0;

      final isArchived = ((log['archived'] as int?) ?? 0) != 0;
      final actionKey = '$newDayNumber:${log['action_type']}';
      int archivedFlag = isArchived ? 1 : 0;
      if (!isArchived) {
        if (assignedActiveKeys.contains(actionKey)) {
          // Extremely rare DST/timezone collapse of two timestamps into same day:
          // soft-archive duplicate rather than aborting user's plant update.
          archivedFlag = 1;
        } else {
          assignedActiveKeys.add(actionKey);
        }
      }

      await txn.update(
        'plant_logs',
        {
          'day_number': newDayNumber,
          'phase': newPhase,
          'phase_day_number': newPhaseDayNumber,
          'archived': archivedFlag,
        },
        where: 'id = ?',
        whereArgs: [log['id']],
      );
      updated++;
    }

    AppLogger.info(
      'PlantRepo',
      '✅ Comprehensive log recalculation completed',
      'updated=$updated, deleted=$deleted',
    );
    return purgedPhotoPaths;
  }

  /// Get count of logs for a plant (used to show warning before seed date change)
  @override
  Future<int> getLogCount(int plantId) async {
    final db = await _dbHelper.database;
    final result = await db.rawQuery(
      'SELECT COUNT(*) as count FROM plant_logs WHERE plant_id = ?',
      [plantId],
    );
    return Sqflite.firstIntValue(result) ?? 0;
  }

  /// Get plants by RDWC System ID
  @override
  Future<List<Plant>> findByRdwcSystem(int systemId) async {
    try {
      final db = await _dbHelper.database;
      final maps = await db.query(
        'plants',
        where: 'rdwc_system_id = ? AND archived = ?',
        whereArgs: [systemId, 0],
        orderBy: 'bucket_number ASC',
      );

      return maps.map((map) => Plant.fromMap(map)).toList();
    } catch (e, stackTrace) {
      AppLogger.error(
        'PlantRepository',
        'Failed to load plants by RDWC system',
        e,
        stackTrace,
      );
      return [];
    }
  }

  /// ✅ FIX #5: Check if RDWC bucket is occupied
  /// Returns true if bucket is occupied by a non-archived plant
  /// [excludePlantId] - Optional: exclude specific plant ID (for UPDATE validation)
  @override
  Future<bool> isBucketOccupied(
    int systemId,
    int bucketNumber, {
    int? excludePlantId,
  }) async {
    try {
      final db = await _dbHelper.database;

      // Build WHERE clause
      String whereClause =
          'rdwc_system_id = ? AND bucket_number = ? AND archived = 0';
      final List<dynamic> whereArgs = [systemId, bucketNumber];

      // Exclude specific plant ID if provided (for UPDATE validation)
      if (excludePlantId != null) {
        whereClause += ' AND id != ?';
        whereArgs.add(excludePlantId);
      }

      final result = await db.rawQuery(
        'SELECT COUNT(*) as count FROM plants WHERE $whereClause',
        whereArgs,
      );

      final count = Sqflite.firstIntValue(result) ?? 0;
      return count > 0;
    } catch (e, stackTrace) {
      AppLogger.error(
        'PlantRepository',
        'Failed to check bucket occupation',
        e,
        stackTrace,
      );
      return false; // Conservative: assume not occupied if check fails
    }
  }

  /// ✅ DATA LOSS PREVENTION: Find orphaned plants
  /// Returns plants that have NO grow_id AND NO room_id
  /// These plants were likely "lost" when their grow/room was deleted with ON DELETE SET NULL
  @override
  Future<List<Plant>> findOrphans() async {
    try {
      final db = await _dbHelper.database;
      final maps = await db.query(
        'plants',
        where: 'grow_id IS NULL AND room_id IS NULL AND archived = ?',
        whereArgs: [0],
        orderBy: 'created_at DESC',
      );

      AppLogger.info('PlantRepository', 'Found ${maps.length} orphaned plants');

      return maps.map((map) => Plant.fromMap(map)).toList();
    } catch (e, stackTrace) {
      AppLogger.error(
        'PlantRepository',
        'Failed to load orphaned plants',
        e,
        stackTrace,
      );
      return [];
    }
  }
}
