part of 'ingestion_worker.dart';

/// Executes private chat jobs against the exact selected, published versions.
class NotebookChatWorker extends NotebookIngestionWorker {
  NotebookChatWorker({
    required super.provider,
    required super.embeddingMicrosPerMillionTokens,
    required super.embeddingSpace,
    required this.generationInputMicrosPerMillionTokens,
    required this.generationOutputMicrosPerMillionTokens,
  }) {
    if (generationInputMicrosPerMillionTokens <= 0 ||
        generationOutputMicrosPerMillionTokens <= 0) {
      throw ArgumentError('Configure positive generation prices.');
    }
  }

  final int generationInputMicrosPerMillionTokens;
  final int generationOutputMicrosPerMillionTokens;
  final _processingTimings = <String, int>{};

  /// Per-attempt wall times for controlled measurement; no content is recorded.
  /// Authorization within retrieval/persistence overlaps those parent stages.
  Map<String, int> get processingTimings =>
      Map.unmodifiable(_processingTimings);

  Future<T> _measure<T>(String stage, Future<T> Function() work) async {
    final watch = Stopwatch()..start();
    try {
      return await work();
    } finally {
      _processingTimings.update(
        stage,
        (n) => n + watch.elapsedMicroseconds,
        ifAbsent: () => watch.elapsedMicroseconds,
      );
    }
  }

  @override
  String get jobType => 'chat';

  Future<NotebookExecutionSnapshot> _snapshot(
    Session session,
    NotebookJobRecord job, {
    Transaction? transaction,
  }) => _measure('authorization', () async {
    if (job.notebookId == null) {
      throw const NotebookIngestionException('invalid_job');
    }
    if (transaction != null) {
      final notebook = await NotebookRecord.db.findById(
        session,
        job.notebookId!,
        transaction: transaction,
      );
      if (notebook == null) {
        throw const NotebookIngestionException('unavailable');
      }
      final repository = NotebookRepository();
      await repository.lock(
        session,
        'course:${notebook.courseId}',
        transaction,
      );
      await repository.lock(session, 'notebook:${notebook.id}', transaction);
    }
    final payload = _payload(job);
    final question = payload['question'];
    final ids = payload['sourceIds'];
    final versions = payload['sourceVersions'];
    if (question is! String ||
        question.trim().isEmpty ||
        question.length > 4000 ||
        ids is! List ||
        ids.any((id) => id is! String) ||
        versions is! Map) {
      throw const NotebookIngestionException('invalid_job');
    }
    final snapshot = await NotebookExecutionAccess.require(
      session,
      job.notebookId!,
      job.ownerUserId,
      transaction: transaction,
      embeddingSpace: embeddingSpace,
    );
    final current = snapshot.versions;
    if (payload['configRevision'] != snapshot.config.revision ||
        ids.length != current.length ||
        ids.toSet().length != ids.length ||
        current.entries.any(
          (entry) =>
              !ids.contains(entry.key.toString()) ||
              versions[entry.key.toString()] != entry.value.version,
        )) {
      throw const NotebookIngestionException('sources_changed');
    }
    if (current.isEmpty) {
      throw const NotebookIngestionException('no_ready_sources');
    }
    return snapshot;
  });

  @override
  Future<void> _validateWork(
    Session session,
    NotebookJobRecord job,
    Transaction tx,
  ) async {
    await _snapshot(session, job, transaction: tx);
  }

  Future<List<NotebookChunkRecord>> _retrieve(
    Session session,
    NotebookExecutionSnapshot snapshot,
    String question,
    List<double> vector,
  ) => _measure('retrieval', () async {
    final parameters = <String, Object?>{
      'query': question,
      'embedding': '[${vector.join(',')}]',
    };
    final placeholders = <String>[];
    var index = 0;
    for (final version in snapshot.versions.values) {
      parameters['v$index'] = version.id.toString();
      placeholders.add('CAST(@v${index++} AS uuid)');
    }
    final filter = '"sourceVersionId" IN (${placeholders.join(',')})';
    final rankings = <List<NotebookRankedChunk>>[];
    final records = <String, NotebookChunkRecord>{};
    // Both rankings are restricted before scoring, including lexical retrieval.
    for (final order in [
      '"embedding" <=> CAST(@embedding AS vector)',
      "ts_rank_cd(to_tsvector('simple', content), plainto_tsquery('simple', @query)) DESC",
    ]) {
      final where = order.contains('@query')
          ? "$filter AND to_tsvector('simple', content) @@ plainto_tsquery('simple', @query)"
          : filter;
      final rows = await session.db.unsafeQuery(
        'SELECT id FROM poodle_notebook_chunk WHERE $where ORDER BY $order, id LIMIT 20',
        parameters: QueryParameters.named(
          {...parameters}
            ..remove(order.contains('@embedding') ? 'query' : 'embedding'),
        ),
      );
      final ranking = <NotebookRankedChunk>[];
      for (final row in rows) {
        final chunk = await NotebookChunkRecord.db.findById(
          session,
          UuidValue.withValidation(row[0].toString()),
        );
        if (chunk == null ||
            snapshot.versions[chunk.sourceId]?.id != chunk.sourceVersionId ||
            utf8.encode(chunk.content).length > 8000) {
          continue;
        }
        records[chunk.id.toString()] = chunk;
        ranking.add(
          NotebookRankedChunk(id: chunk.id.toString(), text: chunk.content),
        );
      }
      rankings.add(ranking);
    }
    return NotebookRankFusion.merge(
      rankings,
    ).take(8).map((c) => records[c.id]!).toList();
  });

  /// Evaluation subclasses supply a frozen agent; production always uses the
  /// bounded retrieve-first agent and has no legacy configuration or fallback.
  NotebookRagAgent createAgent() => NotebookRagAgent(
    provider: provider,
    embeddingMicrosPerMillionTokens: embeddingMicrosPerMillionTokens,
    generationInputMicrosPerMillionTokens:
        generationInputMicrosPerMillionTokens,
    generationOutputMicrosPerMillionTokens:
        generationOutputMicrosPerMillionTokens,
  );

  @override
  Future<void> process(Session session, NotebookJobRecord claimed) async {
    _processingTimings.clear();
    _requirePrivateSession(session);
    try {
      if (await session.db.transaction((tx) => _fenced(session, claimed, tx)) ==
          null) {
        return;
      }
      await _snapshot(session, claimed);
      final question = _payload(claimed)['question'] as String;
      final agent = createAgent();
      await _reserveMicros(session, claimed, agent.reservationMicros(question));
      final records = <String, NotebookChunkRecord>{};
      final result = await agent.run(
        question: question,
        recheck: () async {
          await _snapshot(session, claimed);
        },
        retrieve: (query, vector) async {
          // Rebuild authority immediately before each SQL query, never from a
          // model-provided source id or an earlier pass's snapshot.
          final current = await _snapshot(session, claimed);
          final found = await _retrieve(session, current, query, vector);
          for (final chunk in found) {
            // Evidence merging retains the first occurrence of an ID. Keep its
            // exact record too, so a later passage mutation fails at commit.
            records.putIfAbsent(chunk.id.toString(), () => chunk);
          }
          return [
            for (final c in found)
              NotebookContextChunk(
                id: c.id.toString(),
                location: c.locationLabel ?? c.blockId,
                text: c.content,
                sourceTitle: current.versions[c.sourceId]?.title,
              ),
          ];
        },
      );
      agent.checkDeadline();
      final answer = result.answer;
      final insufficient = result.insufficientEvidence;
      final ids = result.citationIds;
      final chunks = result.chunks.map((c) => records[c.id]!).toList();
      await _measure(
        'persistence',
        () => session.db.transaction((tx) async {
          await _lock(session, tx);
          final job = await _fenced(session, claimed, tx);
          if (job == null) return;
          final current = await _snapshot(session, job, transaction: tx);
          agent.checkDeadline();
          final citations = <NotebookCitation>[];
          for (final id in ids) {
            final chunk = chunks.singleWhere((c) => c.id.toString() == id);
            final version = current.versions[chunk.sourceId];
            final stored = await NotebookChunkRecord.db.findById(
              session,
              chunk.id!,
              transaction: tx,
            );
            if (version == null ||
                version.id != chunk.sourceVersionId ||
                stored == null ||
                stored.sourceId != chunk.sourceId ||
                stored.sourceVersionId != version.id ||
                stored.content != chunk.content ||
                stored.blockId != chunk.blockId ||
                stored.locationLabel != chunk.locationLabel ||
                stored.pageNumber != chunk.pageNumber) {
              throw const NotebookIngestionException('sources_changed');
            }
            citations.add(
              NotebookCitation(
                chunkId: chunk.id!,
                sourceId: chunk.sourceId,
                sourceVersionId: version.id!,
                sourceVersion: version.version,
                title: version.title,
                locationLabel: chunk.locationLabel,
                pageNumber: chunk.pageNumber,
              ),
            );
          }
          final last = await NotebookTurnRecord.db.findFirstRow(
            session,
            where: (t) => t.notebookId.equals(job.notebookId),
            orderBy: (t) => t.turnIndex.desc(),
            transaction: tx,
          );
          final turn = (last?.turnIndex ?? -1) + 1;
          for (final assistant in [false, true]) {
            await NotebookTurnRecord.db.insertRow(
              session,
              NotebookTurnRecord(
                notebookId: job.notebookId!,
                ownerUserId: job.ownerUserId,
                requestKey: '${job.id}:${assistant ? 'assistant' : 'user'}',
                turnIndex: turn + (assistant ? 1 : 0),
                role: assistant ? 'assistant' : 'user',
                content: assistant ? answer : question,
                sourceRevision: current.config.revision,
                citationsJson: assistant
                    ? jsonEncode(citations.map((c) => c.toJson()).toList())
                    : '[]',
                insufficientEvidence: assistant && insufficient,
              ),
              transaction: tx,
            );
          }
          await _settleBudget(
            session,
            job,
            tx,
            actualMicros: result.actualMicros,
          );
          await NotebookJobRecord.db.updateRow(
            session,
            job.copyWith(
              status: 'complete',
              leaseToken: null,
              leaseExpiresAt: null,
              failureCode: null,
              privatePayload: _withoutBudget(job),
              updatedAt: DateTime.now().toUtc(),
            ),
            transaction: tx,
          );
          agent.checkDeadline();
        }),
      );
    } on NotebookError catch (error) {
      await _fail(session, claimed, error.code, retryable: false);
    } on NotebookIngestionException catch (error) {
      await _fail(session, claimed, error.code, retryable: error.retryable);
    } on NotebookProviderException catch (error) {
      await _fail(
        session,
        claimed,
        error.code,
        retryable: {
          'timeout',
          'rate_limited',
          'provider_unavailable',
        }.contains(error.code),
      );
    } on FormatException {
      await _fail(session, claimed, 'invalid_citations', retryable: false);
    } on TimeoutException {
      await _fail(session, claimed, 'timeout', retryable: true);
    } catch (_) {
      await _fail(session, claimed, 'chat_failed', retryable: true);
    }
  }
}
