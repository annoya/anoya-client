final class SystemSettingsQueue {
  Future<void> _tail = Future.value();

  Future<void> run(Future<void> Function() apply) {
    final turn = _tail.then((_) => apply());
    _tail = turn.then((_) {}, onError: (_) {});
    return turn;
  }
}
