@Tags(['integration'])
library;

import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' show RunOrigin;
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show WorkflowRunStatus;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        WorkflowDefinition,
        WorkflowGitStrategy,
        WorkflowGitWorktreeMode,
        WorkflowGitWorktreeStrategy,
        workflowIntegrationBranch,
        WorkflowStep,
        WorkflowTaskType,
        WorkflowVariable;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '../integration/team_conversations_fixture.dart';
import '../runtime/headless_runtime_test_support.dart' show HeadlessRuntimeFixture, git;

void main() {
  test('a failed server run keeps its clean worktree and integration branch for retry', () async {
    final app = await TeamServe.start(dreaming: false);
    final fixture = HeadlessRuntimeFixture(app.directory);
    final workflows = app.runtime.workflowService;
    // Status becomes terminal before its cleanup receipt is committed.
    Future<void> waitForCleanup(String id, WorkflowRunStatus status) async {
      await awaitTeamState(() async {
        final rows = await app.db.query('SELECT state FROM workflow_effects WHERE run_id=? AND slot=?', [
          id,
          'cleanup:${status.name}',
        ]);
        return rows.singleOrNull?['state'] == 'confirmed' ? true : null;
      }, '${status.name} run cleanup');
    }

    for (final bound in [false, true]) {
      final checkout = fixture.seedGitRepo('repo-$bound');
      final project = await app.runtime.projectService.create(name: 'repo-$bound', localPath: checkout.path);
      final marker = File(p.join(app.directory.path, 'ready-$bound'));
      final definition = WorkflowDefinition(
        name: 'retry-git',
        description: 'Fail on a clean branch, then continue there.',
        variables: const {
          'PROJECT': WorkflowVariable(description: 'Target project'),
          'BRANCH': WorkflowVariable(description: 'Base branch', required: false, defaultValue: ''),
        },
        project: '{{PROJECT}}',
        gitStrategy: WorkflowGitStrategy(
          integrationBranch: true,
          promotion: 'none',
          worktree: WorkflowGitWorktreeStrategy(
            mode: bound ? WorkflowGitWorktreeMode.shared : WorkflowGitWorktreeMode.inline,
          ),
        ),
        steps: [
          if (bound) const WorkflowStep(id: 'open', name: 'Open', taskType: WorkflowTaskType.agent, prompts: ['Go.']),
          WorkflowStep(
            id: 'check',
            name: 'Check',
            taskType: WorkflowTaskType.bash,
            prompts: ["test -e '${marker.path}'"],
          ),
        ],
      );
      final run = await workflows.start(definition, {'PROJECT': project.id}, origin: const RunOrigin(surface: 'api'));
      if (bound) await app.claude.replyNext('Ready.');
      await waitForCleanup(run.id, WorkflowRunStatus.failed);
      final failed = (await workflows.get(run.id))!;
      expect(failed.status, WorkflowRunStatus.failed);
      expect(failed.errorMessage, contains("Step 'check'"));
      final branch = workflowIntegrationBranch(failed)!;
      expect(git(checkout.path, ['rev-parse', branch]), git(checkout.path, ['rev-parse', 'main']));
      expect(failed.workflowWorktrees, hasLength(bound ? 1 : 0));
      if (bound) expect(Directory(failed.workflowWorktrees.single.path).existsSync(), isTrue);

      marker.createSync();
      await workflows.retry(run.id);
      await waitForCleanup(run.id, WorkflowRunStatus.completed);
      final done = (await workflows.get(run.id))!;
      expect(done.status, WorkflowRunStatus.completed, reason: done.errorMessage);
      if (bound) expect(Directory(failed.workflowWorktrees.single.path).existsSync(), isFalse);
    }
  });
}
