import 'package:dartclaw_core/dartclaw_core.dart'
    show ReviewFeedback, ReviewFeedbackFilter, ReviewFeedbackResolution, ReviewResolver, ReviewResolverKind;
import 'package:dartclaw_testing/dartclaw_testing.dart';
import 'package:test/test.dart';

ReviewFeedback _row(String id) => ReviewFeedback(
  id: id,
  runId: 'run-1',
  resolution: ReviewFeedbackResolution.approved,
  resolver: const ReviewResolver(kind: ReviewResolverKind.admin, surface: 'web'),
  createdAt: DateTime.utc(2026, 11, 26),
);

void main() {
  test('records each append, and with failAppends throws and records nothing', () async {
    final repository = RecordingReviewFeedbackRepository();
    await repository.append(_row('a'));
    repository.failAppends = true;

    await expectLater(repository.append(_row('b')), throwsException);
    expect(repository.appended.map((row) => row.id), ['a']);
  });

  test('records each listing request and pages the configured rows', () async {
    final repository = RecordingReviewFeedbackRepository()..rows = [_row('a'), _row('b'), _row('c')];
    const filter = ReviewFeedbackFilter(runId: 'run-1');

    final page = await repository.list(filter, limit: 1, offset: 1);

    expect(page.map((row) => row.id), ['b']);
    expect(repository.listed.single, (filter: filter, limit: 1, offset: 1));
  });
}
