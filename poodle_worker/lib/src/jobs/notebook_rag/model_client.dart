import 'dart:convert';

import 'package:poodle_server/notebook_worker.dart';

import '../../extractors/text_extractor.dart';
import '../notebook_pricing.dart';
import 'execution.dart';
import 'limits.dart';

/// Validates provider payloads before recording usage or exposing vectors/JSON.
class NotebookRagModelClient {
  const NotebookRagModelClient({
    required this.provider,
    required this.execution,
    required this.pricing,
  });

  final NotebookAiProvider provider;
  final NotebookRagExecution execution;
  final NotebookRagPricing pricing;
  static const _invalid = NotebookIngestionException('invalid_response');

  Future<NotebookGenerationResult> generate({
    required String instructions,
    required String question,
    required List<NotebookContextChunk> chunks,
    required Map<String, Object?> schema,
  }) async {
    const output = NotebookRagLimits.answerTokens;
    final structured = provider;
    if (structured is! NotebookStructuredGenerationProvider) {
      throw const NotebookIngestionException('not_configured');
    }
    final encoded = jsonEncode({
      'question': question,
      'evidence': [
        for (final c in chunks)
          {
            'chunk_id': c.id,
            'location': c.location,
            'source_title': c.sourceTitle,
            'text': c.text,
          },
      ],
      'instructions': instructions,
      'schema': schema,
    });
    final inputAllowance = utf8.encode(encoded).length + 4096;
    if (inputAllowance > NotebookRagLimits.maxInputTokens) throw _invalid;
    final result = await execution.timed(
      execution.followUp ? 'finalGeneration' : 'decisionGeneration',
      () => execution.bounded(
        () => (structured as NotebookStructuredGenerationProvider)
            .generateStructured(
              instructions: instructions,
              question: question,
              context: chunks,
              schema: schema,
              maxOutputTokens: output,
            ),
        providerCall: true,
      ),
    );
    if (result.inputTokens < 0 ||
        result.inputTokens > inputAllowance ||
        result.outputTokens < 0 ||
        result.outputTokens > output) {
      throw _invalid;
    }
    if (utf8.encode(jsonEncode(result.json)).length >
        NotebookRagLimits.responseBytes) {
      throw _invalid;
    }
    execution.recordUsage(
      inputTokens: result.inputTokens,
      outputTokens: result.outputTokens,
      micros: pricing.generationCost(result.inputTokens, result.outputTokens),
    );
    return result;
  }

  Future<List<double>> embed(String query) async {
    final result = await execution.timed(
      execution.followUp ? 'followUpEmbedding' : 'initialEmbedding',
      () => execution.bounded(
        () => provider is NotebookQueryEmbeddingProvider
            ? (provider as NotebookQueryEmbeddingProvider).embedQuery(query)
            : provider.embed([query]),
        providerCall: true,
      ),
    );
    if (result.inputTokens < 0 ||
        result.inputTokens > utf8.encode(query).length + 32 ||
        result.vectors.length != 1 ||
        result.vectors.single.length != 1536 ||
        result.vectors.single.any((v) => !v.isFinite) ||
        !result.vectors.single.any((v) => v != 0)) {
      throw const NotebookIngestionException('invalid_embeddings');
    }
    execution.recordUsage(
      inputTokens: result.inputTokens,
      micros: pricing.embeddingCost(result.inputTokens),
    );
    return result.vectors.single;
  }
}
