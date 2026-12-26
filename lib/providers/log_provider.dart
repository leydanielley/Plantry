// =============================================
// GROWLOG - Log Provider (State Management)
// =============================================

import 'package:flutter/foundation.dart';
import 'package:synchronized/synchronized.dart';
import 'package:growlog_app/models/plant_log.dart';
import 'package:growlog_app/repositories/interfaces/i_plant_log_repository.dart';
import 'package:growlog_app/utils/app_logger.dart';
import 'package:growlog_app/utils/async_value.dart';

/// Provider for managing plant log state across the app
///
/// Usage:
/// ```dart
/// // In main.dart, add to MultiProvider:
/// ChangeNotifierProvider(
///   create: (_) => LogProvider(getIt<PlantLogRepository>()),
///   child: MaterialApp(...),
/// )
///
/// // In screens:
/// final provider = context.watch<LogProvider>();
/// final logs = provider.logsForPlant;
///
/// // Or with Consumer:
/// Consumer<LogProvider>(
///   builder: (context, provider, child) {
///     return switch (provider.logsForPlant) {
///       Loading() => CircularProgressIndicator(),
///       Success(:final data) => LogList(data),
///       Error(:final message) => ErrorView(message),
///     };
///   },
/// )
/// ```
class LogProvider with ChangeNotifier {
  final IPlantLogRepository _repository;

  LogProvider(this._repository);

  // ═══════════════════════════════════════════
  // STATE
  // ═══════════════════════════════════════════

  /// ✅ FIX: Track dispose state to prevent notifyListeners after dispose
  bool _disposed = false;

  /// ✅ CRITICAL FIX: Lock to prevent concurrent state modifications
  final _saveLock = Lock();

  int _logsLoadGen = 0;
  int _detailsLoadGen = 0;
  int _logLoadGen = 0;
  int _recentLoadGen = 0;
  int? _detailsPlantId;
  int? _recentLimit;
  String? _lastError;

  /// Logs for a specific plant
  AsyncValue<List<PlantLog>> _logsForPlant = const Loading();

  /// Currently selected/viewed log
  AsyncValue<PlantLog> _currentLog = const Loading();

  /// Recent activity across all plants
  AsyncValue<List<PlantLog>> _recentActivity = const Loading();

  /// Logs with details (includes fertilizers/photos)
  AsyncValue<List<Map<String, dynamic>>> _logsWithDetails = const Loading();

  /// Current plant ID being viewed
  int? _currentPlantId;

  // ═══════════════════════════════════════════
  // GETTERS
  // ═══════════════════════════════════════════

  AsyncValue<List<PlantLog>> get logsForPlant => _logsForPlant;
  AsyncValue<PlantLog> get currentLog => _currentLog;
  AsyncValue<List<PlantLog>> get recentActivity => _recentActivity;
  AsyncValue<List<Map<String, dynamic>>> get logsWithDetails =>
      _logsWithDetails;
  int? get currentPlantId => _currentPlantId;
  String? get lastError => _lastError;

  // ═══════════════════════════════════════════
  // ACTIONS
  // ═══════════════════════════════════════════

  /// Load logs for a specific plant
  /// Acquires the save lock to prevent _currentPlantId race conditions.
  Future<void> loadLogsForPlant(int plantId, {int? limit, int? offset}) async {
    AppLogger.debug(
      'LogProvider',
      'Loading logs for plant',
      'plantId=$plantId, limit=$limit, offset=$offset',
    );

    await _saveLock.synchronized(
      () => _loadLogsForPlantUnlocked(plantId, limit: limit, offset: offset),
    );
  }

  /// Internal load implementation — must only be called while already holding
  /// [_saveLock], or during the initial unconstrained load path.
  /// Extracted to avoid deadlock when save/delete operations trigger a reload
  /// while they already hold the lock.
  Future<void> _loadLogsForPlantUnlocked(
    int plantId, {
    int? limit,
    int? offset,
  }) async {
    final gen = ++_logsLoadGen;
    _currentPlantId = plantId;
    _logsForPlant = const Loading();
    _safeNotifyListeners();

    try {
      final logs = await _repository.findByPlant(
        plantId,
        limit: limit,
        offset: offset,
      );
      if (gen != _logsLoadGen) {
        return;
      }
      _logsForPlant = Success(logs);
      AppLogger.info(
        'LogProvider',
        'Loaded ${logs.length} logs for plant $plantId',
      );
    } catch (e, stack) {
      if (gen != _logsLoadGen) {
        return;
      }
      _lastError = e.toString();
      _logsForPlant = Error('Failed to load logs', e, stack);
      AppLogger.error('LogProvider', 'Failed to load logs', e, stack);
    }
    _safeNotifyListeners();
  }

  /// Load logs with full details (includes fertilizers/photos)
  Future<void> loadLogsWithDetails(int plantId) async {
    AppLogger.debug('LogProvider', 'Loading logs with details', plantId);

    final gen = ++_detailsLoadGen;
    _detailsPlantId = plantId;
    _logsWithDetails = const Loading();
    _safeNotifyListeners();

    try {
      final logs = await _repository.getLogsWithDetails(plantId);
      if (gen != _detailsLoadGen) {
        return;
      }
      _logsWithDetails = Success(logs);
      AppLogger.info(
        'LogProvider',
        'Loaded ${logs.length} logs with details for plant $plantId',
      );
    } catch (e, stack) {
      if (gen != _detailsLoadGen) {
        return;
      }
      _lastError = e.toString();
      _logsWithDetails = Error('Failed to load logs with details', e, stack);
      AppLogger.error(
        'LogProvider',
        'Failed to load logs with details',
        e,
        stack,
      );
    }

    _safeNotifyListeners();
  }

  /// Load a single log by ID
  Future<void> loadLog(int id) async {
    AppLogger.debug('LogProvider', 'Loading log', id);

    final gen = ++_logLoadGen;
    _currentLog = const Loading();
    _safeNotifyListeners();

    try {
      final log = await _repository.findById(id);
      if (gen != _logLoadGen) {
        return;
      }
      if (log == null) {
        _currentLog = Error('Log not found with ID: $id');
      } else {
        _currentLog = Success(log);
        AppLogger.info('LogProvider', 'Loaded log', 'day=${log.dayNumber}');
      }
    } catch (e, stack) {
      if (gen != _logLoadGen) {
        return;
      }
      _lastError = e.toString();
      _currentLog = Error('Failed to load log', e, stack);
      AppLogger.error('LogProvider', 'Failed to load log', e, stack);
    }

    _safeNotifyListeners();
  }

  /// Load recent activity across all plants
  Future<void> loadRecentActivity({int limit = 20}) async {
    AppLogger.debug('LogProvider', 'Loading recent activity', 'limit=$limit');

    final gen = ++_recentLoadGen;
    _recentLimit = limit;
    _recentActivity = const Loading();
    _safeNotifyListeners();

    try {
      final logs = await _repository.getRecentActivity(limit: limit);
      if (gen != _recentLoadGen) {
        return;
      }
      _recentActivity = Success(logs);
      AppLogger.info('LogProvider', 'Loaded ${logs.length} recent activities');
    } catch (e, stack) {
      if (gen != _recentLoadGen) {
        return;
      }
      _lastError = e.toString();
      _recentActivity = Error('Failed to load recent activity', e, stack);
      AppLogger.error(
        'LogProvider',
        'Failed to load recent activity',
        e,
        stack,
      );
    }

    _safeNotifyListeners();
  }

  Future<void> _refreshSecondaryCaches({Set<int>? affectedPlantIds}) async {
    if (_detailsPlantId != null &&
        (affectedPlantIds == null ||
            affectedPlantIds.contains(_detailsPlantId))) {
      await loadLogsWithDetails(_detailsPlantId!);
    }
    if (_recentLimit != null) {
      await loadRecentActivity(limit: _recentLimit!);
    }
  }

  /// Save a log (create or update)
  /// ✅ CRITICAL FIX: Wrapped in Lock to prevent concurrent save race conditions
  Future<bool> saveLog(PlantLog log) async {
    AppLogger.debug('LogProvider', 'Saving log', 'day=${log.dayNumber}');

    return await _saveLock.synchronized(() async {
      _lastError = null;
      try {
        final savedLog = await _repository.save(log);

        // Update current log if it's the same one
        if (_currentLog case Success(:final data)) {
          if (data.id == savedLog.id) {
            _currentLog = Success(savedLog);
          }
        }

        // Reload logs list if we're viewing the same plant.
        // Use unlocked variant — we already hold _saveLock here.
        if (_currentPlantId == log.plantId) {
          await _loadLogsForPlantUnlocked(_currentPlantId!);
        }
        await _refreshSecondaryCaches(affectedPlantIds: {log.plantId});

        AppLogger.info('LogProvider', '✅ Log saved', 'id=${savedLog.id}');
        return true;
      } catch (e, stack) {
        _lastError = e.toString();
        AppLogger.error('LogProvider', 'Failed to save log', e, stack);
        return false;
      }
    });
  }

  /// Save multiple logs in a batch
  /// ✅ CRITICAL FIX: Wrapped in Lock to prevent concurrent batch save race conditions
  Future<bool> saveBatch(List<PlantLog> logs) async {
    AppLogger.debug(
      'LogProvider',
      'Saving batch of logs',
      'count=${logs.length}',
    );

    return await _saveLock.synchronized(() async {
      _lastError = null;
      try {
        final ids = await _repository.saveBatch(logs);
        final affectedPlantIds = logs.map((l) => l.plantId).toSet();

        // Reload if any log belongs to current plant.
        // Use unlocked variant — we already hold _saveLock here.
        if (_currentPlantId != null &&
            affectedPlantIds.contains(_currentPlantId)) {
          await _loadLogsForPlantUnlocked(_currentPlantId!);
        }
        await _refreshSecondaryCaches(affectedPlantIds: affectedPlantIds);

        AppLogger.info('LogProvider', '✅ Batch saved', '${ids.length} logs');
        return true;
      } catch (e, stack) {
        _lastError = e.toString();
        AppLogger.error('LogProvider', 'Failed to save batch', e, stack);
        return false;
      }
    });
  }

  /// Delete a log
  /// ✅ CRITICAL FIX: Wrapped in Lock to prevent concurrent delete race conditions
  Future<bool> deleteLog(int id, {int? plantId}) async {
    AppLogger.debug('LogProvider', 'Deleting log', id);

    return await _saveLock.synchronized(() async {
      _lastError = null;
      try {
        await _repository.delete(id);

        // Clear current log if it was deleted
        if (_currentLog case Success(:final data)) {
          if (data.id == id) {
            _currentLog = const Loading();
          }
        }

        // Reload logs list if we know the plant ID.
        // Use unlocked variant — we already hold _saveLock here.
        if (plantId != null && _currentPlantId == plantId) {
          await _loadLogsForPlantUnlocked(plantId);
        }
        await _refreshSecondaryCaches(
          affectedPlantIds: plantId != null ? {plantId} : null,
        );

        AppLogger.info('LogProvider', '✅ Log deleted', id);
        return true;
      } catch (e, stack) {
        _lastError = e.toString();
        AppLogger.error('LogProvider', 'Failed to delete log', e, stack);
        return false;
      }
    });
  }

  /// Delete multiple logs in a batch
  /// ✅ CRITICAL FIX: Wrapped in Lock to prevent concurrent batch delete race conditions
  Future<bool> deleteBatch(List<int> logIds, {int? plantId}) async {
    AppLogger.debug(
      'LogProvider',
      'Deleting batch of logs',
      'count=${logIds.length}',
    );

    return await _saveLock.synchronized(() async {
      _lastError = null;
      try {
        await _repository.deleteBatch(logIds);

        if (_currentLog case Success(:final data)) {
          if (data.id != null && logIds.contains(data.id)) {
            _currentLog = const Loading();
          }
        }

        // Reload if we know the plant ID.
        // Use unlocked variant — we already hold _saveLock here.
        if (plantId != null && _currentPlantId == plantId) {
          await _loadLogsForPlantUnlocked(plantId);
        }
        await _refreshSecondaryCaches(
          affectedPlantIds: plantId != null ? {plantId} : null,
        );

        AppLogger.info(
          'LogProvider',
          '✅ Batch deleted',
          '${logIds.length} logs',
        );
        return true;
      } catch (e, stack) {
        _lastError = e.toString();
        AppLogger.error('LogProvider', 'Failed to delete batch', e, stack);
        return false;
      }
    });
  }

  /// Get last log for a plant
  Future<PlantLog?> getLastLogForPlant(int plantId) async {
    try {
      return await _repository.findLastLog(plantId);
    } catch (e) {
      AppLogger.error('LogProvider', 'Failed to get last log', e);
      return null;
    }
  }

  /// Get next day number for a plant
  Future<int> getNextDayNumber(int plantId, {DateTime? forDate}) async {
    try {
      return await _repository.getNextDayNumber(plantId, forDate: forDate);
    } catch (e) {
      AppLogger.error('LogProvider', 'Failed to get next day number', e);
      return 1;
    }
  }

  /// Get log count for a plant
  Future<int> getLogCountForPlant(int plantId) async {
    try {
      return await _repository.countByPlant(plantId);
    } catch (e) {
      AppLogger.error('LogProvider', 'Failed to get log count', e);
      return 0;
    }
  }

  /// Refresh current plant logs
  Future<void> refresh() async {
    if (_currentPlantId != null) {
      AppLogger.debug(
        'LogProvider',
        'Refreshing logs for plant',
        _currentPlantId,
      );
      await loadLogsForPlant(_currentPlantId!);
    }
    await _refreshSecondaryCaches(
      affectedPlantIds: _currentPlantId != null ? {_currentPlantId!} : null,
    );
  }

  /// Clear current log selection
  void clearCurrentLog() {
    _currentLog = const Loading();
    _safeNotifyListeners();
  }

  /// Clear all logs state
  void clearAll() {
    _logsForPlant = const Loading();
    _currentLog = const Loading();
    _recentActivity = const Loading();
    _logsWithDetails = const Loading();
    _currentPlantId = null;
    _detailsPlantId = null;
    _recentLimit = null;
    _safeNotifyListeners();
  }

  // ═══════════════════════════════════════════
  // LIFECYCLE
  // ═══════════════════════════════════════════

  /// ✅ FIX: Override dispose to mark provider as disposed
  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  /// ✅ FIX: Safe notifyListeners that checks dispose state
  void _safeNotifyListeners() {
    if (!_disposed) {
      notifyListeners();
    }
  }
}
