import 'package:flutter_test/flutter_test.dart';
import 'package:growlog_app/models/app_settings.dart';

void main() {
  group('PpmScaleExtension', () {
    test('provides canonical display names and conversion factors', () {
      expect(PpmScale.scale500.displayName, '500 (USA/Hanna)');
      expect(PpmScale.scale500.conversionFactor, 500);
      expect(PpmScale.scale700.displayName, '700 (EU/Eutech)');
      expect(PpmScale.scale700.conversionFactor, 700);
      expect(PpmScale.scale640.displayName, '640 (Truncheon)');
      expect(PpmScale.scale640.conversionFactor, 640);
    });
  });
}
