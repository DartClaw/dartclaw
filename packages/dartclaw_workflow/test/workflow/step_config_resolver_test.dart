import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        EffectiveStepConfig,
        StepConfigDefault,
        WorkflowDefinition,
        WorkflowRoleDefault,
        WorkflowRoleDefaults,
        WorkflowStep,
        globMatchStepId,
        resolveEffectiveStepConfig,
        resolveStepConfig;
import 'package:test/test.dart';

void main() {
  group('globMatchStepId', () {
    test('review* matches review-code', () {
      expect(globMatchStepId('review*', 'review-code'), isTrue);
    });

    test('review* matches review-security', () {
      expect(globMatchStepId('review*', 'review-security'), isTrue);
    });

    test('review* matches bare review', () {
      expect(globMatchStepId('review*', 'review'), isTrue);
    });

    test('review* does not match implement', () {
      expect(globMatchStepId('review*', 'implement'), isFalse);
    });

    test('* matches everything', () {
      expect(globMatchStepId('*', 'review-code'), isTrue);
      expect(globMatchStepId('*', 'implement-feature'), isTrue);
      expect(globMatchStepId('*', 'x'), isTrue);
    });

    test('exact pattern matches only identical step id', () {
      expect(globMatchStepId('implement', 'implement'), isTrue);
      expect(globMatchStepId('implement', 'implement-feature'), isFalse);
    });

    test('*-analysis matches gap-analysis but not analysis-gap', () {
      expect(globMatchStepId('*-analysis', 'gap-analysis'), isTrue);
      expect(globMatchStepId('*-analysis', 'analysis-gap'), isFalse);
    });

    test('pattern without wildcard is exact match', () {
      expect(globMatchStepId('step-a', 'step-a'), isTrue);
      expect(globMatchStepId('step-a', 'step-b'), isFalse);
    });

    test('wildcard in middle: review-*-step matches review-code-step', () {
      expect(globMatchStepId('review-*-step', 'review-code-step'), isTrue);
      expect(globMatchStepId('review-*-step', 'review-code'), isFalse);
    });
  });

  group('resolveStepConfig', () {
    WorkflowStep makeStep({
      String id = 'review-code',
      String? provider,
      String? model,
      String? effort,
      int? maxTokens,
      int? maxRetries,
      int? timeoutSeconds,
      int? turnTimeoutSeconds,
      List<String>? allowedTools,
    }) {
      return WorkflowStep(
        id: id,
        name: id,
        prompts: ['p'],
        provider: provider,
        model: model,
        effort: effort,
        maxTokens: maxTokens,
        maxRetries: maxRetries,
        timeoutSeconds: timeoutSeconds,
        turnTimeoutSeconds: turnTimeoutSeconds,
        allowedTools: allowedTools,
      );
    }

    test('null defaults returns all-null resolved config', () {
      final step = makeStep();
      final resolved = resolveStepConfig(step, null);
      expect(resolved.provider, isNull);
      expect(resolved.model, isNull);
      expect(resolved.maxTokens, isNull);
      expect(resolved.maxRetries, isNull);
      expect(resolved.timeoutSeconds, isNull);
      expect(resolved.turnTimeoutSeconds, isNull);
      expect(resolved.allowedTools, isNull);
    });

    test('empty defaults list returns all-null resolved config', () {
      final step = makeStep();
      final resolved = resolveStepConfig(step, []);
      expect(resolved.provider, isNull);
      expect(resolved.model, isNull);
    });

    test('first match wins: review-code matches review* not *', () {
      final step = makeStep(id: 'review-code');
      final defaults = [
        const StepConfigDefault(match: 'review*', model: 'opus'),
        const StepConfigDefault(match: '*', model: 'sonnet'),
      ];
      final resolved = resolveStepConfig(step, defaults);
      expect(resolved.model, 'opus');
    });

    test('step with no matching pattern gets no defaults', () {
      final step = makeStep(id: 'custom-step');
      final defaults = [const StepConfigDefault(match: 'review*', model: 'opus')];
      final resolved = resolveStepConfig(step, defaults);
      expect(resolved.model, isNull);
    });

    test('per-step explicit model overrides matching default model', () {
      final step = makeStep(model: 'step-model');
      final defaults = [const StepConfigDefault(match: 'review*', model: 'default-model')];
      final resolved = resolveStepConfig(step, defaults);
      expect(resolved.model, 'step-model');
    });

    test('step null model inherits from matching default', () {
      final step = makeStep(model: null);
      final defaults = [const StepConfigDefault(match: 'review*', model: 'default-model')];
      final resolved = resolveStepConfig(step, defaults);
      expect(resolved.model, 'default-model');
    });

    test('per-step explicit provider overrides matching default provider', () {
      final step = makeStep(provider: 'step-provider');
      final defaults = [const StepConfigDefault(match: 'review*', provider: 'default-provider')];
      final resolved = resolveStepConfig(step, defaults);
      expect(resolved.provider, 'step-provider');
    });

    test('field-level precedence: step.model wins, step.provider null → default.provider used', () {
      final step = makeStep(model: 'my-model', provider: null);
      final defaults = [
        const StepConfigDefault(match: 'review*', model: 'default-model', provider: 'default-provider'),
      ];
      final resolved = resolveStepConfig(step, defaults);
      expect(resolved.model, 'my-model');
      expect(resolved.provider, 'default-provider');
    });

    test('all fields inherited from matching default when step has none', () {
      final step = makeStep();
      final defaults = [
        const StepConfigDefault(
          match: 'review*',
          provider: 'claude',
          model: 'claude-opus-4',
          maxRetries: 3,
          turnTimeoutSeconds: 900,
          allowedTools: ['Read', 'Grep'],
        ),
      ];
      final resolved = resolveStepConfig(step, defaults);
      expect(resolved.provider, 'claude');
      expect(resolved.model, 'claude-opus-4');
      expect(resolved.maxRetries, 3);
      expect(resolved.turnTimeoutSeconds, 900);
      expect(resolved.allowedTools, ['Read', 'Grep']);
    });

    test('per-step turn timeout overrides stepDefaults turn timeout', () {
      final step = makeStep(id: 'review-code', turnTimeoutSeconds: 120);
      final defaults = [const StepConfigDefault(match: 'review*', turnTimeoutSeconds: 900)];
      final resolved = resolveStepConfig(step, defaults);
      expect(resolved.turnTimeoutSeconds, 120);
    });

    test('* catch-all matches any step', () {
      final step = makeStep(id: 'any-step-name');
      final defaults = [const StepConfigDefault(match: '*', provider: 'catch-all-provider')];
      final resolved = resolveStepConfig(step, defaults);
      expect(resolved.provider, 'catch-all-provider');
    });

    test('role aliases resolve against configured workflow defaults', () {
      final step = makeStep(id: 'review-code');
      final defaults = [const StepConfigDefault(match: 'review*', provider: '@reviewer', model: '@reviewer')];
      final resolved = resolveStepConfig(
        step,
        defaults,
        roleDefaults: const WorkflowRoleDefaults(
          workflow: WorkflowRoleDefault(provider: 'claude', model: 'claude-sonnet-4'),
          reviewer: WorkflowRoleDefault(provider: 'codex', model: 'gpt-5.4'),
        ),
      );

      expect(resolved.provider, 'codex');
      expect(resolved.model, 'gpt-5.4');
    });

    test('role-specific blanks inherit from general workflow defaults', () {
      final step = makeStep(id: 'plan');
      final defaults = [const StepConfigDefault(match: 'plan', provider: '@planner', model: '@planner')];
      final resolved = resolveStepConfig(
        step,
        defaults,
        roleDefaults: const WorkflowRoleDefaults(
          workflow: WorkflowRoleDefault(provider: 'claude', model: 'claude-sonnet-4'),
          planner: WorkflowRoleDefault(model: 'claude-opus-4'),
        ),
      );

      expect(resolved.provider, 'claude');
      expect(resolved.model, 'claude-opus-4');
    });

    test('effort inherited from stepDefaults', () {
      final step = makeStep(id: 'discover-plan-state');
      final defaults = [const StepConfigDefault(match: 'discover*', effort: 'low')];
      final resolved = resolveStepConfig(step, defaults);
      expect(resolved.effort, 'low');
    });

    test('per-step effort overrides stepDefaults effort', () {
      final step = makeStep(id: 'review-code', effort: 'high');
      final defaults = [const StepConfigDefault(match: 'review*', effort: 'low')];
      final resolved = resolveStepConfig(step, defaults);
      expect(resolved.effort, 'high');
    });

    test('effort falls back to role default when provider uses role alias', () {
      final step = makeStep(id: 'plan');
      final defaults = [const StepConfigDefault(match: 'plan', provider: '@planner', model: '@planner')];
      final resolved = resolveStepConfig(
        step,
        defaults,
        roleDefaults: const WorkflowRoleDefaults(
          workflow: WorkflowRoleDefault(provider: 'claude', model: 'claude-sonnet-4', effort: 'medium'),
          planner: WorkflowRoleDefault(model: 'claude-opus-4', effort: 'high'),
        ),
      );
      expect(resolved.effort, 'high');
    });

    test('effort role default inherits from workflow when role-specific effort is null', () {
      final step = makeStep(id: 'plan');
      final defaults = [const StepConfigDefault(match: 'plan', provider: '@planner', model: '@planner')];
      final resolved = resolveStepConfig(
        step,
        defaults,
        roleDefaults: const WorkflowRoleDefaults(
          workflow: WorkflowRoleDefault(provider: 'claude', model: 'claude-sonnet-4', effort: 'medium'),
          planner: WorkflowRoleDefault(model: 'claude-opus-4'),
        ),
      );
      expect(resolved.effort, 'medium');
    });

    test('effort is null when no source provides it', () {
      final step = makeStep();
      final resolved = resolveStepConfig(step, null);
      expect(resolved.effort, isNull);
    });
  });
  test('reports the source of each resolved value', () {
    const roleDefaults = WorkflowRoleDefaults(
      workflow: WorkflowRoleDefault(provider: 'claude', model: 'claude-sonnet-5'),
      executor: WorkflowRoleDefault(provider: 'codex', effort: 'high'),
      reviewer: WorkflowRoleDefault(provider: 'claude', model: 'claude-opus-5'),
    );
    const definition = WorkflowDefinition(
      name: 'wf',
      description: 'd',
      stepDefaults: [
        StepConfigDefault(match: 'b', model: 'gpt-5.5'),
        StepConfigDefault(match: 'planned', provider: '@planner', model: '@planner'),
      ],
      steps: [
        WorkflowStep(id: 'a', name: 'A', provider: 'codex'),
        WorkflowStep(id: 'b', name: 'B'),
        WorkflowStep(id: 'c', name: 'C', provider: '@executor', model: '@executor'),
        WorkflowStep(id: 'planned', name: 'Planned'),
        WorkflowStep(id: 'd', name: 'D'),
        WorkflowStep(id: 'review', name: 'Review', provider: '@reviewer', model: '@reviewer'),
        WorkflowStep(id: 'fix', name: 'Fix', provider: 'codex', continueSession: 'review'),
        WorkflowStep(id: 'refix', name: 'Refix', provider: 'codex', model: 'gpt-5.5', continueSession: '@previous'),
        WorkflowStep(id: 'after-unset', name: 'After unset', provider: 'codex', continueSession: 'd'),
      ],
    );
    EffectiveStepConfig effective(String id, {String? agentModel}) => resolveEffectiveStepConfig(
      definition,
      definition.steps.singleWhere((step) => step.id == id),
      roleDefaults: roleDefaults,
      launchDefaults: (provider: 'claude', model: agentModel, effort: 'low'),
    );
    Map<String, Object?> provider(String id) => effective(id).provider.toJson();
    Map<String, Object?> model(String id, {String? agentModel}) => effective(id, agentModel: agentModel).model.toJson();
    Map<String, Object?> effort(String id) => effective(id).effort.toJson();

    expect(provider('a'), {'value': 'codex', 'source': 'step'});
    expect(model('b'), {'value': 'gpt-5.5', 'source': 'stepDefault'});

    expect(provider('c'), {'value': 'codex', 'source': 'roleDefault', 'role': 'executor'});
    expect(model('c'), {
      'value': null,
      'source': 'providerDefault',
    }, reason: "the workflow role's model is set for claude, and the executor role names only codex");
    expect(model('planned'), {'value': 'claude-sonnet-5', 'source': 'roleDefault', 'role': 'workflow'});
    expect(effort('c'), {'value': 'high', 'source': 'roleDefault', 'role': 'executor'});
    expect(provider('planned'), {'value': 'claude', 'source': 'roleDefault', 'role': 'workflow'});

    expect(provider('d'), {'value': 'claude', 'source': 'providerDefault'});
    expect(model('d'), {'value': null, 'source': 'providerDefault'});
    expect(effort('d'), {'value': 'low', 'source': 'providerDefault'});
    expect(effective('d').settings.effort, isNull, reason: 'a launch default is not something the step sets');

    const inherited = {'value': 'claude', 'source': 'roleDefault', 'role': 'reviewer', 'fromStep': 'review'};
    expect(provider('fix'), inherited);
    expect(provider('refix'), inherited, reason: 'the chain ends at the step that opened the session');
    expect(model('refix'), {'value': 'gpt-5.5', 'source': 'step'});
    expect(provider('after-unset'), {'value': 'codex', 'source': 'step'}, reason: 'the root sets no provider');

    // agent.model belongs to agent.provider; agent.effort reaches every worker.
    expect(model('a', agentModel: 'claude-sonnet-5'), {'value': null, 'source': 'providerDefault'});
    expect(model('d', agentModel: 'claude-sonnet-5'), {'value': 'claude-sonnet-5', 'source': 'providerDefault'});
    expect(effort('a'), {'value': 'low', 'source': 'providerDefault'});
  });

  group('roles on the configured provider', () {
    const step = WorkflowStep(id: 's', name: 'S', provider: '@executor', model: '@executor');
    (String?, String?, String?) resolved(
      WorkflowRoleDefaults roleDefaults, {
      WorkflowStep step = step,
      List<WorkflowStep> before = const [],
    }) {
      final effective = resolveEffectiveStepConfig(
        WorkflowDefinition(name: 'wf', description: 'd', steps: [...before, step]),
        step,
        roleDefaults: roleDefaults,
        launchDefaults: (provider: 'codex', model: 'gpt-5.5', effort: 'medium'),
      );
      return (effective.provider.value, effective.model.value, effective.effort.value);
    }

    test('unset roles take the configured provider, model and effort', () {
      expect(resolved(const WorkflowRoleDefaults()), ('codex', 'gpt-5.5', 'medium'));
    });

    test('an explicit role value wins, field by field', () {
      expect(resolved(const WorkflowRoleDefaults(executor: WorkflowRoleDefault(model: 'gpt-5.6-sol'))), (
        'codex',
        'gpt-5.6-sol',
        'medium',
      ));
      expect(
        resolved(
          const WorkflowRoleDefaults(
            workflow: WorkflowRoleDefault(model: 'gpt-5.6-luna', effort: 'low'),
            executor: WorkflowRoleDefault(effort: 'high'),
          ),
        ),
        ('codex', 'gpt-5.6-luna', 'high'),
      );
    });

    test('a role that names only another provider gets no model set for the first one', () {
      const claude = WorkflowRoleDefault(provider: 'claude');
      expect(resolved(const WorkflowRoleDefaults(executor: claude)), ('claude', null, 'medium'));
      expect(
        resolved(
          const WorkflowRoleDefaults(
            workflow: WorkflowRoleDefault(model: 'gpt-5.6-sol'),
            executor: claude,
          ),
        ),
        ('claude', null, 'medium'),
        reason: 'the workflow role names no provider, so its model is set for the configured one',
      );
    });

    test('a step on another provider than the role its model names gets no model of that role', () {
      const roles = WorkflowRoleDefaults(
        executor: WorkflowRoleDefault(provider: 'claude', model: 'opus'),
      );
      const modelOnly = WorkflowStep(id: 's', name: 'S', model: '@executor');
      const acp = WorkflowStep(id: 's', name: 'S', provider: 'goose', model: '@executor');
      const claudeStep = WorkflowStep(id: 's', name: 'S', provider: 'claude', model: '@executor');
      expect(resolved(roles, step: modelOnly), ('codex', 'gpt-5.5', 'medium'));
      expect(resolved(roles, step: acp), ('goose', null, 'medium'));
      expect(resolved(roles, step: claudeStep), ('claude', 'opus', 'medium'));
    });

    test('a role back on the configured provider takes its model, not the one of the workflow role', () {
      expect(
        resolved(
          const WorkflowRoleDefaults(
            workflow: WorkflowRoleDefault(provider: 'claude', model: 'sonnet'),
            executor: WorkflowRoleDefault(provider: 'Codex'),
          ),
        ),
        ('Codex', 'gpt-5.5', 'medium'),
      );
    });

    test('a continued step takes the provider of a root whose role is unset, and no model of another', () {
      const root = WorkflowStep(id: 'root', name: 'Root', provider: '@reviewer');
      const claudeRoot = WorkflowStep(id: 'root', name: 'Root', provider: 'claude');
      const fix = WorkflowStep(id: 'fix', name: 'Fix', provider: 'claude', continueSession: 'root');
      const follow = WorkflowStep(id: 'fix', name: 'Fix', model: '@executor', continueSession: 'root');
      expect(resolved(const WorkflowRoleDefaults(), step: fix, before: [root]).$1, 'codex');
      expect(
        resolved(
          const WorkflowRoleDefaults(workflow: WorkflowRoleDefault(model: 'gpt-5.6-sol')),
          step: follow,
          before: [claudeRoot],
        ),
        ('claude', null, 'medium'),
      );
    });
  });
}
