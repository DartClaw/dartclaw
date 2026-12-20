import 'package:dartclaw_core/dartclaw_core.dart' show ReviewFeedback, ReviewFeedbackFilter, ReviewFeedbackRepository;

/// A feedback record that keeps each appended row and each listing request in memory; [failAppends] makes every
/// append throw, as an unwritable table does.
final class RecordingReviewFeedbackRepository implements ReviewFeedbackRepository {
  final appended = <ReviewFeedback>[];
  final listed = <({ReviewFeedbackFilter filter, int limit, int offset})>[];
  List<ReviewFeedback> rows = const [];
  bool failAppends = false;

  @override
  Future<void> append(ReviewFeedback feedback) async {
    if (failAppends) throw Exception('review_feedback is unavailable');
    appended.add(feedback);
  }

  @override
  Future<List<ReviewFeedback>> list(ReviewFeedbackFilter filter, {int limit = 50, int offset = 0}) async {
    listed.add((filter: filter, limit: limit, offset: offset));
    return rows.where(filter.includesWork).skip(offset).take(limit).toList();
  }
}
