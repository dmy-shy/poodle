import 'dart:convert';

import 'notebook_rag/limits.dart';

/// Integer ceiling cost for one operation, in millionths of a currency unit.
int notebookTokenCostMicros(int tokens, int microsPerMillionTokens) =>
    (tokens * microsPerMillionTokens + 999999) ~/ 1000000;

/// Configured RAG prices and the conservative allowance reserved before work.
class NotebookRagPricing {
  const NotebookRagPricing({
    required this.embeddingMicrosPerMillionTokens,
    required this.generationInputMicrosPerMillionTokens,
    required this.generationOutputMicrosPerMillionTokens,
  });

  final int embeddingMicrosPerMillionTokens;
  final int generationInputMicrosPerMillionTokens;
  final int generationOutputMicrosPerMillionTokens;

  int embeddingCost(int tokens) =>
      notebookTokenCostMicros(tokens, embeddingMicrosPerMillionTokens);

  int generationCost(int inputTokens, int outputTokens) =>
      notebookTokenCostMicros(
        inputTokens,
        generationInputMicrosPerMillionTokens,
      ) +
      notebookTokenCostMicros(
        outputTokens,
        generationOutputMicrosPerMillionTokens,
      );

  /// Bytes bound input tokens, including JSON/schema overhead. The original
  /// 4000-character question is independent of the 512-byte follow-up limit.
  /// Failed/unknown usage retains the worker's full-reservation settlement.
  int reservationMicros(String question) =>
      embeddingCost(utf8.encode(question).length + 32) +
      (NotebookRagLimits.maxQueries - 1) *
          embeddingCost(NotebookRagLimits.queryBytes + 32) +
      NotebookRagLimits.maxPasses *
          generationCost(
            NotebookRagLimits.maxInputTokens,
            NotebookRagLimits.answerTokens,
          );
}
