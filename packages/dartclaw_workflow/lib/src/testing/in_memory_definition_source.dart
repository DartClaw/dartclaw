import '../workflow/workflow_definition.dart';
import '../workflow/workflow_definition_resolver.dart';
import '../workflow/workflow_definition_source.dart';

/// In-memory [WorkflowDefinitionSource] for consuming test suites.
///
/// Populated at construction time with the shared definitions and, per project
/// ID, that project's own and those of its files that failed to load. Immutable
/// after creation.
class InMemoryDefinitionSource implements WorkflowDefinitionSource {
  final Map<String, WorkflowDefinition> _shared;
  final Map<String, Map<String, WorkflowDefinition>> _projectScopes;
  final List<WorkflowDefinitionLoadException> _loadFailures;
  static const _resolver = WorkflowDefinitionResolver();

  new(
    List<WorkflowDefinition> definitions, {
    Map<String, List<WorkflowDefinition>> projectDefinitions = const {},
    this._loadFailures = const [],
  }) : _shared = {for (final d in definitions) d.name: d},
       _projectScopes = {
         for (final MapEntry(key: projectId, value: own) in projectDefinitions.entries)
           projectId: {for (final d in own) d.name: d},
       };

  @override
  WorkflowDefinition? getByName(String name, {String? projectId}) {
    for (final failure in _loadFailures) {
      if (failure.name == name && failure.projectId == projectId) throw failure;
    }
    return _projectScopes[projectId]?[name] ?? _shared[name];
  }

  @override
  WorkflowDefinitionOrigin? originOf(String name, {String? projectId}) {
    if (getByName(name, projectId: projectId) == null) return null;
    return _projectScopes[projectId]?.containsKey(name) ?? false
        ? (source: .project, projectId: projectId, path: null)
        : (source: .builtIn, projectId: null, path: null);
  }

  @override
  String? authoredYaml(String name, {String? projectId}) {
    final definition = getByName(name, projectId: projectId);
    if (definition == null) return null;
    return _resolver.emitYaml(definition);
  }

  @override
  List<WorkflowSummary> listSummaries() => [
    for (final d in _shared.values) _summary(d),
    for (final MapEntry(key: projectId, value: own) in _projectScopes.entries)
      for (final d in own.values) _summary(d, projectId: projectId),
  ];

  static WorkflowSummary _summary(WorkflowDefinition d, {String? projectId}) => (
    name: d.name,
    projectId: projectId,
    description: d.description,
    stepCount: d.steps.length,
    hasLoops: d.loops.isNotEmpty,
    maxTokens: d.maxTokens,
    variables: d.variables,
  );
}
