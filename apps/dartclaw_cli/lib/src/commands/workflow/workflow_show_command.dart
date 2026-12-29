import 'workflow_connected_command.dart';
import '../command_path.dart';

import 'dart:convert';
import 'dart:io';

import 'package:args/command_runner.dart';
import 'package:dartclaw_runtime/dartclaw_runtime.dart'
    show
        LaunchProjectNotFoundError,
        ProjectServiceImpl,
        WorkflowPreview,
        WorkflowStepNotFoundException,
        localRepositoryDirOf,
        previewWorkflow;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show WorkflowAssetSourceResolver, WorkflowDefinitionLoadException;

import '../config_loader.dart';
import '../connected_command_support.dart';
import 'workflow_connection.dart' show parseWorkflowVariables;
import 'workflow_list_command.dart' show buildWorkflowRegistry;

/// Prints the workflow definition a `run` with the same name, `--project` and
/// `--var` values starts.
///
/// Raw by default. `--resolved` applies `stepDefaults` and the variables, and
/// gives each agent step the provider, model and effort configured for it;
/// `--step <id>` narrows the resolved output to a single step. `--json` prints
/// the whole preview document, which also names where the definition comes from
/// and, with `--resolved`, where each step's values come from.
///
/// Connected mode reads the document from `GET /api/workflows/definitions/<name>`;
/// standalone mode builds it with [previewWorkflow]. Neither executes anything.
class WorkflowShowCommand extends WorkflowConnectedCommand {
  final Map<String, String>? _environment;
  final String? _projectFallbackCwd;
  final void Function(String) _write;
  final Iterable<String>? _candidateRootsForTesting;

  final bool standaloneOnly;

  /// [candidateRootsForTesting] is
  /// [WorkflowAssetSourceResolver.resolveBuiltInWorkflowSourceDir]'s.
  new({
    this.standaloneOnly = false,
    super.config,
    super.connection,
    Map<String, String>? environment,
    String? projectFallbackCwd,
    void Function(String)? write,
    super.writeLine,
    super.stderrLine,
    super.exitFn,
    Iterable<String>? candidateRootsForTesting,
  }) : _environment = environment,
       _projectFallbackCwd = projectFallbackCwd,
       _write = write ?? stdout.write,
       _candidateRootsForTesting = candidateRootsForTesting {
    argParser
      ..addFlag(
        'resolved',
        negatable: false,
        help:
            'Print the fully merged form: stepDefaults and variables applied, and the provider, model and effort '
            'configured for each agent step',
      )
      ..addMultiOption('var', abbr: 'v', help: 'Variable (KEY=VALUE)', valueHelp: 'KEY=VALUE', splitCommas: false)
      ..addOption('step', help: 'When combined with --resolved, emit a single resolved step')
      ..addOption('project', abbr: 'p', help: "Print the definition this project's runs use")
      ..addFlag(
        'json',
        negatable: false,
        help:
            'Emit the preview document as JSON: the YAML, the definition source and, with --resolved, each step value',
      )
      ..addFlag(
        'standalone',
        negatable: false,
        help: standaloneOnly
            ? 'Always on; accepted for script compatibility.'
            : 'Load the workflow from the local registry (bypasses the server)',
      );
  }

  @override
  String get name => 'show';

  @override
  String get description => 'Print a workflow definition (raw or fully resolved)';

  @override
  String get invocation => '${commandPath(this)} <name>';

  @override
  Future<void> run() async {
    final args = argResults!.rest;
    if (args.isEmpty) {
      throw UsageException('Workflow name required', usage);
    }
    final workflowName = args.first;
    final resolved = argResults!['resolved'] as bool;
    final stepId = argResults!['step'] as String?;
    final projectId = argResults!['project'] as String?;
    final variables = parseWorkflowVariables(argResults!['var'] as List<String>, usage: usage);
    final asJson = argResults!['json'] as bool;

    if (standaloneOnly || argResults!['standalone'] as bool) {
      final preview = await _previewStandalone(
        workflowName,
        projectId: projectId,
        variables: variables,
        resolved: resolved,
        stepId: stepId,
      );
      _emit(preview.toJson(), asJson: asJson);
      return;
    }

    await connection!.definition(
      connectionContext,
      workflowName,
      projectId: projectId,
      variables: variables,
      resolved: resolved,
      stepId: stepId,
      onResult: (document) => _emit(document, asJson: asJson),
    );
  }

  Future<WorkflowPreview> _previewStandalone(
    String name, {
    required String? projectId,
    required Map<String, String> variables,
    required bool resolved,
    required String? stepId,
  }) async {
    final configPath = resolveStandaloneWorkflowConfigPath(
      configPath: globalOptionString(globalResults, 'config'),
      env: _environment,
      currentDirectory: _projectFallbackCwd,
    );
    final config = injectedConfig ?? loadCliConfig(configPath: configPath, env: _environment);
    final definitions = await buildWorkflowRegistry(
      config,
      stderrLine: stderrLine,
      candidateRootsForTesting: _candidateRootsForTesting,
    );
    // The projects a standalone run resolves with. The `_local` project such a
    // run may add owns no definitions, so it is left out.
    final projects = ProjectServiceImpl(
      dataDir: config.server.dataDir,
      localDir: null,
      projectConfig: config.projects,
      credentials: config.credentials,
    );
    try {
      await projects.initialize(readOnly: true);
      final preview = await previewWorkflow(
        definitions,
        projects,
        config,
        name,
        projectId: projectId,
        variables: variables,
        resolved: resolved,
        stepId: stepId,
        inCurrentCheckout:
            localRepositoryDirOf(_projectFallbackCwd ?? Directory.current.path, dataDir: config.server.dataDir) != null,
      );
      if (preview != null) return preview;
      writeLine('Workflow not found: $name');
    } on WorkflowDefinitionLoadException catch (error) {
      stderrLine(error.message);
    } on LaunchProjectNotFoundError catch (error) {
      stderrLine('${error.message}');
    } on WorkflowStepNotFoundException catch (error) {
      writeLine(error.message);
    } finally {
      await projects.dispose();
    }
    exitFn(1);
  }

  void _emit(Map<String, Object?> document, {required bool asJson}) {
    if (asJson) {
      writeLine(jsonEncode(document));
      return;
    }
    final yaml = document['yaml'] as String;
    _write(yaml);
    if (!yaml.endsWith('\n')) _write('\n');
  }
}
