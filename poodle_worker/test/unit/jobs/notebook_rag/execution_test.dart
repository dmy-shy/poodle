import 'dart:async';

import 'package:poodle_worker/src/jobs/notebook_rag/execution.dart';
import 'package:test/test.dart';

class ManualStopwatch implements Stopwatch {
  @override
  Duration elapsed = Duration.zero;
  @override
  bool isRunning = false;
  @override
  int get elapsedMicroseconds => elapsed.inMicroseconds;
  @override
  int get elapsedMilliseconds => elapsed.inMilliseconds;
  @override
  int get elapsedTicks => elapsedMicroseconds;
  @override
  int get frequency => 1000000;
  @override
  void start() => isRunning = true;
  @override
  void stop() => isRunning = false;
  @override
  void reset() => elapsed = Duration.zero;
}

void main() {
  late ManualStopwatch clock;
  late ManualStopwatch followUpClock;
  late NotebookRagExecution execution;
  setUp(() {
    clock = ManualStopwatch();
    followUpClock = ManualStopwatch();
    execution = NotebookRagExecution(
      timeLimit: const Duration(seconds: 180),
      clock: clock,
      followUpClock: followUpClock,
    )..start();
  });

  test('expired deadline prevents work and rejects a late result', () async {
    clock.elapsed = const Duration(seconds: 179);
    await expectLater(
      execution.bounded(() async {
        clock.elapsed = const Duration(seconds: 180);
        return 'late';
      }),
      throwsA(isA<TimeoutException>()),
    );
    var started = false;
    await expectLater(
      execution.bounded(() async => started = true),
      throwsA(isA<TimeoutException>()),
    );
    expect(started, false);
  });

  test(
    'provider timeout is capped by both 45 seconds and remaining time',
    () async {
      final timeouts = <Duration>[];
      await runZoned(
        () async {
          Future<int> pendingResult(int value) {
            final completion = Completer<int>();
            scheduleMicrotask(() => completion.complete(value));
            return completion.future;
          }

          await execution.bounded(() => pendingResult(1), providerCall: true);
          clock.elapsed = const Duration(seconds: 177);
          await execution.bounded(() => pendingResult(2), providerCall: true);
          await execution.bounded(() => pendingResult(3));
        },
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            timeouts.add(duration);
            return parent.createTimer(zone, duration, callback);
          },
        ),
      );
      expect(timeouts, [
        const Duration(seconds: 45),
        const Duration(seconds: 3),
        const Duration(seconds: 3),
      ]);
    },
  );

  test(
    'answer freezes follow-up timing while persistence deadline continues',
    () {
      execution.startFollowUp();
      followUpClock.elapsed = const Duration(seconds: 2);
      clock.elapsed = const Duration(seconds: 3);
      execution.finishAnswer();
      expect(followUpClock.isRunning, false);
      expect(clock.isRunning, true);
      expect(execution.metrics['followUp'], true);
      expect((execution.metrics['stageMicros'] as Map)['followUp'], 2000000);
      clock.elapsed = const Duration(seconds: 180);
      expect(execution.checkDeadline, throwsA(isA<TimeoutException>()));
    },
  );

  test(
    'failure timing and metric snapshots remain observable and isolated',
    () async {
      final before = execution.metrics;
      await expectLater(
        execution.timed<void>(
          'retrieval',
          () async => throw StateError('failed'),
        ),
        throwsStateError,
      );
      expect(before['calls'], isEmpty);
      expect(execution.metrics['calls'], {'retrieval': 1});
      expect(
        (execution.metrics['stageMicros'] as Map)['retrieval'],
        isNonNegative,
      );
    },
  );
}
