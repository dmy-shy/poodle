import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';

import 'package:poodle_server/notebook_worker.dart';
import 'package:poodle_server/src/generated/protocol.dart';
import 'package:poodle_worker/poodle_worker.dart';
import 'package:serverpod/serverpod.dart';
import 'package:test/test.dart';
import '../../tool/controls/database_control_worker.dart';
import '../../tool/evaluate_agentic_rag.dart';

import '../../../poodle_server/test/integration/test_tools/serverpod_test_tools.dart';

class ChatProvider
    implements NotebookAiProvider, NotebookStructuredGenerationProvider {
  int embeds = 0;
  int generations = 0;
  bool forged = false;
  bool insufficient = false;
  bool unavailable = false;
  Future<void> Function()? duringGeneration;
  Future<void> Function()? duringAssessment;
  Future<void> Function()? duringEmbedding;
  List<String> refinedQueries = [];
  final searches = <String>[];
  int checks = 0;
  bool citeAll = false;
  List<NotebookContextChunk> evidence = [];
  @override
  Future<NotebookEmbeddingBatch> embed(List<String> texts) async {
    embeds++;
    searches.addAll(texts);
    if (unavailable) throw const NotebookProviderException('rate_limited');
    await duringEmbedding?.call();
    return NotebookEmbeddingBatch(
      vectors: [List.filled(1536, 0.1)],
      inputTokens: 4,
    );
  }

  @override
  Future<NotebookGenerationResult> generate({
    required String instructions,
    required String question,
    required List<NotebookContextChunk> context,
  }) async {
    generations++;
    evidence = context;
    await duringGeneration?.call();
    return NotebookGenerationResult(
      json: {
        'answer': insufficient ? '' : 'Grounded answer',
        'citationIds': insufficient
            ? []
            : [
                if (forged)
                  const Uuid().v4()
                else if (citeAll)
                  ...context.map((c) => c.id)
                else
                  context.first.id,
              ],
        'insufficientEvidence': insufficient,
      },
      inputTokens: 40,
      outputTokens: 8,
    );
  }

  @override
  Future<NotebookGenerationResult> generateStructured({
    required String instructions,
    required String question,
    required List<NotebookContextChunk> context,
    Map<String, Object?>? schema,
    int maxOutputTokens = 1200,
  }) async {
    final actions = (schema!['properties'] as Map)['action'] as Map;
    final canSearch = (actions['enum'] as List).contains('search');
    if (canSearch) {
      checks++;
      await duringAssessment?.call();
      if (refinedQueries.isNotEmpty) {
        return NotebookGenerationResult(
          json: {
            'action': 'search',
            'answer': '',
            'citationIds': <String>[],
            'queries': refinedQueries,
            'gap': 'Ranking details are missing.',
          },
          inputTokens: 40,
          outputTokens: 8,
        );
      }
    }
    final result = await generate(
      instructions: instructions,
      question: question,
      context: context,
    );
    return NotebookGenerationResult(
      json: {
        ...(Map<String, Object?>.from(result.json)
          ..remove('insufficientEvidence')),
        'action': 'answer',
        'queries': <String>[],
        'gap': '',
      },
      inputTokens: result.inputTokens,
      outputTokens: result.outputTokens,
    );
  }
}

class StudioProvider extends OpenAiNotebookProvider {
  StudioProvider() : super(apiKey: 'unused', generationModel: 'fixture');
  bool forged = false, insufficient = false, unavailable = false;
  String kind = 'flashcards';
  final languages = <String>[];
  Future<void> Function()? duringGeneration;

  @override
  Future<NotebookGenerationResult> generateStructured({
    required String instructions,
    required String question,
    required List<NotebookContextChunk> context,
    Map<String, Object?>? schema,
    int maxOutputTokens = 1200,
  }) async {
    final uk = question.contains('Ukrainian');
    languages.add(uk ? 'uk' : 'en');
    await duringGeneration?.call();
    if (unavailable) throw const NotebookProviderException('rate_limited');
    final ids = [forged ? const Uuid().v4() : context.single.id];
    return NotebookGenerationResult(
      json: {
        'title': uk ? 'Навчальні матеріали' : 'Study materials',
        'insufficientEvidence': insufficient,
        if (kind == 'quiz')
          'items': [
            for (var i = 0; i < 8; i++)
              {
                'type': i < 6 ? 'multipleChoice' : 'shortAnswer',
                'prompt': 'Question $i',
                'options': i < 6
                    ? ['Evidence', 'Guess', 'Unrelated', 'Unclear']
                    : null,
                'correctIndex': i < 6 ? 0 : null,
                'answer': 'Evidence',
                'explanation': 'Retrieval finds relevant evidence.',
                'citationIds': ids,
              },
          ]
        else if (kind == 'audio')
          'sections': [
            for (var i = 0; i < 3; i++)
              {
                'text': uk
                    ? 'Розділ $i. Джерело містить докази.'
                    : 'Section $i. Retrieval finds evidence.',
                'citationIds': ids,
              },
          ]
        else
          'cards': [
            for (var i = 0; i < 12; i++)
              {
                'front': 'Запитання $i',
                'back': 'Пошук знаходить відповідні докази.',
                'citationIds': ids,
              },
          ],
      },
      inputTokens: 40,
      outputTokens: 8,
    );
  }
}

/// Deterministic PCM fixture. The integration test runs the real MP3 encoder.
Uint8List studioWav() {
  const sampleRate = 8000;
  const bytes = sampleRate * 2 * 43;
  final data = ByteData(bytes + 44);
  void tag(int offset, String value) {
    for (final (i, unit) in value.codeUnits.indexed) {
      data.setUint8(offset + i, unit);
    }
  }

  tag(0, 'RIFF');
  tag(8, 'WAVE');
  tag(12, 'fmt ');
  tag(36, 'data');
  data
    ..setUint32(4, bytes + 36, Endian.little)
    ..setUint32(16, 16, Endian.little)
    ..setUint16(20, 1, Endian.little)
    ..setUint16(22, 1, Endian.little)
    ..setUint32(24, sampleRate, Endian.little)
    ..setUint32(28, sampleRate * 2, Endian.little)
    ..setUint16(32, 2, Endian.little)
    ..setUint16(34, 16, Endian.little)
    ..setUint32(40, bytes, Endian.little);
  return data.buffer.asUint8List();
}

void main() {
  withServerpod(
    'Private notebook chat execution',
    (builder, endpoints) {
      late Session session;
      late ChatProvider provider;
      late NotebookChatWorker worker;
      setUp(() async {
        session = builder.build();
        addTearDown(session.close);
        provider = ChatProvider();
        worker = NotebookChatWorker(
          provider: provider,
          embeddingSpace: 'test-chat-v1',
          embeddingMicrosPerMillionTokens: 1000000,
          generationInputMicrosPerMillionTokens: 1000000,
          generationOutputMicrosPerMillionTokens: 1000000,
        );
      });
      Future<
        ({
          NotebookJobRecord job,
          NotebookRecord notebook,
          NotebookSourceRecord source,
          CourseActivityRecord material,
          CourseMembership membership,
          NotebookAssessmentConfigRecord config,
        })
      >
      fixture({
        String space = 'test-chat-v1',
        String? studioKind,
        String language = 'en',
      }) async {
        final user = await AuthUser.db.insertRow(
          session,
          AuthUser(scopeNames: <String>{}, blocked: false),
        );
        await AccountAccess.db.insertRow(
          session,
          AccountAccess(authUserId: user.id!),
        );
        final course = await CourseRecord.db.insertRow(
          session,
          CourseRecord(title: 'Test data'),
        );
        final membership = await CourseMembership.db.insertRow(
          session,
          CourseMembership(
            courseId: course.id!,
            authUserId: user.id!,
            role: 'student',
          ),
        );
        final section = await CourseSectionRecord.db.insertRow(
          session,
          CourseSectionRecord(
            courseId: course.id!,
            title: 'Test data',
            sortOrder: 0,
            published: true,
          ),
        );
        final test = await CourseActivityRecord.db.insertRow(
          session,
          CourseActivityRecord(
            sectionId: section.id!,
            title: 'Test data',
            kind: 'test',
            sortOrder: 1,
            published: true,
            assessment: CourseAssessmentInfo(instructions: 'Prepare'),
          ),
        );
        final material = await CourseActivityRecord.db.insertRow(
          session,
          CourseActivityRecord(
            sectionId: section.id!,
            title: 'Study notes',
            kind: 'file',
            sortOrder: 0,
            published: true,
            storageId: 'private',
            storagePath: 'chat/${course.id}',
            file: CourseFileInfo(
              fileName: 'notes.txt',
              mimeType: 'text/plain',
              sizeBytes: 42,
              checksum: 'v1',
            ),
          ),
        );
        final config = await NotebookAssessmentConfigRecord.db.insertRow(
          session,
          NotebookAssessmentConfigRecord(
            courseId: course.id!,
            assessmentActivityId: test.id!,
            teacherUserId: user.id!,
            allowedFormats: ['txt'],
          ),
        );
        await NotebookAssessmentMaterialRecord.db.insertRow(
          session,
          NotebookAssessmentMaterialRecord(
            configId: config.id!,
            activityId: material.id!,
            sortOrder: 0,
          ),
        );
        final notebook = await NotebookRecord.db.insertRow(
          session,
          NotebookRecord(
            courseId: course.id!,
            assessmentActivityId: test.id!,
            ownerUserId: user.id!,
          ),
        );
        final source = await NotebookSourceRecord.db.insertRow(
          session,
          NotebookSourceRecord(
            courseId: course.id!,
            activityId: material.id!,
            fileName: 'notes.txt',
            format: 'txt',
            storageId: 'private',
            storagePath: material.storagePath!,
            status: 'ready',
            currentVersion: 1,
          ),
        );
        final version = await NotebookSourceVersionRecord.db.insertRow(
          session,
          NotebookSourceVersionRecord(
            sourceId: source.id!,
            version: 1,
            checksum: 'v1',
            title: 'Study notes',
            extractedText: 'Retrieval finds relevant evidence.',
            status: 'ready',
            embeddingSpace: space,
          ),
        );
        await NotebookChunkRecord.db.insertRow(
          session,
          NotebookChunkRecord(
            sourceId: source.id!,
            sourceVersionId: version.id!,
            blockId: 'block-1',
            locationLabel: 'Paragraph 1',
            content: 'Retrieval finds relevant evidence.',
            embedding: Vector(List.filled(1536, 0.1)),
          ),
        );
        final job = await NotebookJobRecord.db.insertRow(
          session,
          NotebookJobRecord(
            ownerUserId: user.id!,
            notebookId: notebook.id!,
            jobType: studioKind == null ? 'chat' : 'studio',
            requestKey: const Uuid().v4(),
            privatePayload: jsonEncode({
              'question': 'How does retrieval work?',
              'sourceIds': [source.id.toString()],
              'sourceVersions': {source.id.toString(): 1},
              'configRevision': config.revision,
              'kind': ?studioKind,
              if (studioKind != null) 'language': language,
            }),
          ),
        );
        return (
          job: job,
          notebook: notebook,
          source: source,
          material: material,
          membership: membership,
          config: config,
        );
      }

      Future<NotebookJobRecord> stored(NotebookJobRecord job) async =>
          (await NotebookJobRecord.db.findById(session, job.id!))!;
      Future<List<NotebookTurnRecord>> turns(NotebookRecord notebook) =>
          NotebookTurnRecord.db.find(
            session,
            where: (t) => t.notebookId.equals(notebook.id),
            orderBy: (t) => t.turnIndex,
          );

      NotebookStudioWorker studio(
        StudioProvider provider, {
        NotebookNarration? narrate,
      }) {
        addTearDown(provider.close);
        return NotebookStudioWorker(
          provider: provider,
          embeddingSpace: 'test-chat-v1',
          embeddingMicrosPerMillionTokens: 1000000,
          generationInputMicrosPerMillionTokens: 1000000,
          generationOutputMicrosPerMillionTokens: 1000000,
          audioReservationMicros: 500000,
          narrate:
              narrate ??
              (_, _) async => throw StateError('Unexpected speech call'),
        );
      }

      test(
        'Studio publishes a mixed quiz and Ukrainian flashcards once and settles budget',
        () async {
          final quiz = await fixture(studioKind: 'quiz');
          final cards = await fixture(studioKind: 'flashcards', language: 'uk');
          final provider = StudioProvider()..kind = 'quiz';
          final worker = studio(provider);
          expect(await worker.runOnce(session), isTrue);
          provider.kind = 'flashcards';
          expect(await worker.runOnce(session), isTrue);
          expect(await worker.runOnce(session), isFalse);
          expect(provider.languages, ['en', 'uk']);
          for (final job in [quiz.job, cards.job]) {
            expect((await stored(job)).status, 'complete');
            final artifact = (await NotebookArtifactRecord.db.find(
              session,
              where: (t) => t.jobId.equals(job.id),
            )).single;
            final body = jsonDecode(artifact.contentJson) as Map;
            final items = (body['items'] ?? body['cards']) as List;
            expect(items, hasLength(artifact.kind == 'quiz' ? 8 : 12));
            if (artifact.kind == 'quiz') {
              expect(
                items.where((row) => row['type'] == 'shortAnswer'),
                hasLength(2),
              );
            }
            expect(
              await turns(
                job.id == quiz.job.id ? quiz.notebook : cards.notebook,
              ),
              isEmpty,
            );
          }
          final usage = await NotebookUsageMonthRecord.db.findFirstRow(session);
          expect(usage!.reservedMicros, 0);
          expect(usage.spentMicros, 96);
        },
      );

      test(
        'Studio refuses invented citations and evidence changed during generation',
        () async {
          final forged = await fixture(studioKind: 'flashcards');
          final changed = await fixture(studioKind: 'flashcards');
          final empty = await fixture(studioKind: 'flashcards');
          final provider = StudioProvider()..forged = true;
          final worker = studio(provider);
          await worker.runOnce(session);
          expect((await stored(forged.job)).failureCode, 'invalid_response');
          provider.forged = false;
          provider.duringGeneration = () async {
            await NotebookSourceRecord.db.updateRow(
              session,
              changed.source.copyWith(currentVersion: 2),
            );
          };
          await worker.runOnce(session);
          expect((await stored(changed.job)).failureCode, 'sources_changed');
          provider.duringGeneration = null;
          provider.insufficient = true;
          await worker.runOnce(session);
          expect(
            (await stored(empty.job)).failureCode,
            'insufficient_evidence',
          );
          expect(
            await NotebookArtifactRecord.db.find(
              session,
              where: (t) => t.jobId.inSet({
                forged.job.id!,
                changed.job.id!,
                empty.job.id!,
              }),
            ),
            isEmpty,
          );
          expect(
            (await NotebookUsageMonthRecord.db.findFirstRow(
              session,
            ))!.reservedMicros,
            0,
          );
        },
      );

      test(
        'Studio retries provider failures and reclaims an abandoned audio lease',
        () async {
          final f = await fixture(studioKind: 'audio', language: 'uk');
          final provider = StudioProvider()
            ..kind = 'audio'
            ..unavailable = true;
          var narration = 0;
          final worker = studio(
            provider,
            narrate: (script, language) async {
              narration++;
              expect(language, 'uk');
              return (wav: studioWav(), transcript: script);
            },
          );
          await worker.runOnce(session);
          var job = await stored(f.job);
          expect(job.status, 'queued');
          expect(job.failureCode, 'rate_limited');
          final lease = const Uuid().v4();
          final abandoned = 'notebook-studio/${job.id}/$lease.mp3';
          await session.storage.storeFile(
            storageId: 'private',
            path: abandoned,
            byteData: ByteData(1),
          );
          await NotebookJobRecord.db.updateRow(
            session,
            job.copyWith(
              status: 'processing',
              leaseToken: lease,
              attempts: 2,
              leaseExpiresAt: DateTime.now().toUtc().subtract(
                const Duration(minutes: 1),
              ),
            ),
          );
          provider.unavailable = false;
          await worker.runOnce(session);
          job = await stored(f.job);
          expect(job.status, 'complete', reason: job.failureCode);
          expect(narration, 3);
          expect(
            await session.storage.fileExists(
              storageId: 'private',
              path: abandoned,
            ),
            isFalse,
          );
          final artifact = (await NotebookArtifactRecord.db.find(
            session,
            where: (t) => t.jobId.equals(job.id),
          )).single;
          expect(artifact.language, 'uk');
          expect(artifact.audioStoragePath, isNotNull);
          expect(
            await session.storage.fileExists(
              storageId: 'private',
              path: artifact.audioStoragePath!,
            ),
            isTrue,
          );
          expect(
            (jsonDecode(artifact.contentJson) as Map)['transcript'],
            contains('Розділ 2'),
          );
        },
      );

      test(
        'live PostgreSQL claim-through-commit RAG comparison',
        () async {
          final env = Platform.environment;
          int configured(String key) => int.parse(env[key]!);
          final embeddingPrice = configured(
            'NOTEBOOK_EMBEDDING_MICROS_PER_MILLION_TOKENS',
          );
          final inputPrice = configured(
            'NOTEBOOK_INPUT_MICROS_PER_MILLION_TOKENS',
          );
          final outputPrice = configured(
            'NOTEBOOK_OUTPUT_MICROS_PER_MILLION_TOKENS',
          );
          final cap = configured('NOTEBOOK_EVALUATION_CAP_MICROS');
          final delegate = OpenAiNotebookProvider(
            apiKey: env['OPENAI_API_KEY']!,
            generationModel: env['NOTEBOOK_GENERATION_MODEL']!,
            reasoningEffort: env['NOTEBOOK_REASONING_EFFORT'],
          );
          addTearDown(delegate.close);
          final metered = EvaluationMeteredProvider(
            delegate,
            embeddingPrice,
            inputPrice,
            outputPrice,
          );
          final corpus =
              jsonDecode(
                    await File(
                      'test/fixtures/agentic_rag/v1.json',
                    ).readAsString(),
                  )
                  as Map;
          await verifyFrozenEvaluationInputs();
          final passages = corpus['chunks'] as List;
          final corpusAllowance =
              utf8.encode(jsonEncode(passages)).length + 1024;
          if ((corpusAllowance * embeddingPrice + 999999) ~/ 1000000 > cap) {
            fail('Database indexing cap exhausted');
          }
          late NotebookEmbeddingBatch indexed;
          var indexingCost = 0;
          var corpusUnknown =
              (corpusAllowance * embeddingPrice + 999999) ~/ 1000000;
          final rows = <Map<String, Object?>>[];
          var unknown = 0;
          final report = File(
            env['NOTEBOOK_DATABASE_EVALUATION_REPORT'] ??
                '/tmp/poodle-rag-database.json',
          );
          final schedule = <Map<String, Object?>>[
            for (final size in [14, 140])
              for (final (caseIndex, c) in (corpus['cases'] as List).indexed)
                for (final path
                    in caseIndex.isEven
                        ? ['control', 'optimized']
                        : ['optimized', 'control'])
                  {
                    'path': path,
                    'caseId': c['id'],
                    'category': c['category'],
                    'language': c['language'],
                    'selectedSourceCount': 1,
                    'selectedChunkCount': size,
                  },
          ];
          Map<String, Object?>? activeAttempt;
          List<Map<String, Object?>> reportRows() => [
            ...rows,
            ?activeAttempt,
            for (final pending in schedule.skip(
              rows.length + (activeAttempt == null ? 0 : 1),
            ))
              {
                ...pending,
                'notRun': true,
                'failed': true,
                'failureCode': 'not_run',
              },
          ];
          Future<void> saveSnapshot() => writeEvaluationReport(report, {
            'status': 'incomplete',
            'passed': false,
            'scheduled': 96,
            'executed': rows.length,
            'startedOutcomes': rows.length + (activeAttempt == null ? 0 : 1),
            'corpusEmbeddingCostMicros': indexingCost,
            'unknownUsageAllowanceMicros':
                unknown +
                corpusUnknown +
                (activeAttempt?['unknownUsageAllowanceMicros'] as int? ?? 0),
            'results': reportRows(),
            'teacherReview': 'deferred',
          });
          try {
            await saveSnapshot();
            indexed = await metered.embed([
              for (final c in passages) c['text'] as String,
            ]);
            indexingCost = metered.micros;
            corpusUnknown = 0;
            for (final copies in [1, 10]) {
              final f = await fixture();
              await NotebookJobRecord.db.updateRow(
                session,
                f.job.copyWith(status: 'failed'),
              );
              final version = (await NotebookSourceVersionRecord.db
                  .findFirstRow(
                    session,
                    where: (t) => t.sourceId.equals(f.source.id),
                  ))!;
              await NotebookChunkRecord.db.deleteWhere(
                session,
                where: (t) => t.sourceId.equals(f.source.id),
              );
              await NotebookChunkRecord.db.insert(session, [
                for (var copy = 0; copy < copies; copy++)
                  for (var i = 0; i < passages.length; i++)
                    NotebookChunkRecord(
                      sourceId: f.source.id!,
                      sourceVersionId: version.id!,
                      blockId: '${passages[i]['id']}-$copy',
                      locationLabel: '${passages[i]['location']} (copy $copy)',
                      content: passages[i]['text'] as String,
                      embedding: Vector(indexed.vectors[i]),
                    ),
              ]);
              for (final (caseIndex, c) in (corpus['cases'] as List).indexed) {
                for (final path
                    in caseIndex.isEven
                        ? ['control', 'optimized']
                        : ['optimized', 'control']) {
                  final subject = path == 'control'
                      ? DatabaseControlWorker(
                          provider: metered,
                          embeddingSpace: 'test-chat-v1',
                          embeddingMicrosPerMillionTokens: embeddingPrice,
                          generationInputMicrosPerMillionTokens: inputPrice,
                          generationOutputMicrosPerMillionTokens: outputPrice,
                        )
                      : NotebookChatWorker(
                          provider: metered,
                          embeddingSpace: 'test-chat-v1',
                          embeddingMicrosPerMillionTokens: embeddingPrice,
                          generationInputMicrosPerMillionTokens: inputPrice,
                          generationOutputMicrosPerMillionTokens: outputPrice,
                        );
                  final reservation = subject.createAgent().reservationMicros(
                    c['question'] as String,
                  );
                  if (metered.micros + unknown + reservation > cap) {
                    fail('Database comparison cap exhausted');
                  }
                  activeAttempt = {
                    ...schedule[rows.length],
                    'notRun': false,
                    'failed': true,
                    'incompleteAttempt': true,
                    'failureCode': 'incomplete_attempt',
                    'unknownUsageAllowanceMicros': reservation,
                  };
                  await saveSnapshot();
                  final payload = Map<String, Object?>.from(
                    jsonDecode(f.job.privatePayload!) as Map,
                  )..['question'] = c['question'];
                  final job = await NotebookJobRecord.db.insertRow(
                    session,
                    NotebookJobRecord(
                      ownerUserId: f.job.ownerUserId,
                      notebookId: f.notebook.id,
                      jobType: 'chat',
                      requestKey: const Uuid().v4(),
                      privatePayload: jsonEncode(payload),
                    ),
                  );
                  final queued = Stopwatch()..start();
                  final watch = Stopwatch()..start();
                  final claimed = await subject.claim(session);
                  final claimMicros = watch.elapsedMicroseconds;
                  final startCost = metered.micros;
                  final operationStart = metered.operations.length;
                  if (claimed == null || claimed.id != job.id) {
                    fail('Database comparison claim mismatch');
                  }
                  await subject.process(session, claimed);
                  metered.sealAttempt();
                  watch.stop();
                  queued.stop();
                  final done = await stored(job);
                  final saved = await turns(f.notebook);
                  final complete = done.status == 'complete';
                  if (!complete) unknown += reservation;
                  activeAttempt = null;
                  rows.add({
                    'path': path,
                    'caseId': c['id'],
                    'category': c['category'],
                    'language': c['language'],
                    'selectedSourceCount': 1,
                    'selectedChunkCount': passages.length * copies,
                    'latencyMs': watch.elapsedMicroseconds / 1000,
                    'claimMicros': claimMicros,
                    'queuedToCommitMicros': queued.elapsedMicroseconds,
                    'failed': !complete,
                    'failureCode': complete
                        ? null
                        : evaluationFailureCode(
                            NotebookIngestionException(
                              done.failureCode ?? 'evaluation_failed',
                            ),
                          ),
                    'providerCostMicros': metered.micros - startCost,
                    'unknownUsageAllowanceMicros': complete ? 0 : reservation,
                    'inputTokens': metered.operations
                        .skip(operationStart)
                        .fold<int>(
                          0,
                          (n, op) => n + (op['inputTokens'] as int? ?? 0),
                        ),
                    'outputTokens': metered.operations
                        .skip(operationStart)
                        .fold<int>(
                          0,
                          (n, op) => n + (op['outputTokens'] as int? ?? 0),
                        ),
                    'operations': metered.operations
                        .skip(operationStart)
                        .toList(),
                    'workerStageMicros': subject.processingTimings,
                    'citationValidity':
                        complete &&
                        (saved.last.insufficientEvidence ||
                            (jsonDecode(saved.last.citationsJson) as List)
                                .isNotEmpty),
                  });
                  await saveSnapshot();
                }
              }
            }
          } finally {
            final all = reportRows();
            final summary = summarizeEvaluation(all);
            final control = summary['control'] as Map,
                candidate = summary['optimized'] as Map;
            final complete =
                rows.length == 96 && rows.every((r) => r['failed'] == false);
            bool noRegression(String key) =>
                candidate[key] is num &&
                control[key] is num &&
                (candidate[key] as num) <= (control[key] as num);
            final sizeSummaries = {
              for (final size in [14, 140])
                '$size': summarizeEvaluation(
                  all.where((r) => r['selectedChunkCount'] == size).toList(),
                ),
            };
            final sizesPass = sizeSummaries.values.every((summaries) {
              final a = summaries['control'] as Map,
                  b = summaries['optimized'] as Map;
              return a['scheduled'] == 24 &&
                  b['scheduled'] == 24 &&
                  b['p50Ms'] is num &&
                  a['p50Ms'] is num &&
                  b['p95Ms'] is num &&
                  a['p95Ms'] is num &&
                  (b['p50Ms'] as num) <= (a['p50Ms'] as num) &&
                  (b['p95Ms'] as num) <= (a['p95Ms'] as num);
            });
            final passed =
                complete &&
                sizesPass &&
                noRegression('p50Ms') &&
                noRegression('p95Ms');
            final candidateFingerprint = await evaluationCandidateFingerprint();
            await writeEvaluationReport(report, {
              'status': rows.length != 96
                  ? 'incomplete'
                  : complete
                  ? 'completed'
                  : 'completed_with_failures',
              'passed': passed,
              'scheduled': 96,
              'executed': rows.length,
              'startedOutcomes': rows.length + (activeAttempt == null ? 0 : 1),
              'candidateSha256': candidateFingerprint.sha256,
              'candidateFilesSha256': candidateFingerprint.files,
              'controlSha256': frozenControlHash,
              'fixtureSha256': frozenFixtureHash,
              'model': delegate.generationModel,
              'reasoningEffort': delegate.reasoningEffort,
              'prices': {
                'embedding': embeddingPrice,
                'input': inputPrice,
                'output': outputPrice,
              },
              'timingBoundaries':
                  'claim call through committed process return; polling absent; immediate claim, no production queue load; post-commit inspection excluded',
              'corpusEmbeddingCostMicros': indexingCost,
              'unknownUsageAllowanceMicros':
                  unknown +
                  corpusUnknown +
                  (activeAttempt?['unknownUsageAllowanceMicros'] as int? ?? 0),
              'bySelectedChunkCount': sizeSummaries,
              'summary': summary,
              'results': all,
              'teacherReview': 'deferred',
            });
            expect(
              passed,
              true,
              reason:
                  'Database comparison must complete without median/p95 regression',
            );
          }
        },
        skip: Platform.environment['NOTEBOOK_LIVE_DATABASE_EVALUATION'] != '1'
            ? 'Explicit paid database evaluation opt-in required'
            : false,
        timeout: const Timeout(Duration(minutes: 30)),
      );

      for (final timeout in [true, false]) {
        test(
          'late or unexpected provider completion retains conservative settlement ($timeout)',
          () async {
            final f = await fixture();
            provider.duringGeneration = () async {
              if (timeout) throw TimeoutException('private');
              throw StateError('private');
            };
            await worker.runOnce(session);
            expect(
              (await stored(f.job)).failureCode,
              timeout ? 'timeout' : 'chat_failed',
            );
            expect((await stored(f.job)).status, 'queued');
            expect(await turns(f.notebook), isEmpty);
            expect(
              (await NotebookUsageMonthRecord.db.findFirstRow(
                session,
              ))!.reservedMicros,
              0,
            );
          },
        );
      }
      test(
        'hybrid retrieval persists two private turns with server-owned citations and settles budget',
        () async {
          final f = await fixture();
          // A different course's equally similar content must never reach the provider.
          final other = await fixture();
          await NotebookJobRecord.db.updateRow(
            session,
            other.job.copyWith(status: 'failed'),
          );
          final priorSpent =
              (await NotebookUsageMonthRecord.db.findFirstRow(
                session,
              ))?.spentMicros ??
              0;
          await worker.runOnce(session);
          expect((await stored(f.job)).status, 'complete');
          final saved = await turns(f.notebook);
          expect(saved.map((t) => t.role), ['user', 'assistant']);
          expect(saved.last.content, 'Grounded answer');
          expect(
            worker.processingTimings.keys,
            containsAll(['authorization', 'retrieval', 'persistence']),
          );
          expect(provider.generations, 1);
          final citation =
              (jsonDecode(saved.last.citationsJson) as List).single as Map;
          expect(citation['sourceId'], f.source.id.toString());
          expect(citation['title'], 'Study notes');
          expect(provider.evidence, hasLength(1));
          final usage = await NotebookUsageMonthRecord.db.findFirstRow(session);
          expect(usage!.reservedMicros, 0);
          expect(usage.spentMicros - priorSpent, 52);
          expect(await worker.runOnce(session), false);
          expect(await turns(f.notebook), hasLength(2));
        },
      );
      test(
        'follow-up retrieval resolves a new passage in the same selected version',
        () async {
          final f = await fixture();
          final version = (await NotebookSourceVersionRecord.db.findFirstRow(
            session,
            where: (t) => t.sourceId.equals(f.source.id),
          ))!;
          for (var i = 0; i < 8; i++) {
            await NotebookChunkRecord.db.insertRow(
              session,
              NotebookChunkRecord(
                sourceId: f.source.id!,
                sourceVersionId: version.id!,
                blockId: 'filler-$i',
                locationLabel: 'Paragraph ${i + 2}',
                content: 'Retrieval finds evidence $i.',
                embedding: Vector(List.filled(1536, 0.1)),
              ),
            );
          }
          final target = await NotebookChunkRecord.db.insertRow(
            session,
            NotebookChunkRecord(
              sourceId: f.source.id!,
              sourceVersionId: version.id!,
              blockId: 'ranking',
              locationLabel: 'Page 7',
              pageNumber: 7,
              content: 'Ranking orders the evidence.',
              embedding: Vector(List.filled(1536, -0.1)),
            ),
          );
          provider.refinedQueries = ['ranking'];
          provider.citeAll = true;
          await worker.runOnce(session);
          expect((await stored(f.job)).status, 'complete');
          expect(provider.searches, ['How does retrieval work?', 'ranking']);
          expect(provider.evidence, hasLength(8));
          expect(
            provider.evidence.map((c) => c.id),
            contains(target.id.toString()),
          );
          final saved = await turns(f.notebook);
          final citations = jsonDecode(saved.last.citationsJson) as List;
          final citation = citations.cast<Map>().singleWhere(
            (c) => c['chunkId'] == target.id.toString(),
          );
          expect(citation['locationLabel'], 'Page 7');
          expect(citation['sourceVersionId'], version.id.toString());
          final passage = await NotebookChunkRecord.db.findById(
            session,
            UuidValue.withValidation(citation['chunkId'] as String),
          );
          expect(passage!.content, 'Ranking orders the evidence.');
          expect(
            (await NotebookUsageMonthRecord.db.findFirstRow(
              session,
            ))!.reservedMicros,
            0,
          );
        },
      );
      for (final change in [
        'membership',
        'selection',
        'version',
        'config',
        'publication',
      ]) {
        test(
          '$change change between passes stops retrieval and persistence',
          () async {
            final f = await fixture();
            provider.refinedQueries = ['ranking'];
            provider.duringAssessment = () async {
              switch (change) {
                case 'membership':
                  await CourseMembership.db.updateRow(
                    session,
                    f.membership.copyWith(active: false),
                  );
                case 'selection':
                  await NotebookSourceSelectionRecord.db.insertRow(
                    session,
                    NotebookSourceSelectionRecord(
                      notebookId: f.notebook.id!,
                      sourceId: f.source.id!,
                      selected: false,
                      selectedVersion: 1,
                    ),
                  );
                case 'version':
                  await NotebookSourceRecord.db.updateRow(
                    session,
                    f.source.copyWith(currentVersion: 2),
                  );
                case 'config':
                  await NotebookAssessmentConfigRecord.db.updateRow(
                    session,
                    f.config.copyWith(revision: f.config.revision + 1),
                  );
                case 'publication':
                  await CourseActivityRecord.db.updateRow(
                    session,
                    f.material.copyWith(published: false),
                  );
              }
            };
            await worker.runOnce(session);
            expect((await stored(f.job)).status, 'failed');
            expect(
              (await stored(f.job)).failureCode,
              change == 'membership' ? 'unavailable' : 'sources_changed',
            );
            expect(provider.searches, ['How does retrieval work?']);
            expect(await turns(f.notebook), isEmpty);
            expect(
              (await NotebookUsageMonthRecord.db.findFirstRow(
                session,
              ))!.reservedMicros,
              0,
            );
          },
        );
      }
      test('unselected private text never reaches either pass', () async {
        final f = await fixture();
        final privateSource = await NotebookSourceRecord.db.insertRow(
          session,
          NotebookSourceRecord(
            courseId: f.source.courseId,
            ownerUserId: f.notebook.ownerUserId,
            notebookId: f.notebook.id,
            fileName: 'unselected.txt',
            format: 'txt',
            storageId: 'private',
            storagePath: 'not-selected',
            status: 'ready',
            currentVersion: 1,
          ),
        );
        final version = await NotebookSourceVersionRecord.db.insertRow(
          session,
          NotebookSourceVersionRecord(
            sourceId: privateSource.id!,
            version: 1,
            checksum: 'v1',
            title: 'Private unselected',
            extractedText: 'ranking private-secret',
            status: 'ready',
            embeddingSpace: 'test-chat-v1',
          ),
        );
        await NotebookChunkRecord.db.insertRow(
          session,
          NotebookChunkRecord(
            sourceId: privateSource.id!,
            sourceVersionId: version.id!,
            blockId: 'secret',
            content: 'ranking private-secret',
            embedding: Vector(List.filled(1536, 0.1)),
          ),
        );
        await NotebookSourceSelectionRecord.db.insertRow(
          session,
          NotebookSourceSelectionRecord(
            notebookId: f.notebook.id!,
            sourceId: privateSource.id!,
            selected: false,
            selectedVersion: 1,
          ),
        );
        provider.refinedQueries = ['ranking'];
        await worker.runOnce(session);
        expect((await stored(f.job)).status, 'complete');
        expect(provider.searches, ['How does retrieval work?', 'ranking']);
        expect(
          provider.evidence.any((c) => c.text.contains('private-secret')),
          false,
        );
      });
      test(
        'budget exhaustion blocks retrieval before any provider call',
        () async {
          final f = await fixture();
          final now = DateTime.now().toUtc();
          final usage = await NotebookUsageMonthRecord.db.findFirstRow(session);
          final row =
              usage ??
              await NotebookUsageMonthRecord.db.insertRow(
                session,
                NotebookUsageMonthRecord(
                  monthUtc: DateTime.utc(now.year, now.month),
                ),
              );
          await NotebookUsageMonthRecord.db.updateRow(
            session,
            row.copyWith(capMicros: 1),
          );
          try {
            await worker.runOnce(session);
            expect(
              (await stored(f.job)).failureCode,
              'monthly_budget_exceeded',
            );
            expect(provider.checks, 0);
            expect(provider.embeds, 0);
            expect(await turns(f.notebook), isEmpty);
          } finally {
            final current = (await NotebookUsageMonthRecord.db.findById(
              session,
              row.id!,
            ))!;
            await NotebookUsageMonthRecord.db.updateRow(
              session,
              current.copyWith(capMicros: row.capMicros),
            );
          }
        },
      );
      test(
        'passage changed between retrieval passes cannot persist old evidence',
        () async {
          final f = await fixture();
          provider.refinedQueries = ['ranking'];
          provider.duringAssessment = () async {
            final chunk = (await NotebookChunkRecord.db.findFirstRow(
              session,
              where: (t) => t.sourceId.equals(f.source.id),
            ))!;
            await NotebookChunkRecord.db.updateRow(
              session,
              chunk.copyWith(content: 'Changed passage.'),
            );
          };
          await worker.runOnce(session);
          expect((await stored(f.job)).failureCode, 'sources_changed');
          expect(await turns(f.notebook), isEmpty);
        },
      );
      test(
        'changed citation location during generation cannot persist',
        () async {
          final f = await fixture();
          provider.duringGeneration = () async {
            final chunk = (await NotebookChunkRecord.db.findFirstRow(
              session,
              where: (t) => t.sourceId.equals(f.source.id),
            ))!;
            await NotebookChunkRecord.db.updateRow(
              session,
              chunk.copyWith(locationLabel: 'Forged page'),
            );
          };
          await worker.runOnce(session);
          expect((await stored(f.job)).failureCode, 'sources_changed');
          expect(await turns(f.notebook), isEmpty);
        },
      );
      test(
        'an expired chat lease is recovered and the old owner cannot save',
        () async {
          final f = await fixture();
          final old = (await worker.claim(session))!;
          await NotebookJobRecord.db.updateRow(
            session,
            old.copyWith(
              leaseExpiresAt: DateTime.now().toUtc().subtract(
                const Duration(minutes: 1),
              ),
            ),
          );
          final recovered = (await worker.claim(session))!;
          expect(recovered.attempts, 2);
          await worker.process(session, old);
          expect(provider.checks, 0);
          await worker.process(session, recovered);
          await worker.process(session, recovered);
          expect((await stored(f.job)).status, 'complete');
          expect(await turns(f.notebook), hasLength(2));
          expect(provider.checks, 1);
        },
      );
      test(
        'forged citation fails permanently without saving an answer',
        () async {
          final f = await fixture();
          provider.forged = true;
          await worker.runOnce(session);
          expect((await stored(f.job)).failureCode, 'invalid_citations');
          expect((await stored(f.job)).status, 'failed');
          expect(await turns(f.notebook), isEmpty);
        },
      );
      test(
        'insufficient evidence replaces model text with server refusal',
        () async {
          final f = await fixture();
          provider.insufficient = true;
          await worker.runOnce(session);
          final saved = await turns(f.notebook);
          expect(saved.last.insufficientEvidence, true);
          expect(saved.last.content, contains('not contain enough'));
          expect(saved.last.citationsJson, '[]');
        },
      );
      test(
        'embedding spaces cannot be mixed even with identical dimensions',
        () async {
          final f = await fixture(space: 'different-provider');
          await worker.runOnce(session);
          expect((await stored(f.job)).failureCode, 'sources_changed');
          expect(provider.embeds, 0);
        },
      );
      test('revoked membership blocks provider access', () async {
        final f = await fixture();
        await CourseMembership.db.updateRow(
          session,
          f.membership.copyWith(active: false),
        );
        await worker.runOnce(session);
        expect((await stored(f.job)).failureCode, 'unavailable');
        expect(provider.embeds, 0);
      });
      test(
        'withdrawal during generation prevents saving either turn',
        () async {
          final f = await fixture();
          provider.duringGeneration = () async {
            await CourseActivityRecord.db.updateRow(
              session,
              f.material.copyWith(published: false),
            );
          };
          await worker.runOnce(session);
          expect((await stored(f.job)).failureCode, 'sources_changed');
          expect(await turns(f.notebook), isEmpty);
        },
      );
      test(
        'deselection before processing invalidates the queued snapshot',
        () async {
          final f = await fixture();
          await NotebookSourceSelectionRecord.db.insertRow(
            session,
            NotebookSourceSelectionRecord(
              notebookId: f.notebook.id!,
              sourceId: f.source.id!,
              selected: false,
              selectedVersion: 1,
            ),
          );
          await worker.runOnce(session);
          expect((await stored(f.job)).failureCode, 'sources_changed');
          expect(provider.embeds, 0);
        },
      );
      test(
        'provider throttling retries with durable backoff and releases reservation',
        () async {
          final f = await fixture();
          provider.unavailable = true;
          await worker.runOnce(session);
          final job = await stored(f.job);
          expect(job.status, 'queued');
          expect(job.failureCode, 'rate_limited');
          expect(job.leaseExpiresAt, isNotNull);
          expect(await worker.claim(session), isNull);
          // Prevent this intentionally delayed job from affecting later tests.
          await NotebookJobRecord.db.updateRow(
            session,
            job.copyWith(status: 'failed'),
          );
          expect(
            (await NotebookUsageMonthRecord.db.findFirstRow(
              session,
            ))!.reservedMicros,
            0,
          );
        },
      );
      for (final scenario in ['clean', 'unsafe', 'deleted', 'revoked']) {
        test(
          'private ingestion checks ownership and scanner before embeddings: $scenario',
          () async {
            final f = await fixture();
            final bytes = Uint8List.fromList(
              utf8.encode('Private study notes about retrieval.'),
            );
            final path =
                'notebook-uploads/${f.notebook.ownerUserId}/${f.notebook.id}/${f.source.id}.txt';
            await NotebookSourceRecord.db.updateRow(
              session,
              f.source.copyWith(
                ownerUserId: f.notebook.ownerUserId,
                notebookId: f.notebook.id,
                activityId: null,
                storagePath: path,
                status: 'queued',
                currentVersion: 1,
              ),
            );
            await NotebookJobRecord.db.updateRow(
              session,
              f.job.copyWith(
                jobType: 'ingest',
                sourceId: f.source.id,
                privatePayload: jsonEncode({
                  'checksum': sha256.convert(bytes).toString(),
                  'sizeBytes': bytes.length,
                  'storageId': 'private',
                  'storagePath': path,
                  'format': 'txt',
                }),
              ),
            );
            var scans = 0;
            final ingestion = NotebookIngestionWorker(
              provider: provider,
              embeddingSpace: 'test-chat-v1',
              embeddingMicrosPerMillionTokens: 1000000,
              readObject: (_, _, _) async => ByteData.sublistView(bytes),
              scanUpload: (_) async {
                scans++;
                if (scenario == 'unsafe') {
                  throw const NotebookIngestionException('unsafe_upload');
                }
                if (scenario == 'deleted') {
                  final source = (await NotebookSourceRecord.db.findById(
                    session,
                    f.source.id!,
                  ))!;
                  await NotebookSourceRecord.db.updateRow(
                    session,
                    source.copyWith(status: 'deleted'),
                  );
                }
                if (scenario == 'revoked') {
                  await CourseMembership.db.updateRow(
                    session,
                    f.membership.copyWith(active: false),
                  );
                }
              },
            );
            await ingestion.runOnce(session);
            expect(scans, 1);
            expect(provider.embeds, scenario == 'clean' ? 1 : 0);
            expect(
              (await stored(f.job)).status,
              scenario == 'clean' ? 'complete' : 'failed',
            );
            if (scenario == 'unsafe') {
              expect((await stored(f.job)).failureCode, 'unsafe_upload');
            }
          },
        );
      }
    },
    serverDirectory: Directory('../poodle_server').absolute,
    rollbackDatabase: RollbackDatabase.disabled,
  );
}
