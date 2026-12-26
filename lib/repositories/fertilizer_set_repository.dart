// =============================================
// GROWLOG - FertilizerSet Repository
// =============================================

import 'package:growlog_app/database/database_helper.dart';
import 'package:growlog_app/models/fertilizer_set.dart';
import 'package:growlog_app/repositories/repository_error_handler.dart';

class FertilizerSetRepository with RepositoryErrorHandler {
  final DatabaseHelper _dbHelper = DatabaseHelper.instance;

  @override
  String get repositoryName => 'FertilizerSetRepository';

  /// Alle Sets laden (neueste zuerst), inkl. Anzahl der enthaltenen Dünger
  Future<List<FertilizerSet>> findAll() {
    return handleQuery(
      operation: () async {
        final db = await _dbHelper.database;
        final rows = await db.rawQuery('''
          SELECT fs.*, COUNT(fsi.id) AS item_count
          FROM fertilizer_sets fs
          LEFT JOIN fertilizer_set_items fsi ON fsi.set_id = fs.id
          GROUP BY fs.id
          ORDER BY fs.created_at DESC
        ''');

        return rows
            .map(
              (row) => FertilizerSet.fromMap(
                row,
                itemCount: (row['item_count'] as num?)?.toInt() ?? 0,
              ),
            )
            .toList();
      },
      operationName: 'findAll',
      defaultValue: [],
    );
  }

  /// Items eines Sets laden
  Future<List<FertilizerSetItem>> findItems(int setId) {
    return handleQuery(
      operation: () async {
        final db = await _dbHelper.database;
        final rows = await db.query(
          'fertilizer_set_items',
          where: 'set_id = ?',
          whereArgs: [setId],
        );
        return rows.map(FertilizerSetItem.fromMap).toList();
      },
      operationName: 'findItems',
      defaultValue: [],
      context: {'setId': setId},
    );
  }

  /// Neues Set speichern mit seinen Items
  Future<FertilizerSet> save(String name, Map<int, double> fertilizers) {
    return handleMutation(
      operation: () async {
        final db = await _dbHelper.database;
        return await db.transaction((txn) async {
          final setId = await txn.insert('fertilizer_sets', {
            'name': name,
            'created_at': DateTime.now().toIso8601String(),
          });
          for (final entry in fertilizers.entries) {
            await txn.insert('fertilizer_set_items', {
              'set_id': setId,
              'fertilizer_id': entry.key,
              'amount': entry.value,
            });
          }
          return FertilizerSet(
            id: setId,
            name: name,
            createdAt: DateTime.now(),
            itemCount: fertilizers.length,
          );
        });
      },
      operationName: 'save',
      context: {'name': name},
    );
  }

  /// Set löschen (CASCADE löscht Items automatisch)
  Future<void> delete(int setId) {
    return handleMutation(
      operation: () async {
        final db = await _dbHelper.database;
        await db.delete('fertilizer_sets', where: 'id = ?', whereArgs: [setId]);
      },
      operationName: 'delete',
      context: {'setId': setId},
    );
  }
}
