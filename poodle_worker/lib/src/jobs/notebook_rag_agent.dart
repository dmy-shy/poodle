import 'package:poodle_server/notebook_worker.dart';

import '../extractors/text_extractor.dart';
import 'notebook_pricing.dart';
import 'notebook_rag/evidence.dart';
import 'notebook_rag/execution.dart';
import 'notebook_rag/limits.dart';
import 'notebook_rag/model_client.dart';
import 'notebook_rag/protocol.dart';

typedef NotebookRagRetrieval =
    Future<List<NotebookContextChunk>> Function(
      String query,
      List<double> vector,
    );

class NotebookRagAnswer {
  const NotebookRagAnswer({
    required this.answer,
    required this.citationIds,
    required this.insufficientEvidence,
    required this.chunks,
    required this.actualMicros,
    required this.retrievalPasses,
    this.metrics = const {},
  });
  final String answer;
  final List<String> citationIds;
  final bool insufficientEvidence;
  final List<NotebookContextChunk> chunks;
  final int actualMicros;
  final int retrievalPasses;
  final Map<String, Object?> metrics;
}

/// A single-use, bounded question agent. It has no database or tool authority;
/// the worker supplies retrieval and rechecks the authorized job snapshot.
class NotebookRagAgent {
  NotebookRagAgent({
    required this.provider,
    required this.embeddingMicrosPerMillionTokens,
    required this.generationInputMicrosPerMillionTokens,
    required this.generationOutputMicrosPerMillionTokens,
    this.timeLimit = const Duration(seconds: 180),
  }) {
    if (timeLimit <= Duration.zero ||
        timeLimit > const Duration(seconds: 180) ||
        [
          embeddingMicrosPerMillionTokens,
          generationInputMicrosPerMillionTokens,
          generationOutputMicrosPerMillionTokens,
        ].any((p) => p <= 0)) {
      throw ArgumentError(
        'Positive prices and a deadline of at most 180s required.',
      );
    }
  }
  final NotebookAiProvider provider;
  final int embeddingMicrosPerMillionTokens;
  final int generationInputMicrosPerMillionTokens;
  final int generationOutputMicrosPerMillionTokens;
  final Duration timeLimit;
  static const maxQueries = NotebookRagLimits.maxQueries;
  static const maxPasses = NotebookRagLimits.maxPasses;
  static const maxChunks = NotebookRagLimits.maxChunks;
  static const _invalid = NotebookIngestionException('invalid_response');
  late final _execution = NotebookRagExecution(timeLimit: timeLimit);
  late final _pricing = NotebookRagPricing(
    embeddingMicrosPerMillionTokens: embeddingMicrosPerMillionTokens,
    generationInputMicrosPerMillionTokens:
        generationInputMicrosPerMillionTokens,
    generationOutputMicrosPerMillionTokens:
        generationOutputMicrosPerMillionTokens,
  );
  late final _models = NotebookRagModelClient(
    provider: provider,
    execution: _execution,
    pricing: _pricing,
  );

  /// Stage durations are elapsed wall time; follow-up overlaps its child stages.
  Map<String, Object?> get metrics => _execution.metrics;

  int reservationMicros(String question) =>
      _pricing.reservationMicros(question);

  void checkDeadline() => _execution.checkDeadline();

  static String refusal(String question) =>
      NotebookRagProtocol.refusal(question);

  Future<NotebookRagAnswer> run({
    required String question,
    required Future<void> Function() recheck,
    required NotebookRagRetrieval retrieve,
  }) async {
    if (_execution.isRunning) {
      throw StateError('A notebook agent handles one job only.');
    }
    NotebookRagProtocol.validateQuestion(question);
    _execution.start();
    final seen = <String>{NotebookRagProtocol.normalizeQuery(question)};
    final rankings = <List<NotebookContextChunk>>[];
    var passes = 0;
    Future<void> authorize() =>
        _execution.timed('authorization', () => _execution.bounded(recheck));
    Future<void> search(List<String> queries) async {
      if (++passes > maxPasses) throw _invalid;
      await authorize();
      for (final query in queries) {
        final vector = await _models.embed(query);
        await authorize();
        rankings.add(
          await _execution.timed(
            _execution.followUp ? 'followUpRetrieval' : 'initialRetrieval',
            () => _execution.bounded(() => retrieve(query, vector)),
          ),
        );
      }
    }

    await search([question]);
    while (true) {
      final chunks = mergeNotebookEvidence(rankings);
      await authorize();
      final json = (await _models.generate(
        instructions: NotebookRagProtocol.instructions(
          followUp: _execution.followUp,
        ),
        question: question,
        chunks: chunks,
        schema: NotebookRagProtocol.schema(
          chunks,
          followUp: _execution.followUp,
        ),
      )).json;
      final decision = NotebookRagProtocol.decode(
        json,
        followUp: _execution.followUp,
        seenQueries: seen,
      );
      switch (decision) {
        case NotebookRagSearch(:final queries):
          _execution.startFollowUp();
          await search(queries);
          continue;
        case NotebookRagResponse():
          final ids = NotebookCitationValidator.validate(
            citedChunkIds: decision.citationIds,
            retrievedChunkIds: chunks.map((c) => c.id).toSet(),
          );
          checkDeadline();
          _execution.finishAnswer();
          return NotebookRagAnswer(
            answer: decision.insufficientEvidence
                ? refusal(question)
                : decision.text,
            citationIds: List.unmodifiable(ids),
            insufficientEvidence: decision.insufficientEvidence,
            chunks: chunks,
            actualMicros: _execution.actualMicros,
            retrievalPasses: passes,
            metrics: metrics,
          );
      }
    }
  }
}
