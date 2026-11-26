import 'package:dartclaw_core/dartclaw_core.dart' show ProposalTargetKind;

import 'workflow_definition.dart' show OutputConfig, OutputFormat;

import 'output_resolver.dart';
import 'review_scoring_fragment.dart' show reviewSeverityOrder;
import 'story_specs_schema.dart';

/// A built-in schema preset with JSON Schema and prompt fragment.
class SchemaPreset {
  /// Preset name (used in YAML: `schema: verdict`).
  final String name;

  /// Output format this preset expects when referenced as output shorthand.
  final OutputFormat format;

  /// JSON Schema definition. Per-property `description` fields drive prompt
  /// generation for JSON presets – see `PromptAugmenter._writeProperties`.
  final Map<String, dynamic> schema;

  /// Optional override prompt fragment for JSON outputs. When null, the
  /// augmenter derives the fragment from [schema] itself (property types +
  /// JSON Schema `description` fields), which keeps the shape definition in
  /// one place. Null for `format: text` presets (no schema section rendered).
  final String? promptFragment;

  /// Optional canonical one-line description for this output. Used when a
  /// workflow references the preset without overriding `description:` on
  /// the output config, so common semantic fields stay consistent across
  /// workflows.
  final String? description;

  /// Default resolver used when [fieldResolvers] does not name a field.
  final OutputResolver? defaultResolver;

  /// Field-specific resolver declarations for canonical output keys.
  final Map<String, OutputResolver> fieldResolvers;

  const new({
    required this.name,
    required this.format,
    required this.schema,
    this.promptFragment,
    this.description,
    this.defaultResolver,
    this.fieldResolvers = const <String, OutputResolver>{},
  });

  /// Returns the resolver declared for [fieldName].
  OutputResolver? resolverFor(String fieldName) {
    final explicit = fieldResolvers[fieldName];
    if (explicit != null) return _withSchemaKey(explicit, fieldName);
    final fallback = defaultResolver;
    return fallback == null ? null : _withSchemaKey(fallback, fieldName);
  }
}

/// Resolves the output source policy for [outputKey].
OutputResolver outputResolverFor(String outputKey, OutputConfig? config) {
  final override = config?.resolverOverride;
  if (override != null) return _withSchemaKey(override, outputKey);
  final presetName = config?.presetName;
  if (presetName != null) {
    final resolver = schemaPresets[presetName]?.resolverFor(outputKey);
    if (resolver != null) return resolver;
  }
  return defaultOutputResolverFor(outputKey, config);
}

/// Resolver for an output that declares no `resolver:`/`pathPattern`/preset.
///
/// Name-agnostic: a `format: path` output falls back to the uniform `**/*`
/// glob, a path-list to the same in list mode, and everything else to inline.
/// Key-specific resolution comes only from an explicit declaration or a preset
/// – never from the output key's name.
OutputResolver defaultOutputResolverFor(String outputKey, OutputConfig? config) {
  if (config?.format == OutputFormat.path) {
    return const FileSystemOutput(pathPattern: '**/*', listMode: false);
  }
  if (config?.format == OutputFormat.lines && _looksLikePathList(outputKey)) {
    return const FileSystemOutput(pathPattern: '**/*', listMode: true);
  }
  return InlineOutput(schemaKey: outputKey);
}

bool _looksLikePathList(String outputKey) => outputKey.endsWith('_paths');

OutputResolver _withSchemaKey(OutputResolver resolver, String fieldName) {
  return switch (resolver) {
    FileSystemOutput(:final pathPattern, :final listMode, :final preferPatterns) => FileSystemOutput(
      pathPattern: pathPattern,
      listMode: listMode,
      preferPatterns: preferPatterns,
    ),
    InlineOutput() => InlineOutput(schemaKey: fieldName),
  };
}

/// Built-in schema preset declarations.
final schemaPresetValues = [
  verdictPreset,
  storySpecsPreset,
  nonNegativeIntegerPreset,
  narrativeTextPreset,
  diffSummaryPreset,
  validationSummaryPreset,
  gatingFindingsCountPreset,
  findingsCountPreset,
  reviewReportPathPreset,
  improvementProposalsPreset,
];

/// Built-in schema presets indexed by their declared names.
final schemaPresets = _validatedSchemaPresets({for (final preset in schemaPresetValues) preset.name: preset});

/// Whether [presetName] identifies a review-report path preset. Read by
/// `aggregate-reviews` wiring and validation only — never by output resolution.
bool isReviewReportPathPreset(String? presetName) => presetName == 'review_report_path';

Map<String, SchemaPreset> _validatedSchemaPresets(Map<String, SchemaPreset> presets) {
  for (final entry in presets.entries) {
    if (entry.value.name != entry.key) {
      throw StateError('Schema preset key "${entry.key}" does not match preset name "${entry.value.name}".');
    }
    if (OutputFormat.fromYaml(entry.key) != null) {
      throw StateError('Schema preset "${entry.key}" must not shadow an output format shorthand keyword.');
    }
  }
  return Map.unmodifiable(presets);
}

const verdictPreset = SchemaPreset(
  name: 'verdict',
  format: OutputFormat.json,
  defaultResolver: InlineOutput(schemaKey: 'verdict'),
  schema: {
    'type': 'object',
    'additionalProperties': false,
    'required': ['pass', 'findings_count', 'findings', 'summary'],
    'properties': {
      'pass': {'type': 'boolean', 'description': 'Whether the review passes overall.'},
      'findings_count': {'type': 'integer', 'description': 'Total number of findings in `findings`.'},
      'findings': {
        'type': 'array',
        'description': 'Every finding, including those below the gating severity. Empty only when there are none.',
        'items': {
          'type': 'object',
          'additionalProperties': false,
          'required': ['severity', 'location', 'description'],
          'properties': {
            'severity': {'type': 'string', 'enum': reviewSeverityOrder, 'description': 'Severity tier.'},
            'location': {'type': 'string', 'description': 'File path and line reference.'},
            'description': {'type': 'string', 'description': 'What the issue is and why it matters.'},
          },
        },
      },
      'summary': {'type': 'string', 'description': '2-3 sentence overall assessment.'},
    },
  },
);

const storySpecsPreset = SchemaPreset(
  name: 'story_specs',
  format: OutputFormat.json,
  defaultResolver: InlineOutput(schemaKey: 'story_specs'),
  fieldResolvers: {'story_specs': InlineOutput(schemaKey: 'story_specs')},
  schema: storySpecsSchema,
  description: 'Per-story records driving the foreach controller; populated from an existing plan or by the plan step for a synthesized plan.',
);

const _nonNegativeIntegerPromptFragment = 'Produce a non-negative integer (0 or greater). Output the number directly.';

/// Simple scalar schema for non-negative integer counters like `findings_count`.
const nonNegativeIntegerPreset = SchemaPreset(
  name: 'non_negative_integer',
  format: OutputFormat.json,
  defaultResolver: InlineOutput(schemaKey: 'count'),
  schema: {'type': 'integer', 'minimum': 0},
  promptFragment: _nonNegativeIntegerPromptFragment,
);

/// Generic free-text output. Carries **no description** – framework
/// semantics live in each call site's inline `description:` (per package
/// convention: only generic presets belong in the engine registry).
const narrativeTextPreset = SchemaPreset(
  name: 'narrative_text',
  format: OutputFormat.text,
  defaultResolver: InlineOutput(schemaKey: 'narrative_text'),
  schema: {'type': 'string'},
);

/// Canonical text shape for `diff_summary` outputs across implementation,
/// remediation, and validation steps.
const diffSummaryPreset = SchemaPreset(
  name: 'diff_summary',
  format: OutputFormat.text,
  defaultResolver: InlineOutput(schemaKey: 'diff_summary'),
  schema: {'type': 'string'},
  description: 'Compact description of file-level changes produced by this step (files touched, nature of edits).',
);

/// Canonical text shape for `validation_summary` outputs emitted by verify /
/// re-validate steps.
const validationSummaryPreset = SchemaPreset(
  name: 'validation_summary',
  format: OutputFormat.text,
  defaultResolver: InlineOutput(schemaKey: 'validation_summary'),
  schema: {'type': 'string'},
  description: 'Summary of validation outcomes for this step (build, tests, analyzer, and any refinements applied).',
);

const _gatingFindingsCountDescription =
    'Non-negative count of findings at or above the resolved gating-severity threshold. The remediation loop reads this field to decide whether to iterate; 0 means no finding of gating severity remains.';

const gatingFindingsCountPreset = SchemaPreset(
  name: 'gating_findings_count',
  format: OutputFormat.json,
  defaultResolver: InlineOutput(schemaKey: 'count'),
  schema: {'type': 'integer', 'minimum': 0},
  description: _gatingFindingsCountDescription,
  promptFragment: _nonNegativeIntegerPromptFragment,
);

const findingsCountPreset = SchemaPreset(
  name: 'findings_count',
  format: OutputFormat.json,
  defaultResolver: InlineOutput(schemaKey: 'count'),
  schema: {'type': 'integer', 'minimum': 0},
  description: 'Number of issues flagged by this review; 0 means clean.',
  promptFragment: _nonNegativeIntegerPromptFragment,
);

const reviewReportPathPreset = SchemaPreset(
  name: 'review_report_path',
  format: OutputFormat.path,
  // Step-artifacts selector: markdown only, so an agent's scratch file cannot take its place.
  defaultResolver: FileSystemOutput(pathPattern: '**/*.md', listMode: false),
  schema: {'type': 'string'},
  description: 'Path to the review report file written by the invoking review skill. The form is dictated by the skill contract: absolute when the skill writes via --output-dir outside the project root; otherwise project-root-relative. Aggregate-reviews joins relative values under the active workspace root.',
);

/// Proposals the host reads at run completion: a step declaring this preset binds read-only to the workflow project,
/// and the run hands its value to the host's improvement intake. Consumed by the host like [verdictPreset], so it is a
/// preset rather than an inline schema. Its target kinds are the proposal record's own, so the engine names no
/// framework (ADR-041).
final improvementProposalsPreset = SchemaPreset(
  name: 'improvement_proposals',
  format: OutputFormat.json,
  defaultResolver: InlineOutput(schemaKey: 'improvement_proposals'),
  schema: {
    'type': 'object',
    'additionalProperties': false,
    'required': ['proposals'],
    'properties': {
      'proposals': {
        'type': 'array',
        'description':
            'One entry per recurring pattern found, including patterns cited by fewer than 3 runs. Empty '
            'when none recurs.',
        'items': {
          'type': 'object',
          'additionalProperties': false,
          'required': ['pattern', 'problem', 'fix', 'target', 'cited_run_ids'],
          'properties': {
            'pattern': {
              'type': 'string',
              'description': 'Short name of the recurring mistake, worded the same each time it recurs.',
            },
            'problem': {'type': 'string', 'description': 'What goes wrong, and how the cited runs show it.'},
            'fix': {'type': 'string', 'description': 'The change to the target that would prevent it.'},
            'target': {
              'type': 'object',
              'additionalProperties': false,
              'required': ['kind', 'value'],
              'description': 'Where the fix belongs.',
              'properties': {
                'kind': {
                  'type': 'string',
                  'enum': [for (final kind in ProposalTargetKind.values) kind.wireName],
                  'description': 'project_file for a file in the project; the other kind for an installed skill.',
                },
                'value': {
                  'type': 'string',
                  'description': 'The project-relative POSIX path, or the skill\'s `<plugin>:<name>` reference.',
                },
              },
            },
            'cited_run_ids': {
              'type': 'array',
              'description': 'Ids of the runs showing the pattern, exactly as the signals tool returned them.',
              'items': {'type': 'string'},
            },
            'content': {
              'type': 'string',
              'description': 'The full new content of the target file. Required for project_file, absent otherwise.',
            },
          },
        },
      },
    },
  },
);
