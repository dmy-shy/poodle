import 'dart:convert';

import 'package:poodle_server/notebook_worker.dart';

import '../../extractors/text_extractor.dart';
import 'limits.dart';

/// Interleaves query rankings, preserving the first record for each chunk ID.
List<NotebookContextChunk> mergeNotebookEvidence(
  List<List<NotebookContextChunk>> rankings,
) {
  final chunks = <String, NotebookContextChunk>{};
  // Interleave focused rankings so one query cannot consume all eight slots.
  for (var rank = 0; rank < NotebookRagLimits.maxChunks; rank++) {
    for (final ranking in rankings) {
      if (rank >= ranking.length) continue;
      final c = ranking[rank];
      if (c.id.isEmpty ||
          c.id.length > 64 ||
          c.text.trim().isEmpty ||
          utf8.encode(c.text).length > 8000 ||
          utf8
                  .encode(jsonEncode([c.id, c.location, c.sourceTitle, c.text]))
                  .length >
              20000) {
        throw const NotebookIngestionException('invalid_response');
      }
      chunks.putIfAbsent(c.id, () => c);
      if (chunks.length == NotebookRagLimits.maxChunks) {
        return List.unmodifiable(chunks.values);
      }
    }
  }
  return List.unmodifiable(chunks.values);
}
