import 'dart:convert';

import 'package:dartclaw_core/dartclaw_core.dart' show HarnessFactory;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart'
    show WriteLine, loadWorkflowDefinitions, workflowValidationFromConfig;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        WorkflowAssetSourceResolver,
        WorkflowDefinitionOrigin,
        WorkflowDefinitionParser,
        WorkflowRegistry,
        WorkflowSource,
        WorkflowSummary;

import '../cli_command.dart';
import '../cli_global_options.dart' show globalOptionString;
import '../config_loader.dart';

/// Lists available workflows: the built-ins, the instance's and each project's.
///
/// Default output is tabular with columns NAME, STEPS, SOURCE, DESCRIPTION.
/// Use `--json` for machine-readable JSON array output.
class WorkflowListCommand extends CliCommand {
  final bool standaloneOnly;
  final Iterable<String>? _candidateRootsForTesting;

  /// [candidateRootsForTesting] is
  /// [WorkflowAssetSourceResolver.resolveBuiltInWorkflowSourceDir]'s.
  new({
    this.standaloneOnly = false,
    super.config,
    super.writeLine,
    super.stderrLine,
    Iterable<String>? candidateRootsForTesting,
  }) : _candidateRootsForTesting = candidateRootsForTesting {
    argParser
      ..addFlag('json', negatable: false, help: 'Output as JSON')
      ..addFlag(
        'standalone',
        negatable: false,
        hide: !standaloneOnly,
        help: 'Always on; accepted for script compatibility.',
      );
  }

  @override
  String get name => 'list';

  @override
  String get description => 'List available workflows';

  @override
  Future<void> run() async {
    final globalConfigPath = globalOptionString(globalResults, 'config');
    final configPath = (standaloneOnly || argResults!['standalone'] as bool)
        ? resolveStandaloneWorkflowConfigPath(configPath: globalConfigPath)
        : resolveCliConfigPath(configPath: globalConfigPath);
    final config = injectedConfig ?? loadCliConfig(configPath: configPath);
    final registry = await buildWorkflowRegistry(
      config,
      stderrLine: stderrLine,
      candidateRootsForTesting: _candidateRootsForTesting,
    );

    final rows = [
      for (final summary in registry.listSummaries())
        (summary: summary, origin: registry.originOf(summary.name, projectId: summary.projectId)),
    ];
    if (argResults!['json'] as bool) {
      _printJson(rows);
    } else {
      _printTable(rows, registry);
    }
  }

  void _printExclusions(WorkflowRegistry registry) {
    final exclusions = registry.exclusions;
    if (exclusions.isEmpty) return;
    writeLine('');
    writeLine('Excluded at load time (${exclusions.length}):');
    for (final excl in exclusions) {
      final name = excl.workflowName;
      final label = name == null ? excl.sourcePath : '$name (${excl.sourcePath})';
      writeLine('  $label: ${excl.errors.join('; ')}');
    }
  }

  void _printJson(List<_ListRow> rows) {
    final list = [
      for (final (:summary, :origin) in rows)
        {
          'name': summary.name,
          'project': ?origin?.projectId,
          'description': summary.description,
          'stepCount': summary.stepCount,
          'source': origin?.source.name,
          'variables': {
            for (final entry in summary.variables.entries)
              entry.key: {
                'required': entry.value.required,
                if (entry.value.description.isNotEmpty) 'description': entry.value.description,
                if (entry.value.defaultValue != null) 'default': entry.value.defaultValue,
              },
          },
        },
    ];
    writeLine(const JsonEncoder.withIndent('  ').convert(list));
  }

  void _printTable(List<_ListRow> rows, WorkflowRegistry registry) {
    if (rows.isEmpty) {
      writeLine('No workflows available.');
      _printExclusions(registry);
      return;
    }

    writeLine('Available workflows:');
    writeLine('');

    // Calculate column widths
    const minNameWidth = 24;
    const minDescWidth = 40;
    const minSourceWidth = 11;
    const minVarsWidth = 9; // 'VARIABLES'.length
    int widest(int floor, String Function(_ListRow) label) =>
        rows.fold(floor, (w, row) => label(row).length > w ? label(row).length : w);
    final nameWidth = widest(minNameWidth, (row) => row.summary.name);
    final sourceWidth = widest(minSourceWidth, _sourceLabel);
    final varsWidth = widest(minVarsWidth, _requiredVariablesLabel);

    writeLine(
      '  ${'NAME'.padRight(nameWidth)}  ${'STEPS'.padRight(5)}  ${'SOURCE'.padRight(sourceWidth)}  '
      '${'VARIABLES'.padRight(varsWidth)}  DESCRIPTION',
    );

    for (final row in rows) {
      final summary = row.summary;
      final desc = summary.description.length > minDescWidth
          ? '${summary.description.substring(0, minDescWidth - 3)}...'
          : summary.description;
      writeLine(
        '  ${summary.name.padRight(nameWidth)}  ${summary.stepCount.toString().padRight(5)}  '
        '${_sourceLabel(row).padRight(sourceWidth)}  ${_requiredVariablesLabel(row).padRight(varsWidth)}  $desc',
      );
    }

    writeLine('');
    final breakdown = [
      for (final source in WorkflowSource.values)
        if (rows.where((row) => row.origin?.source == source).length case final count when count > 0)
          '$count ${source.name}',
    ];
    writeLine('Total: ${rows.length} workflow${rows.length == 1 ? '' : 's'} (${breakdown.join(', ')})');
    _printExclusions(registry);
  }
}

typedef _ListRow = ({WorkflowSummary summary, WorkflowDefinitionOrigin? origin});

/// A project's own definition names its project; the others name their source.
String _sourceLabel(_ListRow row) => switch (row.origin) {
  (source: .project, :final projectId, path: _) => 'project:$projectId',
  final origin => origin?.source.name ?? 'unknown',
};

/// Comma-joined required-variable names for a definition, or `—` when none are
/// required. Names only — types/defaults stay in `--json`.
String _requiredVariablesLabel(_ListRow row) {
  final required = row.summary.variables.entries.where((e) => e.value.required).map((e) => e.key).toList();
  return required.isEmpty ? '—' : required.join(', ');
}

/// Builds the local [WorkflowRegistry] the `list` and `show` commands read:
/// the built-ins, the instance's custom workflows and each configured
/// project's own.
///
/// These commands install no logging, so the loader's notice goes to
/// [stderrLine], which keeps `--json` output parseable.
Future<WorkflowRegistry> buildWorkflowRegistry(
  DartclawConfig config, {
  required WriteLine stderrLine,
  Iterable<String>? candidateRootsForTesting,
}) async {
  final (:validator, :continuityProviders) = workflowValidationFromConfig(config, HarnessFactory());
  final registry = WorkflowRegistry(
    parser: WorkflowDefinitionParser(),
    validator: validator,
    continuityProviders: continuityProviders,
  );
  final notice = await loadWorkflowDefinitions(
    registry,
    config,
    dataDir: config.server.dataDir,
    builtInSourceDir: WorkflowAssetSourceResolver.resolveBuiltInWorkflowSourceDir(
      candidateRootsForTesting: candidateRootsForTesting,
    ),
  );
  if (notice != null) stderrLine(notice);
  return registry;
}
