/// Stops the core's sync while the iOS app is in the background, so the
/// Share extension can take the Matrix store's lock and send as this device,
/// and starts it again when the app comes back.
///
/// A call keeps running in the background and needs sync for its signalling,
/// so sync stays on while one is up; the extension then waits for the lock
/// or says it can't send.
///
/// Pauses and resumes can come faster than sync stops and starts. They only
/// record what the app's state calls for; one stop or start runs at a time,
/// and each, when its turn comes, brings sync to whatever the latest
/// transition asked for. So a resume that arrives while a stop is still
/// going starts sync once the stop is done.
class SyncLifecycle {
  SyncLifecycle({required this.stop, required this.start, required this.inCall});

  final Future<void> Function() stop;
  final Future<void> Function() start;
  final bool Function() inCall;

  /// What the latest transition asked for.
  bool _wantStopped = false;

  /// Whether this stopped sync and hasn't started it again.
  bool _stopped = false;

  Future<void> _queue = Future.value();

  bool get stopped => _stopped;

  /// Completes when sync has caught up with this pause.
  Future<void> paused() {
    if (!inCall()) _wantStopped = true;
    return _settle();
  }

  /// Completes when sync has caught up with this resume.
  Future<void> resumed() {
    _wantStopped = false;
    return _settle();
  }

  Future<void> _settle() => _queue = _queue.then((_) => _apply());

  Future<void> _apply() async {
    if (_wantStopped && !_stopped) {
      _stopped = true;
      try {
        await stop();
      } catch (_) {
        // Sync stops when the app is suspended either way.
      }
    } else if (!_wantStopped && _stopped) {
      try {
        await start();
        _stopped = false;
      } catch (_) {
        // The sync status shows the app offline; the next resume tries again.
      }
    }
  }
}
