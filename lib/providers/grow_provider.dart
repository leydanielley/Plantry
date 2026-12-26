// =============================================
// GROWLOG - Grow Provider (State Management)
// =============================================

import 'package:flutter/foundation.dart';
import 'package:synchronized/synchronized.dart';
import 'package:growlog_app/models/grow.dart';
import 'package:growlog_app/repositories/interfaces/i_grow_repository.dart';
import 'package:growlog_app/utils/app_logger.dart';
import 'package:growlog_app/utils/async_value.dart';

/// Provider for managing grow state across the app
///
/// Usage:
/// ```dart
/// // In main.dart, add to MultiProvider:
/// ChangeNotifierProvider(
///   create: (_) => GrowProvider(getIt<GrowRepository>()),
///   child: MaterialApp(...),
/// )
///
/// // In screens:
/// final provider = context.watch<GrowProvider>();
/// final grows = provider.grows;
///
/// // Or with Consumer:
/// Consumer<GrowProvider>(
///   builder: (context, provider, child) {
///     return switch (provider.grows) {
///       Loading() => CircularProgressIndicator(),
///       Success(:final data) => GrowList(data),
///       Error(:final message) => ErrorView(message),
///     };
///   },
/// )
/// ```
class GrowProvider with ChangeNotifier {
  final IGrowRepository _repository;

  GrowProvider(this._repository);

  // ═══════════════════════════════════════════
  // STATE
  // ═══════════════════════════════════════════

  /// ✅ FIX: Track dispose state to prevent notifyListeners after dispose
  bool _disposed = false;

  /// ✅ CRITICAL FIX: Lock to prevent concurrent state modifications
  final _saveLock = Lock();

  int _growsLoadGen = 0;
  int _growLoadGen = 0;
  bool _lastIncludeArchived = false;
  String? _lastError;

  /// List of all grows
  AsyncValue<List<Grow>> _grows = const Loading();

  /// Currently selected/viewed grow
  AsyncValue<Grow> _currentGrow = const Loading();

  /// Plant counts for grows (growId -> count)
  Map<int, int> _plantCounts = {};

  // ═══════════════════════════════════════════
  // GETTERS
  // ═══════════════════════════════════════════

  AsyncValue<List<Grow>> get grows => _grows;
  AsyncValue<Grow> get currentGrow => _currentGrow;
  Map<int, int> get plantCounts => _plantCounts;
  String? get lastError => _lastError;

  // ═══════════════════════════════════════════
  // ACTIONS
  // ═══════════════════════════════════════════

  /// Load all grows (not archived by default)
  Future<void> loadGrows({bool includeArchived = false}) async {
    AppLogger.debug(
      'GrowProvider',
      'Loading grows',
      'includeArchived=$includeArchived',
    );

    final gen = ++_growsLoadGen;
    _lastIncludeArchived = includeArchived;
    _grows = const Loading();
    _safeNotifyListeners();

    try {
      final growList = await _repository.getAll(
        includeArchived: includeArchived,
      );
      if (gen != _growsLoadGen) {
        return;
      }

      // Load plant counts for all grows (reset when empty to avoid stale counts)
      final counts = growList.isNotEmpty
          ? await _repository.getPlantCountsForGrows(
              growList.map((g) => g.id!).toList(),
            )
          : <int, int>{};
      if (gen != _growsLoadGen) {
        return;
      }

      _grows = Success(growList);
      _plantCounts = counts;

      AppLogger.info('GrowProvider', 'Loaded ${growList.length} grows');
    } catch (e, stack) {
      if (gen != _growsLoadGen) {
        return;
      }
      _lastError = e.toString();
      _grows = Error('Failed to load grows', e, stack);
      AppLogger.error('GrowProvider', 'Failed to load grows', e, stack);
    }

    _safeNotifyListeners();
  }

  /// Load a single grow by ID
  Future<void> loadGrow(int id) async {
    AppLogger.debug('GrowProvider', 'Loading grow', id);

    final gen = ++_growLoadGen;
    _currentGrow = const Loading();
    _safeNotifyListeners();

    try {
      final grow = await _repository.getById(id);
      if (gen != _growLoadGen) {
        return;
      }
      if (grow == null) {
        _currentGrow = Error('Grow not found with ID: $id');
      } else {
        _currentGrow = Success(grow);
        AppLogger.info('GrowProvider', 'Loaded grow', grow.name);
      }
    } catch (e, stack) {
      if (gen != _growLoadGen) {
        return;
      }
      _lastError = e.toString();
      _currentGrow = Error('Failed to load grow', e, stack);
      AppLogger.error('GrowProvider', 'Failed to load grow', e, stack);
    }

    _safeNotifyListeners();
  }

  /// Create a new grow
  /// ✅ CRITICAL FIX: Wrapped in Lock to prevent concurrent create race conditions
  Future<bool> createGrow(Grow grow) async {
    AppLogger.debug('GrowProvider', 'Creating grow', grow.name);

    return await _saveLock.synchronized(() async {
      _lastError = null;
      try {
        final id = await _repository.create(grow);
        final createdGrow = grow.copyWith(id: id);
        _currentGrow = Success(createdGrow);

        // Reload grows list to reflect changes
        await loadGrows(includeArchived: _lastIncludeArchived);

        AppLogger.info('GrowProvider', '✅ Grow created', grow.name);
        return true;
      } catch (e, stack) {
        _lastError = e.toString();
        AppLogger.error('GrowProvider', 'Failed to create grow', e, stack);
        return false;
      }
    });
  }

  /// Update an existing grow
  /// ✅ CRITICAL FIX: Wrapped in Lock to prevent concurrent update race conditions
  Future<bool> updateGrow(Grow grow) async {
    AppLogger.debug('GrowProvider', 'Updating grow', grow.name);

    return await _saveLock.synchronized(() async {
      _lastError = null;
      try {
        await _repository.update(grow);

        // Update current grow if it's the same one
        if (_currentGrow case Success(:final data)) {
          if (data.id == grow.id) {
            _currentGrow = Success(grow);
          }
        }

        // Reload grows list to reflect changes
        await loadGrows(includeArchived: _lastIncludeArchived);

        AppLogger.info('GrowProvider', '✅ Grow updated', grow.name);
        return true;
      } catch (e, stack) {
        _lastError = e.toString();
        AppLogger.error('GrowProvider', 'Failed to update grow', e, stack);
        return false;
      }
    });
  }

  /// Delete a grow
  /// ✅ CRITICAL FIX: Wrapped in Lock to prevent concurrent delete race conditions
  Future<bool> deleteGrow(int id) async {
    AppLogger.debug('GrowProvider', 'Deleting grow', id);

    return await _saveLock.synchronized(() async {
      _lastError = null;
      try {
        await _repository.delete(id);

        // Clear current grow if it was deleted
        if (_currentGrow case Success(:final data)) {
          if (data.id == id) {
            _currentGrow = const Loading();
          }
        }

        // Reload grows list
        await loadGrows(includeArchived: _lastIncludeArchived);

        AppLogger.info('GrowProvider', '✅ Grow deleted', id);
        return true;
      } catch (e, stack) {
        _lastError = e.toString();
        AppLogger.error('GrowProvider', 'Failed to delete grow', e, stack);
        return false;
      }
    });
  }

  /// Archive a grow
  /// ✅ CRITICAL FIX: Wrapped in Lock to prevent concurrent archive race conditions
  Future<bool> archiveGrow(int id) async {
    AppLogger.debug('GrowProvider', 'Archiving grow', id);

    return await _saveLock.synchronized(() async {
      _lastError = null;
      try {
        await _repository.archive(id);

        if (_currentGrow case Success(:final data)) {
          if (data.id == id) {
            _currentGrow = Success(data.copyWith(archived: true));
          }
        }

        // Reload to reflect changes
        await loadGrows(includeArchived: _lastIncludeArchived);

        AppLogger.info('GrowProvider', '✅ Grow archived', id);
        return true;
      } catch (e, stack) {
        _lastError = e.toString();
        AppLogger.error('GrowProvider', 'Failed to archive grow', e, stack);
        return false;
      }
    });
  }

  /// Unarchive a grow
  /// ✅ CRITICAL FIX: Wrapped in Lock to prevent concurrent unarchive race conditions
  Future<bool> unarchiveGrow(int id) async {
    AppLogger.debug('GrowProvider', 'Unarchiving grow', id);

    return await _saveLock.synchronized(() async {
      _lastError = null;
      try {
        await _repository.unarchive(id);

        if (_currentGrow case Success(:final data)) {
          if (data.id == id) {
            _currentGrow = Success(data.copyWith(archived: false));
          }
        }

        // Reload to reflect changes
        await loadGrows(includeArchived: _lastIncludeArchived);

        AppLogger.info('GrowProvider', '✅ Grow unarchived', id);
        return true;
      } catch (e, stack) {
        _lastError = e.toString();
        AppLogger.error('GrowProvider', 'Failed to unarchive grow', e, stack);
        return false;
      }
    });
  }

  /// Update phase for all plants in a grow
  /// ✅ CRITICAL FIX: Wrapped in Lock to prevent concurrent update race conditions
  Future<bool> updatePhaseForAllPlants(int growId, String newPhase) async {
    AppLogger.debug(
      'GrowProvider',
      'Updating phase for all plants in grow',
      'growId=$growId, phase=$newPhase',
    );

    return await _saveLock.synchronized(() async {
      _lastError = null;
      try {
        await _repository.updatePhaseForAllPlants(growId, newPhase);

        // Reload current grow if it matches
        if (_currentGrow case Success(:final data)) {
          if (data.id == growId) {
            await loadGrow(growId);
          }
        }

        AppLogger.info(
          'GrowProvider',
          '✅ Updated phase for all plants in grow',
          newPhase,
        );
        return true;
      } catch (e, stack) {
        _lastError = e.toString();
        AppLogger.error(
          'GrowProvider',
          'Failed to update phase for plants',
          e,
          stack,
        );
        return false;
      }
    });
  }

  /// Get plant count for a specific grow
  int getPlantCountForGrow(int growId) {
    return _plantCounts[growId] ?? 0;
  }

  /// Refresh all data
  Future<void> refresh() async {
    AppLogger.debug('GrowProvider', 'Refreshing all grow data');
    await loadGrows(includeArchived: _lastIncludeArchived);
  }

  /// Clear current grow selection
  void clearCurrentGrow() {
    _currentGrow = const Loading();
    _safeNotifyListeners();
  }

  // ═══════════════════════════════════════════
  // LIFECYCLE
  // ═══════════════════════════════════════════

  /// ✅ FIX: Override dispose to mark provider as disposed
  /// ✅ PHASE 3: Clear maps to prevent memory leaks
  @override
  void dispose() {
    _disposed = true;
    _plantCounts.clear(); // Clear map to prevent memory leaks
    super.dispose();
  }

  /// ✅ FIX: Safe notifyListeners that checks dispose state
  void _safeNotifyListeners() {
    if (!_disposed) {
      notifyListeners();
    }
  }
}
