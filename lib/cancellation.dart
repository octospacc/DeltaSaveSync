/// Cooperative cancellation flag. The sync engine checks it at every safe
/// boundary (between games, between files, between remote record fetches) and
/// throws [SyncCancelledException] when it has been set.
class CancellationToken {
  bool _cancelled = false;

  bool get isCancelled => _cancelled;

  void cancel() => _cancelled = true;

  void throwIfCancelled() {
    if (_cancelled) throw const SyncCancelledException();
  }
}

class SyncCancelledException implements Exception {
  const SyncCancelledException();
  @override
  String toString() => 'Cancelled';
}