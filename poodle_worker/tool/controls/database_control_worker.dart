import 'package:poodle_worker/poodle_worker.dart';
import 'three_generation_agent.dart' show ControlRagAgent;

/// Evaluation-only adapter. No control imports or switches enter production.
class DatabaseControlWorker extends NotebookChatWorker {
  DatabaseControlWorker({
    required super.provider,
    required super.embeddingSpace,
    required super.embeddingMicrosPerMillionTokens,
    required super.generationInputMicrosPerMillionTokens,
    required super.generationOutputMicrosPerMillionTokens,
  });
  @override
  NotebookRagAgent createAgent() => _ControlAdapter(
    provider: provider,
    embeddingMicrosPerMillionTokens: embeddingMicrosPerMillionTokens,
    generationInputMicrosPerMillionTokens:
        generationInputMicrosPerMillionTokens,
    generationOutputMicrosPerMillionTokens:
        generationOutputMicrosPerMillionTokens,
  );
}

class _ControlAdapter extends NotebookRagAgent {
  _ControlAdapter({
    required super.provider,
    required super.embeddingMicrosPerMillionTokens,
    required super.generationInputMicrosPerMillionTokens,
    required super.generationOutputMicrosPerMillionTokens,
  }) {
    control = ControlRagAgent(
      provider: provider,
      embeddingMicrosPerMillionTokens: embeddingMicrosPerMillionTokens,
      generationInputMicrosPerMillionTokens:
          generationInputMicrosPerMillionTokens,
      generationOutputMicrosPerMillionTokens:
          generationOutputMicrosPerMillionTokens,
    );
  }
  late final ControlRagAgent control;
  @override
  int reservationMicros(String question) => control.reservationMicros(question);
  @override
  void checkDeadline() => control.checkDeadline();
  @override
  Future<NotebookRagAnswer> run({
    required String question,
    required Future<void> Function() recheck,
    required NotebookRagRetrieval retrieve,
  }) async {
    final answer = await control.run(
      question: question,
      recheck: recheck,
      retrieve: retrieve,
    );
    return NotebookRagAnswer(
      answer: answer.answer,
      citationIds: answer.citationIds,
      insufficientEvidence: answer.insufficientEvidence,
      chunks: answer.chunks,
      actualMicros: answer.actualMicros,
      retrievalPasses: answer.retrievalPasses,
    );
  }
}
