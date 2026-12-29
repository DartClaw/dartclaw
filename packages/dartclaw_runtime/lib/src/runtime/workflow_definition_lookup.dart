import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' show ProjectService;
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show DartclawConfig, canonicalizePathWithExistingAncestors;
import 'package:dartclaw_workflow/dartclaw_workflow.dart'
    show
        WorkflowDefinition,
        WorkflowDefinitionLoadException,
        WorkflowDefinitionSource,
        WorkflowRegistry,
        WorkflowSource,
        embeddedWorkflowAssets;
import 'package:path/path.dart' as p;

import 'project_definition_paths.dart';

/// Where the instance's own workflow definitions live (`<dataDir>/workflows/custom/`).
///
/// Operator- or profile-authored; DartClaw only reads it.
String customWorkflowsDir(String dataDir) => p.join(dataDir, 'workflows', 'custom');

/// Loads [registry] with the built-ins, the instance's definition directories
/// under [dataDir] and each configured project's own `workflows/` directory.
///
/// The built-ins are read in place from [builtInSourceDir]
/// (`WorkflowAssetSourceResolver.resolveBuiltInWorkflowSourceDir`), or from the
/// binary when it is null. Nothing is copied into [dataDir].
///
/// The server and the CLI's local registry both load through here, so a name
/// resolves to the same definition on either.
///
/// Returns a notice the caller must show the user, or null: the first load on
/// a data directory that still holds an earlier version's copies of the
/// built-ins says that they are no longer read.
Future<String?> loadWorkflowDefinitions(
  WorkflowRegistry registry,
  DartclawConfig config, {
  required String dataDir,
  required String? builtInSourceDir,
}) async {
  if (builtInSourceDir == null) {
    registry.loadBuiltInAssets(embeddedWorkflowAssets);
  } else {
    await registry.loadFromDirectory(builtInSourceDir, source: WorkflowSource.builtIn);
  }
  final customDir = customWorkflowsDir(dataDir);
  await registry.loadFromDirectory(customDir);
  await registry.loadFromDeprecatedLegacyDirectory(p.join(dataDir, 'workflows'), replacementDirectory: customDir);
  for (final project in config.projects.definitions.values) {
    await registry.loadFromDirectory(
      p.join(configuredProjectDirectory(config, project), 'workflows'),
      projectId: project.id,
    );
  }
  return _retiredBuiltInDirNotice(dataDir, customDir: customDir);
}

/// Versions before 0.32 copied the built-ins into `<dataDir>/workflows/built-in/`.
///
/// The directory may hold the user's edits, so it is left in place. A note
/// written into it records that the notice was given and goes away with it.
String? _retiredBuiltInDirNotice(String dataDir, {required String customDir}) {
  final retiredDir = p.join(dataDir, 'workflows', 'built-in');
  final note = File(p.join(retiredDir, 'NO-LONGER-READ.txt'));
  if (!Directory(retiredDir).existsSync() || note.existsSync()) return null;
  note.writeAsStringSync(
    'DartClaw no longer reads this directory: built-in workflows now come from the binary.\n'
    "Move an edited definition to a project's workflows/ directory or to\n"
    '$customDir\n'
    'to keep using it. This directory can then be deleted.\n',
  );
  return 'The workflow directory "$retiredDir" is no longer read: built-in workflows now come from the binary. '
      "An edited definition belongs in a project's workflows/ directory or in \"$customDir\".";
}

/// The project a launch belongs to, which the start binds its run to: the one the request names ([projectId], else its
/// `PROJECT` variable), else the default project.
///
/// With [inCurrentCheckout] a launch that names none works in the repository its process runs in, so it belongs to
/// `_local`, which has no definitions of its own. True only without a server and with a local repository
/// ([localRepositoryDirOf]).
Future<String?> resolveLaunchProjectId(
  ProjectService? projects, {
  String? projectId,
  Map<String, String> variables = const {},
  bool inCurrentCheckout = false,
}) async {
  final named = (projectId ?? variables['PROJECT'])?.trim();
  if (named != null && named.isNotEmpty) return named;
  return inCurrentCheckout ? '_local' : (await projects?.defaultProject)?.id;
}

/// The local repository of a runtime that runs in [runtimeCwd], or null when that is or lies inside [dataDir]: agents
/// write there, so it is never a project repository.
String? localRepositoryDirOf(String runtimeCwd, {required String dataDir}) {
  final resolved = p.normalize(p.absolute(runtimeCwd));
  final canonical = canonicalizePathWithExistingAncestors(resolved);
  final canonicalDataDir = canonicalizePathWithExistingAncestors(dataDir);
  return p.equals(canonicalDataDir, canonical) || p.isWithin(canonicalDataDir, canonical) ? null : resolved;
}

/// Raised when a launch, or its preview, names a project that does not exist.
final class LaunchProjectNotFoundError extends ArgumentError {
  new(String projectId) : super('Project "$projectId" not found');
}

/// The definition a launch of [name] runs: its project's own definition when it
/// has one ([resolveLaunchProjectId]), else the shared one.
///
/// Throws [WorkflowDefinitionLoadException] when the project has its own
/// definition of [name] and it failed to load.
Future<WorkflowDefinition?> resolveLaunchDefinition(
  WorkflowDefinitionSource definitions,
  ProjectService? projects,
  String name, {
  String? projectId,
  Map<String, String> variables = const {},
  bool inCurrentCheckout = false,
}) async => definitions.getByName(
  name,
  projectId: await resolveLaunchProjectId(
    projects,
    projectId: projectId,
    variables: variables,
    inCurrentCheckout: inCurrentCheckout,
  ),
);
