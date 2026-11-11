import 'package:flutter_test/flutter_test.dart';
import 'package:growlog_app/services/notification_service.dart';

void main() {
  test('concurrent initialize calls share the in-flight future', () {
    final service = NotificationService();

    final first = service.initialize();
    final second = service.initialize();

    expect(identical(first, second), isTrue);
  });
}
