import 'package:poodle_server/notebook_worker.dart';
import 'package:poodle_worker/poodle_worker.dart';
import 'package:poodle_worker/src/jobs/notebook_rag/evidence.dart';
import 'package:test/test.dart';

NotebookContextChunk chunk(String id, {String text = 'Evidence'}) =>
    NotebookContextChunk(id: id, location: 'P1', text: text);

void main() {
  test('duplicate candidates are validated before they are discarded', () {
    expect(
      () => mergeNotebookEvidence([
        [chunk('same')],
        [chunk('same', text: ' ')],
      ]),
      throwsA(
        isA<NotebookIngestionException>().having(
          (e) => e.code,
          'code',
          'invalid_response',
        ),
      ),
    );
  });

  test('only the first eight ranks are visited even when all IDs repeat', () {
    final first = chunk('same');
    final result = mergeNotebookEvidence([
      [for (var i = 0; i < 8; i++) first, chunk('ninth', text: '')],
    ]);
    expect(result, [first]);
    expect(result.single, same(first));
  });

  test(
    'reaching eight unique chunks stops before later invalid candidates',
    () {
      final result = mergeNotebookEvidence([
        [
          for (var i = 0; i < 9; i++)
            chunk('$i', text: i == 8 ? '' : 'Evidence'),
        ],
      ]);
      expect(result.map((c) => c.id), ['0', '1', '2', '3', '4', '5', '6', '7']);
    },
  );
}
