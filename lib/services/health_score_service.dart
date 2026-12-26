// =============================================
// GROWLOG - Health Score Service
// =============================================

import 'dart:math';

import 'package:growlog_app/models/plant.dart';
import 'package:growlog_app/models/plant_log.dart';
import 'package:growlog_app/models/health_score.dart';
import 'package:growlog_app/models/enums.dart'; // For PlantPhase
import 'package:growlog_app/repositories/interfaces/i_plant_log_repository.dart';
import 'package:growlog_app/repositories/interfaces/i_photo_repository.dart';
import 'package:growlog_app/utils/app_logger.dart';
import 'package:growlog_app/config/health_score_config.dart'; // ✅ AUDIT FIX: Magic numbers extracted to HealthScoreConfig
import 'package:growlog_app/services/interfaces/i_health_score_service.dart';

class HealthScoreService implements IHealthScoreService {
  final IPlantLogRepository _logRepo;
  final IPhotoRepository _photoRepo;

  HealthScoreService(this._logRepo, this._photoRepo);

  /// Calculate health score for a plant
  @override
  Future<HealthScore> calculateHealthScore(Plant plant) async {
    if (plant.id == null) {
      return _getDefaultScore();
    }

    try {
      final factors = <String, double>{};
      final warnings = <String>[];
      final recommendations = <String>[];

      // Single DB fetch for all log-based factors (eliminates 4x redundant queries)
      final allLogs = await _logRepo.findByPlant(plant.id!);

      // Factor 1: Watering Regularity (30%) - Phase-specific
      final wateringScore = _calculateWateringScore(
        allLogs,
        plant.phase,
        warnings,
        recommendations,
      );
      factors['watering'] = wateringScore;

      // Factor 2: pH Stability (25%)
      final phScore = _calculatePhScore(allLogs, warnings, recommendations);
      factors['ph_stability'] = phScore;

      // Factor 3: EC/Nutrient Trends (20%) - Phase-specific
      final ecScore = _calculateEcScore(
        allLogs,
        plant.phase,
        warnings,
        recommendations,
      );
      factors['nutrient_health'] = ecScore;

      // Factor 4: Photo Documentation (15%)
      final photoScore = await _calculatePhotoScore(
        plant.id!,
        warnings,
        recommendations,
      );
      factors['documentation'] = photoScore;

      // Factor 5: Log Activity (10%)
      final activityScore = _calculateActivityScore(
        allLogs,
        warnings,
        recommendations,
      );
      factors['activity'] = activityScore;

      // Calculate weighted total score
      final totalScore =
          ((wateringScore * HealthScoreConfig.wateringWeight) +
                  (phScore * HealthScoreConfig.phStabilityWeight) +
                  (ecScore * HealthScoreConfig.ecWeight) +
                  (photoScore * HealthScoreConfig.photoWeight) +
                  (activityScore * HealthScoreConfig.activityWeight))
              .round()
              .clamp(
                HealthScoreConfig.minScore.toInt(),
                HealthScoreConfig.maxScore.toInt(),
              );

      final level = HealthScore.getLevelFromScore(totalScore);

      return HealthScore(
        score: totalScore,
        level: level,
        factors: factors,
        warnings: warnings,
        recommendations: recommendations,
        calculatedAt: DateTime.now(),
      );
    } catch (e) {
      AppLogger.error(
        'HealthScoreService',
        'Failed to calculate health score',
        e,
      );
      return _getDefaultScore();
    }
  }

  // ============================================================
  // PHASE-SPECIFIC THRESHOLDS
  // ============================================================

  Map<String, int> _getWateringThresholds(PlantPhase phase) {
    return HealthScoreConfig.getWateringThresholds(phase);
  }

  Map<String, double> _getEcThresholds(PlantPhase phase) {
    return HealthScoreConfig.getEcThresholds(phase);
  }

  // ============================================================
  // FACTOR CALCULATIONS
  // ============================================================

  /// Factor 1: Watering Regularity (30%) - Phase-specific thresholds
  double _calculateWateringScore(
    List<PlantLog> logs,
    PlantPhase phase,
    List<String> warnings,
    List<String> recommendations,
  ) {
    try {
      final waterLogs = logs
          .where((l) => l.waterAmount != null && l.waterAmount! > 0)
          .toList();

      if (waterLogs.isEmpty) {
        warnings.add('Noch keine Bewässerungseinträge');
        recommendations.add('Beginne mit regelmäßigem Gießen');
        return HealthScoreConfig.noWateringLogsScore;
      }

      waterLogs.sort((a, b) => a.logDate.compareTo(b.logDate));

      final thresholds = _getWateringThresholds(phase);
      final warningDays = thresholds['warning']!;
      final criticalDays = thresholds['critical']!;

      // Always evaluate recency even when only 1 or 2 watering logs exist!
      final daysSinceLastWater = DateTime.now()
          .difference(waterLogs.last.logDate)
          .inDays;

      if (daysSinceLastWater > warningDays) {
        warnings.add(
          'Zuletzt vor $daysSinceLastWater Tagen gegossen (${phase.name} Phase)',
        );
        recommendations.add('Prüfe, ob die Pflanze Wasser braucht');
      }

      double score;
      if (waterLogs.length == 1) {
        score = HealthScoreConfig.singleWateringLogScore;
      } else {
        final intervals = <int>[];
        for (int i = 1; i < waterLogs.length; i++) {
          final daysDiff = waterLogs[i].logDate
              .difference(waterLogs[i - 1].logDate)
              .inDays;
          intervals.add(daysDiff);
        }

        if (intervals.length == 1) {
          score = intervals.first <= warningDays
              ? 90.0
              : HealthScoreConfig.insufficientPhDataScore;
        } else {
          score = HealthScoreConfig.baseScore;
          final mean = intervals.reduce((a, b) => a + b) / intervals.length;
          final variance =
              intervals
                  .map((i) => (i - mean) * (i - mean))
                  .reduce((a, b) => a + b) /
              intervals.length;
          final stdDev = variance.isNaN ? 0.0 : sqrt(variance);

          if (stdDev > HealthScoreConfig.wateringInconsistencyStdDevThreshold) {
            score -= HealthScoreConfig.wateringInconsistencyPenalty;
            warnings.add('Unregelmäßiges Gießen');
            recommendations.add('Versuche es regelmäßiger');
          }
        }
      }

      // Apply phase-specific recency penalty across ALL watering log counts
      if (daysSinceLastWater > criticalDays) {
        score -= HealthScoreConfig.wateringCriticalPenalty;
      } else if (daysSinceLastWater > warningDays) {
        score -= HealthScoreConfig.wateringWarningPenalty;
      } else if (daysSinceLastWater > (warningDays - 1)) {
        score -= HealthScoreConfig.wateringMinorPenalty;
      }

      return score.clamp(
        HealthScoreConfig.minScore,
        HealthScoreConfig.maxScore,
      );
    } catch (e) {
      return HealthScoreConfig.defaultScore;
    }
  }

  /// Factor 2: pH Stability (25%)
  double _calculatePhScore(
    List<PlantLog> logs,
    List<String> warnings,
    List<String> recommendations,
  ) {
    try {
      final phLogs = logs.where((l) => l.phIn != null).toList();

      if (phLogs.isEmpty) {
        return HealthScoreConfig.noPhLogsScore;
      }

      if (phLogs.length < HealthScoreConfig.minPhLogsForTrend) {
        return HealthScoreConfig.insufficientPhDataScore;
      }

      phLogs.sort((a, b) => b.logDate.compareTo(a.logDate));
      final recentPh = phLogs
          .take(HealthScoreConfig.recentPhLogsCount)
          .map((l) => l.phIn!)
          .toList();

      if (recentPh.isEmpty) return HealthScoreConfig.noPhLogsScore;

      final avgPh = recentPh.reduce((a, b) => a + b) / recentPh.length;
      final minPh = recentPh.reduce((a, b) => a < b ? a : b);
      final maxPh = recentPh.reduce((a, b) => a > b ? a : b);
      final range = maxPh - minPh;

      double score = HealthScoreConfig.baseScore;

      if (HealthScoreConfig.isPhInCriticalRange(avgPh)) {
        score -= HealthScoreConfig.phCriticalRangePenalty;
        warnings.add('pH außerhalb optimal (Ø ${avgPh.toStringAsFixed(1)})');
        recommendations.add(
          'pH auf ${HealthScoreConfig.phOptimalMin}-${HealthScoreConfig.phOptimalMax} anpassen',
        );
      } else if (!HealthScoreConfig.isPhInOptimalRange(avgPh)) {
        score -= HealthScoreConfig.phAcceptableRangePenalty;
        warnings.add('pH kann optimiert werden');
      }

      if (range > HealthScoreConfig.phStabilityCriticalRange) {
        score -= HealthScoreConfig.phStabilityCriticalPenalty;
        warnings.add(
          'pH schwankt stark (${minPh.toStringAsFixed(1)} - ${maxPh.toStringAsFixed(1)})',
        );
        recommendations.add('pH stabilisieren');
      } else if (range > HealthScoreConfig.phStabilityWarningRange) {
        score -= HealthScoreConfig.phStabilityWarningPenalty;
        warnings.add('pH schwankt leicht');
      }

      return score.clamp(
        HealthScoreConfig.minScore,
        HealthScoreConfig.maxScore,
      );
    } catch (e) {
      return HealthScoreConfig.noPhLogsScore;
    }
  }

  /// Factor 3: EC/Nutrient Health (20%)
  double _calculateEcScore(
    List<PlantLog> logs,
    PlantPhase phase,
    List<String> warnings,
    List<String> recommendations,
  ) {
    try {
      final ecLogs = logs.where((l) => l.ecIn != null).toList();

      if (ecLogs.isEmpty) {
        return HealthScoreConfig.noEcLogsScore;
      }

      if (ecLogs.length < HealthScoreConfig.minEcLogsForTrend) {
        return HealthScoreConfig.insufficientEcDataScore;
      }

      ecLogs.sort((a, b) => b.logDate.compareTo(a.logDate));
      final recentEc = ecLogs
          .take(HealthScoreConfig.recentEcLogsCount)
          .map((l) => l.ecIn!)
          .toList();

      if (recentEc.isEmpty) return HealthScoreConfig.noEcLogsScore;

      final avgEc = recentEc.reduce((a, b) => a + b) / recentEc.length;

      final thresholds = _getEcThresholds(phase);
      final minEc = thresholds['min']!;
      final maxEc = thresholds['max']!;

      double score = HealthScoreConfig.baseScore;

      if (recentEc.length >= HealthScoreConfig.minEcLogsForTrendDetection) {
        final isIncreasing = recentEc[0] > recentEc[recentEc.length - 1];
        final change = (recentEc[0] - recentEc[recentEc.length - 1]).abs();

        if (change > HealthScoreConfig.ecTrendChangeThreshold && isIncreasing) {
          score -= HealthScoreConfig.ecTrendPenalty;
          warnings.add('EC steigt (Salzaufbau möglich)');
          recommendations.add('Flush mit pH-Wasser erwägen');
        }
      }

      if (avgEc > maxEc) {
        score -= HealthScoreConfig.ecOutOfRangeHighPenalty;
        warnings.add(
          'EC zu hoch für ${phase.name} Phase (${avgEc.toStringAsFixed(2)} > $maxEc)',
        );
        recommendations.add(
          'EC reduzieren, um Nährstoffverbrennung zu vermeiden',
        );
      } else if (avgEc < minEc) {
        score -= HealthScoreConfig.ecOutOfRangeLowPenalty;
        warnings.add(
          'EC zu niedrig für ${phase.name} Phase (${avgEc.toStringAsFixed(2)} < $minEc)',
        );
        recommendations.add('Mehr Nährstoffe geben');
      }

      return score.clamp(
        HealthScoreConfig.minScore,
        HealthScoreConfig.maxScore,
      );
    } catch (e) {
      return HealthScoreConfig.noEcLogsScore;
    }
  }

  /// Factor 4: Photo Documentation (15%)
  Future<double> _calculatePhotoScore(
    int plantId,
    List<String> warnings,
    List<String> recommendations,
  ) async {
    try {
      final photos = await _photoRepo.getPhotosByPlantId(plantId);

      if (photos.isEmpty) {
        warnings.add('Noch keine Fotos');
        recommendations.add('Wöchentliche Fotos helfen beim Vergleich');
        return HealthScoreConfig.noPhotosScore;
      }

      photos.sort((a, b) => b.createdAt.compareTo(a.createdAt));
      final daysSinceLastPhoto = DateTime.now()
          .difference(photos.first.createdAt)
          .inDays;

      double score = HealthScoreConfig.baseScore;

      if (daysSinceLastPhoto > HealthScoreConfig.photoCriticalDays) {
        score -= HealthScoreConfig.photoCriticalPenalty;
        warnings.add('Lange kein Foto gemacht ($daysSinceLastPhoto Tage)');
        recommendations.add('Aktuelles Foto aufnehmen');
      } else if (daysSinceLastPhoto > HealthScoreConfig.photoWarningDays) {
        score -= HealthScoreConfig.photoWarningPenalty;
        warnings.add('Letztes Foto vor $daysSinceLastPhoto Tagen');
      }

      if (photos.length >= HealthScoreConfig.photoBonusMinCount) {
        score += HealthScoreConfig.photoBonus;
      }

      return score.clamp(
        HealthScoreConfig.minScore,
        HealthScoreConfig.maxScore,
      );
    } catch (e) {
      return HealthScoreConfig.defaultScore;
    }
  }

  /// Factor 5: Log Activity (10%)
  double _calculateActivityScore(
    List<PlantLog> logs,
    List<String> warnings,
    List<String> recommendations,
  ) {
    try {
      if (logs.isEmpty) {
        warnings.add('Noch keine Einträge');
        recommendations.add('Beginne mit regelmäßigen Einträgen');
        return HealthScoreConfig.noLogsScore;
      }

      final sortedLogs = List<PlantLog>.from(logs)
        ..sort((a, b) => b.logDate.compareTo(a.logDate));
      final daysSinceLastLog = DateTime.now()
          .difference(sortedLogs.first.logDate)
          .inDays;

      double score = HealthScoreConfig.baseScore;

      if (daysSinceLastLog > HealthScoreConfig.activityCriticalDays) {
        score -= HealthScoreConfig.activityCriticalPenalty;
        warnings.add('Lange kein Eintrag ($daysSinceLastLog Tage)');
        recommendations.add('Regelmäßige Einträge verbessern das Tracking');
      } else if (daysSinceLastLog > HealthScoreConfig.activityWarningDays) {
        score -= HealthScoreConfig.activityWarningPenalty;
      }

      if (sortedLogs.length >= HealthScoreConfig.activityBonusMinCount) {
        score += HealthScoreConfig.activityBonus;
      }

      return score.clamp(
        HealthScoreConfig.minScore,
        HealthScoreConfig.maxScore,
      );
    } catch (e) {
      return HealthScoreConfig.defaultScore;
    }
  }

  // ============================================================
  // HELPERS
  // ============================================================

  HealthScore _getDefaultScore() {
    // ✅ AUDIT FIX: Magic numbers extracted to HealthScoreConfig
    return HealthScore(
      score: HealthScoreConfig.defaultScore.toInt(),
      level: HealthLevel.fair,
      factors: {
        'watering': HealthScoreConfig.defaultScore,
        'ph_stability': HealthScoreConfig.defaultScore,
        'nutrient_health': HealthScoreConfig.defaultScore,
        'documentation': HealthScoreConfig.defaultScore,
        'activity': HealthScoreConfig.defaultScore,
      },
      warnings: ['Nicht genug Daten für Berechnung'],
      recommendations: ['Beginne mit regelmäßigem Logging'],
      calculatedAt: DateTime.now(),
    );
  }
}
