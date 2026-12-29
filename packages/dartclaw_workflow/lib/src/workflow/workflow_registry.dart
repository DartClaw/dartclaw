import 'dart:io';

import 'workflow_definition.dart' show WorkflowDefinition;

import 'package:logging/logging.dart';
import 'package:path/path.dart' as p;

import 'workflow_definition_source.dart';
import 'workflow_definition_parser.dart';
import 'workflow_definition_validator.dart' show ValidationReport, WorkflowDefinitionValidator;

/// Record of a workflow YAML file that the registry could not load.
///
/// Captured for diagnostics so callers (CLI, API) can distinguish
/// "no such workflow" from "workflow exists but was rejected at load time".
class WorkflowExclusion {
  /// Filesystem path of the workflow YAML that was excluded, or a label naming
  /// the embedded asset.
  final String sourcePath;

  /// The name the file declares, or was loaded under before; null when neither is known.
  final String? workflowName;

  /// The project whose own definition this file holds; null for a shared one.
  final String? projectId;

  /// Reason(s) the workflow was excluded — validation errors or parse failures.
  final List<String> errors;

  const new({required this.sourcePath, this.workflowName, this.projectId, required this.errors});

  /// Whether this file is the one a lookup of [name] is about: by the name it
  /// declares, or by its file name when it failed before its name was read.
  bool matches(String name) => (workflowName ?? p.basenameWithoutExtension(sourcePath)) == name;
}

class _RegisteredWorkflow {
  final WorkflowDefinition definition;
  final WorkflowSource source;

  /// The YAML [definition] was parsed from.
  final String authoredYaml;

  /// The file [authoredYaml] was read from; null for a definition read from
  /// the binary, which has no file to re-read.
  final String? sourcePath;

  const new({required this.definition, required this.source, required this.authoredYaml, this.sourcePath});
}

/// Production registry of workflow definitions - built-in and custom.
///
/// Implements [WorkflowDefinitionSource] as the single source of workflow
/// definitions for the API routes, CLI, and UI.
///
/// Built-in workflows are loaded from the binary's embedded assets or, in a
/// source checkout, from the definitions directory in place. Custom workflows
/// are discovered from filesystem directories at startup. A definition loaded
/// from a file is re-read when that file changes.
///
/// Definitions live in two kinds of scope. The shared scope holds the
/// built-ins and the instance's custom workflows, and any run can resolve it.
/// Each project has its own scope, loaded from that project's `workflows/`
/// directory and resolved only for that project.
///
/// Name collision policy: the more specific definition wins. A project's
/// definition is used in place of a shared one of the same name for that
/// project, and a custom definition replaces a built-in one in the shared
/// scope. Two customs of the same name in one scope keep the last loaded.
///
/// A project's own definition that fails to load, at startup or after an edit,
/// refuses that project's lookups of its name with a
/// [WorkflowDefinitionLoadException] until the file is fixed or removed.
class WorkflowRegistry implements WorkflowDefinitionSource {
  final WorkflowDefinitionParser _parser;
  final WorkflowDefinitionValidator _validator;
  final Set<String>? _continuityProviders;
  final Logger _log;

  final Map<String, _RegisteredWorkflow> _shared = {};
  final Map<String, Map<String, _RegisteredWorkflow>> _projectScopes = {};
  final List<WorkflowExclusion> _exclusions = [];

  new({
    required WorkflowDefinitionParser parser,
    required WorkflowDefinitionValidator validator,
    Set<String>? continuityProviders,
    Logger? log,
  }) : _parser = parser,
       _validator = validator,
       _continuityProviders = continuityProviders,
       _log = log ?? Logger('WorkflowRegistry');

  /// Workflow YAML files the registry could not load.
  ///
  /// Populated by the load methods when a YAML fails to parse, fails
  /// validation, or cannot be read. Each entry is scoped to its [sourcePath];
  /// re-running [loadFromDirectory] on the same directory drops prior entries
  /// for files in that directory before recording the new outcome, so a
  /// fixed-and-reloaded YAML disappears from this list. Entries from other
  /// directories are preserved across calls. A project's entries also refuse
  /// that project's lookups of the name. Exposed read-only.
  List<WorkflowExclusion> get exclusions => List.unmodifiable(_exclusions);

  /// Discovers and loads custom workflow YAML files from [directory].
  ///
  /// Scans for `.yaml` files (non-recursive), parses and validates each.
  /// Valid definitions are registered in the shared scope as [source] or, with
  /// a [projectId], in that project's scope as [WorkflowSource.project].
  /// Invalid files are logged and skipped — the server continues without them.
  ///
  /// If [directory] does not exist, this is a no-op (not an error).
  Future<void> loadFromDirectory(String directory, {WorkflowSource source = .instance, String? projectId}) async {
    await _loadFromDirectory(directory, source: projectId == null ? source : .project, projectId: projectId);
  }

  /// Loads the deprecated legacy custom-workflow drop folder.
  ///
  /// This preserves one-release compatibility for workflows placed directly in
  /// `<dataDir>/workflows/`, while pointing authors at the canonical
  /// `<dataDir>/workflows/custom/` location. The warning fires only when this
  /// call registers at least one workflow, so ordinary installs with just the
  /// `built-in/` and `custom/` subdirectories stay quiet.
  Future<void> loadFromDeprecatedLegacyDirectory(String directory, {String? replacementDirectory}) async {
    final loaded = await _loadFromDirectory(directory);
    if (loaded == 0) return;
    final replacement = replacementDirectory ?? p.join(directory, 'custom');
    _log.warning(
      'Deprecated workflow drop-folder "$directory" loaded $loaded workflow(s). '
      'Move custom workflow YAMLs to "$replacement"; direct files in "$directory" will stop loading after this '
      'one-release deprecation window.',
    );
  }

  /// Registers every `workflows/*.yaml` entry of [assets] as a built-in in the
  /// shared scope. Other entries are ignored.
  void loadBuiltInAssets(Map<String, String> assets) {
    for (final MapEntry(key: path, value: content) in assets.entries) {
      if (p.posix.dirname(path) != 'workflows' || !path.endsWith('.yaml')) continue;
      _register(content, origin: 'embedded:$path', source: WorkflowSource.builtIn);
    }
  }

  Future<int> _loadFromDirectory(String directory, {WorkflowSource source = .instance, String? projectId}) async {
    final dir = Directory(directory);
    if (!await dir.exists()) {
      _log.fine('Workflow directory does not exist, skipping: $directory');
      return 0;
    }

    // Drop prior exclusion entries from this directory so a re-load reflects
    // current state (a fixed YAML disappears; a regressed one re-appears).
    // Canonicalize both sides so the comparison survives relative paths,
    // `..`-segments, and trailing-separator differences. Symlink-equivalent
    // forms (macOS `/var` vs `/private/var`) remain distinct — `p.canonicalize`
    // does not resolve symlinks; callers consistently use one form.
    final scopedDir = p.canonicalize(directory);
    _exclusions.removeWhere((excl) => p.canonicalize(p.dirname(excl.sourcePath)) == scopedDir);

    var registeredCount = 0;
    await for (final entity in dir.list()) {
      if (entity is! File) continue;
      if (!entity.path.endsWith('.yaml')) continue;
      if (_registerFile(entity, source: source, projectId: projectId)) registeredCount++;
    }
    return registeredCount;
  }

  /// Reads and registers [file]. [knownName] is the name it was loaded under
  /// before, which an exclusion keeps when the file no longer says one.
  bool _registerFile(File file, {required WorkflowSource source, String? projectId, String? knownName}) {
    final String content;
    try {
      content = file.readAsStringSync();
    } on FileSystemException catch (e) {
      _exclude(file.path, source, ['file read error: $e'], workflowName: knownName, projectId: projectId);
      return false;
    }
    return _register(
      content,
      origin: file.path,
      source: source,
      sourcePath: file.path,
      projectId: projectId,
      knownName: knownName,
    );
  }

  void _exclude(String origin, WorkflowSource source, List<String> errors, {String? workflowName, String? projectId}) {
    _log.warning('${_label(source)} workflow excluded: $origin — ${errors.join('; ')}');
    _exclusions.add(
      WorkflowExclusion(sourcePath: origin, workflowName: workflowName, projectId: projectId, errors: errors),
    );
  }

  /// Parses, validates and registers one definition, recording an exclusion
  /// when it cannot load. [origin] names where [content] came from.
  bool _register(
    String content, {
    required String origin,
    required WorkflowSource source,
    String? sourcePath,
    String? projectId,
    String? knownName,
  }) {
    final scope = projectId == null ? _shared : _projectScopes.putIfAbsent(projectId, () => {});
    final sourceLabel = _label(source);
    void exclude(String error) => _exclude(
      origin,
      source,
      [error],
      workflowName: _parser.declaredName(content) ?? knownName,
      projectId: projectId,
    );

    try {
      final definition = _parser.parse(content, sourcePath: origin);
      final ValidationReport report = _validator.validate(definition, continuityProviders: _continuityProviders);
      if (report.hasErrors) {
        final errors = report.errors.map((e) => e.toString()).toList(growable: false);
        _exclude(origin, source, errors, workflowName: definition.name, projectId: projectId);
        return false;
      }
      if (report.hasWarnings) {
        _log.warning(
          '$sourceLabel workflow "${definition.name}" from $origin '
          'loaded with warnings: ${report.warnings.join('; ')}',
        );
      }

      final existing = scope[definition.name];
      if (existing != null) {
        if (existing.source != .builtIn && source == .builtIn) {
          _log.info(
            'Built-in workflow "${definition.name}" from $origin not loaded '
            '— the custom definition at ${existing.sourcePath} takes its place.',
          );
          return false;
        }
        if (existing.source != .builtIn) {
          _log.warning('Custom workflow "${definition.name}" from $origin replaces previous custom definition.');
        } else if (source != .builtIn) {
          _log.info('Custom workflow "${definition.name}" from $origin replaces the built-in definition.');
        }
      }

      scope[definition.name] = _RegisteredWorkflow(
        definition: definition,
        source: source,
        authoredYaml: content,
        sourcePath: sourcePath,
      );
      if (source == WorkflowSource.builtIn) {
        _log.info('Loaded built-in workflow: ${definition.name}');
      } else if (projectId == null) {
        _log.info('Loaded custom workflow: ${definition.name} from $origin');
      } else {
        _log.info('Loaded workflow for project "$projectId": ${definition.name} from $origin');
      }
      return true;
    } on FormatException catch (e) {
      exclude('invalid YAML: $e');
    } on ArgumentError catch (e) {
      exclude('invalid workflow definition: $e');
    } on TypeError catch (e, st) {
      // TypeError out of the parser indicates a hard cast failure inside
      // WorkflowDefinitionParser (a parser bug), not malformed user input.
      // Log at severe so it stays visible alongside other internal errors;
      // the workflow is still excluded so the registry remains usable.
      _log.severe('$sourceLabel workflow hit an internal parser error: $origin', e, st);
      exclude('internal parser error: $e');
    }
    return false;
  }

  static String _label(WorkflowSource source) => switch (source) {
    WorkflowSource.builtIn => 'Built-in',
    WorkflowSource.instance || WorkflowSource.project => 'Custom',
  };

  @override
  WorkflowDefinition? getByName(String name, {String? projectId}) => _resolve(name, projectId)?.definition;

  @override
  String? authoredYaml(String name, {String? projectId}) => _resolve(name, projectId)?.authoredYaml;

  @override
  WorkflowDefinitionOrigin? originOf(String name, {String? projectId}) => switch (_resolve(name, projectId)) {
    final registered? => (
      source: registered.source,
      projectId: registered.source == .project ? projectId : null,
      path: registered.sourcePath,
    ),
    null => null,
  };

  @override
  List<WorkflowSummary> listSummaries() {
    _refreshAllSources();
    return [
      for (final registered in _shared.values) _toSummary(registered.definition),
      for (final MapEntry(key: projectId, value: scope) in _projectScopes.entries)
        for (final registered in scope.values) _toSummary(registered.definition, projectId: projectId),
    ];
  }

  /// The definitions a run can resolve: the shared scope, with [projectId]'s
  /// own definitions added and used in place of shared ones of the same name.
  List<WorkflowDefinition> listAll({String? projectId}) {
    _refreshAllSources();
    return {..._shared, ...?_projectScopes[projectId]}.values.map((r) => r.definition).toList(growable: false);
  }

  /// Returns only built-in workflow definitions.
  List<WorkflowDefinition> listBuiltIns() => _sharedFrom(WorkflowSource.builtIn);

  /// Returns only the shared scope's custom workflow definitions.
  List<WorkflowDefinition> listCustom() => _sharedFrom(WorkflowSource.instance);

  List<WorkflowDefinition> _sharedFrom(WorkflowSource source) {
    _refreshAllSources();
    return _shared.values.where((r) => r.source == source).map((r) => r.definition).toList(growable: false);
  }

  /// Number of definitions in the shared scope.
  int get length => _shared.length;

  _RegisteredWorkflow? _resolve(String name, String? projectId) {
    if (projectId != null) {
      final own = _resolveOwn(name, projectId);
      if (own != null) return own;
    }
    _refreshIfSourceChanged(_shared, name);
    return _shared[name];
  }

  /// [projectId]'s own definition of [name], or null when it has none. Throws
  /// when it has one that does not load. A file that failed before is read
  /// again, so fixing it is enough.
  _RegisteredWorkflow? _resolveOwn(String name, String projectId) {
    bool isOwnFailure(WorkflowExclusion excl) => excl.projectId == projectId && excl.matches(name);
    if (_projectScopes[projectId] case final scope? when scope.containsKey(name)) {
      _refreshIfSourceChanged(scope, name, projectId: projectId);
    } else {
      for (final failed in _exclusions.where(isOwnFailure).toList()) {
        _exclusions.remove(failed);
        final file = File(failed.sourcePath);
        if (file.existsSync()) _registerFile(file, source: .project, projectId: projectId, knownName: name);
      }
    }
    if (_projectScopes[projectId]?[name] case final own?) return own;

    final failure = _exclusions.where(isOwnFailure).firstOrNull;
    if (failure == null) return null;
    throw WorkflowDefinitionLoadException(
      name: name,
      projectId: projectId,
      path: failure.sourcePath,
      errors: failure.errors,
    );
  }

  void _refreshAllSources() {
    for (final MapEntry(key: projectId, value: scope) in {null: _shared, ..._projectScopes}.entries) {
      for (final name in scope.keys.toList(growable: false)) {
        _refreshIfSourceChanged(scope, name, projectId: projectId);
      }
    }
  }

  /// Reloads [name] when its file changed. A shared definition that no longer
  /// loads keeps its previous version; a project's own is excluded instead, so
  /// no run starts from text the file no longer holds.
  void _refreshIfSourceChanged(Map<String, _RegisteredWorkflow> scope, String name, {String? projectId}) {
    final registered = scope[name];
    if (registered == null) return;
    final sourcePath = registered.sourcePath;
    if (sourcePath == null) return;
    final file = File(sourcePath);
    if (!file.existsSync()) return;

    void reject(String error) {
      if (projectId == null) {
        _log.warning('Workflow source changed but reload was rejected for $sourcePath — $error');
        return;
      }
      scope.remove(name);
      _exclude(sourcePath, registered.source, [error], workflowName: name, projectId: projectId);
    }

    try {
      final content = file.readAsStringSync();
      if (content == registered.authoredYaml) return;

      final definition = _parser.parse(content, sourcePath: sourcePath);
      if (definition.name != name) {
        _log.warning(
          'Workflow source changed name from "$name" to "${definition.name}" in $sourcePath; keeping previous definition.',
        );
        return;
      }
      final report = _validator.validate(definition, continuityProviders: _continuityProviders);
      if (report.hasErrors) {
        reject('validation errors: ${report.errors.join('; ')}');
        return;
      }
      if (report.hasWarnings) {
        _log.warning('Workflow source changed and reloaded for "$name" with warnings: ${report.warnings.join('; ')}');
      }
      scope[name] = _RegisteredWorkflow(
        definition: definition,
        source: registered.source,
        authoredYaml: content,
        sourcePath: sourcePath,
      );
      _log.info('Reloaded workflow definition "$name" from changed source: $sourcePath');
    } on FormatException catch (e) {
      reject('invalid YAML: $e');
    } on ArgumentError catch (e) {
      reject('invalid workflow definition: $e');
    } on TypeError catch (e, st) {
      _log.severe('Workflow source changed but reload hit an internal parser error for $sourcePath', e, st);
      reject('internal parser error: $e');
    } on FileSystemException catch (e) {
      reject('file read error: $e');
    }
  }

  static WorkflowSummary _toSummary(WorkflowDefinition definition, {String? projectId}) => (
    name: definition.name,
    projectId: projectId,
    description: definition.description,
    stepCount: definition.steps.length,
    hasLoops: definition.loops.isNotEmpty,
    maxTokens: definition.maxTokens,
    variables: definition.variables,
  );
}
