import 'package:poodle_worker/src/jobs/notebook_pricing.dart';
import 'package:test/test.dart';

void main() {
  test('token pricing rounds up at million-token boundaries', () {
    for (final (tokens, price, expected) in [
      (0, 1000001, 0),
      (1, 1, 1),
      (999999, 1, 1),
      (1000000, 1, 1),
      (1000001, 1, 2),
      (1, 999999, 1),
      (1, 1000000, 1),
      (1, 1000001, 2),
    ]) {
      expect(notebookTokenCostMicros(tokens, price), expected);
    }
  });

  test('reservation counts original UTF-8 bytes and rounds each call', () {
    const pricing = NotebookRagPricing(
      embeddingMicrosPerMillionTokens: 1000000,
      generationInputMicrosPerMillionTokens: 1000000,
      generationOutputMicrosPerMillionTokens: 1000000,
    );
    expect(pricing.reservationMicros('x'), 409313);
    expect(pricing.reservationMicros('і'), 409314);
    const fractional = NotebookRagPricing(
      embeddingMicrosPerMillionTokens: 1,
      generationInputMicrosPerMillionTokens: 1,
      generationOutputMicrosPerMillionTokens: 1,
    );
    expect(fractional.reservationMicros('x'), 7);
  });
}
