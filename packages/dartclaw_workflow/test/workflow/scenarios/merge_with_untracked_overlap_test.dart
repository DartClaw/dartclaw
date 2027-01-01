import 'package:dartclaw_runtime/src/task/merge_executor.dart';
import 'package:dartclaw_workflow/testing.dart';
import 'package:test/test.dart';

// scenario-types: loop, plain

void main() {
  test('an untracked file the branch also adds refuses the merge before any mutation', () async {
    final git = FakeGitGateway();
    git
      ..initWorktree('/repo', files: {'README.md': 'base'})
      ..addUntracked('/repo', 'foo.md', content: 'local')
      ..commitRef('feature', {'README.md': 'base', 'foo.md': 'feature'});

    final executor = MergeExecutor(projectDir: '/repo', gitPort: git);

    await expectLater(
      () => executor.merge(branch: 'feature', baseRef: 'main', taskId: 't1', taskTitle: 'Fix bug'),
      throwsA(
        isA<PreMergeInvariantException>().having((error) => error.reason, 'reason', isA<UntrackedOverlap>()).having(
          (error) => (error.reason as UntrackedOverlap).paths,
          'paths',
          ['foo.md'],
        ),
      ),
    );

    expect(git.events, isNot(contains('checkout main')));
    expect(git.events, isNot(contains('merge feature')));
    expect(await git.untrackedFiles('/repo', projectDir: '/repo'), ['foo.md']);
  });
}
