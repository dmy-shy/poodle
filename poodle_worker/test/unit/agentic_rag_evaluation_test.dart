import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:poodle_server/notebook_worker.dart';
import 'package:poodle_worker/poodle_worker.dart';
import 'package:test/test.dart';
import '../../tool/evaluate_agentic_rag.dart';

class DelayedEmbeddingProvider extends OpenAiNotebookProvider {
  DelayedEmbeddingProvider()
    : super(apiKey: 'unused', generationModel: 'fixture');
  final completion = Completer<NotebookEmbeddingBatch>();
  @override
  Future<NotebookEmbeddingBatch> embed(List<String> texts) => completion.future;
}

class EvaluationProvider extends OpenAiNotebookProvider {
  EvaluationProvider() : super(apiKey: 'synthetic', generationModel: 'fixture');
  int generations = 0;
  int? failGeneration;
  @override
  Future<NotebookEmbeddingBatch> embed(List<String> texts) async =>
      NotebookEmbeddingBatch(
        vectors: [for (final _ in texts) List.filled(1536, 0.1)],
        inputTokens: texts.length,
      );
  @override
  Future<NotebookGenerationResult> generateStructured({
    required String instructions,
    required String question,
    required List<NotebookContextChunk> context,
    Map<String, Object?>? schema,
    int maxOutputTokens = 1200,
  }) async {
    if (++generations == failGeneration) {
      throw const NotebookProviderException('provider_unavailable');
    }
    final properties = schema?['properties'] as Map?;
    final Map<String, Object?> json;
    if (properties?.containsKey('parts') == true) {
      json = {
        'parts': ['the question'],
        'queries': ['a focused query'],
      };
    } else if (properties?.containsKey('coverage') == true) {
      json = {
        'coverage': ['supported'],
        'queries': <String>[],
      };
    } else {
      final fixture =
          jsonDecode(
                File('test/fixtures/agentic_rag/v1.json').readAsStringSync(),
              )
              as Map;
      final c = (fixture['cases'] as List)
          .cast<Map>()
          .where((c) => c['question'] == question)
          .firstOrNull;
      final insufficient = c?['expectedInsufficient'] == true;
      json = {
        'answer': insufficient ? '' : 'Synthetic supported answer.',
        'citationIds': insufficient ? <String>[] : [context.first.id],
        if (properties?.containsKey('action') == true) ...{
          'action': 'answer',
          'queries': <String>[],
          'gap': '',
        } else
          'insufficientEvidence': insufficient,
      };
    }
    return NotebookGenerationResult(
      json: json,
      inputTokens: 10,
      outputTokens: 10,
    );
  }
}

class HoldingEvaluationProvider extends EvaluationProvider {
  final started = Completer<void>();
  final release = Completer<void>();
  @override
  Future<NotebookGenerationResult> generateStructured({
    required String instructions,
    required String question,
    required List<NotebookContextChunk> context,
    Map<String, Object?>? schema,
    int maxOutputTokens = 1200,
  }) async {
    if (!started.isCompleted) {
      started.complete();
      await release.future;
    }
    return super.generateStructured(
      instructions: instructions,
      question: question,
      context: context,
      schema: schema,
      maxOutputTokens: maxOutputTokens,
    );
  }
}

class HoldingCorpusProvider extends EvaluationProvider {
  final started = Completer<void>();
  final release = Completer<void>();
  @override
  Future<NotebookEmbeddingBatch> embed(List<String> texts) async {
    if (!started.isCompleted) {
      started.complete();
      await release.future;
    }
    return super.embed(texts);
  }
}

void main() {
  late Directory reportsDirectory;
  late Map<String, String> environment;
  setUp(() async {
    reportsDirectory = await Directory.systemTemp.createTemp(
      'poodle-rag-report-',
    );
    environment = {
      'NOTEBOOK_LIVE_EVALUATION': '1',
      'OPENAI_API_KEY': 'synthetic',
      'NOTEBOOK_GENERATION_MODEL': 'fixture',
      'NOTEBOOK_EVALUATION_RUN_INDEX': '1',
      'NOTEBOOK_EMBEDDING_MICROS_PER_MILLION_TOKENS': '1000',
      'NOTEBOOK_INPUT_MICROS_PER_MILLION_TOKENS': '1000',
      'NOTEBOOK_OUTPUT_MICROS_PER_MILLION_TOKENS': '1000',
      'NOTEBOOK_EVALUATION_CAP_MICROS': '1000000',
      'NOTEBOOK_EVALUATION_REPORT': '${reportsDirectory.path}/report.json',
    };
    exitCode = 0;
    addTearDown(() async {
      exitCode = 0;
      await reportsDirectory.delete(recursive: true);
    });
  });
  test(
    'candidate provenance covers every extracted file and new RAG components',
    () async {
      const paths = [
        'lib/src/jobs/notebook_pricing.dart',
        'lib/src/jobs/notebook_rag/evidence.dart',
        'lib/src/jobs/notebook_rag/execution.dart',
        'lib/src/jobs/notebook_rag/limits.dart',
        'lib/src/jobs/notebook_rag/model_client.dart',
        'lib/src/jobs/notebook_rag/protocol.dart',
        'lib/src/jobs/notebook_rag_agent.dart',
      ];
      final production = await evaluationCandidateFingerprint();
      expect(production.files.keys, paths);
      for (final path in paths) {
        final file = File('${reportsDirectory.path}/$path');
        await file.create(recursive: true);
        await file.writeAsString(path);
      }
      final initial = await evaluationCandidateFingerprint(
        root: reportsDirectory.path,
      );
      expect(
        (await evaluationCandidateFingerprint(
          root: reportsDirectory.path,
        )).sha256,
        initial.sha256,
      );
      var previous = initial.sha256;
      for (final path in paths) {
        await File(
          '${reportsDirectory.path}/$path',
        ).writeAsString('changed $path');
        final changed = await evaluationCandidateFingerprint(
          root: reportsDirectory.path,
        );
        expect(changed.sha256, isNot(previous), reason: path);
        previous = changed.sha256;
      }
      await File(
        '${reportsDirectory.path}/lib/src/jobs/notebook_rag/notes.txt',
      ).writeAsString('not source');
      expect(
        (await evaluationCandidateFingerprint(
          root: reportsDirectory.path,
        )).sha256,
        previous,
      );
      await File(
        '${reportsDirectory.path}/lib/src/jobs/notebook_rag/new_component.dart',
      ).writeAsString('new source');
      final added = await evaluationCandidateFingerprint(
        root: reportsDirectory.path,
      );
      expect(added.sha256, isNot(previous));
      expect(
        added.files,
        contains('lib/src/jobs/notebook_rag/new_component.dart'),
      );
    },
  );
  test(
    'CLI pooling uses saved comparable reports and rejects malformed input',
    () async {
      final reports = <String>[];
      for (var run = 1; run <= 5; run++) {
        final path = '${reportsDirectory.path}/run-$run.json';
        reports.add(path);
        await File(path).writeAsString(
          jsonEncode({
            'runIndex': run,
            'configuration': {'model': 'fixture'},
            'status': 'completed',
            'results': [
              for (final path in evaluationPaths)
                for (var i = 0; i < 24; i++)
                  {
                    'runIndex': run,
                    'caseId': '$i',
                    'path': path,
                    'failed': false,
                    'latencyMs': 1000,
                    'providerCostMicros': 1,
                    'citationValidity': true,
                    'unnecessaryRefusal': false,
                  },
            ],
          }),
        );
      }
      await evaluateAgenticRag([
        '--pool',
        ...reports,
      ], environment: environment);
      expect(exitCode, 0);
      final pooled =
          jsonDecode(
                await File(
                  environment['NOTEBOOK_EVALUATION_REPORT']!,
                ).readAsString(),
              )
              as Map;
      expect(pooled['passed'], true);
      expect(pooled['results'], hasLength(360));
      await evaluateAgenticRag([
        '--pool',
        'missing.json',
      ], environment: environment);
      expect(exitCode, 1);
    },
  );
  test('metered legacy generation settles input and output tokens', () async {
    final delegate = EvaluationProvider();
    addTearDown(delegate.close);
    final metered = EvaluationMeteredProvider(
      delegate,
      1000000,
      1000000,
      1000000,
    );
    await metered.generate(
      instructions: 'Use evidence.',
      question: 'Synthetic',
      context: [
        const NotebookContextChunk(
          id: 'one',
          location: 'P1',
          text: 'Evidence.',
        ),
      ],
    );
    expect(metered.inputTokens, 10);
    expect(metered.outputTokens, 10);
    expect(metered.micros, 20);
  });
  test(
    'in-flight work is saved with its full allowance before provider generation',
    () async {
      final provider = HoldingEvaluationProvider();
      final pending = evaluateAgenticRag(
        [],
        environment: environment,
        providerOverride: provider,
      );
      await provider.started.future;
      try {
        final file = File(environment['NOTEBOOK_EVALUATION_REPORT']!);
        expect(file.existsSync(), true);
        final report = jsonDecode(await file.readAsString()) as Map;
        expect(report['startedOutcomes'], 1);
        expect(report['executed'], 0);
        final active = (report['results'] as List)
            .where((r) => r['incompleteAttempt'] == true)
            .single;
        expect(active['unknownUsageAllowanceMicros'], greaterThan(0));
        expect(active['notRun'], false);
      } finally {
        provider.release.complete();
        await pending;
      }
    },
  );
  test(
    'corpus indexing allowance is durable before the embedding request',
    () async {
      final provider = HoldingCorpusProvider();
      final pending = evaluateAgenticRag(
        [],
        environment: environment,
        providerOverride: provider,
      );
      await provider.started.future;
      try {
        final file = File(environment['NOTEBOOK_EVALUATION_REPORT']!);
        expect(file.existsSync(), true);
        final report = jsonDecode(await file.readAsString()) as Map;
        expect(report['corpusUnknownUsageAllowanceMicros'], greaterThan(0));
        expect(report['startedOutcomes'], 0);
        expect(report['executed'], 0);
        expect(
          (report['results'] as List).every((r) => r['notRun'] == true),
          true,
        );
      } finally {
        provider.release.complete();
        await pending;
      }
    },
  );
  test(
    'runner completes all 72 scheduled fake-provider outcomes without paid calls',
    () async {
      await evaluateAgenticRag(
        [],
        environment: environment,
        providerOverride: EvaluationProvider(),
      );
      final report =
          jsonDecode(
                await File(
                  environment['NOTEBOOK_EVALUATION_REPORT']!,
                ).readAsString(),
              )
              as Map;
      expect(report['status'], 'completed');
      expect(report['executed'], 72);
      expect((report['results'] as List).first['retrievalMicros'], isNotEmpty);
      expect((report['gates'] as Map)['passed'], true);
      expect(
        (report['results'] as List).every(
          (r) => (r['teacherReview'] as Map).values.every((v) => v == null),
        ),
        true,
      );
      expect(exitCode, 0);
    },
  );
  test(
    'runner retains failed usage allowance and completes the unchanged denominator',
    () async {
      final fake = EvaluationProvider()..failGeneration = 2;
      await evaluateAgenticRag(
        [],
        environment: environment,
        providerOverride: fake,
      );
      final report =
          jsonDecode(
                await File(
                  environment['NOTEBOOK_EVALUATION_REPORT']!,
                ).readAsString(),
              )
              as Map;
      expect(report['status'], 'completed_with_failures');
      expect(report['executed'], 72);
      final failed = (report['results'] as List)
          .where((r) => r['failed'] == true)
          .toList();
      expect(failed, hasLength(1));
      expect(failed.single['unknownUsageAllowanceMicros'], greaterThan(0));
      expect(exitCode, 1);
    },
  );
  test(
    'cap exhaustion retains all unrun cases and nonzero exit status',
    () async {
      environment['NOTEBOOK_EVALUATION_CAP_MICROS'] = '1';
      await evaluateAgenticRag(
        [],
        environment: environment,
        providerOverride: EvaluationProvider(),
      );
      final report =
          jsonDecode(
                await File(
                  environment['NOTEBOOK_EVALUATION_REPORT']!,
                ).readAsString(),
              )
              as Map;
      expect(report['status'], 'incomplete');
      expect(report['executed'], 0);
      expect(report['results'], hasLength(72));
      expect(exitCode, 1);
      expect(
        (report['results'] as List).every((r) => r['notRun'] == true),
        true,
      );
    },
  );
  test(
    'CLI rejects live configuration and unknown arguments before provider work',
    () async {
      await evaluateAgenticRag([], environment: {});
      expect(exitCode, 78);
      exitCode = 0;
      await evaluateAgenticRag(['--unknown'], environment: {});
      expect(exitCode, 64);
      exitCode = 0;
      await evaluateAgenticRag(['--validate'], environment: {});
      expect(exitCode, 0);
    },
  );
  test(
    'late provider completion cannot charge or mutate a sealed next row',
    () async {
      final delegate = DelayedEmbeddingProvider();
      addTearDown(delegate.close);
      final metered = EvaluationMeteredProvider(
        delegate,
        1000000,
        1000000,
        1000000,
      );
      final pending = metered.embed(['synthetic']);
      metered.sealAttempt();
      delegate.completion.complete(
        NotebookEmbeddingBatch(
          vectors: [List.filled(1536, 0.1)],
          inputTokens: 10,
        ),
      );
      await pending;
      expect(metered.micros, 0);
      expect(metered.operations.single['usageUnknown'], true);
      expect(metered.operations.single['completed'], false);
    },
  );
  test(
    'five comparable complete runs must each pass and retain all 360 rows',
    () {
      final reports = [
        for (var run = 1; run <= 5; run++)
          <String, Object?>{
            'runIndex': run,
            'configuration': {'model': 'same'},
            'status': 'completed',
            'results': [
              for (final p in evaluationPaths)
                for (var i = 0; i < 24; i++)
                  <String, Object?>{
                    'runIndex': run,
                    'caseId': '$i',
                    'path': p,
                    'failed': false,
                    'latencyMs': 1000,
                    'providerCostMicros': 10,
                    'unnecessaryRefusal': false,
                    'citationValidity': true,
                  },
            ],
          },
      ];
      final pooled = poolEvaluationReports(reports);
      expect(pooled['passed'], true);
      expect(pooled['results'], hasLength(360));
      ((reports.first['results'] as List).last as Map)['latencyMs'] = 100000;
      ((reports.first['results'] as List)[70] as Map)['latencyMs'] = 100000;
      expect(poolEvaluationReports(reports)['passed'], false);
    },
  );
  test('pooling rejects missing runs and mismatched configurations', () {
    expect(() => poolEvaluationReports([]), throwsFormatException);
    final reports = [
      for (var i = 1; i <= 5; i++)
        <String, Object?>{
          'runIndex': i,
          'configuration': {'model': 'same'},
          'results': <Map<String, Object?>>[],
          'status': 'incomplete',
          'gates': {'passed': false},
        },
    ];
    expect(poolEvaluationReports(reports)['passed'], false);
    reports.last['configuration'] = {'model': 'different'};
    expect(() => poolEvaluationReports(reports), throwsFormatException);
  });
  test('three paths rotate deterministically across five runs and cases', () {
    final fixture =
        jsonDecode(File('test/fixtures/agentic_rag/v1.json').readAsStringSync())
            as Map;
    final a = evaluationSchedule(fixture, 1);
    final b = evaluationSchedule(fixture, 2);
    expect(a, hasLength(72));
    expect(a.take(3).map((r) => r['path']), [
      'one-pass',
      'control',
      'optimized',
    ]);
    expect(b.take(3).map((r) => r['path']), [
      'control',
      'optimized',
      'one-pass',
    ]);
    expect(a.skip(3).take(3).map((r) => r['path']), [
      'control',
      'optimized',
      'one-pass',
    ]);
    expect(() => evaluationSchedule(fixture, 6), throwsArgumentError);
  });
  test('nearest-rank summary retains failures and scheduled denominators', () {
    final rows = <Map<String, Object?>>[
      {
        'path': 'optimized',
        'category': 'direct',
        'language': 'uk',
        'latencyMs': 1000,
        'providerCostMicros': 10,
        'failed': false,
        'followUp': false,
      },
      {
        'path': 'optimized',
        'category': 'direct',
        'language': 'uk',
        'latencyMs': 6000,
        'providerCostMicros': 20,
        'unknownUsageAllowanceMicros': 100,
        'failed': true,
        'followUp': true,
      },
      {
        'path': 'optimized',
        'category': 'direct',
        'language': 'uk',
        'latencyMs': null,
        'providerCostMicros': 0,
        'failed': true,
        'notRun': true,
      },
    ];
    final summary = summarizeEvaluation(rows)['optimized'] as Map;
    expect(summary['scheduled'], 3);
    expect(summary['failures'], 2);
    expect(summary['p50Ms'], 3500);
    expect(summary['p95Ms'], 6000);
    expect(summary['meanAccountedCostMicros'], closeTo(130 / 3, 0.0001));
    expect((summary['byLanguage'] as Map)['uk']['scheduled'], 3);
    expect((summary['byCohort'] as Map)['follow-up']['failures'], 1);
  });
  test('acceptance requires complete paired outcomes and zero refusals', () {
    final rows = [
      for (final p in ['one-pass', 'control', 'optimized'])
        for (var i = 0; i < 24; i++)
          <String, Object?>{
            'path': p,
            'caseId': '$i',
            'latencyMs': p == 'one-pass' ? 1000 : 1500,
            'providerCostMicros': 10,
            'failed': false,
            'citationValidity': true,
            'unnecessaryRefusal': false,
          },
    ];
    expect(evaluationGates(rows)['passed'], true);
    rows.last['unnecessaryRefusal'] = true;
    expect(evaluationGates(rows)['passed'], false);
    rows.removeLast();
    expect(evaluationGates(rows)['passed'], false);
  });
  test('frozen control and corpus fingerprints are enforced', () async {
    await verifyFrozenEvaluationInputs();
  });
  test('evaluation failures retain only fixed diagnostic codes', () {
    expect(
      evaluationFailureCode(
        const NotebookIngestionException('invalid_response'),
      ),
      'invalid_response',
    );
    expect(
      evaluationFailureCode(const NotebookProviderException('rate_limited')),
      'rate_limited',
    );
    expect(
      evaluationFailureCode(TimeoutException('private question')),
      'timeout',
    );
    expect(
      evaluationFailureCode(const FormatException('private passage')),
      'invalid_citations',
    );
    expect(
      evaluationFailureCode(StateError('private body')),
      'evaluation_failed',
    );
    expect(
      evaluationFailureCode(const NotebookProviderException('private body')),
      'evaluation_failed',
    );
  });
  test(
    'a rejected case is retained and does not prevent the next result',
    () async {
      final rejected = await captureEvaluationOutcome(() async {
        throw const NotebookIngestionException('invalid_response');
      });
      final accepted = await captureEvaluationOutcome(
        () async => {'answer': 'Supported'},
      );
      expect(rejected, {'failed': true, 'failureCode': 'invalid_response'});
      expect(accepted, {'answer': 'Supported', 'failed': false});
    },
  );
  test('versioned evaluation covers both languages and all six categories', () {
    final fixture =
        jsonDecode(File('test/fixtures/agentic_rag/v1.json').readAsStringSync())
            as Map;
    expect(() => validateEvaluationFixture(fixture), returnsNormally);
    (fixture['cases'] as List).removeLast();
    expect(() => validateEvaluationFixture(fixture), throwsFormatException);
  });
  test(
    'comparison retrieval uses both lexical and semantic rankings',
    () async {
      final chunks = [
        for (var i = 0; i < 10; i++)
          NotebookContextChunk(
            id: '$i',
            location: 'Paragraph $i',
            text: i == 9 ? 'ranking' : 'other',
          ),
      ];
      final retrieval = EvaluationRetriever(chunks, [
        for (var i = 0; i < 10; i++) i == 9 ? [-1, 0] : [1, 0],
      ]);
      final result = await retrieval.retrieve('ranking', [1, 0]);
      expect(result, hasLength(8));
      expect(result.map((c) => c.id), contains('9'));
    },
  );
}
