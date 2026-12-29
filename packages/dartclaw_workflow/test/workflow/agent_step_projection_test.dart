import 'package:dartclaw_workflow/dartclaw_workflow.dart';
import 'package:test/test.dart';

import '_support/built_in_workflow_definitions.dart';

void main() {
  test('projects every agent step of implement-plan without a role alias', () {
    final definition = loadBuiltInWorkflow('implement-plan.yaml');
    final projected = projectAgentSteps(
      definition,
      roleDefaults: const WorkflowRoleDefaults(
        workflow: WorkflowRoleDefault(provider: 'claude', model: 'claude-sonnet-5'),
        executor: WorkflowRoleDefault(provider: 'codex', model: 'gpt-5.5', effort: 'high'),
        reviewer: WorkflowRoleDefault(model: 'claude-opus-5'),
      ),
      launchDefaults: (provider: 'claude', model: null, effort: null),
    );

    final agentSteps = definition.steps.where((step) => step.taskType == WorkflowTaskType.agent);
    expect(projected.map((step) => step.id), agentSteps.map((step) => step.id));
    for (final step in projected) {
      for (final value in [step.provider, step.model]) {
        expect(value.value, allOf(isNotNull, isNot(startsWith('@'))), reason: step.id);
      }
      expect(step.effort.value, isNot(startsWith('@')), reason: step.id);
    }

    (String?, String?, String?) valuesOf(String id) {
      final step = projected.singleWhere((step) => step.id == id);
      return (step.provider.value, step.model.value, step.effort.value);
    }

    expect(valuesOf('implement'), ('codex', 'gpt-5.5', 'high'));
    expect(valuesOf('remediate'), ('codex', 'gpt-5.5', 'high'));
    for (final id in ['re-review', 're-architecture-review', 'plan-review', 'architecture-review']) {
      expect(valuesOf(id), ('claude', 'claude-opus-5', null), reason: id);
    }
    expect(valuesOf('discover-plan-state'), ('claude', 'claude-sonnet-5', null));
  });
}
