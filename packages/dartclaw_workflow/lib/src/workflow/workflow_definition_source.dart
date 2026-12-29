import 'workflow_definition.dart' show WorkflowDefinition, WorkflowVariable;

/// Summary projection of a workflow definition — enough for browsing and
/// selection without loading full prompt bodies.
typedef WorkflowSummary = ({
  String name,

  /// The project whose own definition this is, or null for a shared one.
  String? projectId,
  String description,
  int stepCount,
  bool hasLoops,
  int? maxTokens,
  Map<String, WorkflowVariable> variables,
});

/// Where a workflow definition comes from, least specific first.
enum WorkflowSource {
  /// Shipped with DartClaw — read from the binary, or in place from a source
  /// checkout's definitions directory.
  builtIn,

  /// The instance's own, from its data directory; any run can resolve it.
  instance,

  /// One project's own, from that project's `workflows/` directory.
  project,
}

/// Where the definition a lookup resolved comes from. [projectId] is set only
/// for [WorkflowSource.project]; [path] is null for a definition with no file
/// to read, such as a built-in from the binary.
typedef WorkflowDefinitionOrigin = ({WorkflowSource source, String? projectId, String? path});

/// Refuses the lookup of a name whose definition exists for the asked project
/// but failed to load, so no other definition runs in its place.
final class const WorkflowDefinitionLoadException({
  required final String name,
  required final String projectId,

  /// The file that failed to load.
  required final String path,
  required final List<String> errors,
}) implements Exception {
  String get message => 'Workflow "$name" of project "$projectId" failed to load from $path: ${errors.join('; ')}';

  @override
  String toString() => message;
}

/// Abstraction for looking up workflow definitions by name.
///
/// A [projectId] selects the definition a run for that project uses: the
/// project's own definition of that name when it has one, else the shared one.
/// Without it only shared definitions resolve.
///
/// A lookup for a project whose own definition of that name failed to load
/// throws [WorkflowDefinitionLoadException] instead of resolving the shared one.
///
/// Separates summary listing (discovery) from full-definition fetching (detail).
/// Listing surfaces use [listSummaries] to stay lightweight; execution paths
/// use [getByName] when the full definition (including prompt bodies) is needed.
abstract interface class WorkflowDefinitionSource {
  /// Returns the full definition with [name], or null if not found.
  ///
  /// Use for workflow execution and detail display. Includes all step prompts.
  WorkflowDefinition? getByName(String name, {String? projectId});

  /// Returns the authored YAML for [name] when available.
  ///
  /// Implementations backed only by in-memory definitions may synthesize an
  /// equivalent YAML representation.
  String? authoredYaml(String name, {String? projectId});

  /// Returns where the definition [getByName] resolves comes from, or null if
  /// there is none.
  WorkflowDefinitionOrigin? originOf(String name, {String? projectId});

  /// Returns summary metadata for every definition: the shared ones, then
  /// each project's own, which may repeat a shared name.
  ///
  /// Summaries are safe for listing and picker surfaces — they contain
  /// descriptions and variable hints but never eager-load prompt bodies.
  List<WorkflowSummary> listSummaries();
}
