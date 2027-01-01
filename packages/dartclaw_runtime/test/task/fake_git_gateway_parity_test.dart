import 'dart:io';

import 'package:dartclaw_runtime/dartclaw_runtime.dart' show WorkflowGitPortProcess;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show WorkflowGitException, WorkflowGitMergeStrategy, WorkflowGitPort;
import 'package:dartclaw_workflow/testing.dart';
import 'package:test/test.dart';

void main() {
  group('FakeGitGateway contract parity', () {
    test('happy path commit and pathExistsAtRef agree with production', () async {
      final fake = _fakeHarness({'base.txt': 'base'});
      final production = await _processHarness({'base.txt': 'base'});
      addTearDown(production.dispose);

      final fakePreCommit = await _writeUntracked(fake.port, fake.worktreePath, 'draft.md', 'draft');
      final productionPreCommit = await _writeUntracked(production.port, production.worktreePath, 'draft.md', 'draft');

      expect(fakePreCommit, productionPreCommit);

      final fakeObserved = await _commitArtifact(fake.port, fake.worktreePath);
      final productionObserved = await _commitArtifact(production.port, production.worktreePath);

      expect(fakeObserved.changed, productionObserved.changed);
      expect(fakeObserved.exists, productionObserved.exists);
      expect(fakeObserved.absent, productionObserved.absent);
    });

    test('an untracked file and an incoming path agree with production across a checkout', () async {
      final fake = _fakeHarness({'base.txt': 'base'});
      final production = await _processHarness({'base.txt': 'base'});
      addTearDown(production.dispose);

      fake.port.commitRef('feature', {'base.txt': 'base', 'incoming.md': 'feature'});
      await _git(production.worktreePath, ['checkout', '-qb', 'feature']);
      File('${production.worktreePath}/incoming.md').writeAsStringSync('feature');
      await _git(production.worktreePath, ['add', 'incoming.md']);
      await _git(production.worktreePath, ['commit', '-qm', 'feature']);
      await _git(production.worktreePath, ['checkout', '-q', 'main']);

      fake.port.addUntracked(fake.worktreePath, 'dräft.md', content: 'draft');
      File('${production.worktreePath}/dräft.md').writeAsStringSync('draft');

      final fakeObserved = await _untrackedAcrossCheckout(fake.port, fake.worktreePath);
      final productionObserved = await _untrackedAcrossCheckout(production.port, production.worktreePath);

      expect(fakeObserved, productionObserved);
      expect(productionObserved, [
        ['incoming.md'],
        ['dräft.md'],
      ]);
    });

    test('merge conflict and abort observables agree with production', () async {
      final fake = _fakeHarness({'conflict.txt': 'base'});
      fake.port
        ..commitRef('feature', {'conflict.txt': 'feature'})
        ..conflictOnMerge('feature', ['conflict.txt']);

      final production = await _processHarness({'conflict.txt': 'base'});
      addTearDown(production.dispose);
      await _createConflictingBranch(production.worktreePath);

      final fakeObserved = await _mergeConflictAndAbort(fake.port, fake.worktreePath);
      final productionObserved = await _mergeConflictAndAbort(production.port, production.worktreePath);

      expect(fakeObserved.conflicts, productionObserved.conflicts);
      expect(fakeObserved.cleanAfterAbort, productionObserved.cleanAfterAbort);
    });
  });
}

Future<List<String>> _writeUntracked(WorkflowGitPort port, String worktreePath, String path, String content) async {
  if (port is FakeGitGateway) {
    port.addUntracked(worktreePath, path, content: content);
  } else {
    File('$worktreePath/$path').writeAsStringSync(content);
  }
  return port.diffNameOnly(worktreePath, projectDir: worktreePath);
}

Future<_CommitObservation> _commitArtifact(WorkflowGitPort port, String worktreePath) async {
  if (port is FakeGitGateway) {
    port.addUntracked(worktreePath, 'plan.md', content: 'plan');
  } else {
    File('$worktreePath/plan.md').writeAsStringSync('plan');
  }
  await port.add(worktreePath, ['plan.md'], projectDir: worktreePath);
  final changed = await port.diffNameOnly(worktreePath, projectDir: worktreePath, cached: true);
  await port.commit(
    worktreePath,
    projectDir: worktreePath,
    message: 'chore(workflow): artifacts',
    authorName: 'DartClaw Workflow',
    authorEmail: 'workflow@dartclaw.local',
  );
  return _CommitObservation(
    changed: changed,
    exists: await port.pathExistsAtRef(worktreePath, projectDir: worktreePath, ref: 'HEAD', path: 'plan.md'),
    absent: await port.pathExistsAtRef(worktreePath, projectDir: worktreePath, ref: 'HEAD', path: 'missing.md'),
  );
}

Future<List<List<String>>> _untrackedAcrossCheckout(WorkflowGitPort port, String worktreePath) async {
  final incoming = await port.diffNameOnly(
    worktreePath,
    projectDir: worktreePath,
    against: 'HEAD..feature',
    diffFilter: 'd',
  );
  await port.checkout(worktreePath, 'feature', projectDir: worktreePath);
  return [incoming, await port.untrackedFiles(worktreePath, projectDir: worktreePath)];
}

Future<_MergeObservation> _mergeConflictAndAbort(WorkflowGitPort port, String worktreePath) async {
  await expectLater(
    () => port.merge(
      worktreePath,
      projectDir: worktreePath,
      ref: 'feature',
      strategy: WorkflowGitMergeStrategy.merge,
      message: 'merge feature',
    ),
    throwsA(isA<WorkflowGitException>()),
  );
  final conflicts = await port.diffNameOnly(worktreePath, projectDir: worktreePath, diffFilter: 'U');
  await port.mergeAbort(worktreePath, projectDir: worktreePath);
  final cleanAfterAbort = (await port.status(worktreePath, projectDir: worktreePath)).indexClean;
  return _MergeObservation(conflicts: conflicts, cleanAfterAbort: cleanAfterAbort);
}

_FakeHarness _fakeHarness(Map<String, String> files) {
  final fake = FakeGitGateway();
  fake.initWorktree('/repo', files: files);
  return _FakeHarness(port: fake, worktreePath: '/repo');
}

Future<_ProcessHarness> _processHarness(Map<String, String> files) async {
  final dir = Directory.systemTemp.createTempSync('fake_git_gateway_parity_');
  await _git(dir.path, ['init', '-q']);
  await _git(dir.path, ['checkout', '-qb', 'main']);
  // Persist identity to the repo's local config so production calls running under
  // SafeProcess's sanitized env (no GIT_AUTHOR_*, GIT_CONFIG_NOSYSTEM=1, HOME with
  // no ~/.gitconfig on CI) still find an identity. Without this `git merge --no-ff`
  // refuses to start on Linux runners because the resulting merge commit would
  // have no author, so MERGE_HEAD is never created and mergeAbort then errors.
  await _git(dir.path, ['config', 'user.name', 'DartClaw Test']);
  await _git(dir.path, ['config', 'user.email', 'test@example.com']);
  for (final entry in files.entries) {
    File('${dir.path}/${entry.key}').writeAsStringSync(entry.value);
  }
  await _git(dir.path, ['add', '.']);
  await _git(dir.path, ['commit', '-qm', 'initial']);
  return _ProcessHarness(
    port: WorkflowGitPortProcess(),
    worktreePath: dir.path,
    dispose: () => dir.delete(recursive: true),
  );
}

Future<void> _createConflictingBranch(String repoPath) async {
  await _git(repoPath, ['checkout', '-qb', 'feature']);
  File('$repoPath/conflict.txt').writeAsStringSync('feature');
  await _git(repoPath, ['add', 'conflict.txt']);
  await _git(repoPath, ['commit', '-qm', 'feature change']);
  await _git(repoPath, ['checkout', 'main']);
  File('$repoPath/conflict.txt').writeAsStringSync('main');
  await _git(repoPath, ['add', 'conflict.txt']);
  await _git(repoPath, ['commit', '-qm', 'main change']);
}

Future<void> _git(String workingDirectory, List<String> args) async {
  final result = await Process.run('git', args, workingDirectory: workingDirectory);
  if (result.exitCode != 0) {
    fail('git ${args.join(' ')} failed in $workingDirectory: ${result.stderr}');
  }
}

typedef _Dispose = Future<void> Function();

final class _FakeHarness {
  final FakeGitGateway port;
  final String worktreePath;

  const new({required this.port, required this.worktreePath});
}

final class _ProcessHarness {
  final WorkflowGitPort port;
  final String worktreePath;
  final _Dispose dispose;

  const new({required this.port, required this.worktreePath, required this.dispose});
}

final class _CommitObservation {
  final List<String> changed;
  final bool exists;
  final bool absent;

  const new({required this.changed, required this.exists, required this.absent});
}

final class _MergeObservation {
  final List<String> conflicts;
  final bool cleanAfterAbort;

  const new({required this.conflicts, required this.cleanAfterAbort});
}
