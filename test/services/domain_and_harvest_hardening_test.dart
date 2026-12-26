// =============================================
// GROWLOG - Domain Repositories, Services, Harvest Reopen & SettingsProvider Tests
// =============================================

import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';
import 'package:growlog_app/database/database_helper.dart';
import 'package:growlog_app/models/enums.dart';
import 'package:growlog_app/models/fertilizer.dart';
import 'package:growlog_app/models/harvest.dart';
import 'package:growlog_app/models/plant.dart';
import 'package:growlog_app/models/plant_log.dart';
import 'package:growlog_app/models/rdwc_log.dart';
import 'package:growlog_app/models/rdwc_log_fertilizer.dart';
import 'package:growlog_app/models/rdwc_recipe.dart';
import 'package:growlog_app/models/rdwc_system.dart';
import 'package:growlog_app/providers/settings_provider.dart';
import 'package:growlog_app/repositories/fertilizer_repository.dart';
import 'package:growlog_app/repositories/harvest_repository.dart';
import 'package:growlog_app/repositories/photo_repository.dart';
import 'package:growlog_app/repositories/plant_log_repository.dart';
import 'package:growlog_app/repositories/plant_repository.dart';
import 'package:growlog_app/repositories/rdwc_repository.dart';
import 'package:growlog_app/repositories/repository_error_handler.dart';
import 'package:growlog_app/repositories/settings_repository.dart';
import 'package:growlog_app/services/harvest_service.dart';
import 'package:growlog_app/services/health_score_service.dart';
import 'package:growlog_app/services/interfaces/i_notification_service.dart';
import 'package:growlog_app/services/warning_service.dart';
import '../helpers/test_database_helper.dart';

class _RecordingNotificationService implements INotificationService {
  final List<String?> appliedTimezones = [];

  @override
  void applyTimezoneOverride(String? ianaTimezone) {
    appliedTimezones.add(ianaTimezone);
  }

  @override
  Future<void> cancelAllNotifications() async {}

  @override
  Future<void> cancelPlantReminders(int plantId) async {}

  @override
  Future<List<PendingNotificationRequest>> getPendingNotifications() async =>
      [];

  @override
  Future<void> initialize() async {}

  @override
  Future<bool> requestPermissions() async => true;

  @override
  Future<void> scheduleFertilizingReminder({
    required int plantId,
    required String plantName,
    required DateTime lastFertilizing,
    required int intervalDays,
    String notificationTime = '09:00',
  }) async {}

  @override
  Future<void> scheduleHarvestReminder({
    required int plantId,
    required String plantName,
    required DateTime estimatedHarvestDate,
    String notificationTime = '09:00',
  }) async {}

  @override
  Future<void> schedulePhotoReminder({
    required int plantId,
    required String plantName,
    required DateTime lastPhoto,
    required int intervalDays,
    String notificationTime = '09:00',
  }) async {}

  @override
  Future<void> scheduleWateringReminder({
    required int plantId,
    required String plantName,
    required DateTime lastWatering,
    required int intervalDays,
    String notificationTime = '09:00',
  }) async {}

  @override
  Future<void> showTestNotification() async {}
}

void main() {
  late Database db;
  late PlantRepository plantRepo;
  late PlantLogRepository logRepo;
  late FertilizerRepository fertRepo;
  late RdwcRepository rdwcRepo;
  late HarvestRepository harvestRepo;
  late PhotoRepository photoRepo;

  setUpAll(() {
    TestDatabaseHelper.initFfi();
  });

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    db = await TestDatabaseHelper.createTestDatabase();
    DatabaseHelper.setTestDatabase(db);
    await TestDatabaseHelper.seedTestData(db);

    plantRepo = PlantRepository();
    logRepo = PlantLogRepository();
    fertRepo = FertilizerRepository();
    rdwcRepo = RdwcRepository();
    harvestRepo = HarvestRepository();
    photoRepo = PhotoRepository();
  });

  tearDown(() async {
    await db.close();
    DatabaseHelper.setTestDatabase(null);
  });

  group('PlantRepository seedDate Recalculation & Safe Restore', () {
    test(
      'shifting seedDate backward and forward recalculates consecutive day_numbers '
      'without UNIQUE collision and requires allowLogDeletion when logs fall before new seedDate',
      () async {
        // Enforce production unique index to prove two-phase negative day_number shift prevents collisions!
        await db.execute(
          'CREATE UNIQUE INDEX IF NOT EXISTS idx_plant_logs_unique_per_action '
          'ON plant_logs(plant_id, day_number, action_type) WHERE archived = 0',
        );

        final plant = await plantRepo.save(
          Plant(
            name: 'Wedding Cake',
            seedType: SeedType.photo,
            medium: Medium.erde,
            seedDate: DateTime(2026, 3, 10),
          ),
        );

        // Create consecutive logs on March 10, 11, 12 (days 1, 2, 3)
        for (int i = 0; i < 3; i++) {
          await logRepo.save(
            PlantLog(
              plantId: plant.id!,
              dayNumber: i + 1,
              logDate: DateTime(2026, 3, 10 + i),
              actionType: ActionType.water,
            ),
          );
        }

        // 1. Shift seedDate earlier to March 8 -> days become 3, 4, 5 (upward shift!)
        await plantRepo.save(plant.copyWith(seedDate: DateTime(2026, 3, 8)));
        var logs = await logRepo.findByPlant(plant.id!);
        expect(
          logs.map((l) => l.dayNumber).toList()..sort(),
          equals([3, 4, 5]),
        );

        // 2. Shift seedDate forward to March 11 without allowLogDeletion -> blocked!
        await expectLater(
          plantRepo.save(
            plant.copyWith(seedDate: DateTime(2026, 3, 11)),
            allowLogDeletion: false,
          ),
          throwsA(
            predicate(
              (Object e) => e.toString().contains('SEED_DATE_CHANGE_WARNING'),
            ),
          ),
        );

        // 3. Confirming allowLogDeletion: true deletes March 10 log and shifts remaining to days 1, 2
        await plantRepo.save(
          plant.copyWith(seedDate: DateTime(2026, 3, 11)),
          allowLogDeletion: true,
        );
        logs = await logRepo.findByPlant(plant.id!);
        expect(logs.map((l) => l.dayNumber).toList()..sort(), equals([1, 2]));
      },
    );

    test(
      'PlantRepository.restore detaches occupied RDWC bucket instead of violating bucket occupancy',
      () async {
        final sysId = await rdwcRepo.createSystem(
          RdwcSystem(
            name: 'Hydro 4',
            maxCapacity: 100,
            currentLevel: 80,
            bucketCount: 4,
          ),
        );

        final archivedPlant = await plantRepo.save(
          Plant(
            name: 'Clone 1',
            seedType: SeedType.photo,
            medium: Medium.rdwc,
            rdwcSystemId: sysId,
            bucketNumber: 2,
          ),
        );
        await plantRepo.archive(archivedPlant.id!);

        // Occupy bucket 2 with a new active plant AND reuse name 'Clone 1'
        await plantRepo.save(
          Plant(
            name: 'Clone 1',
            seedType: SeedType.photo,
            medium: Medium.rdwc,
            rdwcSystemId: sysId,
            bucketNumber: 2,
          ),
        );

        await plantRepo.restore(archivedPlant.id!);
        final restored = await plantRepo.findById(archivedPlant.id!);
        expect(restored, isNotNull);
        expect(restored!.archived, isFalse);
        expect(restored.rdwcSystemId, equals(sysId));
        expect(restored.bucketNumber, isNull);
      },
    );
  });

  group('FertilizerRepository & RdwcRepository Data Integrity', () {
    test(
      'FertilizerRepository.delete blocks deletion when referenced by log_templates',
      () async {
        final fert = await fertRepo.save(
          Fertilizer(name: 'Template Protected'),
        );
        final tplId = await db.insert('log_templates', {
          'name': 'Week 1 Feed',
          'action_type': 'FEED',
        });
        await db.insert('template_fertilizers', {
          'template_id': tplId,
          'fertilizer_id': fert.id,
          'amount': 2.0,
        });

        await expectLater(
          fertRepo.delete(fert.id!),
          throwsA(isA<RepositoryException>()),
        );
        expect(await fertRepo.findById(fert.id!), isNotNull);
      },
    );

    test(
      'RdwcRepository batch loads fertilizers, preserves fertilizers on updateLog, '
      'ignores pending_measurement for current_level, and updates only target recipe',
      () async {
        final sysId = await rdwcRepo.createSystem(
          RdwcSystem(
            name: 'Main RDWC',
            maxCapacity: 120,
            currentLevel: 80,
            bucketCount: 6,
          ),
        );

        await rdwcRepo.createLog(
          RdwcLog(
            systemId: sysId,
            logType: RdwcLogType.addback,
            levelBefore: 70,
            waterAdded: 25,
            levelAfter: 95,
            phAfter: 5.8,
            ecAfter: 1.6,
            note: 'Initial addback',
            fertilizers: [
              RdwcLogFertilizer(
                rdwcLogId: 0,
                fertilizerId: 1,
                amount: 30,
                amountType: FertilizerAmountType.total,
              ),
            ],
          ),
        );

        // Batch load preserves note & fertilizers
        final recent = await rdwcRepo.getRecentLogsWithFertilizers(
          sysId,
          limit: 5,
        );
        expect(recent.length, equals(1));
        expect(recent.first.note, equals('Initial addback'));
        expect(recent.first.fertilizers?.length, equals(1));

        // Update log WITHOUT passing fertilizers -> existing fertilizers preserved!
        await rdwcRepo.updateLog(
          recent.first.copyWith(levelAfter: 98.0, note: 'Adjusted level'),
        );
        final updatedSys = await rdwcRepo.getSystemById(sysId);
        expect(updatedSys!.currentLevel, equals(98.0));
        final reloadedLogs = await rdwcRepo.getRecentLogsWithFertilizers(
          sysId,
          limit: 5,
        );
        expect(reloadedLogs.first.fertilizers?.length, equals(1));

        // Newer pending_measurement log must NOT clobber system.current_level
        final pendingId = await rdwcRepo.createLog(
          RdwcLog(
            systemId: sysId,
            logType: RdwcLogType.addback,
            levelBefore: 85,
            waterAdded: 10,
            levelAfter: 10,
            logStatus: 'pending_measurement',
          ),
        );
        final pendingLoaded = (await rdwcRepo.getLogsBySystem(
          sysId,
        )).firstWhere((l) => l.id == pendingId);
        await rdwcRepo.updateLog(pendingLoaded.copyWith(note: 'Still pending'));
        expect(
          (await rdwcRepo.getSystemById(sysId))!.currentLevel,
          equals(98.0),
        );

        // Create two recipes and update only recipe 1 -> recipe 2 remains untouched!
        final r1Id = await rdwcRepo.createRecipe(
          RdwcRecipe(
            name: 'Veg Recipe',
            targetEc: 1.2,
            fertilizers: [
              RecipeFertilizer(recipeId: 0, fertilizerId: 1, mlPerLiter: 1.5),
            ],
          ),
        );
        final r2Id = await rdwcRepo.createRecipe(
          RdwcRecipe(
            name: 'Bloom Recipe',
            targetEc: 2.0,
            fertilizers: [
              RecipeFertilizer(recipeId: 0, fertilizerId: 2, mlPerLiter: 3.0),
            ],
          ),
        );

        await rdwcRepo.updateRecipe(
          RdwcRecipe(
            id: r1Id,
            name: 'Veg Recipe v2',
            targetEc: 1.4,
            fertilizers: [
              RecipeFertilizer(
                recipeId: r1Id,
                fertilizerId: 1,
                mlPerLiter: 2.0,
              ),
            ],
          ),
        );

        final r1After = await rdwcRepo.getRecipeById(r1Id);
        final r2After = await rdwcRepo.getRecipeById(r2Id);
        expect(r1After!.name, equals('Veg Recipe v2'));
        expect(r2After!.name, equals('Bloom Recipe'));
        expect(r2After.targetEc, equals(2.0));
      },
    );
  });

  group('Issue #19 HarvestService.reopenHarvest, HealthScore & WarningService', () {
    test(
      'HarvestService.reopenHarvest transitions cured -> curing with audit note and rejects non-cured harvests',
      () async {
        final plant = await plantRepo.save(
          Plant(
            name: 'Gelato',
            seedType: SeedType.photo,
            medium: Medium.coco,
            phase: PlantPhase.harvest,
          ),
        );
        final harvestId = await harvestRepo.createHarvest(
          Harvest(
            plantId: plant.id!,
            harvestDate: DateTime(2026, 4, 1),
            wetWeight: 320,
            dryWeight: 78,
            dryingStartDate: DateTime(2026, 4, 1),
            dryingEndDate: DateTime(2026, 4, 10),
            dryingDays: 9,
            curingStartDate: DateTime(2026, 4, 10),
            curingEndDate: DateTime(2026, 4, 30),
            curingDays: 20,
            curingNotes: 'Initial cure',
          ),
        );

        final harvestService = HarvestService(harvestRepo);
        final cured = (await harvestRepo.getHarvestById(harvestId))!;
        expect(HarvestService.phaseOf(cured), equals(HarvestPhase.cured));

        final reopened = await harvestService.reopenHarvest(
          cured,
          reason: 'RH still at 66%',
        );
        expect(HarvestService.phaseOf(reopened), equals(HarvestPhase.curing));
        expect(reopened.curingEndDate, isNull);
        expect(reopened.curingDays, isNull);
        expect(reopened.curingNotes, contains('Initial cure'));
        expect(reopened.curingNotes, contains('RH still at 66%'));

        // Reopening an already-curing harvest is rejected with HarvestTransitionException
        await expectLater(
          harvestService.reopenHarvest(reopened),
          throwsA(isA<HarvestTransitionException>()),
        );
      },
    );

    test(
      'HealthScoreService penalizes overdue plant with single watering log and WarningService reports both pH and EC warnings',
      () async {
        final plant = await plantRepo.save(
          Plant(
            name: ' neglected Coco ',
            seedType: SeedType.photo,
            medium: Medium.coco,
            phase: PlantPhase.veg,
          ),
        );

        // Single watering log 15 days ago with BOTH out-of-range pH (8.2) AND high EC (4.5)
        await logRepo.save(
          PlantLog(
            plantId: plant.id!,
            dayNumber: 1,
            logDate: DateTime.now().subtract(const Duration(days: 15)),
            actionType: ActionType.water,
            phIn: 8.2,
            ecIn: 4.5,
          ),
        );

        final healthService = HealthScoreService(logRepo, photoRepo);
        final score = await healthService.calculateHealthScore(plant);
        expect(
          score.factors['watering'],
          lessThan(70),
          reason: '15-day overdue plant with 1 watering log must be penalized',
        );

        final warningService = WarningService(logRepo, photoRepo);
        final warnings = await warningService.checkWarnings(plant);
        final messages = warnings
            .map((w) => w.message.toLowerCase())
            .join(' | ');
        expect(messages, contains('ph'));
        expect(messages, contains('ec'));
      },
    );
  });

  group('Issue #13 SettingsProvider Atomic Persistence & Timezone Sync', () {
    test(
      'SettingsProvider loads, updates individual settings atomically without clobbering notificationTimezone, and notifies listeners',
      () async {
        final repo = SettingsRepository();
        await repo.setNotificationTimezone('Europe/Berlin');

        final notif = _RecordingNotificationService();
        final provider = SettingsProvider(repo, notificationService: notif);
        addTearDown(provider.dispose);

        int notifications = 0;
        provider.addListener(() => notifications++);

        await provider.loadSettings();
        expect(provider.isLoaded, isTrue);
        expect(provider.notificationTimezone, equals('Europe/Berlin'));
        expect(notif.appliedTimezones, contains('Europe/Berlin'));

        await provider.setLanguage('en');
        await provider.setExpertMode(true);
        await provider.setDarkMode(true);

        expect(provider.language, equals('en'));
        expect(provider.isExpertMode, isTrue);
        expect(provider.isDarkMode, isTrue);
        // Timezone was NOT clobbered by subsequent updates
        expect(provider.notificationTimezone, equals('Europe/Berlin'));
        expect(notifications, greaterThanOrEqualTo(4));

        final persisted = await repo.getSettings();
        expect(persisted.language, equals('en'));
        expect(persisted.isExpertMode, isTrue);
        expect(persisted.isDarkMode, isTrue);
        expect(persisted.notificationTimezone, equals('Europe/Berlin'));
      },
    );
  });
}
