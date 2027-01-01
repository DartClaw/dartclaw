import 'dart:convert';

import 'package:logging/logging.dart';

import 'map_context.dart';
import 'shell_escape.dart';
import 'workflow_context.dart';

/// Context-correct escaping applied to substituted values by
/// [WorkflowTemplateEngine.resolve] / [WorkflowTemplateEngine.resolveWithMap].
///
/// The enum is intentionally extensible (`json`/`html` could join later) but
/// only the modes a current caller needs are implemented.
enum EscapeMode {
  /// Verbatim substitution — the default; preserves prompt and commit-message
  /// rendering byte-for-byte.
  raw,

  /// Single-quote-wrapped shell escaping via [shellEscape], so a substituted
  /// value carrying shell metacharacters is inert data, not active syntax.
  ///
  /// Intended for scalar substitutions. A composite resolved value — a
  /// JSON-encoded `{{map.item}}` or a bullet-list array field — is escaped as
  /// one single-quoted argument: safe (inert), but collapsed into a single
  /// token rather than expanded.
  shell,
}

/// Resolves `{{variable}}` and `{{context.key}}` references in templates.
///
/// Simple substitution only — no Handlebars conditionals.
class WorkflowTemplateEngine {
  static final _log = Logger('WorkflowTemplateEngine');
  static final _pattern = RegExp(r'\{\{([^}]+)\}\}');
  // Captures `<key>[map.index]` and optional `.field[.sub…]` tail.
  static final _indexedContextPattern = RegExp(r'^([\w]+)\[([A-Za-z_][\w]*)\.index\](?:\.(.+))?$');
  static final Object _missingIndexedElement = Object();

  /// Workflow system-variable keys that are valid in `{{workflow.*}}` templates.
  static const knownWorkflowSystemVariables = {'workflow.runtime_artifacts_dir'};

  final Set<String> _knownWorkflowSystemVariables;

  new({Set<String> knownWorkflowSystemVariableKeys = knownWorkflowSystemVariables})
    : _knownWorkflowSystemVariables = identical(knownWorkflowSystemVariableKeys, knownWorkflowSystemVariables)
          ? knownWorkflowSystemVariables
          : Set.unmodifiable(knownWorkflowSystemVariableKeys);

  /// Resolves all template references in [template] against [context].
  ///
  /// - `{{VARIABLE}}` resolves against workflow variables
  /// - `{{workflow.KEY}}` resolves against render-only workflow system variables
  /// - `{{context.KEY}}` resolves against accumulated context data
  /// - Missing variables throw [ArgumentError] (fail-fast at start time)
  /// - Missing context keys resolve to empty string with a log warning
  ///
  /// [escape] selects context-correct escaping for every substituted value
  /// (default [EscapeMode.raw] keeps substitution verbatim). Under
  /// [EscapeMode.shell] resolved values — including the missing-context
  /// empty-string fallback — are single-quote-wrapped via [shellEscape];
  /// fail-fast paths for undefined variables and workflow system variables are
  /// unchanged.
  String resolve(String template, WorkflowContext context, {EscapeMode escape = EscapeMode.raw}) {
    return template.replaceAllMapped(_pattern, (match) {
      final ref = match.group(1)!.trim();
      if (ref.startsWith('context.')) {
        final key = ref.substring('context.'.length);
        final value = context[key];
        if (value == null) {
          _log.warning(
            'Template reference {{$ref}} resolved to empty string '
            '(key "$key" not in context)',
          );
          return _applyEscape('', escape);
        }
        return _applyEscape(value.toString(), escape);
      }
      if (ref.startsWith('workflow.')) {
        final value = context.systemVariable(ref);
        if (value == null) {
          throw ArgumentError('Template references undefined workflow system variable: {{$ref}}');
        }
        return _applyEscape(value, escape);
      }
      final value = context.variable(ref);
      if (value == null) {
        throw ArgumentError('Template references undefined variable: {{$ref}}');
      }
      return _applyEscape(value, escape);
    });
  }

  /// Applies [escape] to a resolved substitution [value].
  String _applyEscape(String value, EscapeMode escape) => switch (escape) {
    EscapeMode.raw => value,
    EscapeMode.shell => shellEscape(value),
  };

  /// Resolves all template references in [template] against [context] and [mapCtx].
  ///
  /// Extends [resolve] with support for map-iteration references:
  /// - `{{map.item}}` — current item (JSON-encoded if Map, toString otherwise)
  /// - `{{map.item.field}}` — field access on Map item (fail-fast if item is scalar)
  /// - `{{map.item.a.b.…}}` — nested traversal (up to 10 segments after `map.item`)
  /// - `{{map.index}}` — 0-based iteration index
  /// - `{{map.display_index}}` — 1-based iteration index for author-facing text
  /// - `{{map.length}}` — total collection size
  /// - `{{context.key[map.index]}}` — indexed lookup into a List-typed context value
  ///
  /// When [mapCtx] is null, delegates to [resolve] (backward compat).
  ///
  /// [escape] selects context-correct escaping for every substituted value
  /// (default [EscapeMode.raw]); it is applied at every resolution seam —
  /// variable, `context.*`, `workflow.*`, `map.*`, and indexed-context
  /// references — so no path is left raw under [EscapeMode.shell].
  String resolveWithMap(
    String template,
    WorkflowContext context,
    MapContext? mapCtx, {
    EscapeMode escape = EscapeMode.raw,
  }) {
    if (mapCtx == null) return resolve(template, context, escape: escape);
    return template.replaceAllMapped(_pattern, (match) {
      final ref = match.group(1)!.trim();

      if (ref == 'map' || ref.startsWith('map.')) {
        return _applyEscape(_resolveMapRef(ref, mapCtx), escape);
      }

      // context.key[map.index] or context.key[map.index].field
      if (ref.startsWith('context.')) {
        final keyPart = ref.substring('context.'.length);
        final indexedMatch = _indexedContextPattern.firstMatch(keyPart);
        if (indexedMatch != null) {
          final key = indexedMatch.group(1)!;
          final indexPrefix = indexedMatch.group(2)!;
          final dotSuffix = indexedMatch.group(3); // null if no dot-access suffix
          if (indexPrefix != 'map') {
            _log.warning(
              'Indexed context reference {{$ref}}: unknown prefix "$indexPrefix" '
              '(expected "map") — resolving to empty string.',
            );
            return _applyEscape('', escape);
          }
          return _applyEscape(_resolveIndexedContext(key, dotSuffix, context, mapCtx), escape);
        }
        // Plain context reference — use normal resolution
        final value = context[keyPart];
        if (value == null) {
          _log.warning(
            'Template reference {{$ref}} resolved to empty string '
            '(key "$keyPart" not in context)',
          );
          return _applyEscape('', escape);
        }
        return _applyEscape(value.toString(), escape);
      }

      if (ref.startsWith('workflow.')) {
        final value = context.systemVariable(ref);
        if (value == null) {
          throw ArgumentError('Template references undefined workflow system variable: {{$ref}}');
        }
        return _applyEscape(value, escape);
      }

      // Variable reference
      final value = context.variable(ref);
      if (value == null) {
        throw ArgumentError('Template references undefined variable: {{$ref}}');
      }
      return _applyEscape(value, escape);
    });
  }

  /// The project ID a workflow's [template] (its `project:` field) names, trimmed; [mapCtx] as in [resolveWithMap].
  ///
  /// Null when [template] is absent, resolves to blank, or references an unset variable: start-up enforces the required
  /// variables, so an unset one (`{{PROJECT}}` in a run without a registered project) means the run has no project.
  String? resolveProjectId(String? template, WorkflowContext context, {MapContext? mapCtx}) {
    if (template == null) return null;
    try {
      final resolved = resolveWithMap(template, context, mapCtx).trim();
      return resolved.isEmpty ? null : resolved;
    } on ArgumentError {
      return null;
    }
  }

  /// Resolves a `map.*` reference using the current [MapContext].
  String _resolveMapRef(String ref, MapContext mapCtx) {
    if (ref == 'map') {
      throw ArgumentError('Template reference {{$ref}}: "map" alone has no value; did you mean {{map.item}}?');
    }
    final suffix = ref.substring('map.'.length);
    if (suffix == 'index') return mapCtx.index.toString();
    if (suffix == 'display_index') return (mapCtx.index + 1).toString();
    if (suffix == 'length') return mapCtx.length.toString();
    if (suffix == 'item') {
      final item = mapCtx.item;
      if (item is Map) return jsonEncode(item);
      return item.toString();
    }

    // map.item.field[.sub…] — dot notation, max 10 segments after `item.`
    if (suffix.startsWith('item.')) {
      final path = suffix.substring('item.'.length).split('.');
      if (path.length > 10) {
        throw ArgumentError('Template reference {{$ref}}: dot notation exceeds 10 levels after map.item.');
      }
      final item = mapCtx.item;
      if (item is! Map) {
        throw ArgumentError(
          'Template reference {{$ref}}: dot access on non-Map item '
          '(item is ${item.runtimeType}). Only Map items support field access.',
        );
      }
      return _traverseMap(item, path, ref);
    }

    throw ArgumentError('Unknown map template reference: {{$ref}}');
  }

  /// Traverses nested Maps following [path] segments, starting at [root].
  String _traverseMap(Map<dynamic, dynamic> root, List<String> path, String originalRef) {
    Object? current = root;
    for (var i = 0; i < path.length; i++) {
      final segment = path[i];
      if (current is! Map) {
        throw ArgumentError(
          'Template reference {{$originalRef}}: intermediate value at segment '
          '"$segment" is not a Map (got ${current.runtimeType}).',
        );
      }
      current = current[segment];
    }

    if (current == null) return '';
    if (current is List) {
      // Array-typed field: render as bullet list
      return current.map((e) => '- $e').join('\n');
    }
    return current.toString();
  }

  /// Resolves `{{context.key[map.index]}}` or `{{context.key[map.index].field}}`.
  String _resolveIndexedContext(String key, String? dotSuffix, WorkflowContext context, MapContext mapCtx) {
    final raw = context[key];
    if (raw == null) {
      _log.warning(
        'Indexed context reference {{context.$key[map.index]}}: '
        'key "$key" not in context — resolving to empty string.',
      );
      return '';
    }
    final element = switch (raw) {
      final List<dynamic> list => _resolveIndexedListElement(key, list, mapCtx),
      final Map<dynamic, dynamic> map => _resolveIndexedMapElement(key, map, mapCtx),
      _ => _missingIndexedElement,
    };
    if (identical(element, _missingIndexedElement)) {
      _log.warning(
        'Indexed context reference {{context.$key[map.index]}}: '
        'value for "$key" could not be indexed (got ${raw.runtimeType}) — resolving to empty string.',
      );
      return '';
    }

    if (dotSuffix != null) {
      // Explicit dot-access: bypass auto-extraction, resolve named field
      final segments = dotSuffix.split('.');
      if (element is! Map) {
        _log.warning(
          'Indexed context reference {{context.$key[map.index].$dotSuffix}}: '
          'element is not a Map — resolving to empty string.',
        );
        return '';
      }
      return _traverseMap(element, segments, 'context.$key[map.index].$dotSuffix');
    }

    // Auto-extract .text from Map elements (supports structured results)
    if (element is Map && element.containsKey('text')) {
      return element['text'].toString();
    }

    if (element == null) return '';
    return element.toString();
  }

  Object? _resolveIndexedListElement(String key, List<dynamic> raw, MapContext mapCtx) {
    final idx = mapCtx.index;
    if (idx < 0 || idx >= raw.length) {
      _log.warning(
        'Indexed context reference {{context.$key[map.index]}}: '
        'index $idx out of bounds for list of length ${raw.length} — resolving to empty string.',
      );
      return _missingIndexedElement;
    }
    return raw[idx];
  }

  Object? _resolveIndexedMapElement(String key, Map<dynamic, dynamic> raw, MapContext mapCtx) {
    if (raw.length == 1 && raw.values.first is List<dynamic>) {
      return _resolveIndexedListElement(key, raw.values.first as List<dynamic>, mapCtx);
    }

    final item = mapCtx.item;
    if (item is Map<dynamic, dynamic>) {
      final itemId = item['id'];
      if (itemId != null && raw.containsKey(itemId)) {
        return raw[itemId];
      }
    }

    if (raw.containsKey(mapCtx.index)) {
      return raw[mapCtx.index];
    }

    final stringIndex = mapCtx.index.toString();
    if (raw.containsKey(stringIndex)) {
      return raw[stringIndex];
    }

    return _missingIndexedElement;
  }

  /// Extracts all variable references (non-context) from [template].
  ///
  /// Used by validation to check that all referenced variables are declared.
  Set<String> extractVariableReferences(String template) {
    return _pattern.allMatches(template).map((m) => m.group(1)!.trim()).where((ref) {
      if (ref.startsWith('context.')) return false;
      if (ref.startsWith('workflow.')) return false;
      if (ref == 'map' || ref.startsWith('map.')) return false;
      return true;
    }).toSet();
  }

  /// Extracts all workflow system-variable references from [template].
  Set<String> extractWorkflowSystemReferences(String template) =>
      _pattern.allMatches(template).map((m) => m.group(1)!.trim()).where((ref) => ref.startsWith('workflow.')).toSet();

  /// Returns whether [ref] names a supported workflow system variable.
  bool isKnownWorkflowSystemVariable(String ref) => _knownWorkflowSystemVariables.contains(ref);

  /// Human-readable list of supported workflow system-variable keys.
  String get knownWorkflowSystemVariablesDescription {
    final keys = _knownWorkflowSystemVariables.toList()..sort();
    return keys.join(', ');
  }

  /// Extracts all context key references from [template].
  Set<String> extractContextReferences(String template) {
    return _pattern.allMatches(template).map((m) => m.group(1)!.trim()).where((ref) => ref.startsWith('context.')).map((
      ref,
    ) {
      final keyPart = ref.substring('context.'.length);
      // Strip `[<prefix>.index]` suffix and dot-access if present
      final bracketIdx = keyPart.indexOf('[');
      return bracketIdx >= 0 ? keyPart.substring(0, bracketIdx) : keyPart;
    }).toSet();
  }
}
