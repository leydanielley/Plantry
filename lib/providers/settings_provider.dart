// =============================================
// GROWLOG - Settings Provider (State Management)
// =============================================

import 'package:flutter/foundation.dart';
import 'package:synchronized/synchronized.dart';
import 'package:growlog_app/models/app_settings.dart';
import 'package:growlog_app/repositories/interfaces/i_settings_repository.dart';
import 'package:growlog_app/services/interfaces/i_notification_service.dart';
import 'package:growlog_app/utils/app_logger.dart';

/// Central source of truth for application settings (Issue #13 / FR-X-003).
///
/// Eliminates fragmented per-screen `ISettingsRepository.getSettings()` snapshots
/// and prevents lifecycle `paused` full-state overwrites from clobbering individual
/// preference updates such as `notificationTimezone`.
class SettingsProvider with ChangeNotifier {
  final ISettingsRepository _repository;
  final INotificationService? _notificationService;

  SettingsProvider(
    this._repository, {
    INotificationService? notificationService,
  }) : _notificationService = notificationService;

  bool _disposed = false;
  final Lock _lock = Lock();

  AppSettings _settings = AppSettings();
  bool _isLoaded = false;
  String? _lastError;

  AppSettings get settings => _settings;
  bool get isLoaded => _isLoaded;
  String? get lastError => _lastError;

  String get language => _settings.language;
  bool get isDarkMode => _settings.isDarkMode;
  bool get isExpertMode => _settings.isExpertMode;
  NutrientUnit get nutrientUnit => _settings.nutrientUnit;
  PpmScale get ppmScale => _settings.ppmScale;
  TemperatureUnit get temperatureUnit => _settings.temperatureUnit;
  LengthUnit get lengthUnit => _settings.lengthUnit;
  VolumeUnit get volumeUnit => _settings.volumeUnit;
  String? get notificationTimezone => _settings.notificationTimezone;

  /// Loads persisted settings from [ISettingsRepository] and applies any
  /// configured notification timezone override.
  Future<void> loadSettings() async {
    await _lock.synchronized(() async {
      try {
        final loaded = await _repository.getSettings().timeout(
          const Duration(seconds: 5),
        );
        _settings = loaded;
        _isLoaded = true;
        _lastError = null;
        _applyTimezoneSafely(loaded.notificationTimezone);
      } catch (e, stack) {
        _lastError = e.toString();
        AppLogger.error(
          'SettingsProvider',
          'Failed to load settings',
          e,
          stack,
        );
      }
      _safeNotifyListeners();
    });
  }

  Future<bool> setLanguage(String language) {
    return _mutate(
      next: _settings.copyWith(language: language),
      persist: () => _repository.setLanguage(language),
      operation: 'setLanguage',
    );
  }

  Future<bool> setDarkMode(bool isDarkMode) {
    return _mutate(
      next: _settings.copyWith(isDarkMode: isDarkMode),
      persist: () => _repository.setDarkMode(isDarkMode),
      operation: 'setDarkMode',
    );
  }

  Future<bool> setExpertMode(bool isExpertMode) {
    return _mutate(
      next: _settings.copyWith(isExpertMode: isExpertMode),
      persist: () => _repository.setExpertMode(isExpertMode),
      operation: 'setExpertMode',
    );
  }

  Future<bool> setNutrientUnit(NutrientUnit unit) {
    return _mutate(
      next: _settings.copyWith(nutrientUnit: unit),
      persist: () => _repository.setNutrientUnit(unit),
      operation: 'setNutrientUnit',
    );
  }

  Future<bool> setPpmScale(PpmScale scale) {
    return _mutate(
      next: _settings.copyWith(ppmScale: scale),
      persist: () => _repository.setPpmScale(scale),
      operation: 'setPpmScale',
    );
  }

  Future<bool> setTemperatureUnit(TemperatureUnit unit) {
    return _mutate(
      next: _settings.copyWith(temperatureUnit: unit),
      persist: () => _repository.setTemperatureUnit(unit),
      operation: 'setTemperatureUnit',
    );
  }

  Future<bool> setLengthUnit(LengthUnit unit) {
    return _mutate(
      next: _settings.copyWith(lengthUnit: unit),
      persist: () => _repository.setLengthUnit(unit),
      operation: 'setLengthUnit',
    );
  }

  Future<bool> setVolumeUnit(VolumeUnit unit) {
    return _mutate(
      next: _settings.copyWith(volumeUnit: unit),
      persist: () => _repository.setVolumeUnit(unit),
      operation: 'setVolumeUnit',
    );
  }

  Future<bool> setNotificationTimezone(String? ianaTimezone) {
    return _mutate(
      next: _settings.copyWith(notificationTimezone: ianaTimezone),
      persist: () async {
        await _repository.setNotificationTimezone(ianaTimezone);
        _applyTimezoneSafely(ianaTimezone);
      },
      operation: 'setNotificationTimezone',
    );
  }

  /// Atomically persists and broadcasts a full [AppSettings] snapshot.
  Future<bool> updateSettings(AppSettings newSettings) {
    return _mutate(
      next: newSettings,
      persist: () async {
        final tzChanged =
            _settings.notificationTimezone != newSettings.notificationTimezone;
        await _repository.saveSettings(newSettings);
        if (tzChanged) {
          _applyTimezoneSafely(newSettings.notificationTimezone);
        }
      },
      operation: 'updateSettings',
    );
  }

  Future<bool> _mutate({
    required AppSettings next,
    required Future<void> Function() persist,
    required String operation,
  }) async {
    return await _lock.synchronized(() async {
      final previous = _settings;
      _settings = next;
      _lastError = null;
      _safeNotifyListeners();

      try {
        await persist();
        _isLoaded = true;
        return true;
      } catch (e, stack) {
        _settings = previous;
        _lastError = e.toString();
        AppLogger.error(
          'SettingsProvider',
          'Failed during $operation',
          e,
          stack,
        );
        _safeNotifyListeners();
        return false;
      }
    });
  }

  void _applyTimezoneSafely(String? ianaTimezone) {
    if (_notificationService == null) {
      return;
    }
    try {
      _notificationService.applyTimezoneOverride(ianaTimezone);
    } catch (e) {
      AppLogger.warning(
        'SettingsProvider',
        'Could not apply timezone override "$ianaTimezone": $e',
      );
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  void _safeNotifyListeners() {
    if (!_disposed) {
      notifyListeners();
    }
  }
}
