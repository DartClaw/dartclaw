import 'dart:io';

import 'package:dartclaw_runtime/src/runtime/workflow_git_support.dart';
import 'package:dartclaw_runtime/src/task/host_worktree_git.dart' show TamperedWorktreeException;
import 'package:dartclaw_runtime/dartclaw_runtime.dart' show PushAuthFailure, PushSuccess;
import 'package:dartclaw_core/dartclaw_core.dart' show Task;
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show Project;
import 'package:path/path.dart' as p;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        WorkflowGitLandingResult,
        WorkflowGitPromotionResult,
        WorkflowGitPromotionSuccess,
        WorkflowGitPromotionHeld,
        WorkflowGitPromotionError,
        WorkflowGitPublishResult,
        WorkflowPublishStatus,
        WorkflowPullRequestHandoff;
import 'package:test/test.dart';

import '../task/host_worktree_tamper_fixture.dart';
import '../task/task_executor_test_support.dart' show initGitRepo;
import '../task/task_review_test_support.dart' show installMarkerGitHook;

/// Gives [projectDir] an `origin` at [remote] that holds its `main`.
Future<void> _addOriginWithMain(String projectDir, String remote) async {
  for (final args in [
    ['init', '--bare', remote],
    ['remote', 'add', 'origin', remote],
    ['push', 'origin', 'main'],
  ]) {
    final result = await _git(projectDir, args);
    expect(result.exitCode, 0, reason: 'git ${args.join(' ')}: ${result.stderr}');
  }
}

/// Stands in for fetching `main` in a fixture without a remote.
Future<ProcessResult> _fetchMain(String projectDir) =>
    _git(projectDir, ['update-ref', 'refs/remotes/origin/main', 'refs/heads/main']);

Future<ProcessResult> _git(String workingDirectory, List<String> arguments) {
  return Process.run('git', arguments, workingDirectory: workingDirectory);
}

void main() {
  group('originDefaultBranch', () {
    late Directory checkout;

    setUp(() async {
      checkout = await Directory.systemTemp.createTemp('origin_default_branch_');
      addTearDown(() => checkout.delete(recursive: true));
      expect((await _git(checkout.path, ['init'])).exitCode, 0);
    });

    test('gives up on a remote that never answers', () async {
      final silent = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final connections = <Socket>[];
      silent.listen(connections.add);
      addTearDown(() async {
        for (final connection in connections) {
          connection.destroy();
        }
        await silent.close();
      });
      await _git(checkout.path, ['remote', 'add', 'origin', 'http://127.0.0.1:${silent.port}/app.git']);

      final (:branch, :problem) = await originDefaultBranch(checkout.path, timeout: const Duration(seconds: 1));

      expect(branch, isNull);
      expect(problem, 'origin did not answer within 1 s');
    });

    test('never prompts for credentials, and passes on what Git said', () async {
      final locked = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => locked.close(force: true));
      locked.listen((request) {
        request.response
          ..statusCode = HttpStatus.unauthorized
          ..headers.set(HttpHeaders.wwwAuthenticateHeader, 'Basic realm="git"')
          ..close();
      });
      await _git(checkout.path, ['config', 'credential.helper', '']);
      await _git(checkout.path, ['remote', 'add', 'origin', 'http://127.0.0.1:${locked.port}/app.git']);

      final (:branch, :problem) = await originDefaultBranch(checkout.path);

      expect(branch, isNull);
      expect(problem, contains('terminal prompts disabled'));
    });

    test("fails SSH's questions through the user's own SSH command", () async {
      await _git(checkout.path, [
        'config',
        'core.sshCommand',
        r'echo "ask=$SSH_ASKPASS require=$SSH_ASKPASS_REQUIRE" >&2; false',
      ]);
      await _git(checkout.path, ['remote', 'add', 'origin', 'git@example.invalid:acme/app.git']);

      final (:branch, :problem) = await originDefaultBranch(checkout.path);

      expect(branch, isNull);
      expect(problem, contains('ask=false require=force'));
    });
  });

  // The standalone lane runs against the invocation repository, where a commit
  // is local by definition. Cutting the integration branch from `origin/<base>`
  // there bases every step on the last *pushed* state, so a just-committed file
  // is invisible to the whole run — which is how a live workflow reported a
  // seeded specification missing and re-synthesized it.
  group('workflowBranchFollowsRemote', () {
    test('the local posture never follows the remote, however remote-backed the project', () {
      expect(
        workflowBranchFollowsRemote(localFallbackDir: '/repo', projectRemoteUrl: 'https://example.com/org/repo.git'),
        isFalse,
      );
    });

    test('the connected lane follows the remote for a remote-backed project', () {
      expect(
        workflowBranchFollowsRemote(localFallbackDir: null, projectRemoteUrl: 'https://example.com/org/repo.git'),
        isTrue,
      );
    });

    test('a project with no remote is local-ref either way', () {
      expect(workflowBranchFollowsRemote(localFallbackDir: null, projectRemoteUrl: '  '), isFalse);
      expect(workflowBranchFollowsRemote(localFallbackDir: '/repo', projectRemoteUrl: ''), isFalse);
    });
  });

  group('workflowProjectHasNoRemote', () {
    Project project(String remoteUrl) => Project(
      id: 'alpha',
      name: 'alpha',
      remoteUrl: remoteUrl,
      localPath: '/repo',
      defaultBranch: 'main',
      createdAt: DateTime.utc(2026),
    );

    test('holds without a project and for a project configured with no remote', () {
      expect(workflowProjectHasNoRemote(null), isTrue);
      expect(workflowProjectHasNoRemote(project('')), isTrue);
      expect(workflowProjectHasNoRemote(project('  ')), isTrue);
    });

    test('fails for a project cloned from its remote', () {
      expect(workflowProjectHasNoRemote(project('https://example.com/org/repo.git')), isFalse);
    });
  });

  late Directory tempDir;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('dartclaw_workflow_git_support_test_');
  });

  tearDown(() {
    if (tempDir.existsSync()) {
      tempDir.deleteSync(recursive: true);
    }
  });

  for (final hooksPath in ['.husky', '.githooks']) {
    test('host commit sweep runs no git hooks from $hooksPath', () async {
      final repo = await initGitRepo();
      addTearDown(() => repo.delete(recursive: true));
      await _git(repo.path, ['config', 'user.email', 'fixture@example.com']);
      await _git(repo.path, ['config', 'user.name', 'Fixture']);
      final marker = await installMarkerGitHook(repo.path, hooksPath: hooksPath);
      File('${repo.path}/work.txt').writeAsStringSync('work\n');
      await commitWorkflowWorktreeChangesIfNeeded(
        projectDir: repo.path,
        branch: 'main',
        commitMessage: 'fixture changes',
      );
      expect((await _git(repo.path, ['show', 'HEAD:work.txt'])).stdout, 'work\n');
      expect(marker.existsSync(), isFalse);
    });
  }

  test('workflow preview, sweep and merge keep worktree hooks disabled', () async {
    final repo = await initGitRepo();
    addTearDown(() => repo.deleteSync(recursive: true));
    final source = p.join(tempDir.path, 'source');
    expect((await _git(repo.path, ['worktree', 'add', '-b', 'story', source, 'main'])).exitCode, 0);
    final indexMarker = await installMarkerGitHook(source, hookName: 'post-index-change');
    final targetIndexMarker = await installMarkerGitHook(repo.path, hookName: 'post-index-change');
    final mergeMarker = await installMarkerGitHook(repo.path, hookName: 'pre-merge-commit');
    final monitorMarker = await installMarkerGitHook(repo.path, hookName: 'fixture-fsmonitor');
    expect(
      (await _git(repo.path, ['config', 'core.fsmonitor', p.join(repo.path, '.husky', 'fixture-fsmonitor')])).exitCode,
      0,
    );
    File(p.join(source, '.envrc')).writeAsStringSync('fixture\n');
    File(p.join(repo.path, 'unrelated.txt')).writeAsStringSync('fixture\n');

    Future<WorkflowGitPromotionResult> promote([String? approved]) => promoteWorkflowBranchLocally(
      projectDir: repo.path,
      runId: 'hook-fixture',
      branch: 'story',
      integrationBranch: 'main',
      strategy: 'merge',
      approvedCandidate: approved,
    );

    final held = await promote() as WorkflowGitPromotionHeld;
    expect(indexMarker.existsSync(), isFalse);
    expect(targetIndexMarker.existsSync(), isFalse);
    expect(await promote(held.candidate), isA<WorkflowGitPromotionSuccess>());
    expect(indexMarker.existsSync(), isFalse);
    expect(targetIndexMarker.existsSync(), isFalse);
    expect(mergeMarker.existsSync(), isFalse);
    expect(monitorMarker.existsSync(), isFalse);
  });

  test('commitWorkflowWorktreeChangesIfNeeded commits pending changes in the branch worktree', () async {
    final repoDir = Directory(p.join(tempDir.path, 'repo'))..createSync(recursive: true);
    final worktreeDir = p.join(tempDir.path, 'feature-worktree');

    expect((await _git(repoDir.path, ['init', '-b', 'main'])).exitCode, 0);
    expect((await _git(repoDir.path, ['config', 'user.name', 'Workflow Test'])).exitCode, 0);
    expect((await _git(repoDir.path, ['config', 'user.email', 'workflow@test.local'])).exitCode, 0);

    File(p.join(repoDir.path, 'README.md')).writeAsStringSync('base\n');
    expect((await _git(repoDir.path, ['add', 'README.md'])).exitCode, 0);
    expect((await _git(repoDir.path, ['commit', '-m', 'initial'])).exitCode, 0);

    expect((await _git(repoDir.path, ['branch', 'feature/story-1'])).exitCode, 0);
    expect((await _git(repoDir.path, ['worktree', 'add', worktreeDir, 'feature/story-1'])).exitCode, 0);

    File(p.join(worktreeDir, 'notes', 'note.md'))
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('# Note\n- Added from worktree.\n');

    await commitWorkflowWorktreeChangesIfNeeded(
      projectDir: repoDir.path,
      branch: 'feature/story-1',
      commitMessage: 'workflow(S01): prepare promotion',
    );

    final status = await _git(worktreeDir, ['status', '--short', '--untracked-files=all']);
    expect((status.stdout as String).trim(), isEmpty);

    final log = await _git(repoDir.path, ['log', '--format=%s', '-1', 'feature/story-1']);
    expect((log.stdout as String).trim(), 'workflow(S01): prepare promotion');

    final tree = await _git(repoDir.path, ['ls-tree', '-r', '--name-only', 'feature/story-1']);
    expect((tree.stdout as String).split('\n'), contains('notes/note.md'));
  });

  test('commitWorkflowWorktreeChangesIfNeeded is a no-op when the branch has no linked worktree', () async {
    final repoDir = Directory(p.join(tempDir.path, 'repo'))..createSync(recursive: true);

    expect((await _git(repoDir.path, ['init', '-b', 'main'])).exitCode, 0);
    expect((await _git(repoDir.path, ['config', 'user.name', 'Workflow Test'])).exitCode, 0);
    expect((await _git(repoDir.path, ['config', 'user.email', 'workflow@test.local'])).exitCode, 0);

    File(p.join(repoDir.path, 'README.md')).writeAsStringSync('base\n');
    expect((await _git(repoDir.path, ['add', 'README.md'])).exitCode, 0);
    expect((await _git(repoDir.path, ['commit', '-m', 'initial'])).exitCode, 0);

    await commitWorkflowWorktreeChangesIfNeeded(
      projectDir: repoDir.path,
      branch: 'missing/worktree',
      commitMessage: 'workflow(S99): prepare promotion',
    );

    final log = await _git(repoDir.path, ['log', '--format=%s', '-1']);
    expect((log.stdout as String).trim(), 'initial');
  });

  for (final (name, linkPath, linkTarget, writePath) in [
    ('directory', '.agents/skills/shared', 'outside', '.agents/skills/shared/SKILL.md'),
    ('leaf', '.agents/skills/own/SKILL.md', 'outside/SKILL.md', '.agents/skills/own/SKILL.md'),
  ]) {
    test('commitWorkflowFileOnBranch refuses a path through a committed $name symlink and writes nothing', () async {
      final outside = Directory(p.join(tempDir.path, 'outside'))..createSync();
      final outsideFile = File(p.join(outside.path, 'SKILL.md'));
      if (name == 'leaf') outsideFile.writeAsStringSync('host skill\n');
      final repo = await initGitRepo(prefix: 'workflow_file_commit_symlink_');
      addTearDown(() => repo.deleteSync(recursive: true));
      Link(p.join(repo.path, linkPath))
        ..parent.createSync(recursive: true)
        ..createSync(p.join(tempDir.path, linkTarget));
      expect((await _git(repo.path, ['add', '--', linkPath])).exitCode, 0);
      expect((await _git(repo.path, ['commit', '-m', 'link', '--no-gpg-sign'])).exitCode, 0);

      await expectLater(
        commitWorkflowFileOnBranch(
          projectDir: repo.path,
          branch: 'dartclaw/improve/p1',
          baseRef: 'main',
          path: writePath,
          content: 'proposed\n',
          commitMessage: 'proposal',
        ),
        throwsA(isA<StateError>().having((e) => e.message, 'message', contains(writePath))),
      );
      if (name == 'leaf') {
        expect(outsideFile.readAsStringSync(), 'host skill\n');
      } else {
        expect(outsideFile.existsSync(), isFalse);
      }
    });
  }

  for (final onIntegration in [false, true]) {
    test('execution-surface promotion approves the reviewed tree (onIntegration=$onIntegration)', () async {
      final repo = await initGitRepo();
      addTearDown(() => repo.deleteSync(recursive: true));
      final source = p.join(tempDir.path, 'source');
      final integration = p.join(tempDir.path, 'integration');
      expect((await _git(repo.path, ['worktree', 'add', '-b', 'story', source, 'main'])).exitCode, 0);
      expect((await _git(repo.path, ['worktree', 'add', '-b', 'integration', integration, 'main'])).exitCode, 0);
      final file = File(p.join(onIntegration ? integration : source, '.mcp.json'))..writeAsStringSync('{}');
      final before = (await _git(repo.path, ['rev-parse', 'integration'])).stdout;

      Future<WorkflowGitPromotionResult> promote([String? reviewed]) => promoteWorkflowBranchLocally(
        projectDir: repo.path,
        runId: 'held',
        branch: 'story',
        integrationBranch: 'integration',
        strategy: 'merge',
        approvedCandidate: reviewed,
      );

      final first = await promote() as WorkflowGitPromotionHeld;
      expect(first.paths, ['.mcp.json']);
      expect(first.destination, 'integration');
      expect((await _git(repo.path, ['rev-parse', 'integration'])).stdout, before);
      expect((await _git(file.parent.path, ['status', '--porcelain'])).stdout, contains('?? .mcp.json'));

      await _addOriginWithMain(repo.path, p.join(tempDir.path, 'remote.git'));
      final publish = await publishWorkflowBranchLocally(
        projectDir: repo.path,
        branch: onIntegration ? 'integration' : 'story',
        pullRequestBase: 'main',
        approvedCandidate: first.candidate,
      );
      expect(publish.status, WorkflowPublishStatus.held);
      expect(publish.heldCandidate, isNot(first.candidate));

      file.writeAsStringSync('{"changed": true}');
      final second = await promote(first.candidate) as WorkflowGitPromotionHeld;
      expect(second.paths, first.paths);
      expect(second.candidate, isNot(first.candidate));
      expect((await _git(repo.path, ['rev-parse', 'integration'])).stdout, before);

      expect(await promote(second.candidate), isA<WorkflowGitPromotionSuccess>());
      expect((await _git(repo.path, ['show', 'integration:.mcp.json'])).stdout, '{"changed": true}');
    });
  }
  test('execution-surface hold refuses promotion when metadata cannot be read', () async {
    final result = await promoteWorkflowBranchLocally(
      projectDir: tempDir.path,
      runId: 'bad',
      branch: 'story',
      integrationBranch: 'integration',
      strategy: 'merge',
    );
    expect(result, isA<WorkflowGitPromotionError>());
  });

  // A `shared` worktree runs its steps on the integration branch itself, so
  // the step branch and the destination are one branch swept once.
  test('promoteWorkflowBranchLocally commits a step that ran on the integration branch', () async {
    final repo = await initGitRepo();
    addTearDown(() => repo.deleteSync(recursive: true));
    final shared = p.join(tempDir.path, 'shared');
    expect((await _git(repo.path, ['worktree', 'add', '-b', 'integration', shared, 'main'])).exitCode, 0);
    File(p.join(shared, 'spec.md')).writeAsStringSync('# Spec\n');

    final result = await promoteWorkflowBranchLocally(
      projectDir: repo.path,
      runId: 'run-shared',
      branch: 'integration',
      integrationBranch: 'integration',
      strategy: 'squash',
    );

    expect(result, isA<WorkflowGitPromotionSuccess>(), reason: '$result');
    expect((await _git(repo.path, ['show', 'integration:spec.md'])).stdout, '# Spec\n');
    expect((await _git(shared, ['status', '--porcelain'])).stdout, isEmpty);
  });

  test('promoteWorkflowBranchLocally restores the original branch after merging into integration', () async {
    final repoDir = Directory(p.join(tempDir.path, 'repo'))..createSync(recursive: true);
    final worktreeDir = p.join(tempDir.path, 'feature-worktree');
    const integrationBranch = 'dartclaw/workflow/run123/integration';

    expect((await _git(repoDir.path, ['init', '-b', 'main'])).exitCode, 0);
    expect((await _git(repoDir.path, ['config', 'user.name', 'Workflow Test'])).exitCode, 0);
    expect((await _git(repoDir.path, ['config', 'user.email', 'workflow@test.local'])).exitCode, 0);

    File(p.join(repoDir.path, 'README.md')).writeAsStringSync('base\n');
    expect((await _git(repoDir.path, ['add', 'README.md'])).exitCode, 0);
    expect((await _git(repoDir.path, ['commit', '-m', 'initial'])).exitCode, 0);

    expect((await _git(repoDir.path, ['branch', integrationBranch])).exitCode, 0);
    expect((await _git(repoDir.path, ['branch', 'feature/story-1'])).exitCode, 0);
    expect((await _git(repoDir.path, ['worktree', 'add', worktreeDir, 'feature/story-1'])).exitCode, 0);

    File(p.join(worktreeDir, 'notes', 'note.md'))
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('# Note\n- Added from worktree.\n');

    final result = await promoteWorkflowBranchLocally(
      projectDir: repoDir.path,
      runId: 'run-123',
      branch: 'feature/story-1',
      integrationBranch: integrationBranch,
      strategy: 'squash',
      storyId: 'S01',
    );

    expect(result, isA<WorkflowGitPromotionSuccess>());

    final currentBranch = await _git(repoDir.path, ['rev-parse', '--abbrev-ref', 'HEAD']);
    expect((currentBranch.stdout as String).trim(), 'main');

    final tree = await _git(repoDir.path, ['ls-tree', '-r', '--name-only', integrationBranch]);
    expect((tree.stdout as String).split('\n'), contains('notes/note.md'));
  });

  test('promoteWorkflowBranchLocally serializes concurrent promotions into one integration worktree', () async {
    final repoDir = Directory(p.join(tempDir.path, 'repo'))..createSync(recursive: true);
    final storyOneWorktree = p.join(tempDir.path, 'story-one-worktree');
    final storyTwoWorktree = p.join(tempDir.path, 'story-two-worktree');
    const integrationBranch = 'dartclaw/workflow/run123/integration';

    expect((await _git(repoDir.path, ['init', '-b', 'main'])).exitCode, 0);
    expect((await _git(repoDir.path, ['config', 'user.name', 'Workflow Test'])).exitCode, 0);
    expect((await _git(repoDir.path, ['config', 'user.email', 'workflow@test.local'])).exitCode, 0);

    File(p.join(repoDir.path, 'README.md')).writeAsStringSync('base\n');
    expect((await _git(repoDir.path, ['add', 'README.md'])).exitCode, 0);
    expect((await _git(repoDir.path, ['commit', '-m', 'initial'])).exitCode, 0);

    expect((await _git(repoDir.path, ['branch', integrationBranch])).exitCode, 0);
    expect((await _git(repoDir.path, ['branch', 'feature/story-1'])).exitCode, 0);
    expect((await _git(repoDir.path, ['branch', 'feature/story-2'])).exitCode, 0);
    expect((await _git(repoDir.path, ['worktree', 'add', storyOneWorktree, 'feature/story-1'])).exitCode, 0);
    expect((await _git(repoDir.path, ['worktree', 'add', storyTwoWorktree, 'feature/story-2'])).exitCode, 0);

    File(p.join(storyOneWorktree, 'notes', 'story-one.md'))
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('# Story One\n');
    File(p.join(storyTwoWorktree, 'notes', 'story-two.md'))
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('# Story Two\n');

    final results = await Future.wait([
      promoteWorkflowBranchLocally(
        projectDir: repoDir.path,
        runId: 'run-123',
        branch: 'feature/story-1',
        integrationBranch: integrationBranch,
        strategy: 'squash',
        storyId: 'S01',
      ),
      promoteWorkflowBranchLocally(
        projectDir: repoDir.path,
        runId: 'run-123',
        branch: 'feature/story-2',
        integrationBranch: integrationBranch,
        strategy: 'squash',
        storyId: 'S02',
      ),
    ]);

    expect(results, everyElement(isA<WorkflowGitPromotionSuccess>()));

    final status = await _git(repoDir.path, ['status', '--porcelain', '--untracked-files=all']);
    expect((status.stdout as String).trim(), isEmpty);

    final tree = await _git(repoDir.path, ['ls-tree', '-r', '--name-only', integrationBranch]);
    final files = (tree.stdout as String).split('\n');
    expect(files, containsAll(['notes/story-one.md', 'notes/story-two.md']));
  });

  test('promoteWorkflowBranchLocally merges in a temporary integration worktree when checkout is dirty', () async {
    final repoDir = Directory(p.join(tempDir.path, 'repo'))..createSync(recursive: true);
    final worktreeDir = p.join(tempDir.path, 'feature-worktree');
    const integrationBranch = 'dartclaw/workflow/run123/integration';

    expect((await _git(repoDir.path, ['init', '-b', 'main'])).exitCode, 0);
    expect((await _git(repoDir.path, ['config', 'user.name', 'Workflow Test'])).exitCode, 0);
    expect((await _git(repoDir.path, ['config', 'user.email', 'workflow@test.local'])).exitCode, 0);

    File(p.join(repoDir.path, 'README.md')).writeAsStringSync('base\n');
    File(p.join(repoDir.path, 'docs', 'STATE.md'))
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('clean\n');
    expect((await _git(repoDir.path, ['add', 'README.md', 'docs/STATE.md'])).exitCode, 0);
    expect((await _git(repoDir.path, ['commit', '-m', 'initial'])).exitCode, 0);

    expect((await _git(repoDir.path, ['branch', integrationBranch])).exitCode, 0);
    expect((await _git(repoDir.path, ['branch', 'feature/story-1'])).exitCode, 0);
    expect((await _git(repoDir.path, ['worktree', 'add', worktreeDir, 'feature/story-1'])).exitCode, 0);

    File(p.join(worktreeDir, 'notes', 'note.md'))
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('# Note\n');
    File(p.join(repoDir.path, 'docs', 'STATE.md')).writeAsStringSync('dirty in main checkout\n');

    final result = await promoteWorkflowBranchLocally(
      projectDir: repoDir.path,
      runId: 'run-123',
      branch: 'feature/story-1',
      integrationBranch: integrationBranch,
      strategy: 'squash',
      storyId: 'S01',
    );

    expect(result, isA<WorkflowGitPromotionSuccess>());

    final tree = await _git(repoDir.path, ['ls-tree', '-r', '--name-only', integrationBranch]);
    expect((tree.stdout as String).split('\n'), contains('notes/note.md'));

    final status = await _git(repoDir.path, ['status', '--porcelain', '--untracked-files=all']);
    expect((status.stdout as String).trim(), 'M docs/STATE.md');
  });

  for (final remotePush in [false, true]) {
    for (final committed in [false, true]) {
      test('execution-surface publish hold (remotePush=$remotePush, committed=$committed)', () async {
        final repo = await initGitRepo();
        addTearDown(() => repo.deleteSync(recursive: true));
        await _git(repo.path, ['checkout', '-b', 'publish']);
        File(p.join(repo.path, '.mcp.json')).writeAsStringSync('{}');
        if (committed) {
          expect((await _git(repo.path, ['add', '.mcp.json'])).exitCode, 0);
          expect(
            (await _git(repo.path, [
              '-c',
              'user.name=Fixture',
              '-c',
              'user.email=fixture@example.com',
              'commit',
              '-m',
              'execution file',
            ])).exitCode,
            0,
          );
        }
        final remote = p.join(tempDir.path, 'remote.git');
        await _addOriginWithMain(repo.path, remote);
        final before = (await _git(repo.path, ['rev-parse', 'HEAD'])).stdout;
        var pushed = 0;
        var fetched = 0;
        Future<WorkflowGitPublishResult> publish([String? reviewed]) => remotePush
            ? publishWorkflowBranchWithRemotePush(
                projectDir: repo.path,
                branch: 'publish',
                pullRequestBase: 'main',
                destination: remote,
                approvedCandidate: reviewed,
                pushBranch: (revision) async {
                  pushed++;
                  expect((await _git(repo.path, ['push', 'origin', '$revision:refs/heads/publish'])).exitCode, 0);
                  return const PushSuccess();
                },
                fetchPullRequestBase: () => _fetchMain(repo.path),
                fetchRemoteTrackingRef: () {
                  fetched++;
                  return _git(repo.path, ['fetch', 'origin', 'refs/heads/publish:refs/remotes/origin/publish']);
                },
              )
            : publishWorkflowBranchLocally(
                projectDir: repo.path,
                branch: 'publish',
                pullRequestBase: 'main',
                approvedCandidate: reviewed,
              );
        final first = await publish();
        expect(first.status, WorkflowPublishStatus.held);
        expect(first.heldPaths, ['.mcp.json']);
        expect(first.heldCandidate, isNotNull);
        expect((await _git(repo.path, ['rev-parse', 'HEAD'])).stdout, before);
        expect(
          (await _git(repo.path, ['status', '--porcelain'])).stdout,
          committed ? isEmpty : contains('?? .mcp.json'),
        );
        expect(pushed, 0);
        expect(fetched, 0);

        File(p.join(repo.path, '.mcp.json')).writeAsStringSync('{"changed": true}');
        final second = await publish(first.heldCandidate);
        expect(second.status, WorkflowPublishStatus.held);
        expect(second.heldPaths, first.heldPaths);
        expect(second.heldCandidate, isNot(first.heldCandidate));
        expect((await _git(remote, ['show-ref', '--verify', 'refs/heads/publish'])).exitCode, isNot(0));

        final released = await publish(second.heldCandidate);
        expect(released.status, WorkflowPublishStatus.success, reason: released.error);
        expect((await _git(remote, ['show', 'publish:.mcp.json'])).stdout, '{"changed": true}');
        expect(pushed, remotePush ? 1 : 0);
        expect(fetched, remotePush ? 1 : 0);
      });
    }
    test('execution-surface publish metadata errors refuse push (remotePush=$remotePush)', () async {
      var pushed = false;
      final result = remotePush
          ? await publishWorkflowBranchWithRemotePush(
              projectDir: tempDir.path,
              branch: 'publish',
              pullRequestBase: 'main',
              pushBranch: (revision) async {
                pushed = true;
                return const PushSuccess();
              },
              fetchPullRequestBase: () async => ProcessResult(0, 0, '', ''),
              fetchRemoteTrackingRef: () async => ProcessResult(0, 0, '', ''),
            )
          : await publishWorkflowBranchLocally(projectDir: tempDir.path, branch: 'publish', pullRequestBase: 'main');
      expect(result.status, WorkflowPublishStatus.failed);
      expect(result.error, contains('inspect execution surface'));
      expect(pushed, isFalse);
    });
  }

  test('execution-surface publish ignores another checkout that will not be swept', () async {
    final repo = await initGitRepo();
    addTearDown(() => repo.deleteSync(recursive: true));
    await _addOriginWithMain(repo.path, p.join(tempDir.path, 'remote.git'));
    expect((await _git(repo.path, ['branch', 'publish'])).exitCode, 0);
    File(p.join(repo.path, '.envrc')).writeAsStringSync('unswept checkout changes');
    final result = await publishWorkflowBranchLocally(
      projectDir: repo.path,
      branch: 'publish',
      pullRequestBase: 'main',
    );
    expect(result.status, WorkflowPublishStatus.success);
    expect((await _git(repo.path, ['status', '--porcelain'])).stdout, contains('.envrc'));
    expect(
      (await _git(repo.path, ['ls-tree', '-r', '--name-only', 'origin/publish'])).stdout,
      isNot(contains('.envrc')),
    );
  });

  test('execution-surface publish approval does not follow a replacement push URL', () async {
    final repo = await initGitRepo();
    addTearDown(() => repo.deleteSync(recursive: true));
    final replacement = p.join(tempDir.path, 'replacement.git');
    await _addOriginWithMain(repo.path, p.join(tempDir.path, 'original.git'));
    expect((await _git(repo.path, ['switch', '-c', 'publish'])).exitCode, 0);
    File(p.join(repo.path, '.envrc')).writeAsStringSync('fixture\n');

    Future<WorkflowGitPublishResult> publish([String? approved]) => publishWorkflowBranchLocally(
      projectDir: repo.path,
      branch: 'publish',
      pullRequestBase: 'main',
      approvedCandidate: approved,
    );

    final held = await publish();
    expect(held.status, WorkflowPublishStatus.held, reason: held.error);
    expect((await _git(repo.path, ['remote', 'set-url', '--push', 'origin', replacement])).exitCode, 0);
    final changedDestination = await publish(held.heldCandidate);
    expect(changedDestination.status, WorkflowPublishStatus.held, reason: changedDestination.error);
    expect(changedDestination.heldCandidate, isNot(held.heldCandidate));
    expect(changedDestination.heldDestination, 'origin/publish');
  });

  test('execution-surface publish approval does not follow a changed pull-request handoff', () async {
    final repo = await initGitRepo();
    addTearDown(() => repo.deleteSync(recursive: true));
    expect((await _git(repo.path, ['switch', '-c', 'publish'])).exitCode, 0);
    File(p.join(repo.path, '.envrc')).writeAsStringSync('fixture\n');
    expect((await _git(repo.path, ['add', '.envrc'])).exitCode, 0);
    expect((await _git(repo.path, ['commit', '-m', 'prepare handoff'])).exitCode, 0);
    final prepared = await _git(repo.path, ['rev-parse', 'HEAD']);
    expect(prepared.exitCode, 0);
    final headSha = (prepared.stdout as String).trim();
    final pushed = <String>[];

    Future<WorkflowGitPublishResult> publish(String handoffDigest, [String? approved]) =>
        publishWorkflowBranchWithRemotePush(
          projectDir: repo.path,
          branch: 'publish',
          pullRequestBase: 'main',
          approvedCandidate: approved,
          handoff: WorkflowPullRequestHandoff(
            directory: repo.path,
            base: 'main',
            head: 'publish',
            headSha: headSha,
            attachments: const [],
            digest: handoffDigest,
          ),
          fetchPullRequestBase: () => _fetchMain(repo.path),
          pushBranch: (revision) async {
            pushed.add(revision);
            return const PushSuccess();
          },
        );

    final held = await publish('handoff-a');
    expect(held.status, WorkflowPublishStatus.held, reason: held.error);
    final changedHandoff = await publish('handoff-b', held.heldCandidate);
    expect(changedHandoff.status, WorkflowPublishStatus.held, reason: changedHandoff.error);
    expect(changedHandoff.heldCandidate, isNot(held.heldCandidate));
    expect(pushed, isEmpty);
    final released = await publish('handoff-b', changedHandoff.heldCandidate);
    expect(released.status, WorkflowPublishStatus.success, reason: released.error);
    expect(pushed, [headSha]);
  });

  Future<({Directory repo, Future<WorkflowGitPublishResult> Function([String?]) publish, bool Function() pushed})>
  filteredPublishFixture(String cleanFilter) async {
    final repo = await initGitRepo();
    addTearDown(() => repo.deleteSync(recursive: true));
    expect((await _git(repo.path, ['switch', '-c', 'publish'])).exitCode, 0);
    expect((await _git(repo.path, ['config', 'filter.fixture.clean', cleanFilter])).exitCode, 0);
    File(p.join(repo.path, '.gitattributes')).writeAsStringSync('.envrc filter=fixture\n');
    File(p.join(repo.path, '.envrc')).writeAsStringSync('original\n');
    var pushed = false;
    Future<WorkflowGitPublishResult> publish([String? approved]) => publishWorkflowBranchWithRemotePush(
      projectDir: repo.path,
      branch: 'publish',
      pullRequestBase: 'main',
      approvedCandidate: approved,
      fetchPullRequestBase: () => _fetchMain(repo.path),
      pushBranch: (_) async {
        pushed = true;
        return const PushSuccess();
      },
    );
    return (repo: repo, publish: publish, pushed: () => pushed);
  }

  test('execution-surface preview stages through configured filters, so the approved sweep publishes', () async {
    final fixture = await filteredPublishFixture("sed 's/original/changed/'");

    final held = await fixture.publish();
    expect(held.status, WorkflowPublishStatus.held, reason: held.error);
    expect((await _git(fixture.repo.path, ['status', '--porcelain'])).stdout, contains('?? .envrc'));
    final released = await fixture.publish(held.heldCandidate);
    expect(released.status, WorkflowPublishStatus.success, reason: released.error);
    expect(fixture.pushed(), isTrue);
    expect((await _git(fixture.repo.path, ['show', 'publish:.envrc'])).stdout, 'changed\n');
  });

  test('execution-surface sweep refuses a tree that differs from the approved preview', () async {
    // The preview stages into a scratch index named by GIT_INDEX_FILE; the
    // sweep uses the worktree's own index, so this filter cleans differently.
    final fixture = await filteredPublishFixture(
      r"""if [ -n "$GIT_INDEX_FILE" ]; then cat; else sed 's/original/changed/'; fi""",
    );
    final head = (await _git(fixture.repo.path, ['rev-parse', 'HEAD'])).stdout;

    final held = await fixture.publish();
    expect(held.status, WorkflowPublishStatus.held, reason: held.error);
    final released = await fixture.publish(held.heldCandidate);
    expect(released.status, WorkflowPublishStatus.failed);
    expect(released.error, contains('Git staged a different tree'));
    expect(fixture.pushed(), isFalse);
    expect((await _git(fixture.repo.path, ['rev-parse', 'HEAD'])).stdout, head);
  });

  for (final splitIndex in [true, false]) {
    test('execution-surface preview refuses an unusable index (split=$splitIndex)', () async {
      final repo = await initGitRepo();
      addTearDown(() => repo.deleteSync(recursive: true));
      expect((await _git(repo.path, ['switch', '-c', 'publish'])).exitCode, 0);
      if (splitIndex) {
        expect((await _git(repo.path, ['update-index', '--split-index'])).exitCode, 0);
      } else {
        File(p.join(repo.path, '.git', 'index')).deleteSync();
      }

      final result = await publishWorkflowBranchWithRemotePush(
        projectDir: repo.path,
        branch: 'publish',
        pullRequestBase: 'main',
        fetchPullRequestBase: () => _fetchMain(repo.path),
        pushBranch: (_) async => throw StateError('Push would deliver an unreadable index.'),
      );
      expect(result.status, WorkflowPublishStatus.failed);
      expect(result.error, contains(splitIndex ? 'cannot preview a split index' : 'index'));
    });
  }

  test('preview preserves tracked paths omitted by sparse checkout', () async {
    final repo = await initGitRepo(extraFiles: {'.github/workflows/example.yml': 'fixture\n', 'docs/note': 'base\n'});
    addTearDown(() => repo.deleteSync(recursive: true));
    expect((await _git(repo.path, ['switch', '-c', 'publish'])).exitCode, 0);
    expect((await _git(repo.path, ['sparse-checkout', 'set', '--cone', '--sparse-index', 'docs'])).exitCode, 0);
    expect(File(p.join(repo.path, '.github', 'workflows', 'example.yml')).existsSync(), isFalse);
    File(p.join(repo.path, 'docs', 'note')).writeAsStringSync('edited\n');

    final result = await publishWorkflowBranchWithRemotePush(
      projectDir: repo.path,
      branch: 'publish',
      pullRequestBase: 'main',
      fetchPullRequestBase: () => _fetchMain(repo.path),
      pushBranch: (revision) async {
        expect((await _git(repo.path, ['show', '$revision:.github/workflows/example.yml'])).stdout, 'fixture\n');
        expect((await _git(repo.path, ['show', '$revision:docs/note'])).stdout, 'edited\n');
        return const PushSuccess();
      },
    );
    expect(result.status, WorkflowPublishStatus.success, reason: result.error);
  });

  test('publishWorkflowBranchLocally refreshes the origin tracking ref after push', () async {
    final remoteDir = Directory(p.join(tempDir.path, 'remote.git'))..createSync(recursive: true);
    final repoDir = Directory(p.join(tempDir.path, 'repo'));

    expect((await _git(tempDir.path, ['init', '--bare', remoteDir.path])).exitCode, 0);
    expect((await _git(tempDir.path, ['clone', remoteDir.path, repoDir.path])).exitCode, 0);
    expect((await _git(repoDir.path, ['config', 'user.name', 'Workflow Test'])).exitCode, 0);
    expect((await _git(repoDir.path, ['config', 'user.email', 'workflow@test.local'])).exitCode, 0);

    File(p.join(repoDir.path, 'README.md')).writeAsStringSync('base\n');
    expect((await _git(repoDir.path, ['add', 'README.md'])).exitCode, 0);
    expect((await _git(repoDir.path, ['commit', '-m', 'initial'])).exitCode, 0);
    expect((await _git(repoDir.path, ['push', 'origin', 'HEAD:main'])).exitCode, 0);

    const branch = 'dartclaw/workflow/run123/integration';
    expect((await _git(repoDir.path, ['checkout', '-b', branch])).exitCode, 0);

    final result = await publishWorkflowBranchLocally(
      projectDir: repoDir.path,
      branch: branch,
      pullRequestBase: 'main',
    );

    expect(result.status, WorkflowPublishStatus.success);

    final remoteTracking = await _git(repoDir.path, ['rev-parse', '--verify', 'origin/$branch']);
    expect(remoteTracking.exitCode, 0);
  });

  test('publishWorkflowBranchWithRemotePush delegates push and refreshes the origin tracking ref', () async {
    final remoteDir = Directory(p.join(tempDir.path, 'remote.git'))..createSync(recursive: true);
    final repoDir = Directory(p.join(tempDir.path, 'repo'));

    expect((await _git(tempDir.path, ['init', '--bare', remoteDir.path])).exitCode, 0);
    expect((await _git(tempDir.path, ['clone', remoteDir.path, repoDir.path])).exitCode, 0);
    expect((await _git(repoDir.path, ['config', 'user.name', 'Workflow Test'])).exitCode, 0);
    expect((await _git(repoDir.path, ['config', 'user.email', 'workflow@test.local'])).exitCode, 0);

    File(p.join(repoDir.path, 'README.md')).writeAsStringSync('base\n');
    expect((await _git(repoDir.path, ['add', 'README.md'])).exitCode, 0);
    expect((await _git(repoDir.path, ['commit', '-m', 'initial'])).exitCode, 0);
    expect((await _git(repoDir.path, ['push', 'origin', 'HEAD:main'])).exitCode, 0);

    const branch = 'dartclaw/workflow/run123/integration';
    expect((await _git(repoDir.path, ['checkout', '-b', branch])).exitCode, 0);
    File(p.join(repoDir.path, 'notes', 'publish.md'))
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('ready\n');

    var pushed = false;
    var fetched = false;
    final result = await publishWorkflowBranchWithRemotePush(
      projectDir: repoDir.path,
      branch: branch,
      pullRequestBase: 'main',
      fetchPullRequestBase: () => _git(repoDir.path, ['fetch', 'origin', 'main:refs/remotes/origin/main']),
      pushBranch: (revision) async {
        pushed = true;
        File(p.join(repoDir.path, 'late-edit.md')).writeAsStringSync('added after validation\n');
        expect((await _git(repoDir.path, ['add', 'late-edit.md'])).exitCode, 0);
        expect((await _git(repoDir.path, ['commit', '-m', 'unrelated local edit'])).exitCode, 0);
        final push = await _git(repoDir.path, ['push', 'origin', '$revision:refs/heads/$branch']);
        expect(push.exitCode, 0);
        return const PushSuccess();
      },
      fetchRemoteTrackingRef: () {
        fetched = true;
        return _git(repoDir.path, ['fetch', '--no-tags', 'origin', 'refs/heads/$branch:refs/remotes/origin/$branch']);
      },
    );

    expect(result.status, WorkflowPublishStatus.success);
    expect(pushed, isTrue);
    expect(fetched, isTrue);

    final remoteTracking = await _git(repoDir.path, ['rev-parse', '--verify', 'origin/$branch']);
    expect(remoteTracking.exitCode, 0);
    final tree = await _git(repoDir.path, ['ls-tree', '-r', '--name-only', 'origin/$branch']);
    expect((tree.stdout as String).split('\n'), contains('notes/publish.md'));
    expect((tree.stdout as String).split('\n'), isNot(contains('late-edit.md')));
    final log = await _git(repoDir.path, ['log', '--format=%s', '-1', 'origin/$branch']);
    expect((log.stdout as String).trim(), 'workflow: prepare publish');
  });

  test('publishWorkflowBranchWithRemotePush returns structured auth failures without fetching', () async {
    final repoDir = Directory(p.join(tempDir.path, 'repo'))..createSync(recursive: true);

    expect((await _git(repoDir.path, ['init', '-b', 'main'])).exitCode, 0);
    expect((await _git(repoDir.path, ['config', 'user.name', 'Workflow Test'])).exitCode, 0);
    expect((await _git(repoDir.path, ['config', 'user.email', 'workflow@test.local'])).exitCode, 0);
    File(p.join(repoDir.path, 'README.md')).writeAsStringSync('base\n');
    expect((await _git(repoDir.path, ['add', 'README.md'])).exitCode, 0);
    expect((await _git(repoDir.path, ['commit', '-m', 'initial'])).exitCode, 0);

    var fetched = false;
    final result = await publishWorkflowBranchWithRemotePush(
      projectDir: repoDir.path,
      branch: 'main',
      pullRequestBase: 'main',
      fetchPullRequestBase: () => _fetchMain(repoDir.path),
      pushBranch: (revision) async => const PushAuthFailure('Authentication denied (credential: github-main).'),
      fetchRemoteTrackingRef: () {
        fetched = true;
        return _git(repoDir.path, ['fetch', '--no-tags', 'origin', 'main']);
      },
    );

    expect(result.status, WorkflowPublishStatus.failed);
    expect(result.error, contains('Authentication failed'));
    expect(result.error, contains('github-main'));
    expect(fetched, isFalse);
  });

  group('landWorkflowBranch', () {
    const branch = 'dartclaw/workflow/run1';
    late Directory repo;
    late String integration;

    Future<String> git(String directory, List<String> arguments) async {
      final result = await _git(directory, arguments);
      expect(result.exitCode, 0, reason: 'git ${arguments.join(' ')}: ${result.stderr}');
      return (result.stdout as String).trim();
    }

    // The run's result: one commit on the integration branch and, still pending in its worktree, a README edit and a
    // new file.
    setUp(() async {
      repo = await initGitRepo(
        prefix: 'workflow_land_',
        extraFiles: {'notes.md': 'notes\n', '.gitignore': 'local.cfg\n'},
      );
      addTearDown(() => repo.deleteSync(recursive: true));
      integration = p.join(tempDir.path, 'integration');
      await git(repo.path, ['worktree', 'add', '-b', branch, integration, 'main']);
      File(p.join(integration, 'committed.txt')).writeAsStringSync('committed\n');
      await git(integration, ['add', 'committed.txt']);
      await git(integration, ['commit', '-m', 'step', '--no-gpg-sign']);
      File(p.join(integration, 'README.md')).writeAsStringSync('result\n');
      File(p.join(integration, 'pending.txt')).writeAsStringSync('pending\n');
    });

    Future<WorkflowGitLandingResult> land({String baseRef = 'main'}) =>
        landWorkflowBranch(projectDir: repo.path, branch: branch, baseRef: baseRef);

    Future<void> expectResultCommitted() async {
      expect(await git(repo.path, ['show', '$branch:committed.txt']), 'committed');
      expect(await git(repo.path, ['show', '$branch:pending.txt']), 'pending');
      expect(await git(repo.path, ['show', '$branch:README.md']), 'result');
      expect(await git(integration, ['status', '--porcelain']), isEmpty);
    }

    /// Everything of the user's that a kept result must leave alone.
    Future<Map<String, Object>> userState() async => {
      'main': await git(repo.path, ['rev-parse', 'refs/heads/main']),
      'HEAD': await git(repo.path, ['rev-parse', 'HEAD']),
      'HEAD branch': await git(repo.path, ['rev-parse', '--abbrev-ref', 'HEAD']),
      'index': await git(repo.path, ['ls-files', '--stage']),
      'status': await git(repo.path, ['status', '--porcelain', '--untracked-files=all', '--ignored']),
      'stash': await git(repo.path, ['stash', 'list']),
      'files': {for (final file in repo.listSync().whereType<File>()) p.basename(file.path): file.readAsStringSync()},
    };

    test(
      'moves the checked-out base forward to the committed result and keeps an unrelated uncommitted edit',
      () async {
        File(p.join(repo.path, 'notes.md')).writeAsStringSync('my edit\n');

        final result = await land();

        expect(result.keptReason, isNull);
        await expectResultCommitted();
        expect(await git(repo.path, ['rev-parse', 'main']), await git(repo.path, ['rev-parse', branch]));
        expect(await git(repo.path, ['symbolic-ref', '--short', 'HEAD']), 'main');
        expect(File(p.join(repo.path, 'pending.txt')).readAsStringSync(), 'pending\n');
        expect(File(p.join(repo.path, 'README.md')).readAsStringSync(), 'result\n');
        expect(File(p.join(repo.path, 'notes.md')).readAsStringSync(), 'my edit\n');
        expect(await git(repo.path, ['status', '--porcelain']), 'M notes.md');
      },
    );

    test('moves a base forward in the linked worktree that has it checked out', () async {
      await git(repo.path, ['switch', '-c', 'other']);
      final other = await git(repo.path, ['rev-parse', 'other']);
      final baseCheckout = p.join(tempDir.path, 'base-checkout');
      await git(repo.path, ['worktree', 'add', baseCheckout, 'main']);
      File(p.join(baseCheckout, 'notes.md')).writeAsStringSync('my edit\n');

      final result = await land();

      expect(result.keptReason, isNull);
      await expectResultCommitted();
      expect(await git(baseCheckout, ['rev-parse', 'HEAD']), await git(repo.path, ['rev-parse', branch]));
      expect(await git(baseCheckout, ['symbolic-ref', '--short', 'HEAD']), 'main');
      expect(File(p.join(baseCheckout, 'pending.txt')).readAsStringSync(), 'pending\n');
      expect(await git(baseCheckout, ['status', '--porcelain']), 'M notes.md');
      expect(await git(repo.path, ['rev-parse', 'HEAD']), other);
      expect(await git(repo.path, ['status', '--porcelain']), isEmpty);
    });

    test('moves a base that is checked out nowhere and leaves the checkout alone', () async {
      await git(repo.path, ['switch', '-c', 'other']);
      File(p.join(repo.path, 'README.md')).writeAsStringSync('my edit\n');
      final before = await userState();

      final result = await land();

      expect(result.keptReason, isNull);
      await expectResultCommitted();
      expect(await git(repo.path, ['rev-parse', 'main']), await git(repo.path, ['rev-parse', branch]));
      expect(await userState(), {
        ...before,
        'main': await git(repo.path, ['rev-parse', branch]),
      });
    });

    test('has landed when the base already holds the result and moved on', () async {
      await git(integration, ['restore', 'README.md']);
      File(p.join(integration, 'pending.txt')).deleteSync();
      await git(repo.path, ['merge', '--quiet', branch]);
      File(p.join(repo.path, 'notes.md')).writeAsStringSync('newer\n');
      await git(repo.path, ['commit', '-am', 'meanwhile', '--no-gpg-sign']);
      final before = await userState();

      expect((await land()).keptReason, isNull);
      expect(await userState(), before);
    });

    Future<void> editReadme() async => File(p.join(repo.path, 'README.md')).writeAsStringSync('my edit\n');

    final fallbacks =
        <({String name, Future<void> Function() arrange, Future<String> Function() baseRef, List<String> reasons})>[
          (
            name: 'a base that gained a commit',
            arrange: () async {
              File(p.join(repo.path, 'notes.md')).writeAsStringSync('newer\n');
              await git(repo.path, ['commit', '-am', 'meanwhile', '--no-gpg-sign']);
            },
            baseRef: () async => 'main',
            reasons: ['"main"', 'has commits the result lacks'],
          ),
          // No merge runs here to refuse on its own; moving the ref would drop the commit.
          (
            name: 'a base checked out nowhere that gained a commit',
            arrange: () async {
              File(p.join(repo.path, 'notes.md')).writeAsStringSync('newer\n');
              await git(repo.path, ['commit', '-am', 'meanwhile', '--no-gpg-sign']);
              await git(repo.path, ['switch', '-c', 'other']);
            },
            baseRef: () async => 'main',
            reasons: ['"main"', 'has commits the result lacks'],
          ),
          // Aborting the rebase puts the base back where it was, and cleanup has deleted a landed branch by then.
          (
            name: 'a base that is being rebased',
            arrange: () async {
              final rebase = await Process.run('git', [
                'rebase',
                '--exec',
                'false',
                '--root',
              ], workingDirectory: repo.path);
              expect(rebase.exitCode, isNot(0), reason: 'the rebase stops at its first exec');
              expect(await git(repo.path, ['rev-parse', '--abbrev-ref', 'HEAD']), 'HEAD');
            },
            baseRef: () async => 'main',
            reasons: ['"main"', 'checked out at'],
          ),
          (
            name: 'a remote-tracking base',
            arrange: () => git(repo.path, ['update-ref', 'refs/remotes/origin/main', 'main']),
            baseRef: () async => 'origin/main',
            reasons: ['"origin/main" is not a local branch'],
          ),
          (
            name: 'a commit as the base',
            arrange: () async {},
            baseRef: () => git(repo.path, ['rev-parse', 'main']),
            reasons: ['is not a local branch'],
          ),
          (
            name: 'no recorded base',
            arrange: () async {},
            baseRef: () async => ' ',
            reasons: ['records no base branch'],
          ),
          (
            name: 'conflicting uncommitted changes',
            arrange: editReadme,
            baseRef: () async => 'main',
            reasons: ['"main"', 'README.md'],
          ),
          (
            name: 'conflicting staged changes',
            arrange: () async {
              await editReadme();
              await git(repo.path, ['add', 'README.md']);
            },
            baseRef: () async => 'main',
            reasons: ['"main"', 'README.md'],
          ),
          (
            name: 'conflicting uncommitted changes that merge.autoStash would stash',
            arrange: () async {
              await git(repo.path, ['config', 'merge.autoStash', 'true']);
              await editReadme();
            },
            baseRef: () async => 'main',
            reasons: ['"main"', 'README.md'],
          ),
          (
            name: 'a conflicting untracked file',
            arrange: () async => File(p.join(repo.path, 'pending.txt')).writeAsStringSync('mine\n'),
            baseRef: () async => 'main',
            reasons: ['"main"', 'pending.txt'],
          ),
          // Git's merge replaces ignored files without a word unless told not to, and no commit holds their content.
          (
            name: 'a conflicting ignored file',
            arrange: () async {
              File(p.join(repo.path, 'local.cfg')).writeAsStringSync('mine\n');
              File(p.join(integration, 'local.cfg')).writeAsStringSync('result\n');
              await git(integration, ['add', '--force', 'local.cfg']);
            },
            baseRef: () async => 'main',
            reasons: ['"main"', 'local.cfg'],
          ),
          (
            name: 'an execution-surface change that is only pending',
            arrange: () async => File(p.join(integration, '.githooks', 'pre-commit'))
              ..parent.createSync()
              ..writeAsStringSync('#!/bin/sh\n'),
            baseRef: () async => 'main',
            reasons: ['"main"', '.githooks/pre-commit'],
          ),
        ];
    for (final fallback in fallbacks) {
      test('keeps the committed result on the integration branch for ${fallback.name}', () async {
        await fallback.arrange();
        final baseRef = await fallback.baseRef();
        final before = await userState();

        final result = await land(baseRef: baseRef);

        // First, so that a wrongly moved base reports what it did to the user's files.
        expect(await userState(), before);
        expect(result.keptReason, allOf(fallback.reasons.map(contains).toList()));
        await expectResultCommitted();
      });
    }
  });

  group('uncommittedWorktrees', () {
    late HostWorktreeTamperFixture fixture;

    setUp(() async => fixture = await HostWorktreeTamperFixture.create());
    tearDown(() => fixture.dispose());

    Future<List<String>> uncommitted() => buildWorkflowCleanupPlan('run', [
      for (final path in [fixture.projectDir, fixture.worktreePath])
        Task(
          id: p.basename(path),
          title: 'Step',
          description: 'x',
          createdAt: DateTime.utc(2026),
          workflowRunId: 'run',
          worktreeJson: {'path': path, 'branch': fixture.branch},
        ),
    ], projectDir: fixture.projectDir).uncommittedWorktrees();

    test('names a worktree with a tracked or an untracked change, never the project checkout', () async {
      File(p.join(fixture.projectDir, 'README.md')).writeAsStringSync('the operator\'s own edit\n');
      expect(await uncommitted(), isEmpty);

      fixture.write('README.md');
      expect(await uncommitted(), [fixture.worktreePath]);

      fixture.write('README.md', 'fixture\n');
      expect(await uncommitted(), isEmpty);

      fixture.write('nested/new.txt');
      expect(await uncommitted(), [fixture.worktreePath]);
    });

    test('names a worktree Git cannot read, runs none of its config, and skips one that is gone', () async {
      await fixture.rewriteGitlinkToAgentGitdir();
      expect(await uncommitted(), [fixture.worktreePath]);
      expect(fixture.existingMarkers, isEmpty);

      Directory(fixture.worktreePath).deleteSync(recursive: true);
      expect(await uncommitted(), isEmpty);
    });
  });

  test('cleaning up a merge-resolve attempt never touches the project checkout', () async {
    final fixture = await HostWorktreeTamperFixture.create();
    addTearDown(fixture.dispose);
    final tip = ((await _git(fixture.projectDir, ['rev-parse', fixture.branch])).stdout as String).trim();
    // An unfinished rebase leaves the story branch checked out nowhere.
    await _git(fixture.worktreePath, ['checkout', '--detach']);
    final edited = File(p.join(fixture.projectDir, 'README.md'))..writeAsStringSync('the operator\'s own edit\n');
    final untracked = File(p.join(fixture.projectDir, 'notes.txt'))..writeAsStringSync('only copy\n');

    final error = await cleanupWorktreeForRetry(
      projectDir: fixture.projectDir,
      branch: fixture.branch,
      preAttemptSha: tip,
    );
    final captured = await captureAndCleanWorktreeForRetry(projectDir: fixture.projectDir, branch: fixture.branch);

    expect(error, contains('no worktree has branch "${fixture.branch}" checked out'));
    expect(captured.cleanupError, error);
    expect(edited.readAsStringSync(), 'the operator\'s own edit\n');
    expect(untracked.readAsStringSync(), 'only copy\n');
  });

  group('tampered worktree gitlink', () {
    late HostWorktreeTamperFixture fixture;

    setUp(() async {
      fixture = await HostWorktreeTamperFixture.create();
      fixture.write('work.txt');
      fixture.write('.envrc');
    });
    tearDown(() => fixture.dispose());

    Future<String> branchTip() async =>
        ((await HostWorktreeTamperFixture.git(fixture.projectDir, ['rev-parse', fixture.branch])).stdout as String)
            .trim();
    List<int> projectIndex() => File(p.join(fixture.projectDir, '.git', 'index')).readAsBytesSync();
    List<int> worktreeIndex() => File(p.join(fixture.adminDir, 'index')).readAsBytesSync();

    test('the sweep refuses a gitlink rewritten to an agent-built gitdir and runs none of its config', () async {
      await fixture.rewriteGitlinkToAgentGitdir();
      final tip = await branchTip();
      final index = projectIndex();
      final storyIndex = worktreeIndex();

      await expectLater(
        commitWorkflowWorktreeChangesIfNeeded(
          projectDir: fixture.projectDir,
          branch: fixture.branch,
          commitMessage: 'sweep',
        ),
        throwsA(isA<TamperedWorktreeException>().having((e) => e.worktreePath, 'worktreePath', fixture.worktreePath)),
      );

      expect(fixture.existingMarkers, isEmpty);
      expect(await branchTip(), tip);
      expect(projectIndex(), index);
      expect(worktreeIndex(), storyIndex);
    });

    for (final strategy in ['promote', 'publish']) {
      test('$strategy computes no execution-surface candidate for the tampered worktree', () async {
        if (strategy == 'publish') {
          await _addOriginWithMain(fixture.projectDir, p.join(tempDir.path, 'remote.git'));
        }
        await fixture.rewriteGitlinkToAgentGitdir();
        final tip = await branchTip();

        final String? error;
        if (strategy == 'promote') {
          final result = await promoteWorkflowBranchLocally(
            projectDir: fixture.projectDir,
            runId: 'tamper',
            branch: fixture.branch,
            integrationBranch: 'main',
            strategy: 'squash',
          );
          expect(result, isA<WorkflowGitPromotionError>());
          error = (result as WorkflowGitPromotionError).message;
        } else {
          final result = await publishWorkflowBranchLocally(
            projectDir: fixture.projectDir,
            branch: fixture.branch,
            pullRequestBase: 'main',
          );
          expect(result.status, WorkflowPublishStatus.failed);
          expect(result.heldCandidate, isNull);
          error = result.error;
        }

        expect(error, contains('tampered worktree "${fixture.worktreePath}"'));
        expect(fixture.existingMarkers, isEmpty);
        expect(await branchTip(), tip);
      });
    }

    test('landing fails with the base unmoved when the pending changes cannot be committed', () async {
      await fixture.rewriteGitlinkToAgentGitdir();
      final tip = await branchTip();
      final base = (await _git(fixture.projectDir, ['rev-parse', 'main'])).stdout;

      await expectLater(
        landWorkflowBranch(projectDir: fixture.projectDir, branch: fixture.branch, baseRef: 'main'),
        throwsA(isA<TamperedWorktreeException>()),
      );

      expect(fixture.existingMarkers, isEmpty);
      expect(await branchTip(), tip);
      expect((await _git(fixture.projectDir, ['rev-parse', 'main'])).stdout, base);
    });

    final variants = <String, Future<void> Function()>{
      'replaced by a repository': () => fixture.replaceGitlinkWithRepository(),
      'replaced by a symlink': () async => fixture.replaceGitlinkWithSymlink(),
      'deleted': () async => fixture.deleteGitlink(),
    };
    for (final MapEntry(key: name, value: tamper) in variants.entries) {
      test('the sweep refuses a gitlink $name and commits nothing anywhere', () async {
        await tamper();
        final tip = await branchTip();

        await expectLater(
          commitWorkflowWorktreeChangesIfNeeded(
            projectDir: fixture.projectDir,
            branch: fixture.branch,
            commitMessage: 'sweep',
          ),
          throwsA(isA<TamperedWorktreeException>()),
        );
        await expectLater(
          cleanupWorktreeForRetry(projectDir: fixture.projectDir, branch: fixture.branch, preAttemptSha: tip),
          throwsA(isA<TamperedWorktreeException>()),
        );

        expect(fixture.existingMarkers, isEmpty);
        expect(await branchTip(), tip);
        final agentRepo = Directory(p.join(fixture.worktreePath, '.git'));
        if (agentRepo.existsSync() &&
            FileSystemEntity.typeSync(agentRepo.path, followLinks: false) == FileSystemEntityType.directory) {
          final log = await Process.run('git', [
            'rev-parse',
            '--verify',
            'HEAD',
          ], workingDirectory: fixture.worktreePath);
          expect(log.exitCode, isNot(0), reason: 'nothing may be committed into the agent-created repository');
        }
      });
    }

    test('a nested repository recorded as a gitlink cannot run its filters through the sweep', () async {
      await fixture.nestRepository();

      try {
        await commitWorkflowWorktreeChangesIfNeeded(
          projectDir: fixture.projectDir,
          branch: fixture.branch,
          commitMessage: 'sweep',
        );
      } on TamperedWorktreeException {
        // Refusing is an allowed outcome; running the nested config is not.
      }

      expect(fixture.existingMarkers, isEmpty);
    });

    test('an untampered worktree still sweeps and promotes', () async {
      final result = await promoteWorkflowBranchLocally(
        projectDir: fixture.projectDir,
        runId: 'clean',
        branch: fixture.branch,
        integrationBranch: 'main',
        strategy: 'squash',
      );
      final held = result as WorkflowGitPromotionHeld;
      expect(held.paths, ['.envrc']);
      expect(
        await promoteWorkflowBranchLocally(
          projectDir: fixture.projectDir,
          runId: 'clean',
          branch: fixture.branch,
          integrationBranch: 'main',
          strategy: 'squash',
          approvedCandidate: held.candidate,
        ),
        isA<WorkflowGitPromotionSuccess>(),
      );
      final shown = await HostWorktreeTamperFixture.git(fixture.projectDir, ['show', 'main:work.txt']);
      expect(shown.stdout, 'changed\n');
    });
  });
}
