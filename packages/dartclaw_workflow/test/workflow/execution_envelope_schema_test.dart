import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show OutputConfig, OutputFormat, SchemaValidator, WorkflowStep;
import 'package:dartclaw_workflow/src/workflow/execution_envelope_schema.dart'
    show buildExecutionEnvelopeSchema, modelDerivedFinalizerKeys, stepNeedsFinalizer;
import 'package:test/test.dart';

void main() {
  test('scalar path constraint reaches the finalizer while null remains claimable', () {
    const step = WorkflowStep(
      id: 'spec',
      name: 'Generate Specification',
      outputs: {
        'spec_path': OutputConfig(format: OutputFormat.path, schema: {'type': 'string', 'minLength': 1}),
      },
    );

    final schema = buildExecutionEnvelopeSchema(step, step.outputs)!;
    final outputs = (schema['properties'] as Map<String, dynamic>)['outputs'] as Map<String, dynamic>;
    final path = (outputs['properties'] as Map<String, dynamic>)['spec_path'] as Map<String, dynamic>;
    expect(path['type'], ['string', 'null']);
    expect(path['minLength'], 1);
  });

  test('a worktree.head output is host-owned: no finalizer is asked for it', () {
    const revision = {'review.reviewed_revision': OutputConfig(source: OutputConfig.sourceWorktreeHead)};
    const review = WorkflowStep(id: 'plan-review', name: 'Review', outputs: {'summary': OutputConfig(), ...revision});
    const revisionOnly = WorkflowStep(id: 'record', name: 'Record', outputs: revision);

    final schema = buildExecutionEnvelopeSchema(review, review.outputs)!;
    final outputs = (schema['properties'] as Map<String, dynamic>)['outputs'] as Map<String, dynamic>;
    expect((outputs['properties'] as Map<String, dynamic>).keys, ['summary']);
    expect(outputs['required'], ['summary']);
    expect(modelDerivedFinalizerKeys(review, review.outputs), ['summary']);
    expect(stepNeedsFinalizer(revisionOnly, revisionOnly.outputs), isFalse);
  });

  group('the improvement_proposals envelope', () {
    const step = WorkflowStep(
      id: 'propose',
      name: 'Propose Improvements',
      outputs: {'proposals': OutputConfig(format: OutputFormat.json, schema: 'improvement_proposals')},
    );
    final schema = buildExecutionEnvelopeSchema(step, step.outputs)!;
    const projectFile = {
      'pattern': 'skills not read first',
      'problem': 'Edits start before the skills are read.',
      'fix': 'Read the skills first.',
      'target': {'kind': 'project_file', 'value': 'workflows/build.yaml'},
      'cited_run_ids': ['run-a', 'run-b', 'run-c'],
      'content': 'name: build\n',
    };
    List<String> warnings(Map<String, Object?> entry) => const SchemaValidator().validate({
      'outputs': {
        'proposals': {
          'proposals': [entry],
        },
      },
      'step_outcome': {'outcome': 'succeeded', 'reason': 'done'},
    }, schema);

    for (final (name, entry) in [
      ('a project file entry', projectFile),
      (
        'a skill entry whose content is null',
        {
          ...projectFile,
          'target': {'kind': 'andthen_skill', 'value': 'andthen:plan'},
          'content': null,
        },
      ),
    ]) {
      test('accepts $name', () => expect(warnings(entry), isEmpty));
    }

    // A malformed entry fails the finalizer, and so the step, before the host's intake sees it.
    for (final (name, entry) in [
      ('missing cited_run_ids', {...projectFile}..remove('cited_run_ids')),
      (
        'with a non-string cited run id',
        {
          ...projectFile,
          'cited_run_ids': ['run-a', 7],
        },
      ),
      (
        'with an unknown target kind',
        {
          ...projectFile,
          'target': {'kind': 'repository', 'value': 'x'},
        },
      ),
      ('with an unexpected property', {...projectFile, 'severity': 'high'}),
    ]) {
      test('rejects an entry $name', () => expect(warnings(entry), isNotEmpty));
    }
  });
}
