// =============================================
// GROWLOG - Room Repository
// =============================================

import 'package:sqflite/sqflite.dart';
import 'package:growlog_app/database/database_helper.dart';
import 'package:growlog_app/models/room.dart';
import 'package:growlog_app/utils/app_logger.dart';
import 'package:growlog_app/repositories/interfaces/i_room_repository.dart';
import 'package:growlog_app/repositories/repository_error_handler.dart';

// ✅ AUDIT FIX: Error handling standardized with RepositoryErrorHandler mixin
class RoomRepository with RepositoryErrorHandler implements IRoomRepository {
  final DatabaseHelper _dbHelper = DatabaseHelper.instance;

  @override
  String get repositoryName => 'RoomRepository';

  /// Alle Räume laden
  /// ✅ CRITICAL FIX: Added limit parameter to prevent memory overflow
  @override
  Future<List<Room>> findAll({int? limit, bool includeArchived = false}) async {
    try {
      final db = await _dbHelper.database;
      final maps = await db.query(
        'rooms',
        where: includeArchived ? null : 'archived = 0',
        orderBy: 'name ASC',
        limit: limit ?? 1000, // Reasonable default limit
      );
      return maps.map((map) => Room.fromMap(map)).toList();
    } catch (e, stackTrace) {
      AppLogger.error('RoomRepository', 'Failed to load rooms', e, stackTrace);
      return [];
    }
  }

  /// Raum nach ID laden
  @override
  Future<Room?> findById(int id) async {
    try {
      final db = await _dbHelper.database;
      final maps = await db.query(
        'rooms',
        where: 'id = ?',
        whereArgs: [id],
        limit: 1,
      );

      if (maps.isEmpty) return null;
      return Room.fromMap(maps.first);
    } catch (e, stackTrace) {
      AppLogger.error(
        'RoomRepository',
        'Failed to load room by id',
        e,
        stackTrace,
      );
      return null;
    }
  }

  /// Raum speichern (INSERT oder UPDATE)
  ///
  /// Synchronisiert die bidirektionale RDWC-FK in einer Transaction:
  /// `rooms.rdwc_system_id` UND `rdwc_systems.room_id` müssen konsistent
  /// bleiben, sonst tauchen "gelöschte" Systeme über den Reverse-Lookup
  /// (`getSystemsByRoom`) wieder auf — siehe Bug C aus dem Review.
  @override
  Future<Room> save(Room room) async {
    try {
      final db = await _dbHelper.database;

      return await db.transaction((txn) async {
        if (room.id == null) {
          // INSERT
          final id = await txn.insert('rooms', room.toMap());
          // Wenn beim Anlegen direkt ein RDWC verknüpft ist, Reverse-FK setzen
          if (room.rdwcSystemId != null) {
            await txn.update(
              'rdwc_systems',
              {'room_id': id},
              where: 'id = ?',
              whereArgs: [room.rdwcSystemId],
            );
          }
          return room.copyWith(id: id);
        } else {
          // UPDATE — alten RDWC-Link lesen, um Drift zu vermeiden
          final oldRows = await txn.query(
            'rooms',
            columns: ['rdwc_system_id'],
            where: 'id = ?',
            whereArgs: [room.id],
            limit: 1,
          );
          final oldRdwcId = oldRows.isNotEmpty
              ? oldRows.first['rdwc_system_id'] as int?
              : null;

          await txn.update(
            'rooms',
            room.toMap(),
            where: 'id = ?',
            whereArgs: [room.id],
          );

          // Reverse-FK nur anfassen wenn sich die Verknüpfung ändert
          if (oldRdwcId != room.rdwcSystemId) {
            // Alten Link kappen (nur wenn er noch auf diesen Raum zeigt)
            if (oldRdwcId != null) {
              await txn.update(
                'rdwc_systems',
                {'room_id': null},
                where: 'id = ? AND room_id = ?',
                whereArgs: [oldRdwcId, room.id],
              );
            }
            // Neuen Link setzen
            if (room.rdwcSystemId != null) {
              await txn.update(
                'rdwc_systems',
                {'room_id': room.id},
                where: 'id = ?',
                whereArgs: [room.rdwcSystemId],
              );
            }
          }
          return room;
        }
      });
    } catch (e, stackTrace) {
      AppLogger.error('RoomRepository', 'Failed to save room', e, stackTrace);
      rethrow;
    }
  }

  Future<Map<String, int>> _queryUsageDetails(
    DatabaseExecutor executor,
    int id, {
    required bool includeArchivedPlants,
  }) async {
    final plantSql = includeArchivedPlants
        ? '''
          SELECT COUNT(*) FROM plants p
          LEFT JOIN grows g ON p.grow_id = g.id
          WHERE p.room_id = ? OR (p.grow_id IS NOT NULL AND g.room_id = ?)
          '''
        : '''
          SELECT COUNT(*) FROM plants p
          LEFT JOIN grows g ON p.grow_id = g.id
          WHERE (p.room_id = ? OR (p.grow_id IS NOT NULL AND g.room_id = ?))
            AND p.archived = 0
          ''';

    final plants =
        Sqflite.firstIntValue(await executor.rawQuery(plantSql, [id, id])) ?? 0;

    final grows =
        Sqflite.firstIntValue(
          await executor.rawQuery(
            'SELECT COUNT(*) FROM grows WHERE room_id = ?',
            [id],
          ),
        ) ??
        0;

    final hardware =
        Sqflite.firstIntValue(
          await executor.rawQuery(
            'SELECT COUNT(*) FROM hardware WHERE room_id = ?',
            [id],
          ),
        ) ??
        0;

    final rdwcSystems =
        Sqflite.firstIntValue(
          await executor.rawQuery(
            'SELECT COUNT(*) FROM rdwc_systems WHERE room_id = ?',
            [id],
          ),
        ) ??
        0;

    return {
      'plants': plants,
      'grows': grows,
      'hardware': hardware,
      'rdwc_systems': rdwcSystems,
    };
  }

  String _formatRoomConflictMessage(Map<String, int> usage) {
    final parts = <String>[];
    if ((usage['plants'] ?? 0) > 0) {
      parts.add('${usage['plants']} Pflanze${usage['plants']! > 1 ? 'n' : ''}');
    }
    if ((usage['grows'] ?? 0) > 0) {
      parts.add('${usage['grows']} Grow${usage['grows']! > 1 ? 's' : ''}');
    }
    if ((usage['hardware'] ?? 0) > 0) {
      parts.add(
        '${usage['hardware']} Hardware-Gerät${usage['hardware']! > 1 ? 'e' : ''}',
      );
    }
    if ((usage['rdwc_systems'] ?? 0) > 0) {
      parts.add(
        '${usage['rdwc_systems']} RDWC-System${usage['rdwc_systems']! > 1 ? 'e' : ''}',
      );
    }
    return 'Raum kann nicht gelöscht werden. '
        'Er enthält noch ${parts.join(', ')}. '
        'Bitte verschieben oder löschen Sie diese Elemente zuerst.';
  }

  /// Prüft ob Raum in Verwendung ist
  @override
  Future<bool> isInUse(int id) async {
    try {
      final db = await _dbHelper.database;
      final usage = await _queryUsageDetails(
        db,
        id,
        includeArchivedPlants: false,
      );
      return usage.values.any((c) => c > 0);
    } catch (e, stackTrace) {
      AppLogger.error(
        'RoomRepository',
        'Failed to check room usage',
        e,
        stackTrace,
      );
      return false;
    }
  }

  /// Gibt detaillierte Nutzungs-Statistik zurück
  @override
  Future<Map<String, int>> getUsageDetails(int id) async {
    try {
      final db = await _dbHelper.database;
      return await _queryUsageDetails(db, id, includeArchivedPlants: true);
    } catch (e, stackTrace) {
      AppLogger.error(
        'RoomRepository',
        'Failed to get room usage details',
        e,
        stackTrace,
      );
      return {'plants': 0, 'grows': 0, 'hardware': 0, 'rdwc_systems': 0};
    }
  }

  /// Raum archivieren (Soft-Delete)
  @override
  Future<int> delete(int id) async {
    try {
      final db = await _dbHelper.database;
      return await db.transaction((txn) async {
        final usage = await _queryUsageDetails(
          txn,
          id,
          includeArchivedPlants: false,
        );
        if (usage.values.any((c) => c > 0)) {
          throw RepositoryException.conflict(_formatRoomConflictMessage(usage));
        }

        return await txn.update(
          'rooms',
          {'archived': 1},
          where: 'id = ?',
          whereArgs: [id],
        );
      });
    } catch (e, stackTrace) {
      AppLogger.error(
        'RoomRepository',
        'Failed to archive room',
        e,
        stackTrace,
      );
      rethrow;
    }
  }

  /// ✅ FIX #3: Check if room can be deleted (archived)
  Future<bool> canDeleteRoom(int id) async {
    try {
      return !(await isInUse(id));
    } catch (e, stackTrace) {
      AppLogger.error(
        'RoomRepository',
        'Failed to check if room can be deleted',
        e,
        stackTrace,
      );
      return false;
    }
  }

  /// ✅ RESTORE: Restores archived room
  Future<int> restore(int id) async {
    try {
      final db = await _dbHelper.database;
      return await db.update(
        'rooms',
        {'archived': 0},
        where: 'id = ?',
        whereArgs: [id],
      );
    } catch (e, stackTrace) {
      AppLogger.error(
        'RoomRepository',
        'Failed to restore room',
        e,
        stackTrace,
      );
      rethrow;
    }
  }

  /// Get all archived rooms
  Future<List<Room>> findArchived({int? limit}) async {
    try {
      final db = await _dbHelper.database;
      final maps = await db.query(
        'rooms',
        where: 'archived = ?',
        whereArgs: [1],
        orderBy: 'name ASC',
        limit: limit ?? 1000,
      );
      return maps.map((map) => Room.fromMap(map)).toList();
    } catch (e, stackTrace) {
      AppLogger.error(
        'RoomRepository',
        'Failed to load archived rooms',
        e,
        stackTrace,
      );
      return [];
    }
  }

  /// Raum permanent löschen (atomar in Transaktion, inkl. Prüfung aller Referenzen)
  Future<int> deletePermanently(int id) async {
    try {
      final db = await _dbHelper.database;

      return await db.transaction((txn) async {
        final usageDetails = await _queryUsageDetails(
          txn,
          id,
          includeArchivedPlants: true,
        );
        if (usageDetails.values.any((c) => c > 0)) {
          throw RepositoryException.conflict(
            _formatRoomConflictMessage(usageDetails),
          );
        }

        return await txn.delete('rooms', where: 'id = ?', whereArgs: [id]);
      });
    } catch (e, stackTrace) {
      AppLogger.error(
        'RoomRepository',
        'Failed to delete room permanently',
        e,
        stackTrace,
      );
      rethrow;
    }
  }

  /// Anzahl Räume
  @override
  Future<int> count({bool includeArchived = false}) async {
    try {
      final db = await _dbHelper.database;
      final whereClause = includeArchived ? '' : ' WHERE archived = 0';
      final result = await db.rawQuery(
        'SELECT COUNT(*) as count FROM rooms$whereClause',
      );
      return Sqflite.firstIntValue(result) ?? 0;
    } catch (e, stackTrace) {
      AppLogger.error('RoomRepository', 'Failed to count rooms', e, stackTrace);
      return 0;
    }
  }
}
