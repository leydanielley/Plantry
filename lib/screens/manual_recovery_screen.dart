// =============================================
// GROWLOG - Manual Recovery Screen
// Allows users to manually restore data from backups
// =============================================

import 'dart:io';
import 'package:flutter/material.dart';
import 'package:growlog_app/widgets/plantry_scaffold.dart';
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart' as path;
import 'package:file_picker/file_picker.dart';
import 'package:provider/provider.dart';
import 'package:growlog_app/utils/app_logger.dart';
import 'package:growlog_app/services/interfaces/i_backup_service.dart';
import 'package:growlog_app/services/interfaces/i_notification_service.dart';
import 'package:growlog_app/di/service_locator.dart';
import 'package:growlog_app/screens/dashboard_screen.dart';
import 'package:growlog_app/database/database_helper.dart';
import 'package:growlog_app/providers/plant_provider.dart';
import 'package:growlog_app/providers/grow_provider.dart';
import 'package:growlog_app/providers/room_provider.dart';
import 'package:growlog_app/providers/log_provider.dart';
import 'package:growlog_app/theme/design_tokens.dart';
import 'package:growlog_app/utils/translations.dart';

class ManualRecoveryScreen extends StatefulWidget {
  final String? errorMessage;
  final bool allowSkip;

  const ManualRecoveryScreen({
    super.key,
    this.errorMessage,
    this.allowSkip = false,
  });

  @override
  State<ManualRecoveryScreen> createState() => _ManualRecoveryScreenState();
}

class _ManualRecoveryScreenState extends State<ManualRecoveryScreen> {
  List<BackupFileInfo> _availableBackups = [];
  bool _isLoading = true;
  bool _isRestoring = false;
  String? _restoreStatus;
  late AppTranslations _t;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _t = AppTranslations(Localizations.localeOf(context).languageCode);
  }

  @override
  void initState() {
    super.initState();
    _loadAvailableBackups();
  }

  Future<void> _reloadProvidersIfAvailable({
    required PlantProvider? plantProvider,
    required GrowProvider? growProvider,
    required RoomProvider? roomProvider,
    required LogProvider? logProvider,
  }) async {
    logProvider?.clearAll();
    final futures = <Future<void>>[
      if (plantProvider != null) plantProvider.loadPlants(),
      if (growProvider != null) growProvider.loadGrows(),
      if (roomProvider != null) roomProvider.loadRooms(),
    ];
    if (futures.isNotEmpty) {
      await Future.wait(futures);
    }
  }

  Future<void> _loadAvailableBackups() async {
    setState(() {
      _isLoading = true;
    });

    try {
      final backups = await _findAllBackups();
      if (!mounted) {
        return;
      }
      setState(() {
        _availableBackups = backups;
        _isLoading = false;
      });
    } catch (e) {
      AppLogger.error('ManualRecoveryScreen', 'Failed to load backups', e);
      if (!mounted) {
        return;
      }
      setState(() {
        _isLoading = false;
      });
    }
  }

  Future<List<BackupFileInfo>> _findAllBackups() async {
    final List<BackupFileInfo> backups = [];

    try {
      // 1. Check app documents directory root (primary BackupService output) & plantry_backups
      final documentsDir = await getApplicationDocumentsDirectory();
      await _scanBackupDirectory(
        documentsDir,
        backups,
        'App Documents',
        prefixFilter: 'plantry_backup_',
      );
      final appBackupsDir = Directory(
        path.join(documentsDir.path, 'plantry_backups'),
      );

      if (await appBackupsDir.exists()) {
        await _scanBackupDirectory(appBackupsDir, backups, 'App Backups');
      }

      // 2. Check emergency backups directory
      final emergencyDir = Directory(
        path.join(documentsDir.path, 'growlog_emergency_backups'),
      );

      if (await emergencyDir.exists()) {
        await _scanBackupDirectory(emergencyDir, backups, 'Emergency Backups');
      }

      // 3. Check Android external / Download folder (only on Android)
      if (Platform.isAndroid) {
        try {
          final extDir = await getExternalStorageDirectory();
          if (extDir != null) {
            final extBackupDir = Directory(
              path.join(extDir.path, 'Plantry Backups'),
            );
            if (await extBackupDir.exists()) {
              await _scanBackupDirectory(
                extBackupDir,
                backups,
                'External Backups',
              );
            }
          }
          final downloadDir = Directory(
            '/storage/emulated/0/Download/Plantry Backups',
          );
          if (await downloadDir.exists()) {
            await _scanBackupDirectory(downloadDir, backups, 'Download Folder');
          }
        } catch (e) {
          // Ignore permission errors
        }
      }

      // Sort by modification time (newest first)
      backups.sort((a, b) => b.modifiedDate.compareTo(a.modifiedDate));
    } catch (e) {
      AppLogger.error('ManualRecoveryScreen', 'Error scanning backups', e);
    }

    return backups;
  }

  Future<void> _scanBackupDirectory(
    Directory dir,
    List<BackupFileInfo> backups,
    String source, {
    String? prefixFilter,
  }) async {
    try {
      await for (final entity in dir.list()) {
        if (entity is File) {
          final fileName = path.basename(entity.path);
          if (prefixFilter != null && !fileName.startsWith(prefixFilter)) {
            continue;
          }
          if (fileName.endsWith('.zip') || fileName.endsWith('.json')) {
            final stats = await entity.stat();
            backups.add(
              BackupFileInfo(
                filePath: entity.path,
                fileName: fileName,
                fileSize: stats.size,
                modifiedDate: stats.modified,
                source: source,
              ),
            );
          }
        }
      }
    } catch (e) {
      AppLogger.warning(
        'ManualRecoveryScreen',
        'Could not scan directory: ${dir.path}',
        e,
      );
    }
  }

  Future<void> _restoreFromBackup(BackupFileInfo backup) async {
    final plantProvider = Provider.of<PlantProvider?>(context, listen: false);
    final growProvider = Provider.of<GrowProvider?>(context, listen: false);
    final roomProvider = Provider.of<RoomProvider?>(context, listen: false);
    final logProvider = Provider.of<LogProvider?>(context, listen: false);

    setState(() {
      _isRestoring = true;
      _restoreStatus = _t['preparing_recovery'];
    });

    try {
      final backupService = getIt<IBackupService>();

      setState(() {
        _restoreStatus = 'Importiere Backup: ${backup.fileName}';
      });

      // Import the backup
      await backupService.importData(backup.filePath);
      if (isRegistered<INotificationService>()) {
        await getIt<INotificationService>().cancelAllNotifications();
      }
      await _reloadProvidersIfAvailable(
        plantProvider: plantProvider,
        growProvider: growProvider,
        roomProvider: roomProvider,
        logProvider: logProvider,
      );

      if (mounted) {
        setState(() {
          _restoreStatus = _t['recovery_success'];
        });
      }

      await Future.delayed(const Duration(seconds: 2));

      if (mounted) {
        // Navigate to dashboard
        Navigator.of(context).pushAndRemoveUntil(
          MaterialPageRoute(builder: (_) => const DashboardScreen()),
          (route) => false,
        );
      }
    } catch (e, stackTrace) {
      AppLogger.error('ManualRecoveryScreen', 'Restore failed', e, stackTrace);

      if (mounted) {
        setState(() {
          _isRestoring = false;
          _restoreStatus = null;
        });

        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Wiederherstellung fehlgeschlagen: $e'),
            backgroundColor: DT.error,
            duration: const Duration(seconds: 5),
          ),
        );
      }
    }
  }

  Future<void> _pickCustomBackup() async {
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['zip', 'json'],
      );

      if (result != null && result.files.single.path != null) {
        final filePath = result.files.single.path!;
        final file = File(filePath);
        final stats = await file.stat();

        final backup = BackupFileInfo(
          filePath: filePath,
          fileName: path.basename(filePath),
          fileSize: stats.size,
          modifiedDate: stats.modified,
          source: 'Custom',
        );

        await _restoreFromBackup(backup);
      }
    } catch (e) {
      AppLogger.error('ManualRecoveryScreen', 'Failed to pick file', e);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Fehler beim Auswählen der Datei: $e'),
            backgroundColor: DT.error,
          ),
        );
      }
    }
  }

  Future<void> _createFreshDatabase() async {
    final plantProvider = Provider.of<PlantProvider?>(context, listen: false);
    final growProvider = Provider.of<GrowProvider?>(context, listen: false);
    final roomProvider = Provider.of<RoomProvider?>(context, listen: false);
    final logProvider = Provider.of<LogProvider?>(context, listen: false);

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: Row(
          children: [
            const Icon(Icons.warning, color: DT.error),
            const SizedBox(width: 12),
            Text(_t['warning']),
          ],
        ),
        content: Text(_t['new_db_warning']),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(_t['cancel']),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            style: FilledButton.styleFrom(backgroundColor: DT.error),
            child: Text(_t['create_new_db']),
          ),
        ],
      ),
    );

    if (confirmed != true) {
      return;
    }

    setState(() {
      _isRestoring = true;
      _restoreStatus = _t['creating_fresh_db'];
    });

    try {
      await DatabaseHelper.maintenanceLock.synchronized(() async {
        final dbHelper = DatabaseHelper.instance;
        final db = await dbHelper.database;
        final dbPath = db.path;

        await dbHelper.close();

        for (final suffix in ['', '-wal', '-shm', '-journal']) {
          final f = File('$dbPath$suffix');
          if (await f.exists()) {
            await f.delete();
          }
        }
      });

      if (isRegistered<INotificationService>()) {
        await getIt<INotificationService>().cancelAllNotifications();
      }
      await _reloadProvidersIfAvailable(
        plantProvider: plantProvider,
        growProvider: growProvider,
        roomProvider: roomProvider,
        logProvider: logProvider,
      );

      if (mounted) {
        setState(() {
          _restoreStatus = _t['new_db_created'];
        });
      }

      await Future.delayed(const Duration(seconds: 1));

      if (mounted) {
        Navigator.of(context).pushAndRemoveUntil(
          MaterialPageRoute(builder: (_) => const DashboardScreen()),
          (route) => false,
        );
      }
    } catch (e, stackTrace) {
      AppLogger.error(
        'ManualRecoveryScreen',
        'Failed to create fresh database',
        e,
        stackTrace,
      );

      setState(() {
        _isRestoring = false;
        _restoreStatus = null;
      });

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Fehler beim Erstellen der Datenbank: $e'),
            backgroundColor: DT.error,
          ),
        );
      }
    }
  }

  String _formatFileSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  String _formatDate(DateTime date) {
    final now = DateTime.now();
    final diff = now.difference(date);

    if (diff.inDays == 0) {
      return 'Heute ${date.hour}:${date.minute.toString().padLeft(2, '0')}';
    } else if (diff.inDays == 1) {
      return 'Gestern ${date.hour}:${date.minute.toString().padLeft(2, '0')}';
    } else if (diff.inDays < 7) {
      return 'Vor ${diff.inDays} Tagen';
    } else {
      return '${date.day}.${date.month}.${date.year}';
    }
  }

  @override
  Widget build(BuildContext context) {
    return PlantryScaffold(
      title: _t['data_recovery'],
      showBack: widget.allowSkip,
      actions: [
        if (widget.allowSkip)
          TextButton(
            onPressed: () {
              Navigator.of(context).pushAndRemoveUntil(
                MaterialPageRoute(builder: (_) => const DashboardScreen()),
                (route) => false,
              );
            },
            child: Text(_t['skip']),
          ),
      ],
      body: _isRestoring
          ? Center(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  const CircularProgressIndicator(),
                  const SizedBox(height: 24),
                  Text(
                    _restoreStatus ?? _t['processing'],
                    style: Theme.of(context).textTheme.titleMedium,
                    textAlign: TextAlign.center,
                  ),
                ],
              ),
            )
          : Column(
              children: [
                // Error info (if provided)
                if (widget.errorMessage != null)
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(16),
                    color: DT.warning.withValues(alpha: 0.12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            const Icon(Icons.error_outline, color: DT.warning),
                            const SizedBox(width: 8),
                            Text(
                              _t['db_error_detected'],
                              style: const TextStyle(
                                fontWeight: FontWeight.bold,
                                fontSize: 16,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                        Text(
                          widget.errorMessage!,
                          style: const TextStyle(fontSize: 12),
                        ),
                      ],
                    ),
                  ),

                // Instructions
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: Card(
                    child: Padding(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _t['recovery_options'],
                            style: const TextStyle(
                              fontWeight: FontWeight.bold,
                              fontSize: 18,
                            ),
                          ),
                          const SizedBox(height: 12),
                          const Text(
                            '1. Wählen Sie ein automatisch gefundenes Backup aus\n'
                            '2. Wählen Sie eine eigene Backup-Datei aus\n'
                            '3. Oder erstellen Sie eine neue, leere Datenbank',
                            style: TextStyle(fontSize: 14),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),

                // Action buttons
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16),
                  child: Row(
                    children: [
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: _pickCustomBackup,
                          icon: const Icon(Icons.folder_open),
                          label: Text(_t['choose_own_file']),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: OutlinedButton.icon(
                          onPressed: _createFreshDatabase,
                          icon: const Icon(Icons.refresh),
                          label: Text(_t['new_db']),
                          style: OutlinedButton.styleFrom(
                            foregroundColor: DT.error,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),

                const SizedBox(height: 16),

                // Available backups list
                Expanded(
                  child: _isLoading
                      ? const Center(child: CircularProgressIndicator())
                      : _availableBackups.isEmpty
                      ? Center(
                          child: Column(
                            mainAxisAlignment: MainAxisAlignment.center,
                            children: [
                              const Icon(
                                Icons.backup_outlined,
                                size: 64,
                                color: DT.textSecondary,
                              ),
                              const SizedBox(height: 16),
                              Text(
                                _t['no_auto_backups'],
                                style: const TextStyle(
                                  fontSize: 16,
                                  color: DT.textSecondary,
                                ),
                              ),
                              const SizedBox(height: 8),
                              Text(
                                _t['choose_backup_file'],
                                style: const TextStyle(fontSize: 14),
                              ),
                            ],
                          ),
                        )
                      : ListView.builder(
                          padding: const EdgeInsets.all(16),
                          itemCount: _availableBackups.length,
                          itemBuilder: (context, index) {
                            final backup = _availableBackups[index];
                            return Card(
                              margin: const EdgeInsets.only(bottom: 8),
                              child: ListTile(
                                leading: Icon(
                                  backup.fileName.endsWith('.json')
                                      ? Icons.code
                                      : Icons.archive,
                                  color: Theme.of(context).primaryColor,
                                ),
                                title: Text(backup.fileName),
                                subtitle: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      backup.source,
                                      style: const TextStyle(fontSize: 12),
                                    ),
                                    Text(
                                      '${_formatDate(backup.modifiedDate)} • ${_formatFileSize(backup.fileSize)}',
                                      style: const TextStyle(
                                        fontSize: 11,
                                        color: DT.textSecondary,
                                      ),
                                    ),
                                  ],
                                ),
                                trailing: FilledButton(
                                  onPressed: () => _restoreFromBackup(backup),
                                  child: Text(_t['restore']),
                                ),
                              ),
                            );
                          },
                        ),
                ),
              ],
            ),
    );
  }
}

/// Information about a backup file
class BackupFileInfo {
  final String filePath;
  final String fileName;
  final int fileSize;
  final DateTime modifiedDate;
  final String source;

  BackupFileInfo({
    required this.filePath,
    required this.fileName,
    required this.fileSize,
    required this.modifiedDate,
    required this.source,
  });
}
