import 'package:dartclaw_runtime/src/runtime/workflow_git_support.dart';
import 'package:dartclaw_core/dartclaw_core.dart';

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  test('buildWorkflowCleanupPlan includes per-map-item and bootstrap branches/worktrees', () {
    final tasks = <Task>[
      Task(
        id: 'task-1',
        title: 'Story 1',
        description: 'x',
        createdAt: DateTime.parse('2026-01-01T00:00:00Z'),
        workflowRunId: 'run-123',
        worktreeJson: {
          'path': '/tmp/worktrees/task-1',
          'branch': 'dartclaw/task-task-1',
          'createdAt': DateTime.parse('2026-01-01T00:00:00Z').toIso8601String(),
        },
      ),
      Task(
        id: 'task-2',
        title: 'Story 2',
        description: 'x',
        createdAt: DateTime.parse('2026-01-01T00:00:01Z'),
        workflowRunId: 'run-123',
        worktreeJson: {
          'path': '/tmp/worktrees/task-2',
          'branch': 'dartclaw/task-task-2',
          'createdAt': DateTime.parse('2026-01-01T00:00:01Z').toIso8601String(),
        },
      ),
    ];

    final plan = buildWorkflowCleanupPlan('run-123', tasks, projectDir: '/tmp/project');

    expect(plan.worktreePaths, containsAll(['/tmp/worktrees/task-1', '/tmp/worktrees/task-2']));
    expect(
      plan.branches,
      containsAll([
        'dartclaw/task-task-1',
        'dartclaw/task-task-2',
        'dartclaw/workflow/run123',
        'dartclaw/workflow/run123/integration',
      ]),
    );
  });

  test('buildWorkflowCleanupPlan leaves an inline task\'s project checkout and branch alone', () {
    final temp = Directory.systemTemp.createTempSync('cleanup_plan_');
    addTearDown(() => temp.deleteSync(recursive: true));
    final checkout = Directory(p.join(temp.path, 'project'))..createSync();
    final link = Link(p.join(temp.path, 'project-link'))..createSync(checkout.path);
    Task inline(String id, String path) => Task(
      id: id,
      title: id,
      description: 'x',
      createdAt: DateTime.parse('2026-01-01T00:00:00Z'),
      workflowRunId: 'run-123',
      // An inline step records the checkout and the branch checked out there, which can be the user's own.
      worktreeJson: {'path': path, 'branch': 'feat/user-branch'},
    );

    final plan = buildWorkflowCleanupPlan('run-123', [
      inline('task-1', checkout.path),
      inline('task-2', '${link.path}/'),
    ], projectDir: checkout.path);

    expect(plan.worktreePaths, isEmpty);
    expect(plan.branches, isNot(contains('feat/user-branch')));
    expect(plan.branches, containsAll(['dartclaw/workflow/run123', 'dartclaw/workflow/run123/integration']));
  });
}
