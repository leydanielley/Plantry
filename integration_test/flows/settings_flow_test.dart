import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../helpers/app_driver.dart';

void settingsFlowTests() {
  group('Settings Flow', () {
    // Settings-Tests können den App-Zustand verändern (Locale, Theme, Expertenmodus).
    // Damit nachfolgende Tests in stabilen DE-Defaults laufen, setzen wir
    // die relevanten Keys nach jedem Test in SharedPreferences zurück.
    tearDown(() async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('language', 'de');
      await prefs.setBool('dark_mode', false);
      await prefs.setBool('expert_mode', false);
    });

    testWidgets('Sprache auf Englisch umschalten', (tester) async {
      final d = AppDriver(tester);
      await d.launch();

      await d.scrollToText('EINSTELLUNGEN', withinType: Scaffold);
      await d.tapText('EINSTELLUNGEN');

      await d.scrollToKey('lang_en', withinType: Scaffold);
      await d.tapKey('lang_en');

      await d.settle(const Duration(seconds: 2));
      expect(tester.takeException(), isNull);

      // Zurück auf Deutsch setzen
      await d.tapKey('lang_de');
      await d.settle(const Duration(seconds: 2));
      expect(tester.takeException(), isNull);
    });

    testWidgets('Theme wechseln', (tester) async {
      final d = AppDriver(tester);
      await d.launch();

      await d.scrollToText('EINSTELLUNGEN', withinType: Scaffold);
      await d.tapText('EINSTELLUNGEN');

      await d.scrollToKey('switch_dark_mode', withinType: Scaffold);
      await d.tapKey('switch_dark_mode');

      await d.settle(const Duration(seconds: 2));
      expect(tester.takeException(), isNull);
    });

    testWidgets('Expertenmodus aktivieren/deaktivieren', (tester) async {
      final d = AppDriver(tester);
      await d.launch();

      await d.scrollToText('EINSTELLUNGEN', withinType: Scaffold);
      await d.tapText('EINSTELLUNGEN');

      await d.scrollToKey('switch_expert_mode', withinType: Scaffold);
      await d.tapKey('switch_expert_mode');
      await d.settle(const Duration(seconds: 2));

      expect(tester.takeException(), isNull);
    });
  });
}
