import 'package:dartclaw_runtime/src/task/merge_executor.dart';
import 'package:dartclaw_workflow/testing.dart';
import 'package:test/test.dart';

// failure twin of: merge_with_untracked_overlap_test.dart
// Regression guard: an overlap check that refuses every untracked file would block this merge.
// scenario-types: loop, plain

void main() {
  test('an untracked file the branch does not touch neither blocks the merge nor moves', () async {
    final git = FakeGitGateway();
    git
      ..initWorktree('/repo', files: {'README.md': 'base'})
      ..addUntracked('/repo', 'local-notes.md', content: 'local notes')
      ..commitRef('feature', {'feature.md': 'feature content', 'README.md': 'base'});

    final executor = MergeExecutor(projectDir: '/repo', gitPort: git);

    expect(
      await executor.merge(branch: 'feature', baseRef: 'main', taskId: 't1', taskTitle: 'Fix bug'),
      isA<MergeSuccess>(),
    );
    expect(await git.pathExistsAtRef('/repo', projectDir: '/repo', ref: 'main', path: 'feature.md'), isTrue);
    expect(await git.untrackedFiles('/repo', projectDir: '/repo'), ['local-notes.md']);
  });
}
