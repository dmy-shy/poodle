import 'dart:async';

/// One attempt's monotonic deadline, usage and diagnostic stage measurements.
/// The deadline stays active after answering so persistence can enforce it.
class NotebookRagExecution {
  NotebookRagExecution({
    required this.timeLimit,
    Stopwatch? clock,
    Stopwatch? followUpClock,
  }) : _clock = clock ?? Stopwatch(),
       _followUpClock = followUpClock ?? Stopwatch();

  final Duration timeLimit;
  final Stopwatch _clock;
  final Stopwatch _followUpClock;
  final _stageMicros = <String, int>{};
  final _calls = <String, int>{};
  int _inputTokens = 0;
  int _outputTokens = 0;
  int _actualMicros = 0;
  bool _followUp = false;

  bool get isRunning => _clock.isRunning;
  bool get followUp => _followUp;
  int get actualMicros => _actualMicros;

  void start() => _clock.start();

  void startFollowUp() {
    _followUp = true;
    _followUpClock.start();
  }

  void finishAnswer() => _followUpClock.stop();

  void recordUsage({
    required int inputTokens,
    int outputTokens = 0,
    required int micros,
  }) {
    _inputTokens += inputTokens;
    _outputTokens += outputTokens;
    _actualMicros += micros;
  }

  /// Follow-up total overlaps its child stages; consumers must not sum it with
  /// embedding/retrieval/generation. Measurements remain readable on failure.
  Map<String, Object?> get metrics => {
    'stageMicros': Map<String, int>.unmodifiable({
      ..._stageMicros,
      if (_followUp) 'followUp': _followUpClock.elapsedMicroseconds,
    }),
    'calls': Map<String, int>.unmodifiable(_calls),
    'inputTokens': _inputTokens,
    'outputTokens': _outputTokens,
    'followUp': _followUp,
    'elapsedMicros': _clock.elapsedMicroseconds,
  };

  Future<T> timed<T>(String stage, Future<T> Function() work) async {
    final watch = Stopwatch()..start();
    _calls.update(stage, (n) => n + 1, ifAbsent: () => 1);
    try {
      return await work();
    } finally {
      _stageMicros.update(
        stage,
        (n) => n + watch.elapsedMicroseconds,
        ifAbsent: () => watch.elapsedMicroseconds,
      );
    }
  }

  void checkDeadline() {
    if (_clock.elapsed >= timeLimit) {
      throw TimeoutException('Notebook deadline');
    }
  }

  Future<T> bounded<T>(
    Future<T> Function() work, {
    bool providerCall = false,
  }) async {
    checkDeadline();
    var remaining = timeLimit - _clock.elapsed;
    if (providerCall && remaining > const Duration(seconds: 45)) {
      remaining = const Duration(seconds: 45);
    }
    final result = await work().timeout(remaining);
    checkDeadline();
    return result;
  }
}
