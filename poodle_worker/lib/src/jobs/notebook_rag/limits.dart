/// Bounds shared by the RAG protocol, model calls, and reservation policy.
abstract final class NotebookRagLimits {
  static const maxQueries = 3;
  static const maxPasses = 2;
  static const maxChunks = 8;
  static const maxInputTokens = 200000;
  static const answerTokens = 4096;
  static const responseBytes = 65536;
  static const queryBytes = 512;
}
