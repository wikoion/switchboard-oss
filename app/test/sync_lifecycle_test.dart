import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:switchboard/src/state/sync_lifecycle.dart';

void main() {
  late List<String> calls;
  late bool inCall;
  late SyncLifecycle lifecycle;

  setUp(() {
    calls = [];
    inCall = false;
    lifecycle = SyncLifecycle(
      stop: () async => calls.add('stop'),
      start: () async => calls.add('start'),
      inCall: () => inCall,
    );
  });

  test('stops sync in the background and starts it again on resume', () async {
    await lifecycle.paused();
    expect(lifecycle.stopped, isTrue);
    await lifecycle.resumed();
    expect(calls, ['stop', 'start']);
    expect(lifecycle.stopped, isFalse);
  });

  test('a resume it did not pause for leaves sync alone', () async {
    await lifecycle.resumed();
    expect(calls, isEmpty);
  });

  test('sync stays on through a call', () async {
    inCall = true;
    await lifecycle.paused();
    await lifecycle.resumed();
    expect(calls, isEmpty);
  });

  test('pausing twice stops once', () async {
    await lifecycle.paused();
    await lifecycle.paused();
    expect(calls, ['stop']);
  });

  group('transitions faster than sync stops and starts', () {
    late Completer<void> stopping;
    late Completer<void> starting;
    late bool syncing;

    setUp(() {
      stopping = Completer<void>();
      starting = Completer<void>();
      syncing = true;
      lifecycle = SyncLifecycle(
        stop: () async {
          calls.add('stop');
          await stopping.future;
          syncing = false;
        },
        start: () async {
          calls.add('start');
          await starting.future;
          syncing = true;
        },
        inCall: () => false,
      );
    });

    test('a resume while the stop is pending starts sync after it', () async {
      final pause = lifecycle.paused();
      await Future<void>.delayed(Duration.zero);
      expect(calls, ['stop']);
      final resume = lifecycle.resumed();
      await Future<void>.delayed(Duration.zero);
      expect(calls, ['stop'], reason: 'start waits for the stop');
      stopping.complete();
      starting.complete();
      await Future.wait([pause, resume]);
      expect(calls, ['stop', 'start']);
      expect(syncing, isTrue);
      expect(lifecycle.stopped, isFalse);
    });

    test('a pause and resume before either runs leave sync on', () async {
      await Future.wait([lifecycle.paused(), lifecycle.resumed()]);
      expect(calls, isEmpty);
      expect(syncing, isTrue);
    });

    test('pause, resume, pause leaves sync stopped', () async {
      stopping.complete();
      starting.complete();
      await Future.wait([lifecycle.paused(), lifecycle.resumed(), lifecycle.paused()]);
      expect(syncing, isFalse);
      expect(lifecycle.stopped, isTrue);
    });

    test('a pause while the start is pending stops sync after it', () async {
      stopping.complete();
      await lifecycle.paused();
      final resume = lifecycle.resumed();
      await Future<void>.delayed(Duration.zero);
      expect(calls, ['stop', 'start']);
      final pause = lifecycle.paused();
      await Future<void>.delayed(Duration.zero);
      expect(calls, ['stop', 'start'], reason: 'the stop waits for the start');
      starting.complete();
      await Future.wait([resume, pause]);
      expect(calls, ['stop', 'start', 'stop']);
      expect(syncing, isFalse);
      expect(lifecycle.stopped, isTrue);
    });
  });

  test('a failed start is tried again on the next resume', () async {
    var fail = true;
    lifecycle = SyncLifecycle(
      stop: () async => calls.add('stop'),
      start: () async {
        calls.add('start');
        if (fail) throw StateError('offline');
      },
      inCall: () => false,
    );
    await lifecycle.paused();
    await lifecycle.resumed();
    expect(lifecycle.stopped, isTrue);
    fail = false;
    await lifecycle.resumed();
    expect(calls, ['stop', 'start', 'start']);
    expect(lifecycle.stopped, isFalse);
  });
}
