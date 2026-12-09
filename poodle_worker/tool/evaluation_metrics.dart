import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';

const evaluationPaths = ['one-pass', 'control', 'optimized'];
const frozenFixtureHash =
    'c1023540e78b4340ca67eff457c980607a4d64f1b0d34805e58fb1973c33d02d';
const frozenControlHash =
    'dd65e661da474fcbaea975dcf45fd236eae88a68e199576ee9abba9c4e3077c8';

Future<String> evaluationFileHash(String path) async =>
    sha256.convert(await File(path).readAsBytes()).toString();

/// Hash every candidate source with its path so extracted code and newly added
/// RAG components remain part of the evaluation's reproducible provenance.
Future<({String sha256, Map<String, String> files})>
evaluationCandidateFingerprint({String root = '.'}) async {
  const ragPath = 'lib/src/jobs/notebook_rag';
  final paths = [
    'lib/src/jobs/notebook_rag_agent.dart',
    'lib/src/jobs/notebook_pricing.dart',
    await for (final entity in Directory(
      '$root/$ragPath',
    ).list(followLinks: false))
      if (entity is File && entity.path.endsWith('.dart'))
        '$ragPath/${entity.uri.pathSegments.last}',
  ]..sort();
  final files = {
    for (final path in paths) path: await evaluationFileHash('$root/$path'),
  };
  return (
    sha256: sha256.convert(utf8.encode(jsonEncode(files))).toString(),
    files: Map<String, String>.unmodifiable(files),
  );
}

Future<void> verifyFrozenEvaluationInputs() async {
  if (await evaluationFileHash('test/fixtures/agentic_rag/v1.json') !=
          frozenFixtureHash ||
      await evaluationFileHash('tool/controls/three_generation_agent.dart') !=
          frozenControlHash) {
    throw const FormatException('Frozen evaluation input changed');
  }
}

List<Map<String, Object?>> evaluationSchedule(Map fixture, int runIndex) {
  if (runIndex < 1 || runIndex > 5) {
    throw ArgumentError.value(runIndex, 'runIndex');
  }
  final cases = fixture['cases'] as List;
  return [
    for (var i = 0; i < cases.length; i++)
      for (var j = 0; j < evaluationPaths.length; j++)
        {
          'caseId': cases[i]['id'],
          'category': cases[i]['category'],
          'language': cases[i]['language'],
          'path':
              evaluationPaths[(i + j + runIndex - 1) % evaluationPaths.length],
        },
  ];
}

num? _percentile(List<num> values, double p) {
  if (values.isEmpty) return null;
  values.sort();
  return values[(values.length * p).ceil() - 1];
}

num? _median(List<num> values) {
  if (values.isEmpty) return null;
  values.sort();
  final middle = values.length ~/ 2;
  return values.length.isOdd
      ? values[middle]
      : (values[middle - 1] + values[middle]) / 2;
}

/// Replace a saved report only after the complete new content is durable.
/// Provider work starts after the reservation snapshot has been written.
Future<void> writeEvaluationReport(
  File report,
  Map<String, Object?> data,
) async {
  final pending = File('${report.path}.pending');
  await pending.writeAsString(
    const JsonEncoder.withIndent('  ').convert(data),
    flush: true,
  );
  await pending.rename(report.path);
}

Map<String, Object?> _summary(List<Map<String, Object?>> rows) {
  final times = rows.map((r) => r['latencyMs']).whereType<num>().toList();
  final known = rows.fold<int>(
    0,
    (n, r) => n + (r['providerCostMicros'] as int? ?? 0),
  );
  final unknown = rows.fold<int>(
    0,
    (n, r) => n + (r['unknownUsageAllowanceMicros'] as int? ?? 0),
  );
  return {
    'scheduled': rows.length,
    'started': rows.where((r) => r['notRun'] != true).length,
    'executed': rows
        .where((r) => r['notRun'] != true && r['incompleteAttempt'] != true)
        .length,
    'failures': rows.where((r) => r['failed'] == true).length,
    'unnecessaryRefusals': rows
        .where((r) => r['unnecessaryRefusal'] == true)
        .length,
    'invalidCitations': rows
        .where((r) => r['citationValidity'] == false)
        .length,
    'p50Ms': _median([...times]),
    'p95Ms': _percentile([...times], 0.95),
    'inputTokens': rows.fold<int>(
      0,
      (n, r) => n + (r['inputTokens'] as int? ?? 0),
    ),
    'outputTokens': rows.fold<int>(
      0,
      (n, r) => n + (r['outputTokens'] as int? ?? 0),
    ),
    'providerCalls': rows.fold<int>(
      0,
      (n, r) => n + ((r['operations'] as List?)?.length ?? 0),
    ),
    'knownCostMicros': known,
    'unknownUsageAllowanceMicros': unknown,
    'totalAccountedCostMicros': known + unknown,
    'meanAccountedCostMicros': rows.isEmpty
        ? null
        : (known + unknown) / rows.length,
  };
}

Map<String, Object?> summarizeEvaluation(List<Map<String, Object?>> rows) => {
  for (final path in evaluationPaths)
    path: (() {
      final selected = rows.where((r) => r['path'] == path).toList();
      Map<String, Object?> groups(String key) => {
        for (final value
            in selected.map((r) => r[key]).whereType<String>().toSet())
          value: _summary(selected.where((r) => r[key] == value).toList()),
      };
      return {
        ..._summary(selected),
        'byCategory': groups('category'),
        'byLanguage': groups('language'),
        'byCategoryLanguage': {
          for (final key
              in selected
                  .map((r) => '${r['category']}/${r['language']}')
                  .toSet())
            key: _summary(
              selected
                  .where((r) => '${r['category']}/${r['language']}' == key)
                  .toList(),
            ),
        },
        'byCohort': {
          for (final followUp in [false, true])
            followUp ? 'follow-up' : 'direct-answer': _summary(
              selected.where((r) => r['followUp'] == followUp).toList(),
            ),
        },
      };
    })(),
};

Map<String, Object?> evaluationGates(
  List<Map<String, Object?>> rows, {
  int runs = 1,
}) {
  final summaries = summarizeEvaluation(rows);
  final baseline = summaries['one-pass'] as Map;
  final optimized = summaries['optimized'] as Map;
  final baselineKeys = rows
      .where((r) => r['path'] == 'one-pass')
      .map((r) => '${r['runIndex']}/${r['caseId']}')
      .toSet();
  final complete = evaluationPaths.every((path) {
    final selected = rows.where((r) => r['path'] == path).toList();
    return selected.length == 24 * runs &&
        selected.map((r) => '${r['runIndex']}/${r['caseId']}').toSet().length ==
            selected.length &&
        selected.every(
          (r) => baselineKeys.contains('${r['runIndex']}/${r['caseId']}'),
        ) &&
        selected.every((r) => r['failed'] == false && r['notRun'] != true);
  });
  final median = optimized['p50Ms'] as num?;
  final p95 = optimized['p95Ms'] as num?;
  final baselineMedian = baseline['p50Ms'] as num?;
  final meanCost = optimized['meanAccountedCostMicros'] as num?;
  final baselineMean = baseline['meanAccountedCostMicros'] as num?;
  final gates = {
    'completeSuccessfulOutcomes': complete,
    'medianAbsolute': median != null && median <= 2500,
    'medianRelative':
        median != null &&
        baselineMedian != null &&
        median <= 1.75 * baselineMedian,
    'p95Absolute': p95 != null && p95 <= 5000,
    'meanCostRelative':
        meanCost != null &&
        baselineMean != null &&
        meanCost <= 1.5 * baselineMean,
    'zeroUnnecessaryRefusals':
        optimized['unnecessaryRefusals'] == 0 &&
        optimized['scheduled'] == 24 * runs,
    'validCitations': rows.every((r) => r['citationValidity'] == true),
  };
  return {
    ...gates,
    'passed': gates.values.every((b) => b),
    'semanticAcceptance': 'deferred',
  };
}

Map<String, Object?> poolEvaluationReports(List<Map<String, Object?>> reports) {
  if (reports.length != 5 ||
      reports.map((r) => r['runIndex']).toSet().length != 5 ||
      !reports.every(
        (r) =>
            r['runIndex'] is int &&
            (r['runIndex'] as int) >= 1 &&
            (r['runIndex'] as int) <= 5,
      ) ||
      reports.map((r) => jsonEncode(r['configuration'])).toSet().length != 1 ||
      reports.any((r) => r['configuration'] is! Map)) {
    throw const FormatException('Five distinct, comparable runs required');
  }
  final rows = <Map<String, Object?>>[
    for (final report in reports)
      for (final row in report['results'] as List)
        Map<String, Object?>.from(row as Map),
  ];
  final gates = evaluationGates(rows, runs: 5);
  return {
    'status': 'pooled',
    'medianDefinition':
        'Arithmetic median; mean of the two central observations for even N',
    'p95Definition': 'Nearest rank',
    'scheduled': 360,
    'configuration': reports.first['configuration'],
    'runSummaries': [
      for (final report in reports)
        {
          'runIndex': report['runIndex'],
          'summary': summarizeEvaluation([
            for (final row in report['results'] as List)
              Map<String, Object?>.from(row as Map),
          ]),
        },
    ],
    'runGates': [
      for (final report in reports)
        evaluationGates([
          for (final r in report['results'] as List)
            Map<String, Object?>.from(r as Map),
        ]),
    ],
    'pooledGates': gates,
    'summary': summarizeEvaluation(rows),
    'passed':
        gates['passed'] == true &&
        reports.every(
          (r) =>
              r['status'] == 'completed' &&
              evaluationGates([
                    for (final row in r['results'] as List)
                      Map<String, Object?>.from(row as Map),
                  ])['passed'] ==
                  true,
        ),
    'teacherReview': 'deferred',
    'results': rows,
  };
}
