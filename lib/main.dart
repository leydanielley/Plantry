import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:growlog_app/models/app_settings.dart';
import 'package:growlog_app/repositories/interfaces/i_settings_repository.dart';
import 'package:growlog_app/services/interfaces/i_notification_service.dart';
import 'package:growlog_app/screens/splash_screen.dart';
import 'package:growlog_app/screens/privacy_policy_screen.dart';
import 'package:growlog_app/utils/app_theme.dart';
import 'package:growlog_app/utils/app_logger.dart';
import 'package:growlog_app/di/service_locator.dart';
import 'package:growlog_app/providers/plant_provider.dart';
import 'package:growlog_app/providers/grow_provider.dart';
import 'package:growlog_app/providers/room_provider.dart';
import 'package:growlog_app/providers/log_provider.dart';
import 'package:growlog_app/providers/settings_provider.dart';

// Import sqflite_ffi for Desktop platforms
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // ===================== MIGRATION STATUS CHECK =====================
  // Only clear 'in_progress' if the migration has genuinely timed out.
  // A 'failed' status must NOT be silently cleared — it indicates a real
  // problem that requires recovery dialog, not a silent reset.
  try {
    final prefs = await SharedPreferences.getInstance();
    final migrationStatus = prefs.getString('migration_status');
    if (migrationStatus == 'in_progress') {
      final startTimeMs = prefs.getInt('migration_start_time');
      final elapsed = startTimeMs != null
          ? DateTime.now().millisecondsSinceEpoch - startTimeMs
          : null;
      // Only clear if elapsed > 30 minutes (genuine timeout scenario).
      // If start time is unknown, treat conservatively as timed-out.
      final timedOut =
          elapsed == null ||
          elapsed > const Duration(minutes: 30).inMilliseconds;
      if (timedOut) {
        await prefs.setString('migration_status', 'timeout');
        await prefs.remove('migration_start_time');
        AppLogger.warning(
          'main.dart',
          'Migration stuck in progress for >30min — marked as timeout.',
        );
      } else {
        AppLogger.info(
          'main.dart',
          'Migration in_progress but within time limit — leaving status intact.',
        );
      }
    }
  } catch (e) {
    AppLogger.error('main.dart', 'Failed to check migration flag', e);
  }
  // ================= END MIGRATION STATUS CHECK =================

  if (!kIsWeb && (Platform.isLinux || Platform.isWindows || Platform.isMacOS)) {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfi;
  }

  await setupServiceLocator();

  FlutterError.onError = (FlutterErrorDetails details) {
    FlutterError.presentError(details);
    AppLogger.error(
      'Flutter',
      'Error: ${details.exception}',
      details.exception,
      details.stack,
    );
  };
  PlatformDispatcher.instance.onError = (error, stack) {
    AppLogger.error('AsyncError', 'Uncaught', error, stack);
    return true;
  };

  runApp(
    MultiProvider(
      providers: [
        ChangeNotifierProvider<SettingsProvider>.value(
          value: getIt<SettingsProvider>()..loadSettings(),
        ),
        ChangeNotifierProvider(create: (_) => PlantProvider(getIt())),
        ChangeNotifierProvider(create: (_) => GrowProvider(getIt())),
        ChangeNotifierProvider(create: (_) => RoomProvider(getIt())),
        ChangeNotifierProvider(create: (_) => LogProvider(getIt())),
      ],
      child: const GrowLogApp(),
    ),
  );
}

class GrowLogApp extends StatefulWidget {
  const GrowLogApp({super.key});

  static GrowLogAppState? of(BuildContext context) =>
      context.findAncestorStateOfType<GrowLogAppState>();

  @override
  State<GrowLogApp> createState() => GrowLogAppState();
}

class GrowLogAppState extends State<GrowLogApp> {
  SettingsProvider? _fallbackSettingsProvider;

  SettingsProvider _resolveSettingsProvider(
    BuildContext context, {
    required bool listen,
  }) {
    final provided = Provider.of<SettingsProvider?>(context, listen: listen);
    if (provided != null) {
      return provided;
    }
    if (isRegistered<SettingsProvider>()) {
      return getIt<SettingsProvider>();
    }
    return _fallbackSettingsProvider ??= SettingsProvider(
      getIt<ISettingsRepository>(),
      notificationService: isRegistered<INotificationService>()
          ? getIt<INotificationService>()
          : null,
    )..loadSettings();
  }

  @override
  void dispose() {
    _fallbackSettingsProvider?.dispose();
    super.dispose();
  }

  void updateSettings(AppSettings newSettings) {
    final provider = _resolveSettingsProvider(context, listen: false);
    unawaited(provider.updateSettings(newSettings));
    if (_fallbackSettingsProvider != null && mounted) {
      setState(() {});
    }
  }

  AppSettings get settings =>
      _resolveSettingsProvider(context, listen: false).settings;

  @override
  Widget build(BuildContext context) {
    final currentSettings = _resolveSettingsProvider(
      context,
      listen: true,
    ).settings;

    return MaterialApp(
      title: 'Plantry',
      debugShowCheckedModeBanner: false,
      themeMode: currentSettings.isDarkMode ? ThemeMode.dark : ThemeMode.light,
      theme: AppTheme.lightTheme(),
      darkTheme: AppTheme.darkTheme(),
      locale: Locale(currentSettings.language),
      supportedLocales: const [Locale('de'), Locale('en')],
      localizationsDelegates: const [
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      home: const SplashScreen(),
      routes: {'/privacy-policy': (context) => const PrivacyPolicyScreen()},
    );
  }
}
