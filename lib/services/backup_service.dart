// =============================================
// GROWLOG - Backup & Restore Service
// =============================================

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:archive/archive_io.dart';
import 'package:sqflite/sqflite.dart';
import 'package:growlog_app/database/database_helper.dart';
import 'package:growlog_app/utils/app_logger.dart';
import 'package:growlog_app/utils/app_version.dart';
import 'package:growlog_app/utils/storage_helper.dart';
import 'package:growlog_app/config/backup_config.dart';
import 'package:growlog_app/services/interfaces/i_backup_service.dart';

/// Custom exception for security violations (Zip-Slip, ZIP bombs, symlinks).
class SecurityException implements Exception {
  final String message;
  SecurityException(this.message);

  @override
  String toString() => 'SecurityException: $message';
}

class BackupService implements IBackupService {
  static const List<String> _allowedPhotoExtensions = [
    '.jpg',
    '.jpeg',
    '.png',
    '.gif',
    '.webp',
    '.heic',
  ];

  @visibleForTesting
  Directory? documentsDirectoryOverride;

  @visibleForTesting
  Directory? tempDirectoryOverride;

  @visibleForTesting
  bool? skipStorageCheckOverride;

  Future<Directory> _getDocumentsDir() async =>
      documentsDirectoryOverride ?? await getApplicationDocumentsDirectory();

  Future<Directory> _getTempDir() async =>
      tempDirectoryOverride ?? await getTemporaryDirectory();

  /// Export all app data to a ZIP file.
  /// Returns the path to the created backup file.
  @override
  Future<String> exportData({
    Database? db,
    BackupProgressCallback? onProgress,
  }) async {
    return await _exportDataInternal(db: db, onProgress: onProgress).timeout(
      BackupConfig.exportTimeout,
      onTimeout: () {
        AppLogger.error(
          'BackupService',
          'Export timeout after ${BackupConfig.exportTimeoutMinutes} minutes',
        );
        throw TimeoutException(
          'Export operation took too long (>${BackupConfig.exportTimeoutMinutes} minutes)',
        );
      },
    );
  }

  Future<String> _exportDataInternal({
    Database? db,
    BackupProgressCallback? onProgress,
  }) async {
    String? zipPathForCleanup;
    Directory? exportDir;
    try {
      AppLogger.info('BackupService', 'Starting export...');

      if (skipStorageCheckOverride != true) {
        final hasSpace = await StorageHelper.hasEnoughStorage(
          bytesNeeded: BackupConfig.minimumStorageBytes,
        );
        if (!hasSpace) {
          final storageInfo = await StorageHelper.getStorageInfo();
          throw Exception(
            'Nicht genügend Speicherplatz für Backup. $storageInfo',
          );
        }
      }

      final database = db ?? await DatabaseHelper.instance.database;

      final dbVersionResult = await database.rawQuery('PRAGMA user_version');
      final dbVersion = Sqflite.firstIntValue(dbVersionResult) ?? 0;

      final now = DateTime.now();
      final timestamp =
          '${now.toIso8601String().replaceAll(':', '-').split('.')[0]}_${now.millisecond.toString().padLeft(3, '0')}';
      final tempDir = await _getTempDir();
      exportDir = Directory(
        path.join(tempDir.path, 'plantry_export_$timestamp'),
      );

      if (await exportDir.exists()) {
        await exportDir.delete(recursive: true);
      }
      await exportDir.create(recursive: true);

      final Map<String, dynamic> backup = {
        'version': BackupConfig.backupVersion,
        'dbVersion': dbVersion,
        'exportDate': now.toIso8601String(),
        'appVersion': AppVersion.version,
        'data': <String, dynamic>{},
      };

      const tables = BackupConfig.exportTables;
      for (final table in tables) {
        try {
          final data = await database.query(table);
          (backup['data'] as Map<String, dynamic>)[table] = data;
          AppLogger.debug(
            'BackupService',
            'Exported table',
            '$table: ${data.length} rows',
          );
        } catch (e) {
          AppLogger.debug(
            'BackupService',
            'Skipped table',
            '$table (table does not exist or is not accessible)',
          );
          (backup['data'] as Map<String, dynamic>)[table] = <dynamic>[];
        }
      }

      final jsonFile = File(
        path.join(exportDir.path, BackupConfig.dataJsonFilename),
      );
      await jsonFile.writeAsString(
        const JsonEncoder.withIndent('  ').convert(backup),
      );

      final backupData = backup['data'] as Map<String, dynamic>;
      final metadata = {
        'backup_version': BackupConfig.backupVersion,
        'db_version': dbVersion,
        'app_version': AppVersion.version,
        'backup_type': 'auto',
        'timestamp': now.toIso8601String(),
        'plants_count': (backupData['plants'] as List?)?.length ?? 0,
        'logs_count': (backupData['plant_logs'] as List?)?.length ?? 0,
        'grows_count': (backupData['grows'] as List?)?.length ?? 0,
        'rooms_count': (backupData['rooms'] as List?)?.length ?? 0,
        'rdwc_systems_count':
            (backupData['rdwc_systems'] as List?)?.length ?? 0,
      };

      final metadataFile = File(
        path.join(exportDir.path, 'backup_metadata.json'),
      );
      await metadataFile.writeAsString(
        const JsonEncoder.withIndent('  ').convert(metadata),
      );

      final photos =
          (backupData['photos'] as List<dynamic>?) ?? const <dynamic>[];
      int copiedCount = 0;
      int missingCount = 0;

      onProgress?.call(0, photos.length, 'Datenbank exportiert');

      if (photos.isNotEmpty) {
        final photosDir = Directory(
          path.join(exportDir.path, BackupConfig.photosDirectoryName),
        );
        await photosDir.create(recursive: true);

        const batchSize = BackupConfig.photoBatchSize;
        for (int i = 0; i < photos.length; i += batchSize) {
          final batch = photos.skip(i).take(batchSize).toList();

          final results = await Future.wait(
            batch.map((photoEntry) async {
              if (photoEntry is! Map) return false;
              // Support both current `file_path` and legacy v14..v20 `image_path`
              final rawPath =
                  (photoEntry['file_path'] ?? photoEntry['image_path'])
                      ?.toString();
              if (rawPath == null || rawPath.isEmpty) {
                return false;
              }
              final sourceFile = File(rawPath);
              if (await sourceFile.exists()) {
                final baseName = path.basename(rawPath);
                final photoId = photoEntry['id'];
                // Prefix with photo ID to eliminate basename collisions across folders
                final archivePhotoName = photoId != null
                    ? 'photo_${photoId}_$baseName'
                    : baseName;
                final destFile = File(
                  path.join(photosDir.path, archivePhotoName),
                );
                await sourceFile.copy(destFile.path);
                return true;
              } else {
                AppLogger.warning(
                  'BackupService',
                  'Photo missing',
                  path.basename(rawPath),
                );
                return false;
              }
            }),
            eagerError: false,
          );

          copiedCount += results.where((r) => r == true).length;
          missingCount += results.where((r) => r == false).length;

          onProgress?.call(
            copiedCount,
            photos.length,
            'Fotos werden kopiert: $copiedCount/${photos.length}',
          );
        }
        if (missingCount > 0) {
          AppLogger.warning(
            'BackupService',
            'Missing photos during export',
            'count=$missingCount',
          );
        }
      }

      final appDir = await _getDocumentsDir();
      if (!await appDir.exists()) {
        await appDir.create(recursive: true);
      }
      final zipPath = path.join(
        appDir.path,
        'plantry_backup_v${dbVersion}_$timestamp.zip',
      );
      zipPathForCleanup = zipPath;

      onProgress?.call(photos.length, photos.length, 'ZIP wird erstellt...');

      final encoder = ZipFileEncoder();
      encoder.create(zipPath);
      await encoder.addDirectory(exportDir, includeDirName: false);
      await encoder.close();

      await exportDir.delete(recursive: true);
      exportDir = null;

      // Best-effort Android external storage mirror (never uses hardcoded /storage/emulated/0)
      if (!kIsWeb && Platform.isAndroid && documentsDirectoryOverride == null) {
        try {
          final mirrorDir = await _mirrorToAndroidExternalStorage(zipPath);
          if (mirrorDir != null) {
            await _cleanupOldBackups(mirrorDir.path, maxBackups: 5);
          }
        } catch (e) {
          AppLogger.warning(
            'BackupService',
            'Could not mirror backup to external storage (sandbox backup intact)',
            e,
          );
        }
      }

      await _cleanupOldBackups(appDir.path, maxBackups: 5);

      AppLogger.info(
        'BackupService',
        '✅ Export complete',
        path.basename(zipPath),
      );
      return zipPath;
    } catch (e, stackTrace) {
      if (zipPathForCleanup != null) {
        try {
          final partialFile = File(zipPathForCleanup);
          if (await partialFile.exists()) await partialFile.delete();
        } catch (_) {}
      }
      if (exportDir != null) {
        try {
          if (await exportDir.exists()) {
            await exportDir.delete(recursive: true);
          }
        } catch (_) {}
      }
      AppLogger.error('BackupService', 'Export failed', e, stackTrace);
      rethrow;
    }
  }

  /// Import data from a backup `.zip` archive or emergency `.json` export.
  @override
  Future<void> importData(String backupFilePath) async {
    return await _importDataInternal(backupFilePath).timeout(
      BackupConfig.importTimeout,
      onTimeout: () {
        AppLogger.error(
          'BackupService',
          'Import timeout after ${BackupConfig.importTimeoutMinutes} minutes',
        );
        throw TimeoutException(
          'Import operation took too long (>${BackupConfig.importTimeoutMinutes} minutes)',
        );
      },
    );
  }

  Future<void> _importDataInternal(String backupFilePath) async {
    Directory? importDir;

    try {
      AppLogger.info(
        'BackupService',
        'Starting import from',
        path.basename(backupFilePath),
      );

      final backupFile = File(backupFilePath);
      if (!await backupFile.exists()) {
        throw Exception('Backup file not found');
      }

      // Direct support for emergency JSON backups generated by DatabaseRecovery.exportToJSON
      if (backupFilePath.toLowerCase().endsWith('.json')) {
        final jsonSize = await backupFile.length();
        if (jsonSize <= 0 ||
            jsonSize > BackupConfig.maxUncompressedEntryBytes) {
          throw SecurityException(
            'Invalid emergency JSON backup size: $jsonSize bytes',
          );
        }
        final content = await backupFile.readAsString();
        final backup = _decodeAndValidateBackupJson(content);
        final tempDir = await _getTempDir();
        importDir = Directory(
          path.join(
            tempDir.path,
            'plantry_json_import_${DateTime.now().microsecondsSinceEpoch}',
          ),
        );
        await importDir.create(recursive: true);
        await _importBackupData(backup, importDir);
        AppLogger.info('BackupService', '✅ Emergency JSON import complete');
        return;
      }

      // Enforce compressed archive size limit BEFORE loading into memory
      final compressedSize = await backupFile.length();
      if (compressedSize < 4) {
        throw Exception('Backup file is empty or truncated');
      }
      if (compressedSize > BackupConfig.maxCompressedArchiveBytes) {
        throw SecurityException(
          'Backup ZIP exceeds maximum allowed size '
          '(${compressedSize ~/ (1024 * 1024)} MB > ${BackupConfig.maxCompressedArchiveBytes ~/ (1024 * 1024)} MB)',
        );
      }

      // Check magic bytes (PK\x03\x04) without reading whole file first
      final headerBytes = await backupFile
          .openRead(0, 4)
          .fold<List<int>>(<int>[], (acc, chunk) => acc..addAll(chunk));
      if (headerBytes.length < 4 ||
          headerBytes[0] != 0x50 ||
          headerBytes[1] != 0x4B ||
          headerBytes[2] != 0x03 ||
          headerBytes[3] != 0x04) {
        throw Exception(
          'Backup file is not a valid ZIP archive (invalid magic bytes). '
          'The file may be corrupt or is not a Plantry backup.',
        );
      }

      final bytes = await backupFile.readAsBytes();
      Archive archive;
      try {
        archive = ZipDecoder().decodeBytes(bytes);
      } catch (e) {
        throw Exception('Backup ZIP is corrupt and cannot be opened: $e');
      }

      if (archive.length > BackupConfig.maxArchiveEntries) {
        throw SecurityException(
          'Backup ZIP contains too many entries '
          '(${archive.length} > ${BackupConfig.maxArchiveEntries})',
        );
      }

      // Reject symbolic links and path-traversal segments BEFORE any further inspection
      for (final entry in archive) {
        final rawName = entry.name;
        if (entry.isSymbolicLink) {
          throw SecurityException(
            'Symbolic link entry rejected in backup archive: $rawName',
          );
        }
        final normalizedParts = path.posix.split(rawName.replaceAll('\\', '/'));
        if (normalizedParts.contains('..') || rawName.contains('\u0000')) {
          throw SecurityException(
            'Path traversal attempt detected in backup file: $rawName',
          );
        }
      }

      final hasDataJson = archive.any(
        (f) =>
            f.isFile && path.basename(f.name) == BackupConfig.dataJsonFilename,
      );
      if (!hasDataJson) {
        throw Exception(
          'Backup ZIP does not contain data.json — '
          'this does not appear to be a valid Plantry backup.',
        );
      }

      final tempDir = await _getTempDir();
      importDir = Directory(
        path.join(
          tempDir.path,
          'plantry_import_${DateTime.now().microsecondsSinceEpoch}',
        ),
      );
      await importDir.create(recursive: true);

      final photosExtractDir = Directory(
        path.join(importDir.path, BackupConfig.photosDirectoryName),
      );
      await photosExtractDir.create(recursive: true);

      int totalUncompressedBytes = 0;

      for (final entry in archive) {
        final rawName = entry.name;

        // Reject symbolic links and explicit path-traversal segments
        if (entry.isSymbolicLink) {
          throw SecurityException(
            'Symbolic link entry rejected in backup archive: $rawName',
          );
        }
        final normalizedParts = path.posix.split(rawName.replaceAll('\\', '/'));
        if (normalizedParts.contains('..') || rawName.contains('\u0000')) {
          throw SecurityException(
            'Path traversal attempt detected in backup file: $rawName',
          );
        }

        if (!entry.isFile) continue;

        final sanitizedName = path.basename(rawName);
        if (sanitizedName.isEmpty ||
            sanitizedName == '.' ||
            sanitizedName == '..') {
          continue;
        }

        // Enforce uncompressed size budgets BEFORE reading/writing content (ZIP-bomb defense)
        final declaredSize = entry.size;
        if (declaredSize < 0 ||
            declaredSize > BackupConfig.maxUncompressedEntryBytes) {
          throw SecurityException(
            'Archive entry "$sanitizedName" exceeds per-file size limit',
          );
        }

        final fileContent = entry.content;
        final actualSize = fileContent.length;
        if (actualSize > BackupConfig.maxUncompressedEntryBytes) {
          throw SecurityException(
            'Archive entry "$sanitizedName" decompressed size exceeds limit',
          );
        }
        totalUncompressedBytes += actualSize;
        if (totalUncompressedBytes > BackupConfig.maxTotalUncompressedBytes) {
          throw SecurityException(
            'Archive total uncompressed data exceeds safety budget',
          );
        }

        // Route recognized files into canonical locations inside importDir
        File? outFile;
        if (sanitizedName == BackupConfig.dataJsonFilename ||
            sanitizedName == 'backup_metadata.json') {
          outFile = File(path.join(importDir.path, sanitizedName));
        } else if (_hasAllowedPhotoExtension(sanitizedName)) {
          outFile = File(path.join(photosExtractDir.path, sanitizedName));
        } else {
          AppLogger.warning(
            'BackupService',
            'Skipping unrecognized file in backup archive',
            sanitizedName,
          );
          continue;
        }

        _verifyCanonicalBoundary(
          outFile.absolute.path,
          importDir.absolute.path,
        );
        await outFile.create(recursive: true);
        await outFile.writeAsBytes(fileContent);
      }

      // Check optional backup_metadata.json for newer-than-app schema version
      int? metadataDbVersion;
      final metadataFile = File(
        path.join(importDir.path, 'backup_metadata.json'),
      );
      if (await metadataFile.exists()) {
        try {
          final metaDecoded = jsonDecode(await metadataFile.readAsString());
          if (metaDecoded is Map) {
            final rawVer = metaDecoded['db_version'];
            if (rawVer is int) metadataDbVersion = rawVer;
          }
        } catch (_) {}
      }

      final jsonFile = File(
        path.join(importDir.path, BackupConfig.dataJsonFilename),
      );
      if (!await jsonFile.exists()) {
        throw Exception(
          '${BackupConfig.dataJsonFilename} not found in extracted backup',
        );
      }

      final content = await jsonFile.readAsString();
      final backup = _decodeAndValidateBackupJson(content);
      await _importBackupData(
        backup,
        importDir,
        metadataDbVersion: metadataDbVersion,
      );

      AppLogger.info('BackupService', '✅ Import complete');
    } catch (e, stackTrace) {
      AppLogger.error('BackupService', 'Import failed', e, stackTrace);
      rethrow;
    } finally {
      if (importDir != null) {
        try {
          if (await importDir.exists()) {
            await importDir.delete(recursive: true);
          }
        } catch (e) {
          AppLogger.warning('BackupService', 'Failed to cleanup temp dir', e);
        }
      }
    }
  }

  Map<String, dynamic> _decodeAndValidateBackupJson(String content) {
    try {
      final decoded = jsonDecode(content);
      if (decoded is! Map) {
        throw Exception('Invalid backup format: expected JSON object');
      }
      return Map<String, dynamic>.from(decoded);
    } on FormatException catch (e) {
      throw Exception('Backup file is corrupted or invalid: ${e.message}');
    }
  }

  static void _verifyCanonicalBoundary(
    String canonicalOut,
    String canonicalBase,
  ) {
    final boundary = canonicalBase.endsWith(Platform.pathSeparator)
        ? canonicalBase
        : '$canonicalBase${Platform.pathSeparator}';
    if (canonicalOut != canonicalBase && !canonicalOut.startsWith(boundary)) {
      throw SecurityException('Path traversal attempt detected in backup file');
    }
  }

  static bool _hasAllowedPhotoExtension(String fileName) {
    final lower = fileName.toLowerCase();
    return _allowedPhotoExtensions.any(lower.endsWith);
  }

  Future<void> _importBackupData(
    Map<String, dynamic> backup,
    Directory importDir, {
    int? metadataDbVersion,
  }) async {
    final rawVersion = backup['version'];
    final version = rawVersion is int
        ? rawVersion
        : int.tryParse(rawVersion?.toString() ?? '');
    if (version == null ||
        version < 1 ||
        version > BackupConfig.backupVersion) {
      throw Exception('Incompatible backup version: $rawVersion');
    }

    final rawDbVersion = metadataDbVersion ?? backup['dbVersion'];
    final backupDbVersion = rawDbVersion is int ? rawDbVersion : null;
    if (backupDbVersion != null &&
        backupDbVersion > DatabaseHelper.currentDbVersion) {
      throw Exception(
        'Backup was created by a newer Plantry database schema '
        '(v$backupDbVersion > v${DatabaseHelper.currentDbVersion}). '
        'Please update Plantry before restoring this backup.',
      );
    }

    final rawData = backup['data'];
    if (rawData is! Map) {
      throw Exception('Invalid backup: "data" section must be an object');
    }
    final data = Map<String, dynamic>.from(rawData);

    await _preValidateBackupData(data);

    final db = await DatabaseHelper.instance.database;

    // Serialize full-DB restore behind DatabaseHelper.maintenanceLock so
    // PRAGMA foreign_keys = OFF never races concurrent repository writes.
    await DatabaseHelper.maintenanceLock.synchronized(() async {
      try {
        await db.execute('PRAGMA foreign_keys = OFF');

        // Cache actual table column sets before entering transaction
        final tableColumns = <String, Set<String>>{};
        for (final tableName in [...BackupConfig.importOrderTables, 'photos']) {
          final cols = await db.rawQuery('PRAGMA table_info($tableName)');
          tableColumns[tableName] = cols
              .map((c) => c['name'] as String)
              .toSet();
        }

        await db.transaction((txn) async {
          for (final table in BackupConfig.deletionOrderTables) {
            if ((tableColumns[table]?.isNotEmpty ?? false) ||
                table == 'photos') {
              try {
                await txn.delete(table);
              } catch (e) {
                AppLogger.debug(
                  'BackupService',
                  'Skipped deleting table',
                  '$table ($e)',
                );
              }
            }
          }

          for (final tableName in BackupConfig.importOrderTables) {
            await _importTableInTransaction(
              txn,
              tableName,
              data[tableName] as List<dynamic>?,
              tableColumns[tableName] ?? const <String>{},
            );
          }

          final photosData = data['photos'] as List<dynamic>?;
          if (photosData != null) {
            await _importTableInTransaction(
              txn,
              'photos',
              photosData,
              tableColumns['photos'] ?? const <String>{},
            );
          }
        });

        await db.execute('PRAGMA foreign_keys = ON');

        final fkErrors = await db.rawQuery('PRAGMA foreign_key_check');
        if (fkErrors.isNotEmpty) {
          AppLogger.warning(
            'BackupService',
            'FK integrity warnings (${fkErrors.length}) after backup import',
            fkErrors.length,
          );
        }

        await _importPhotoFiles(
          data['photos'] as List<dynamic>?,
          importDir,
          db,
        );
      } catch (e) {
        try {
          await db.execute('PRAGMA foreign_keys = ON');
        } catch (fkError, fkStack) {
          AppLogger.error(
            'BackupService',
            'FK re-enable failed after import error',
            fkError,
            fkStack,
          );
        }
        rethrow;
      }
    });
  }

  /// Normalize legacy column names from older schema backups (v13..v44) and
  /// filter out any unknown/removed columns so cross-version restores never crash.
  static Map<String, dynamic> normalizeRecordForTable(
    String tableName,
    Map<String, dynamic> rawRow,
    Set<String> validColumns,
  ) {
    final normalized = Map<String, dynamic>.from(rawRow);

    switch (tableName) {
      case 'plant_logs':
        if (normalized.containsKey('watering_ml') &&
            !normalized.containsKey('water_amount')) {
          normalized['water_amount'] = normalized['watering_ml'];
        }
        if (normalized.containsKey('ph') && !normalized.containsKey('ph_in')) {
          normalized['ph_in'] = normalized['ph'];
        }
        if (normalized.containsKey('nutrient_ec') &&
            !normalized.containsKey('ec_in')) {
          normalized['ec_in'] = normalized['nutrient_ec'];
        }
        normalized['archived'] ??= 0;
        break;
      case 'plants':
        if (normalized.containsKey('planted_date') &&
            !normalized.containsKey('seed_date')) {
          normalized['seed_date'] = normalized['planted_date'];
        }
        if (normalized.containsKey('germination_date') &&
            !normalized.containsKey('seed_date')) {
          normalized['seed_date'] = normalized['germination_date'];
        }
        normalized['archived'] ??= 0;
        break;
      case 'photos':
        if (normalized.containsKey('image_path') &&
            !normalized.containsKey('file_path')) {
          normalized['file_path'] = normalized['image_path'];
        }
        break;
      case 'rooms':
      case 'grows':
      case 'rdwc_systems':
      case 'rdwc_logs':
        normalized['archived'] ??= 0;
        break;
    }

    if (validColumns.isEmpty) {
      return normalized;
    }

    final filtered = <String, dynamic>{};
    for (final entry in normalized.entries) {
      if (validColumns.contains(entry.key)) {
        filtered[entry.key] = entry.value;
      } else {
        AppLogger.debug(
          'BackupService',
          'Filtered unknown column during restore',
          '$tableName.${entry.key}',
        );
      }
    }
    return filtered;
  }

  Future<void> _importTableInTransaction(
    DatabaseExecutor txn,
    String tableName,
    List<dynamic>? rows,
    Set<String> validColumns,
  ) async {
    if (rows == null || rows.isEmpty || validColumns.isEmpty) {
      return;
    }

    int inserted = 0;
    for (final raw in rows) {
      if (raw is! Map) {
        throw Exception('Invalid backup row in "$tableName": expected object');
      }
      final cleaned = normalizeRecordForTable(
        tableName,
        Map<String, dynamic>.from(raw),
        validColumns,
      );
      if (cleaned.isEmpty) continue;
      await txn.insert(
        tableName,
        cleaned,
        conflictAlgorithm: ConflictAlgorithm.replace,
      );
      inserted++;
    }

    AppLogger.debug(
      'BackupService',
      'Imported table',
      '$tableName: $inserted/${rows.length} rows',
    );
  }

  Future<void> _importPhotoFiles(
    List<dynamic>? photos,
    Directory importDir,
    Database db,
  ) async {
    if (photos == null || photos.isEmpty) {
      return;
    }

    final appDir = await _getDocumentsDir();
    final photosDir = Directory(
      path.join(appDir.path, BackupConfig.photosDirectoryName),
    );
    if (!await photosDir.exists()) {
      await photosDir.create(recursive: true);
    }

    int copiedCount = 0;
    const batchSize = BackupConfig.photoBatchSize;

    for (int i = 0; i < photos.length; i += batchSize) {
      final batch = photos.skip(i).take(batchSize).toList();

      final results = await Future.wait(
        batch.map((photoEntry) async {
          if (photoEntry is! Map) return false;
          final oldPath = (photoEntry['file_path'] ?? photoEntry['image_path'])
              ?.toString();
          if (oldPath == null ||
              oldPath.isEmpty ||
              oldPath.contains('\u0000') ||
              oldPath.contains('..')) {
            return false;
          }

          final fileName = path.basename(oldPath);
          if (!_hasAllowedPhotoExtension(fileName)) {
            AppLogger.warning(
              'BackupService',
              'Invalid photo extension',
              fileName,
            );
            return false;
          }

          final photoId = photoEntry['id'];
          final idPrefixedName = photoId != null
              ? 'photo_${photoId}_$fileName'
              : null;

          // Check ID-prefixed archive name first (collision-proof), then legacy basename
          final candidates = <File>[
            if (idPrefixedName != null)
              File(
                path.join(
                  importDir.path,
                  BackupConfig.photosDirectoryName,
                  idPrefixedName,
                ),
              ),
            if (idPrefixedName != null)
              File(path.join(importDir.path, idPrefixedName)),
            File(
              path.join(
                importDir.path,
                BackupConfig.photosDirectoryName,
                fileName,
              ),
            ),
            File(path.join(importDir.path, fileName)),
          ];

          try {
            File? sourceFile;
            for (final candidate in candidates) {
              if (await candidate.exists()) {
                sourceFile = candidate;
                break;
              }
            }

            if (sourceFile != null) {
              final destFileName = idPrefixedName ?? fileName;
              final newPath = path.join(photosDir.path, destFileName);
              await sourceFile.copy(newPath);

              if (photoId != null) {
                await db.update(
                  'photos',
                  {'file_path': newPath},
                  where: 'id = ?',
                  whereArgs: [photoId],
                );
              }
              return true;
            } else {
              // If restoring an emergency JSON backup on the same device, the
              // original photo file in app storage may still exist — keep its path!
              if (await File(oldPath).exists()) {
                return true;
              }
              AppLogger.warning('BackupService', 'Photo not found', fileName);
              return false;
            }
          } catch (e) {
            AppLogger.warning('BackupService', 'Photo copy failed', e);
            return false;
          }
        }),
        eagerError: false,
      );

      copiedCount += results.where((r) => r == true).length;
    }

    AppLogger.info(
      'BackupService',
      'Photo files restored',
      '$copiedCount/${photos.length}',
    );
  }

  /// Get backup metadata summary without modifying database state.
  @override
  Future<Map<String, dynamic>> getBackupInfo(String backupFilePath) async {
    try {
      final file = File(backupFilePath);
      if (!await file.exists()) {
        throw Exception('Backup file not found');
      }

      String content;
      if (backupFilePath.toLowerCase().endsWith('.json')) {
        final size = await file.length();
        if (size > BackupConfig.maxUncompressedEntryBytes) {
          throw SecurityException('JSON backup file too large');
        }
        content = await file.readAsString();
      } else {
        final size = await file.length();
        if (size > BackupConfig.maxCompressedArchiveBytes) {
          throw SecurityException('Backup ZIP exceeds maximum allowed size');
        }
        final bytes = await file.readAsBytes();
        final archive = ZipDecoder().decodeBytes(bytes);
        if (archive.length > BackupConfig.maxArchiveEntries) {
          throw SecurityException('Backup ZIP has too many entries');
        }

        final dataFile = archive.firstWhere(
          (f) =>
              f.isFile &&
              path.basename(f.name) == BackupConfig.dataJsonFilename,
          orElse: () =>
              throw Exception('Invalid backup file: missing data.json'),
        );
        if (dataFile.size > BackupConfig.maxUncompressedEntryBytes) {
          throw SecurityException('data.json exceeds maximum allowed size');
        }
        content = utf8.decode(dataFile.content);
      }

      final backup = _decodeAndValidateBackupJson(content);
      final rawData = backup['data'];
      if (rawData is! Map) {
        throw Exception(
          'Invalid backup format: missing or invalid data section',
        );
      }
      final data = Map<String, dynamic>.from(rawData);

      return {
        'version': backup['version'],
        'exportDate': backup['exportDate'],
        'appVersion': backup['appVersion'],
        'totalPlants': (data['plants'] as List?)?.length ?? 0,
        'totalLogs': (data['plant_logs'] as List?)?.length ?? 0,
        'totalPhotos': (data['photos'] as List?)?.length ?? 0,
        'totalRooms': (data['rooms'] as List?)?.length ?? 0,
        'totalGrows': (data['grows'] as List?)?.length ?? 0,
      };
    } catch (e) {
      AppLogger.error('BackupService', 'Failed to read backup info', e);
      rethrow;
    }
  }

  /// Pre-validate backup data BEFORE deleting existing database data.
  Future<void> _preValidateBackupData(Map<String, dynamic> data) async {
    // Core tables required in every backup since v1; newer tables added in
    // v40+ (fertilizer_sets, fertilizer_set_items) may be absent in older backups.
    const coreRequiredTables = [
      'rooms',
      'grows',
      'plants',
      'plant_logs',
      'fertilizers',
      'harvests',
    ];

    for (final table in coreRequiredTables) {
      if (!data.containsKey(table)) {
        throw Exception('Invalid backup: Missing required table "$table"');
      }
    }

    // Validate every present table entry is a List of Maps
    for (final table in [...BackupConfig.importOrderTables, 'photos']) {
      if (!data.containsKey(table) || data[table] == null) {
        data[table] = <dynamic>[];
        continue;
      }
      final tableData = data[table];
      if (tableData is! List) {
        throw Exception(
          'Invalid backup: Table "$table" must be a list, got ${tableData.runtimeType}',
        );
      }
      for (final item in tableData) {
        if (item is! Map) {
          throw Exception(
            'Invalid backup: Record in table "$table" must be a Map',
          );
        }
      }
    }

    final plants = data['plants'] as List;
    final plantIds = <int>{};
    for (final rawPlant in plants) {
      final plant = rawPlant as Map;
      for (final field in ['id', 'name', 'seed_type', 'medium']) {
        if (!plant.containsKey(field) || plant[field] == null) {
          throw Exception(
            'Invalid backup: Plant missing required field "$field"',
          );
        }
      }
      final id = plant['id'];
      if (id is int) {
        plantIds.add(id);
      }
    }

    final plantLogs = data['plant_logs'] as List;
    final logIds = <int>{};
    for (final rawLog in plantLogs) {
      final log = rawLog as Map;
      final logId = log['id'];
      if (logId is int) {
        logIds.add(logId);
      }
      final plantId = log['plant_id'];
      if (plantId is int && plants.isNotEmpty && !plantIds.contains(plantId)) {
        throw Exception(
          'Invalid backup: plant_log references non-existent plant_id=$plantId',
        );
      }
    }

    final photos = data['photos'] as List;
    for (final rawPhoto in photos) {
      final photo = rawPhoto as Map;
      final filePath = photo['file_path'] ?? photo['image_path'];
      if (filePath != null && filePath is! String) {
        throw Exception('Invalid backup: photo file_path must be a String');
      }
      final logId = photo['log_id'];
      if (logId is int && plantLogs.isNotEmpty && !logIds.contains(logId)) {
        AppLogger.warning(
          'BackupService',
          'Photo references non-existent log_id=$logId',
        );
      }
    }

    AppLogger.info(
      'BackupService',
      'Pre-validation complete: ${plants.length} plants, '
          '${plantLogs.length} logs, ${photos.length} photos',
    );
  }

  /// Mirror backup to Android app-accessible external storage directory.
  Future<Directory?> _mirrorToAndroidExternalStorage(String backupPath) async {
    final externalDir = await getExternalStorageDirectory();
    if (externalDir == null) return null;

    final mirrorDir = Directory(
      path.join(externalDir.path, 'Plantry Backups', 'Auto'),
    );
    if (!await mirrorDir.exists()) {
      await mirrorDir.create(recursive: true);
    }

    final backupFile = File(backupPath);
    final targetPath = path.join(mirrorDir.path, path.basename(backupPath));
    await backupFile.copy(targetPath);
    return mirrorDir;
  }

  Future<void> _cleanupOldBackups(
    String backupDir, {
    int maxBackups = 5,
  }) async {
    try {
      final dir = Directory(backupDir);
      if (!await dir.exists()) return;

      final allFiles = await dir.list().toList();
      final backupFiles = allFiles
          .whereType<File>()
          .where((f) => path.basename(f.path).startsWith('plantry_backup_'))
          .where((f) => path.basename(f.path).endsWith('.zip'))
          .toList();

      if (backupFiles.length <= maxBackups) {
        return;
      }

      backupFiles.sort((a, b) {
        final aStat = a.statSync();
        final bStat = b.statSync();
        return bStat.modified.compareTo(aStat.modified);
      });

      for (int i = maxBackups; i < backupFiles.length; i++) {
        try {
          await backupFiles[i].delete();
        } catch (e) {
          AppLogger.warning('BackupService', 'Could not delete old backup', e);
        }
      }
    } catch (e) {
      AppLogger.warning('BackupService', 'Backup cleanup failed', e);
    }
  }
}
