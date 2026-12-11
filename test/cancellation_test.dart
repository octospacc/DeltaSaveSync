// test/cancellation_test.dart
import 'package:flutter_test/flutter_test.dart';
import 'package:saves_sync/cancellation.dart';

void main() {
  test('starts not cancelled and does not throw', () {
    final t = CancellationToken();
    expect(t.isCancelled, isFalse);
    expect(t.throwIfCancelled, returnsNormally);
  });

  test('throws after cancel()', () {
    final t = CancellationToken()..cancel();
    expect(t.isCancelled, isTrue);
    expect(t.throwIfCancelled, throwsA(isA<SyncCancelledException>()));
  });
}