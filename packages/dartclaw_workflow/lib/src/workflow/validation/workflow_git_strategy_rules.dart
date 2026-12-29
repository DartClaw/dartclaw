part of '../workflow_definition_validator.dart';

extension _WorkflowGitStrategyRules on WorkflowDefinitionValidator {
  void _validateGitStrategy(
    WorkflowDefinition definition,
    List<WorkflowValidationError> errors,
    List<WorkflowValidationError> warnings,
  ) {
    final strategy = definition.gitStrategy;
    if (strategy == null) return;

    const worktreeValues = {'shared', 'per-task', 'per-map-item', 'inline', 'auto'};
    const promotionValues = {'merge', 'rebase', 'none'};

    final worktree = strategy.worktreeMode;
    if (worktree != null && !worktreeValues.contains(worktree)) {
      errors.add(
        _err(
          WorkflowValidationErrorType.invalidReference,
          'gitStrategy.worktree must be one of ${worktreeValues.join(', ')}; '
          'received "$worktree".',
        ),
      );
    }

    final promotion = strategy.promotion;
    if (promotion != null && !promotionValues.contains(promotion)) {
      errors.add(
        _err(
          WorkflowValidationErrorType.invalidReference,
          'gitStrategy.promotion must be one of ${promotionValues.join(', ')}; '
          'received "$promotion".',
        ),
      );
    }

    // Artifact-producing step detection — a step is artifact-producing if any
    // output declares format: path. Shares the runtime committer's detector so
    // validation and commit-time behavior agree on what "artifact-producing"
    // means (ADR-041: generic format: path, not a key-name allowlist).
    final hasArtifactProducer = workflowHasArtifactProducer(definition);

    final artifacts = strategy.artifacts;
    // gitStrategy.artifacts.commit defaulting truth table:
    //   - ≥1 artifact-producing step → default commit=true; commit=false with
    //     worktree=per-map-item is a hard error; commit=false with shared is
    //     allowed but warned.
    //   - No artifact-producing step → default commit=false; any explicit
    //     value is accepted silently.
    if (hasArtifactProducer) {
      final commitExplicit = artifacts?.commit;
      final resolvedArtifactWorktreeMode = _resolvedWorktreeModeForValidation(definition, strategy);
      if (commitExplicit == false && resolvedArtifactWorktreeMode == 'per-map-item') {
        errors.add(
          _err(
            WorkflowValidationErrorType.invalidReference,
            'gitStrategy.artifacts.commit: false is incompatible with '
            'gitStrategy.worktree: per-map-item when the workflow contains '
            'artifact-producing steps — worktrees cannot inherit uncommitted '
            'generated artifacts. Set artifacts.commit: true or change the '
            'worktree strategy.',
          ),
        );
      } else if (commitExplicit == false && resolvedArtifactWorktreeMode == 'shared') {
        warnings.add(
          _err(
            WorkflowValidationErrorType.invalidReference,
            'gitStrategy.artifacts.commit: false with worktree: shared is '
            'allowed but uncommitted artifacts will not persist beyond the '
            'workflow branch trace; consider enabling commit.',
          ),
        );
      }
    }

    final branchDefault = definition.variables['BRANCH']?.defaultValue?.trim();
    if (strategy.integrationBranch == true && branchDefault == 'main') {
      warnings.add(
        _err(
          WorkflowValidationErrorType.invalidReference,
          'variables.BRANCH.default: "main" with gitStrategy.integrationBranch: true '
          'hardcodes workflow branch creation to main for local-path projects. '
          'Prefer leaving BRANCH empty and letting workflow start resolve '
          'the effective base ref from the project.',
        ),
      );
    }

    final pullRequestKey = strategy.publishPullRequest;
    if (pullRequestKey != null) {
      if (strategy.publish != true) {
        errors.add(
          _err(
            WorkflowValidationErrorType.invalidReference,
            'gitStrategy.publish.pullRequest requires gitStrategy.publish.enabled: true.',
          ),
        );
      }
      if (definition.publishHandoffProducers.isEmpty) {
        errors.add(
          _err(
            WorkflowValidationErrorType.invalidReference,
            'gitStrategy.publish.pullRequest names "$pullRequestKey", which no step declares in outputs:.',
          ),
        );
      }
    }

    _validatePublishWhen(definition, strategy, errors);
    _validateMergeResolve(strategy, errors);
  }

  void _validatePublishWhen(
    WorkflowDefinition definition,
    WorkflowGitStrategy strategy,
    List<WorkflowValidationError> errors,
  ) {
    final when = strategy.publishWhen;
    if (when == null) return;
    if (strategy.publish != true) {
      errors.add(
        _err(
          WorkflowValidationErrorType.invalidReference,
          'gitStrategy.publish.when requires gitStrategy.publish.enabled: true.',
        ),
      );
    }
    final readableKeys = {
      ...definition.variables.keys,
      for (final step in definition.steps) ...step.outputKeys,
      workflowPublishLocalEndingKey,
    };
    for (final condition in GateEvaluator.leafConditions(when)) {
      final key = GateEvaluator.referencedKey(condition);
      if (key == null) {
        errors.add(
          _err(
            WorkflowValidationErrorType.invalidGate,
            'gitStrategy.publish.when has invalid expression: "$condition". '
            'Expected: "<key> <operator> <value>" or "<key> isEmpty".',
          ),
        );
      } else if (!readableKeys.contains(key)) {
        errors.add(
          _err(
            WorkflowValidationErrorType.invalidReference,
            'gitStrategy.publish.when reads "$key", which is neither a declared variable, a step output nor '
            '$workflowPublishLocalEndingKey.',
          ),
        );
      }
    }
  }

  void _validateMergeResolve(WorkflowGitStrategy strategy, List<WorkflowValidationError> errors) {
    final mr = strategy.mergeResolve;

    // enabled:true requires promotion:merge
    if (mr.enabled && strategy.promotion != 'merge') {
      errors.add(
        _err(
          WorkflowValidationErrorType.invalidReference,
          'WorkflowDefinitionError: gitStrategy.merge_resolve.enabled requires '
          'gitStrategy.promotion: merge',
        ),
      );
    }

    // max_attempts range 1–5
    if (mr.maxAttempts < 1 || mr.maxAttempts > 5) {
      errors.add(
        _err(
          WorkflowValidationErrorType.invalidReference,
          'WorkflowDefinitionError: gitStrategy.merge_resolve.max_attempts '
          'must be between 1 and 5',
        ),
      );
    }

    // token_ceiling range 10000–500000
    if (mr.tokenCeiling < 10000 || mr.tokenCeiling > 500000) {
      errors.add(
        _err(
          WorkflowValidationErrorType.invalidReference,
          'WorkflowDefinitionError: gitStrategy.merge_resolve.token_ceiling '
          'must be between 10000 and 500000',
        ),
      );
    }

    // escalation:pause reserved; generic enum check
    final rawEsc = mr.rawEscalation;
    if (rawEsc != null) {
      if (rawEsc == 'pause') {
        errors.add(
          _err(
            WorkflowValidationErrorType.invalidReference,
            "WorkflowDefinitionError: gitStrategy.merge_resolve.escalation: 'pause' is reserved for a future release",
          ),
        );
      } else if (mr.escalation == null) {
        errors.add(
          _err(
            WorkflowValidationErrorType.invalidReference,
            'WorkflowDefinitionError: gitStrategy.merge_resolve.escalation '
            'must be one of serialize-remaining, fail',
          ),
        );
      }
    }

    // Unknown fields under merge_resolve.
    for (final name in mr.unknownFields) {
      errors.add(
        _err(
          WorkflowValidationErrorType.invalidReference,
          "WorkflowDefinitionError: unknown field '$name' under gitStrategy.merge_resolve",
        ),
      );
    }
  }

  String _resolvedWorktreeModeForValidation(WorkflowDefinition definition, WorkflowGitStrategy strategy) {
    final authored = strategy.worktreeMode?.trim();
    if (authored != null && authored.isNotEmpty && authored != 'auto') {
      return authored;
    }

    final mapLikeSteps = definition.steps.where((step) => step.mapOver != null);
    if (mapLikeSteps.isEmpty) {
      return strategy.effectiveWorktreeMode(maxParallel: 1, isMap: false);
    }

    for (final step in mapLikeSteps) {
      final maxParallel = _staticMaxParallel(step.maxParallel);
      if (maxParallel == null || maxParallel > 1) {
        return strategy.effectiveWorktreeMode(maxParallel: 2, isMap: true);
      }
    }

    return strategy.effectiveWorktreeMode(maxParallel: 1, isMap: true);
  }

  int? _staticMaxParallel(Object? value) {
    if (value == null) return 1;
    if (value is int) return value;
    if (value is num) return value.toInt();
    if (value is String) {
      final trimmed = value.trim();
      if (trimmed.isEmpty) return 1;
      return int.tryParse(trimmed);
    }
    return null;
  }

  void _validateStepDefaultsOrdering(WorkflowDefinition definition, List<WorkflowValidationError> warnings) {
    final defaults = definition.stepDefaults;
    if (defaults == null || defaults.length < 2) return;

    final seen = <String>{};
    for (final step in definition.steps) {
      for (var i = 0; i < defaults.length; i++) {
        final current = defaults[i];
        if (current.match == '*') continue; // intentional catch-all; too noisy to warn on
        if (current.match.contains('*') || !globMatchStepId(current.match, step.id)) continue;

        for (var j = i + 1; j < defaults.length; j++) {
          final later = defaults[j];
          if (later.match == '*') continue;
          if (!later.match.contains('*') || !globMatchStepId(later.match, step.id)) continue;

          final key = '${step.id}\x00${current.match}\x00${later.match}';
          if (!seen.add(key)) continue;
          warnings.add(
            _err(
              WorkflowValidationErrorType.invalidReference,
              'Info: stepDefaults ordering is load-bearing for step "${step.id}" — '
              'both ${current.match} and ${later.match} match. The first match wins, '
              'so reordering or glob widening can change which provider/model applies.',
              stepId: step.id,
            ),
          );
          break;
        }
      }
    }
  }
}
