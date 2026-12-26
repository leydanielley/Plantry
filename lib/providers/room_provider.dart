// =============================================
// GROWLOG - Room Provider (State Management)
// =============================================

import 'package:flutter/foundation.dart';
import 'package:synchronized/synchronized.dart';
import 'package:growlog_app/models/room.dart';
import 'package:growlog_app/repositories/interfaces/i_room_repository.dart';
import 'package:growlog_app/utils/app_logger.dart';
import 'package:growlog_app/utils/async_value.dart';

/// Provider for managing room state across the app
///
/// Usage:
/// ```dart
/// // In main.dart, add to MultiProvider:
/// ChangeNotifierProvider(
///   create: (_) => RoomProvider(getIt<RoomRepository>()),
///   child: MaterialApp(...),
/// )
///
/// // In screens:
/// final provider = context.watch<RoomProvider>();
/// final rooms = provider.rooms;
///
/// // Or with Consumer:
/// Consumer<RoomProvider>(
///   builder: (context, provider, child) {
///     return switch (provider.rooms) {
///       Loading() => CircularProgressIndicator(),
///       Success(:final data) => RoomList(data),
///       Error(:final message) => ErrorView(message),
///     };
///   },
/// )
/// ```
class RoomProvider with ChangeNotifier {
  final IRoomRepository _repository;

  RoomProvider(this._repository);

  // ═══════════════════════════════════════════
  // STATE
  // ═══════════════════════════════════════════

  /// ✅ FIX: Track dispose state to prevent notifyListeners after dispose
  bool _disposed = false;

  /// ✅ CRITICAL FIX: Lock to prevent concurrent state modifications
  final _saveLock = Lock();

  int _roomsLoadGen = 0;
  int _roomLoadGen = 0;
  String? _lastError;

  /// List of all rooms
  AsyncValue<List<Room>> _rooms = const Loading();

  /// Currently selected/viewed room
  AsyncValue<Room> _currentRoom = const Loading();

  // ═══════════════════════════════════════════
  // GETTERS
  // ═══════════════════════════════════════════

  AsyncValue<List<Room>> get rooms => _rooms;
  AsyncValue<Room> get currentRoom => _currentRoom;
  String? get lastError => _lastError;

  // ═══════════════════════════════════════════
  // ACTIONS
  // ═══════════════════════════════════════════

  /// Load all rooms
  Future<void> loadRooms() async {
    AppLogger.debug('RoomProvider', 'Loading rooms');

    final gen = ++_roomsLoadGen;
    _rooms = const Loading();
    _safeNotifyListeners();

    try {
      final roomList = await _repository.findAll();
      if (gen != _roomsLoadGen) {
        return;
      }
      _rooms = Success(roomList);
      AppLogger.info('RoomProvider', 'Loaded ${roomList.length} rooms');
    } catch (e, stack) {
      if (gen != _roomsLoadGen) {
        return;
      }
      _lastError = e.toString();
      _rooms = Error('Failed to load rooms', e, stack);
      AppLogger.error('RoomProvider', 'Failed to load rooms', e, stack);
    }

    _safeNotifyListeners();
  }

  /// Load a single room by ID
  Future<void> loadRoom(int id) async {
    AppLogger.debug('RoomProvider', 'Loading room', id);

    final gen = ++_roomLoadGen;
    _currentRoom = const Loading();
    _safeNotifyListeners();

    try {
      final room = await _repository.findById(id);
      if (gen != _roomLoadGen) {
        return;
      }
      if (room == null) {
        _currentRoom = Error('Room not found with ID: $id');
      } else {
        _currentRoom = Success(room);
        AppLogger.info('RoomProvider', 'Loaded room', room.name);
      }
    } catch (e, stack) {
      if (gen != _roomLoadGen) {
        return;
      }
      _lastError = e.toString();
      _currentRoom = Error('Failed to load room', e, stack);
      AppLogger.error('RoomProvider', 'Failed to load room', e, stack);
    }

    _safeNotifyListeners();
  }

  /// Save a room (create or update)
  /// ✅ CRITICAL FIX: Wrapped in Lock to prevent concurrent save race conditions
  Future<bool> saveRoom(Room room) async {
    AppLogger.debug('RoomProvider', 'Saving room', room.name);

    return await _saveLock.synchronized(() async {
      _lastError = null;
      try {
        final savedRoom = await _repository.save(room);

        // Update current room if it's the same one
        if (_currentRoom case Success(:final data)) {
          if (data.id == savedRoom.id) {
            _currentRoom = Success(savedRoom);
          }
        }

        // Reload rooms list to reflect changes
        await loadRooms();

        AppLogger.info('RoomProvider', '✅ Room saved', savedRoom.name);
        return true;
      } catch (e, stack) {
        _lastError = e.toString();
        AppLogger.error('RoomProvider', 'Failed to save room', e, stack);
        return false;
      }
    });
  }

  /// Delete a room
  /// ✅ CRITICAL FIX: Wrapped in Lock to prevent concurrent delete race conditions
  Future<bool> deleteRoom(int id) async {
    AppLogger.debug('RoomProvider', 'Deleting room', id);

    return await _saveLock.synchronized(() async {
      _lastError = null;
      try {
        await _repository.delete(id);

        // Clear current room if it was deleted
        if (_currentRoom case Success(:final data)) {
          if (data.id == id) {
            _currentRoom = const Loading();
          }
        }

        // Reload rooms list
        await loadRooms();

        AppLogger.info('RoomProvider', '✅ Room deleted', id);
        return true;
      } catch (e, stack) {
        _lastError = e.toString();
        AppLogger.error('RoomProvider', 'Failed to delete room', e, stack);
        return false;
      }
    });
  }

  /// Refresh all data
  Future<void> refresh() async {
    AppLogger.debug('RoomProvider', 'Refreshing all room data');
    await loadRooms();
  }

  /// Clear current room selection
  void clearCurrentRoom() {
    _currentRoom = const Loading();
    _safeNotifyListeners();
  }

  /// Get room count
  Future<int> getRoomCount() async {
    try {
      return await _repository.count();
    } catch (e) {
      AppLogger.error('RoomProvider', 'Failed to get room count', e);
      return 0;
    }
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
