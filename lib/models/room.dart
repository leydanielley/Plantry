// =============================================
// GROWLOG - Room Model (✅ BUG FIX: WateringSystem Mapping)
// =============================================

import 'package:growlog_app/models/enums.dart';
import 'package:growlog_app/utils/safe_parsers.dart'; // ✅ FIX: Safe parsing utilities
import 'package:growlog_app/config/room_config.dart'; // ✅ FIX: Validation config

/// Sentinel object for copyWith to distinguish between null and undefined
const Object _undefined = Object();

class Room {
  final int? id;
  final String name;
  final String? description;
  final GrowType? growType;
  final WateringSystem? wateringSystem;
  final int? rdwcSystemId; // Link to RDWC System
  final double width;
  final double depth;
  final double height;
  final int? lightWatts; // v41: lighting wattage for g/W yield calculation
  final DateTime createdAt;
  final DateTime updatedAt;

  Room({
    this.id,
    required String name,
    this.description,
    this.growType,
    this.wateringSystem,
    this.rdwcSystemId,
    // ✅ AUDIT FIX: Default values 0.0 are intentional for optional room dimensions
    double width = 0.0,
    double depth = 0.0,
    double height = 0.0,
    this.lightWatts,
    DateTime? createdAt,
    DateTime? updatedAt,
  }) : // ✅ VALIDATION: Apply validation from RoomConfig
       name = RoomConfig.validateName(name),
       width = RoomConfig.validateDimension(width),
       depth = RoomConfig.validateDimension(depth),
       height = RoomConfig.validateDimension(height),
       createdAt = createdAt ?? DateTime.now(),
       updatedAt = updatedAt ?? DateTime.now();

  /// Factory: Aus Map erstellen (von Datenbank)
  factory Room.fromMap(Map<String, dynamic> map) {
    WateringSystem? parseWateringSystem(String? value) {
      if (value == null) return null;
      final normalized = value.toLowerCase().replaceAll('_', '');

      // ✅ BUG FIX: Korrektes Mapping von DB zu Enum
      switch (normalized) {
        case 'manual':
          return WateringSystem.manual;
        case 'drip':
          return WateringSystem.drip;
        case 'autopot':
          return WateringSystem.autopot;
        case 'rdwc':
          return WateringSystem.rdwc;
        case 'flooddrain':
          return WateringSystem.floodDrain;
        default:
          return null;
      }
    }

    return Room(
      id: map['id'] as int?,
      // ✅ CRITICAL FIX: Null-safe cast for required field
      name: map['name'] as String? ?? 'Unknown Room',
      description: map['description'] as String?,
      growType: SafeParsers.parseEnumNullable<GrowType>(
        GrowType.values,
        map['grow_type']?.toString(),
        context: 'Room.fromMap.growType',
      ),
      wateringSystem: parseWateringSystem(map['watering_system']?.toString()),
      rdwcSystemId: map['rdwc_system_id'] as int?,
      width: (map['width'] as num?)?.toDouble() ?? 0.0,
      depth: (map['depth'] as num?)?.toDouble() ?? 0.0,
      height: (map['height'] as num?)?.toDouble() ?? 0.0,
      lightWatts: map['light_watts'] as int?,
      createdAt: SafeParsers.parseDateTime(
        map['created_at'] as String?,
        fallback: DateTime.now(),
        context: 'Room.fromMap.createdAt',
      ),
      updatedAt: SafeParsers.parseDateTime(
        map['updated_at'] as String?,
        fallback: DateTime.now(),
        context: 'Room.fromMap.updatedAt',
      ),
    );
  }

  /// Zu Map konvertieren (für Datenbank)
  Map<String, dynamic> toMap() {
    String? wateringSystemToDb(WateringSystem? ws) {
      if (ws == null) return null;

      // ✅ BUG FIX: Korrektes Mapping von Enum zu DB
      switch (ws) {
        case WateringSystem.manual:
          return 'MANUAL';
        case WateringSystem.drip:
          return 'DRIP';
        case WateringSystem.autopot:
          return 'AUTOPOT';
        case WateringSystem.rdwc:
          return 'RDWC';
        case WateringSystem.floodDrain:
          return 'FLOOD_DRAIN';
      }
      return null;
    }

    return {
      'id': id,
      'name': name,
      'description': description,
      'grow_type': growType?.name.toUpperCase(),
      'watering_system': wateringSystemToDb(wateringSystem),
      'rdwc_system_id': rdwcSystemId,
      'width': width,
      'depth': depth,
      'height': height,
      'light_watts': lightWatts,
      'created_at': createdAt.toIso8601String(),
      'updated_at': updatedAt.toIso8601String(),
    };
  }

  /// Copy mit Änderungen
  /// ✅ FIX: Nullable Felder können jetzt auf null gesetzt werden
  Room copyWith({
    int? id,
    String? name,
    Object? description = _undefined,
    Object? growType = _undefined,
    Object? wateringSystem = _undefined,
    Object? rdwcSystemId = _undefined,
    double? width,
    double? depth,
    double? height,
    Object? lightWatts = _undefined,
    DateTime? createdAt,
    DateTime? updatedAt,
  }) {
    return Room(
      id: id ?? this.id,
      name: name ?? this.name,
      description: description == _undefined
          ? this.description
          : description as String?,
      growType: growType == _undefined ? this.growType : growType as GrowType?,
      wateringSystem: wateringSystem == _undefined
          ? this.wateringSystem
          : wateringSystem as WateringSystem?,
      rdwcSystemId: rdwcSystemId == _undefined
          ? this.rdwcSystemId
          : rdwcSystemId as int?,
      width: width ?? this.width,
      depth: depth ?? this.depth,
      height: height ?? this.height,
      lightWatts: lightWatts == _undefined
          ? this.lightWatts
          : lightWatts as int?,
      createdAt: createdAt ?? this.createdAt,
      updatedAt: updatedAt ?? DateTime.now(),
    );
  }

  /// Volumen in m³
  double get volume => width * depth * height;

  /// Grundfläche in m²
  double get area => width * depth;

  @override
  String toString() {
    return 'Room{id: $id, name: $name, ${width}x${depth}x${height}m}';
  }
}
