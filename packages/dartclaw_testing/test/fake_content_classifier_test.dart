import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:test/test.dart';

void main() {
  group('FakeContentClassifier', () {
    test('returns configured result', () async {
      final classifier = FakeContentClassifier(result: 'prompt_injection');
      expect(await classifier.classify('x'), 'prompt_injection');
    });

    test('defaults to safe', () async {
      expect(await FakeContentClassifier().classify('x'), 'safe');
    });

    test('throws the given error ahead of shouldThrow', () async {
      const failure = ContentClassifierFailure(ContentClassifierFailureReason.timeout, 'slow');
      final classifier = FakeContentClassifier(error: failure)..shouldThrow = true;
      await expectLater(classifier.classify('x'), throwsA(same(failure)));
    });

    test('throws when shouldThrow is set', () {
      final classifier = FakeContentClassifier()..shouldThrow = true;
      expect(() => classifier.classify('x'), throwsException);
    });
  });
}
