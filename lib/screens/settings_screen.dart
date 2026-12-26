// =============================================
// GROWLOG - Settings Screen
// =============================================

import 'dart:io';
import 'package:flutter/material.dart';
import 'package:file_picker/file_picker.dart';
import 'package:path/path.dart' as path;
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:growlog_app/config/backup_config.dart';
import 'package:growlog_app/utils/app_messages.dart';
import 'package:growlog_app/main.dart';
import 'package:growlog_app/models/app_settings.dart';
import 'package:growlog_app/utils/translations.dart';
import 'package:growlog_app/services/interfaces/i_backup_service.dart';
import 'package:growlog_app/services/interfaces/i_notification_service.dart';
import 'package:growlog_app/database/database_helper.dart';
import 'package:growlog_app/utils/app_version.dart';
import 'package:growlog_app/screens/archive_screen.dart';
import 'package:growlog_app/screens/privacy_policy_screen.dart';
import 'package:growlog_app/di/service_locator.dart';
import 'package:growlog_app/widgets/plantry_scaffold.dart';
import 'package:growlog_app/screens/dashboard_screen.dart';
import 'package:growlog_app/providers/plant_provider.dart';
import 'package:growlog_app/providers/grow_provider.dart';
import 'package:growlog_app/providers/room_provider.dart';
import 'package:growlog_app/providers/log_provider.dart';
import 'package:growlog_app/providers/settings_provider.dart';
import 'package:provider/provider.dart';
import 'package:growlog_app/widgets/plantry_card.dart';
import 'package:growlog_app/theme/design_tokens.dart';

class SettingsScreen extends StatefulWidget {
  final Function(AppSettings)? onSettingsChanged;
  const SettingsScreen({super.key, this.onSettingsChanged});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

class _SettingsScreenState extends State<SettingsScreen> {
  final IBackupService _backupService = getIt<IBackupService>();
  final TextEditingController _resetConfirmController = TextEditingController();
  SettingsProvider? _localSettingsProvider;

  SettingsProvider _resolveSettingsProvider({required bool listen}) {
    final provided = Provider.of<SettingsProvider?>(context, listen: listen);
    if (provided != null) {
      return provided;
    }
    if (isRegistered<SettingsProvider>()) {
      return getIt<SettingsProvider>();
    }
    return _localSettingsProvider ??= SettingsProvider(getIt())..loadSettings();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) {
        return;
      }
      final provider = _resolveSettingsProvider(listen: false);
      if (!provider.isLoaded) {
        provider.loadSettings();
      }
    });
  }

  @override
  void dispose() {
    _resetConfirmController.dispose();
    _localSettingsProvider?.dispose();
    super.dispose();
  }

  Future<void> _update(AppSettings ns) async {
    final provider = _resolveSettingsProvider(listen: false);
    await provider.updateSettings(ns);
    if (mounted) {
      setState(() {});
      GrowLogApp.of(context)?.updateSettings(ns);
      widget.onSettingsChanged?.call(ns);
    }
  }

  Future<void> _reloadAllProviders({
    required PlantProvider plantProvider,
    required GrowProvider growProvider,
    required RoomProvider roomProvider,
    required LogProvider? logProvider,
  }) async {
    logProvider?.clearAll();
    await Future.wait([
      plantProvider.loadPlants(),
      growProvider.loadGrows(),
      roomProvider.loadRooms(),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    final settingsProvider = _resolveSettingsProvider(listen: true);
    final settings = settingsProvider.settings;
    final t = AppTranslations(settings.language);

    return PlantryScaffold(
      title: t['settings'],
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 100),
        children: [
          // Sprache
          _section(t['language']),
          PlantryCard(
            child: Column(
              children: [
                _radioTile(
                  'Deutsch',
                  'de',
                  '🇩🇪',
                  settings,
                  tileKey: const Key('lang_de'),
                ),
                const Divider(height: 1, color: DT.border),
                _radioTile(
                  'English',
                  'en',
                  '🇬🇧',
                  settings,
                  tileKey: const Key('lang_en'),
                ),
              ],
            ),
          ),
          const SizedBox(height: 24),

          // Design
          _section(t['personalization']),
          PlantryCard(
            child: Column(
              children: [
                _switch(
                  t['dark_mode'],
                  settings.isDarkMode,
                  (v) => _update(settings.copyWith(isDarkMode: v)),
                  switchKey: const Key('switch_dark_mode'),
                ),
                const Divider(height: 1, color: DT.border),
                _switch(
                  t['expert_mode'],
                  settings.isExpertMode,
                  (v) => _update(settings.copyWith(isExpertMode: v)),
                  switchKey: const Key('switch_expert_mode'),
                ),
              ],
            ),
          ),
          const SizedBox(height: 24),

          // Einheiten
          _section(t['units_section']),
          PlantryCard(
            child: Column(
              children: [
                _unitRow(
                  t['nutrients'],
                  settings.nutrientUnit == NutrientUnit.ec ? 'EC' : 'PPM',
                  () => _update(
                    settings.copyWith(
                      nutrientUnit: settings.nutrientUnit == NutrientUnit.ec
                          ? NutrientUnit.ppm
                          : NutrientUnit.ec,
                    ),
                  ),
                ),
                if (settings.nutrientUnit == NutrientUnit.ppm) ...[
                  const Divider(height: 1, color: DT.border),
                  _unitRow(
                    t['ppm_scale'],
                    settings.ppmScale
                        .toString()
                        .split('.')
                        .last
                        .replaceAll('scale', ''),
                    () => _showPpmScaleDialog(settings, t),
                  ),
                ],
                const Divider(height: 1, color: DT.border),
                _unitRow(
                  t['temperature_unit'],
                  settings.temperatureUnit == TemperatureUnit.celsius
                      ? '°C'
                      : '°F',
                  () => _update(
                    settings.copyWith(
                      temperatureUnit:
                          settings.temperatureUnit == TemperatureUnit.celsius
                          ? TemperatureUnit.fahrenheit
                          : TemperatureUnit.celsius,
                    ),
                  ),
                ),
                const Divider(height: 1, color: DT.border),
                _unitRow(
                  t['volume_unit'],
                  settings.volumeUnit == VolumeUnit.liter
                      ? t['liter']
                      : t['gallon'],
                  () => _update(
                    settings.copyWith(
                      volumeUnit: settings.volumeUnit == VolumeUnit.liter
                          ? VolumeUnit.gallon
                          : VolumeUnit.liter,
                    ),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 24),

          // Datensicherung
          _section(t['backup_section']),
          PlantryCard(
            child: Column(
              children: [
                _actionTile(
                  t['export_data'],
                  Icons.upload_file,
                  DT.accent,
                  () => _exportData(t),
                ),
                const Divider(height: 1, color: DT.border),
                _actionTile(
                  t['import_data'],
                  Icons.download,
                  DT.secondary,
                  () => _importData(t),
                ),
              ],
            ),
          ),
          const SizedBox(height: 24),

          // Archiv & Reset
          _section(t['data_section']),
          PlantryCard(
            child: Column(
              children: [
                _actionTile(
                  t['archive_section'],
                  Icons.archive_outlined,
                  DT.warning,
                  () => Navigator.push(
                    context,
                    MaterialPageRoute(builder: (_) => const ArchiveScreen()),
                  ),
                ),
                const Divider(height: 1, color: DT.border),
                _actionTile(
                  t['reset_database'],
                  Icons.delete_forever,
                  DT.error,
                  () => _showResetConfirmation(t),
                ),
              ],
            ),
          ),
          const SizedBox(height: 24),

          // Rechtliches
          _section(t['information_section']),
          PlantryCard(
            child: Column(
              children: [
                _actionTile(
                  t['privacy_policy'],
                  Icons.privacy_tip_outlined,
                  DT.textSecondary,
                  () => Navigator.push(
                    context,
                    MaterialPageRoute(
                      builder: (_) =>
                          PrivacyPolicyScreen(language: settings.language),
                    ),
                  ),
                ),
                const Divider(height: 1, color: DT.border),
                _actionTile(
                  'GitHub Repository',
                  Icons.code,
                  DT.textSecondary,
                  () => _launch('https://github.com/leydanielley/Plantry'),
                ),
                const Divider(height: 1, color: DT.border),
                _actionTile(
                  t['support_donate'],
                  Icons.favorite_outline,
                  DT.error,
                  () => _launch('https://paypal.me/papayaa74'),
                ),
              ],
            ),
          ),
          const SizedBox(height: 32),

          Center(
            child: Text(
              'Version ${AppVersion.versionWithoutBuild}',
              style: const TextStyle(color: DT.textTertiary, fontSize: 12),
            ),
          ),
          const SizedBox(height: 40),
        ],
      ),
    );
  }

  Widget _section(String t) => Padding(
    padding: const EdgeInsets.only(bottom: 12, left: 4),
    child: Text(
      t.toUpperCase(),
      style: const TextStyle(
        fontSize: 11,
        fontWeight: FontWeight.w800,
        color: DT.textTertiary,
        letterSpacing: 1.5,
      ),
    ),
  );

  Widget _switch(
    String l,
    bool v,
    ValueChanged<bool> onChanged, {
    Key? switchKey,
  }) {
    return SwitchListTile(
      key: switchKey,
      title: Text(
        l,
        style: const TextStyle(color: DT.textPrimary, fontSize: 15),
      ),
      value: v,
      onChanged: onChanged,
      activeThumbColor: DT.accent,
      contentPadding: const EdgeInsets.symmetric(horizontal: 12),
    );
  }

  Widget _radioTile(
    String l,
    String code,
    String flag,
    AppSettings settings, {
    Key? tileKey,
  }) {
    final sel = settings.language == code;
    return ListTile(
      key: tileKey,
      leading: Text(flag, style: const TextStyle(fontSize: 20)),
      title: Text(
        l,
        style: TextStyle(
          color: DT.textPrimary,
          fontSize: 15,
          fontWeight: sel ? FontWeight.bold : FontWeight.normal,
        ),
      ),
      trailing: sel
          ? const Icon(Icons.check_circle, color: DT.accent, size: 20)
          : null,
      onTap: () => _update(settings.copyWith(language: code)),
      contentPadding: const EdgeInsets.symmetric(horizontal: 12),
    );
  }

  Widget _unitRow(String l, String v, VoidCallback onTap) {
    return ListTile(
      title: Text(
        l,
        style: const TextStyle(color: DT.textPrimary, fontSize: 15),
      ),
      trailing: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        decoration: BoxDecoration(
          color: DT.elevated,
          borderRadius: BorderRadius.circular(8),
        ),
        child: Text(
          v,
          style: const TextStyle(
            color: DT.accent,
            fontWeight: FontWeight.bold,
            fontSize: 13,
          ),
        ),
      ),
      onTap: onTap,
      contentPadding: const EdgeInsets.symmetric(horizontal: 12),
    );
  }

  Widget _actionTile(String l, IconData i, Color c, VoidCallback onTap) {
    return ListTile(
      leading: Icon(i, color: c, size: 20),
      title: Text(
        l,
        style: const TextStyle(color: DT.textPrimary, fontSize: 15),
      ),
      trailing: const Icon(
        Icons.chevron_right,
        color: DT.textTertiary,
        size: 18,
      ),
      onTap: onTap,
      contentPadding: const EdgeInsets.symmetric(horizontal: 12),
    );
  }

  // PPM Scale Dialog
  void _showPpmScaleDialog(AppSettings settings, AppTranslations t) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: DT.elevated,
        title: Text(
          t['ppm_scale_select'],
          style: const TextStyle(color: DT.textPrimary),
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            _ppmItem(settings, PpmScale.scale500, '500 (Hanna)'),
            _ppmItem(settings, PpmScale.scale700, '700 (EU/Eutech)'),
            _ppmItem(settings, PpmScale.scale640, '640 (Truncheon)'),
          ],
        ),
      ),
    );
  }

  Widget _ppmItem(AppSettings settings, PpmScale s, String l) {
    return ListTile(
      title: Text(l, style: const TextStyle(color: DT.textPrimary)),
      onTap: () {
        _update(settings.copyWith(ppmScale: s));
        Navigator.pop(context);
      },
    );
  }

  // Backup & Reset Logic
  Future<void> _exportData(AppTranslations t) async {
    try {
      await _backupService.exportData();
      if (!mounted) {
        return;
      }
      AppMessages.showSuccess(context, t['export_success']);
    } catch (e) {
      if (!mounted) {
        return;
      }
      AppMessages.showError(context, '${t['error']}: $e');
    }
  }

  Future<void> _importData(AppTranslations t) async {
    final plantProvider = context.read<PlantProvider>();
    final growProvider = context.read<GrowProvider>();
    final roomProvider = context.read<RoomProvider>();
    final logProvider = Provider.of<LogProvider?>(context, listen: false);

    try {
      final res = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['zip', 'json'],
      );
      if (res != null && res.files.single.path != null) {
        await _backupService.importData(res.files.single.path!);
        if (isRegistered<INotificationService>()) {
          await getIt<INotificationService>().cancelAllNotifications();
        }
        await _reloadAllProviders(
          plantProvider: plantProvider,
          growProvider: growProvider,
          roomProvider: roomProvider,
          logProvider: logProvider,
        );
        if (!mounted) {
          return;
        }
        AppMessages.showSuccess(context, t['import_success']);
      }
    } catch (e) {
      if (!mounted) {
        return;
      }
      AppMessages.showError(context, '${t['error']}: $e');
    }
  }

  Future<void> _showResetConfirmation(AppTranslations t) async {
    _resetConfirmController.clear();
    final plantProvider = context.read<PlantProvider>();
    final growProvider = context.read<GrowProvider>();
    final roomProvider = context.read<RoomProvider>();
    final logProvider = Provider.of<LogProvider?>(context, listen: false);

    final ok = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setDialogState) {
            final canDelete = _resetConfirmController.text.trim() == 'DELETE';
            return AlertDialog(
              backgroundColor: DT.elevated,
              title: Row(
                children: [
                  const Icon(Icons.warning_amber_rounded, color: DT.error),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      t['delete_all_title'],
                      style: const TextStyle(color: DT.error),
                    ),
                  ),
                ],
              ),
              content: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    t['reset_confirm_message'],
                    style: const TextStyle(color: DT.textSecondary),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    t['settings_irreversible_backup'],
                    style: const TextStyle(
                      color: DT.error,
                      fontWeight: FontWeight.bold,
                    ),
                  ),
                  const SizedBox(height: 12),
                  TextField(
                    controller: _resetConfirmController,
                    autofocus: true,
                    style: const TextStyle(color: DT.textPrimary),
                    decoration: InputDecoration(
                      floatingLabelBehavior: FloatingLabelBehavior.always,
                      hintText: t['settings_type_delete_hint'],
                      hintStyle: const TextStyle(color: DT.textSecondary),
                      enabledBorder: const UnderlineInputBorder(
                        borderSide: BorderSide(color: DT.border),
                      ),
                      focusedBorder: const UnderlineInputBorder(
                        borderSide: BorderSide(color: DT.error),
                      ),
                    ),
                    onChanged: (_) => setDialogState(() {}),
                  ),
                ],
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx, false),
                  child: Text(
                    t['cancel'],
                    style: const TextStyle(color: DT.accent),
                  ),
                ),
                TextButton(
                  onPressed: canDelete ? () => Navigator.pop(ctx, true) : null,
                  child: Text(
                    t['delete_all_btn'],
                    style: TextStyle(
                      color: canDelete ? DT.error : DT.textSecondary,
                    ),
                  ),
                ),
              ],
            );
          },
        );
      },
    );

    if (ok != true) {
      return;
    }

    String exportPath;
    try {
      exportPath = await _backupService.exportData();
    } catch (e) {
      if (!mounted) {
        return;
      }
      AppMessages.showError(context, 'Backup: $e');
      return;
    }
    if (!mounted) {
      return;
    }

    final parentDir = path.dirname(exportPath);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        duration: const Duration(seconds: 10),
        content: Text('${t['settings_backup_saved']}:\n$exportPath'),
        action: SnackBarAction(
          label: t['settings_open'],
          onPressed: () async {
            final uri = Uri.file(parentDir);
            if (await canLaunchUrl(uri)) {
              await launchUrl(uri);
            }
          },
        ),
      ),
    );

    try {
      await DatabaseHelper.maintenanceLock.synchronized(() async {
        final db = await DatabaseHelper.instance.database;
        await db.execute('PRAGMA foreign_keys = OFF');
        try {
          await db.transaction((txn) async {
            for (final table in BackupConfig.deletionOrderTables) {
              await txn.delete(table);
            }
          });
        } finally {
          await db.execute('PRAGMA foreign_keys = ON');
        }
      });

      // Clean physical photos directory after DB commit
      try {
        final appDir = await getApplicationDocumentsDirectory();
        final photosDir = Directory(path.join(appDir.path, 'photos'));
        if (await photosDir.exists()) {
          await photosDir.delete(recursive: true);
        }
      } catch (_) {
        // Non-fatal filesystem cleanup
      }

      if (isRegistered<INotificationService>()) {
        await getIt<INotificationService>().cancelAllNotifications();
      }
    } catch (e) {
      if (!mounted) {
        return;
      }
      AppMessages.showError(
        context,
        t['settings_reset_failed'].replaceAll('{path}', exportPath),
      );
      return;
    }
    if (!mounted) {
      return;
    }
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(t['settings_reset_complete_title']),
        content: SelectableText(
          t['settings_reset_done'].replaceAll('{path}', exportPath),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(ctx), child: Text(t['ok'])),
        ],
      ),
    );
    if (!mounted) {
      return;
    }
    ScaffoldMessenger.of(context).clearSnackBars();
    await _reloadAllProviders(
      plantProvider: plantProvider,
      growProvider: growProvider,
      roomProvider: roomProvider,
      logProvider: logProvider,
    );
    if (!mounted) {
      return;
    }
    Navigator.of(context).pushAndRemoveUntil(
      MaterialPageRoute(builder: (_) => const DashboardScreen()),
      (route) => false,
    );
  }

  Future<void> _launch(String url) async {
    final uri = Uri.parse(url);
    if (await canLaunchUrl(uri)) {
      await launchUrl(uri);
    }
  }
}
