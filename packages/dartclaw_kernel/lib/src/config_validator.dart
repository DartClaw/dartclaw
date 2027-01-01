import 'config_constraints.dart';
import 'config_meta.dart';
import 'governance_config.dart' show TurnLimitsConfig;
import 'search_config.dart';
import 'turn_limits_validation.dart';

/// The refusal for a path [ConfigMeta] does not describe.
///
/// The YAML load sweep and [ConfigValidator] must refuse an unknown path in the
/// same words, so this is the only place the sentence is written.
String unknownConfigFieldMessage(String path) => "Unknown config field: '$path'";

/// A validation error for a single config field.
class ValidationError {
  /// YAML path of the field that failed validation.
  final String field;

  /// Human-readable error message.
  final String message;

  /// const ValidationError({required this.field, required this.me.
  const new({required this.field, required this.message});

  @override
  String toString() => 'ValidationError($field: $message)';
}

/// Stateless validator for config field updates.
///
/// Gates a proposed write on the [ConfigMeta] registry — unknown field, then
/// read-only field — and then renders [FieldConstraints]' verdict as an
/// operator-facing sentence. Per-field bounds are decided there, not here, so
/// this class holds no copy of a range, a type or an allowed set.
class ConfigValidator {
  /// const ConfigValidator();.
  const new();

  /// Validates proposed config updates.
  ///
  /// [updates] maps dot-separated YAML paths to proposed values.
  /// Returns a list of validation errors (empty = all valid).
  ///
  /// Checks performed in order for each field:
  /// 1. Field is known (exists in [ConfigMeta])
  /// 2. Field is writable (not readonly)
  /// 3. The field's declaration, via [FieldConstraints.evaluate]
  /// 4. Each entry it carries, against the declared [ConfigEntryShape]
  ///
  /// `ConfigWriter` merges an [ConfigFieldType.objectMap] value by entry key,
  /// each named entry replacing the stored one whole, so the entries named here
  /// are the entries the file ends up with. A null entry deletes that entry and
  /// is always valid.
  List<ValidationError> validate(Map<String, dynamic> updates, {Map<String, dynamic> currentValues = const {}}) {
    final errors = <ValidationError>[];

    for (final MapEntry(key: path, :value) in updates.entries) {
      errors.addAll(_validateField(path, value));
    }

    _validateGoogleChatRequirements(updates, currentValues, errors);
    _validateGitHubRequirements(updates, currentValues, errors);
    _validateSpaceEventsRequirements(updates, currentValues, errors);
    _validateExecutionMode(updates, currentValues, errors);
    _validateTurnLimits(updates, currentValues, errors);
    _validateEmbeddingRequirements(updates, currentValues, errors);
    return errors;
  }

  List<ValidationError> _validateField(String path, Object? value) {
    final meta = ConfigMeta.fields[path];
    if (meta == null) return [ValidationError(field: path, message: unknownConfigFieldMessage(path))];
    if (meta.mutability == ConfigMutability.readonly) {
      return [ValidationError(field: path, message: "Field '$path' is read-only")];
    }
    final error = _validateValue(meta, value);
    return error == null ? _validateEntries(meta, value) : [error];
  }

  void _validateEmbeddingRequirements(
    Map<String, dynamic> updates,
    Map<String, dynamic> currentValues,
    List<ValidationError> errors,
  ) {
    const prefix = 'search.embedding.';
    if (!updates.keys.any((field) => field.startsWith(prefix))) return;
    if (errors.any((error) => error.field == '${prefix}provider')) return;

    final provider = _mergedValue<String>('${prefix}provider', updates, currentValues) ?? 'local';
    final currentProvider = _mergedValue<String>('${prefix}provider', const {}, currentValues) ?? 'local';
    final model = _mergedValue<String>('${prefix}model', updates, currentValues) ?? const EmbeddingConfig().model;
    final endpoint = _mergedValue<String>('${prefix}endpoint', updates, currentValues);
    final credential = _mergedValue<String>('${prefix}credential', updates, currentValues);

    if (provider == 'local') {
      if (model != const EmbeddingConfig().model) {
        _addEmbeddingError(
          errors,
          field: '${prefix}model',
          message: "Field '${prefix}model' must select ${const EmbeddingConfig().model} for local embeddings",
        );
      }
      if (endpoint != null) {
        _addEmbeddingError(
          errors,
          field: '${prefix}endpoint',
          message: "Field '${prefix}endpoint' must be absent for local embeddings",
        );
      }
      if (credential != null) {
        _addEmbeddingError(
          errors,
          field: '${prefix}credential',
          message: "Field '${prefix}credential' must be absent for local embeddings",
        );
      }
      return;
    }

    if (provider != 'http') return;
    final switchedToHttp = updates['${prefix}provider'] == 'http' && currentProvider != 'http';
    if (model.trim().isEmpty || (switchedToHttp && !updates.containsKey('${prefix}model'))) {
      _addEmbeddingError(
        errors,
        field: '${prefix}model',
        message: "Field '${prefix}model' is required for HTTP embeddings",
      );
    }
    if (!_isSafeEmbeddingEndpoint(endpoint)) {
      _addEmbeddingError(
        errors,
        field: '${prefix}endpoint',
        message:
            "Field '${prefix}endpoint' must be an absolute HTTP(S) URI with a host and no userinfo, query, or fragment",
      );
    } else if (!isValidEmbeddingCredentialEndpoint(Uri.tryParse(endpoint!), credential)) {
      _addEmbeddingError(
        errors,
        field: '${prefix}endpoint',
        message:
            "Field '${prefix}endpoint' must use HTTPS when '${prefix}credential' is configured, except for a literal loopback host",
      );
    }
  }

  void _addEmbeddingError(List<ValidationError> errors, {required String field, required String message}) {
    if (errors.any((error) => error.field == field)) return;
    errors.add(ValidationError(field: field, message: message));
  }

  bool _isSafeEmbeddingEndpoint(String? value) {
    if (value == null) return false;
    return isValidEmbeddingEndpoint(Uri.tryParse(value.trim()));
  }

  void _validateTurnLimits(
    Map<String, dynamic> updates,
    Map<String, dynamic> currentValues,
    List<ValidationError> errors,
  ) {
    const stallField = 'governance.turn_limits.stall_timeout';
    const turnField = 'governance.turn_limits.turn_timeout';
    if (!updates.containsKey(stallField) && !updates.containsKey(turnField)) return;
    if (errors.any((error) => error.field == stallField || error.field == turnField)) return;

    const defaults = TurnLimitsConfig.defaults();
    final validated = validateTurnLimitDurations(
      stallTimeout: updates.containsKey(stallField) ? updates[stallField] : currentValues[stallField],
      turnTimeout: updates.containsKey(turnField) ? updates[turnField] : currentValues[turnField],
      fallbackStallTimeout: defaults.stallTimeout,
      fallbackTurnTimeout: defaults.turnTimeout,
    );
    if (validated.errorMessage case final message?) {
      errors.add(ValidationError(field: validated.errorField!, message: message));
    }
  }

  /// Rejects a container execution selection that no enabled container runtime
  /// can satisfy.
  ///
  /// Restart-tier, so the write would otherwise be accepted here and only fail
  /// at the next boot; substituting host execution is forbidden, so the
  /// unsatisfiable value is refused at write time instead.
  void _validateExecutionMode(
    Map<String, dynamic> updates,
    Map<String, dynamic> currentValues,
    List<ValidationError> errors,
  ) {
    if (!updates.containsKey('agent.execution')) return;
    if (updates['agent.execution'] != 'container') return;
    if (_mergedValue<bool>('container.enabled', updates, currentValues) == true) return;
    errors.add(
      const ValidationError(
        field: 'agent.execution',
        message:
            "Field 'agent.execution' cannot be 'container' while container isolation is disabled. "
            "Enable container.enabled first, or select 'host'.",
      ),
    );
  }

  void _validateGoogleChatRequirements(
    Map<String, dynamic> updates,
    Map<String, dynamic> currentValues,
    List<ValidationError> errors,
  ) {
    final enabled = _mergedValue<bool>('channels.google_chat.enabled', updates, currentValues);
    if (enabled != true) {
      return;
    }

    _requireNonBlankString(
      field: 'channels.google_chat.service_account',
      updates: updates,
      currentValues: currentValues,
      errors: errors,
    );
    _requireNonBlankString(
      field: 'channels.google_chat.audience.type',
      updates: updates,
      currentValues: currentValues,
      errors: errors,
    );
    _requireNonBlankString(
      field: 'channels.google_chat.audience.value',
      updates: updates,
      currentValues: currentValues,
      errors: errors,
    );
  }

  void _validateGitHubRequirements(
    Map<String, dynamic> updates,
    Map<String, dynamic> currentValues,
    List<ValidationError> errors,
  ) {
    final enabled = _mergedValue<bool>('github.enabled', updates, currentValues);
    if (enabled == true) {
      _requireNonBlankString(
        field: 'github.webhook_secret',
        updates: updates,
        currentValues: currentValues,
        errors: errors,
        requiredByField: 'github.enabled',
      );
      // The loader refuses these, so saving one would leave a config the server
      // cannot start on. A submitted entry is judged against its declared shape
      // before this; the workflow check here reaches the stored ones.
      final triggers = _mergedValue<List<Object?>>('github.triggers', updates, currentValues) ?? const [];
      final missing = [
        if (triggers.isEmpty) 'github.triggers',
        for (final (index, trigger) in triggers.indexed)
          if (trigger case {'workflow': final String workflow} when workflow.trim().isEmpty)
            'github.triggers[$index].workflow',
      ];
      for (final field in missing.where((field) => !errors.any((error) => error.field == field))) {
        errors.add(ValidationError(field: field, message: "Field '$field' is required when github.enabled is true"));
      }
    }
  }

  void _validateSpaceEventsRequirements(
    Map<String, dynamic> updates,
    Map<String, dynamic> currentValues,
    List<ValidationError> errors,
  ) {
    final enabled = _mergedValue<bool>('channels.google_chat.space_events.enabled', updates, currentValues);
    if (enabled != true) return;

    _requireNonBlankString(
      field: 'channels.google_chat.pubsub.project_id',
      updates: updates,
      currentValues: currentValues,
      errors: errors,
      requiredByField: 'channels.google_chat.space_events.enabled',
    );
    _requireNonBlankString(
      field: 'channels.google_chat.pubsub.subscription',
      updates: updates,
      currentValues: currentValues,
      errors: errors,
      requiredByField: 'channels.google_chat.space_events.enabled',
    );
    _requireNonBlankString(
      field: 'channels.google_chat.space_events.pubsub_topic',
      updates: updates,
      currentValues: currentValues,
      errors: errors,
      requiredByField: 'channels.google_chat.space_events.enabled',
    );
  }

  T? _mergedValue<T>(String field, Map<String, dynamic> updates, Map<String, dynamic> currentValues) {
    final source = updates.containsKey(field) ? updates : currentValues;
    final value = source[field];
    return value is T ? value : null;
  }

  void _requireNonBlankString({
    required String field,
    required Map<String, dynamic> updates,
    required Map<String, dynamic> currentValues,
    required List<ValidationError> errors,
    String requiredByField = 'channels.google_chat.enabled',
  }) {
    final source = updates.containsKey(field) ? updates : currentValues;
    final value = source[field];
    if (value is String && value.trim().isNotEmpty) {
      return;
    }
    if (errors.any((error) => error.field == field)) {
      return;
    }
    errors.add(ValidationError(field: field, message: "Field '$field' is required when $requiredByField is true"));
  }

  /// Checks each entry against the shape the registry declares for it: its
  /// declared keys through the one constraint evaluator, the rest through
  /// [ConfigEntryShape.undeclaredKeys].
  ///
  /// A map key the registry describes as a field of its own, such as
  /// `projects.localPathAllowlist`, is that field and not an entry, so its own
  /// tier and constraints decide.
  List<ValidationError> _validateEntries(FieldMeta meta, Object? value) {
    final shape = meta.entry;
    if (shape == null) return const [];
    return switch (value) {
      Map<Object?, Object?>() => [
        for (final MapEntry(:key, value: entry) in value.entries)
          if ('${meta.yamlPath}.$key' case final path)
            if (ConfigMeta.isKnown(path))
              ..._validateField(path, entry)
            else if (entry != null) ...[
              ..._validateEntry(shape, entry, path),
              ..._unknownEntryFields(shape, entry, path),
            ],
      ],
      List<Object?>() => [
        for (final (index, element) in value.indexed)
          if (meta.type != ConfigFieldType.stringList || element is! String) ...[
            ..._validateEntry(shape, element, '${meta.yamlPath}[$index]'),
            ..._unknownEntryFields(shape, element, '${meta.yamlPath}[$index]'),
          ],
      ],
      _ => const [],
    };
  }

  List<ValidationError> _unknownEntryFields(ConfigEntryShape shape, Object? entry, String path) => [
    for (final key in shape.undeclaredKeys(entry))
      ValidationError(field: '$path.$key', message: unknownConfigFieldMessage('$path.$key')),
  ];

  List<ValidationError> _validateEntry(ConfigEntryShape shape, Object? entry, String path) {
    switch (shape) {
      case OpaqueEntry():
        return const [];
      case ValueEntry(:final value):
        final error = _validateValue(_asFieldMeta(value, path), entry);
        return error == null ? const [] : [error];
      case ObjectEntry(:final fields, :final requiredFields):
        if (entry is! Map) {
          return [ValidationError(field: path, message: "Entry '$path' must be an object")];
        }
        final errors = <ValidationError>[];
        for (final name in requiredFields) {
          if (!entry.containsKey(name)) {
            final fieldPath = '$path.$name';
            errors.add(ValidationError(field: fieldPath, message: "Field '$fieldPath' is required"));
          }
        }
        for (final MapEntry(key: name, value: declared) in fields.entries) {
          if (!entry.containsKey(name)) continue;
          final fieldPath = '$path.$name';
          final error = _validateValue(_asFieldMeta(declared, fieldPath), entry[name]);
          if (error != null) {
            errors.add(error);
            continue;
          }
          final nested = declared.entry;
          if (nested != null) {
            errors.addAll(_validateEntry(nested, entry[name], fieldPath));
          }
        }
        return errors;
    }
  }

  /// Adapts an entry field to the shape [FieldConstraints] evaluates.
  ///
  /// [EntryFieldMeta] deliberately carries no mutability or JSON key — an entry
  /// is replaced through its container, so the container's govern — and those
  /// two are the only fields the evaluator does not read.
  FieldMeta _asFieldMeta(EntryFieldMeta field, String path) => FieldMeta(
    yamlPath: path,
    jsonKey: path,
    type: field.type,
    mutability: ConfigMutability.live,
    description: field.description,
    alsoAccepts: field.alsoAccepts,
    nullable: field.nullable,
    min: field.min,
    max: field.max,
    allowedValues: field.allowedValues,
    entry: field.entry,
  );

  ValidationError? _validateValue(FieldMeta meta, Object? value) {
    final violation = FieldConstraints.evaluate(meta, value);
    if (violation == null) return null;
    return ValidationError(field: meta.yamlPath, message: _messageFor(violation));
  }

  String _messageFor(FieldConstraintViolation violation) {
    final meta = violation.field;
    final path = meta.yamlPath;
    return switch (violation) {
      NullNotAllowed() => "Field '$path' cannot be null",
      TypeMismatch() => "Field '$path' must be ${_typeLabel(meta)}, got ${violation.value.runtimeType}",
      OutOfRange() => "Field '$path' ${_rangeClause(meta)}, got ${violation.value}",
      BlankString() => "Field '$path' must not be empty",
      ValueNotAllowed() =>
        "Field '$path' must be one of: ${meta.allowedValues!.join(', ')} \u2014 got '${violation.value}'",
      ElementTypeMismatch() => "Field '$path' must contain only ${_elementLabel(meta)}",
    };
  }

  String _typeLabel(FieldMeta meta) => switch (meta.type) {
    ConfigFieldType.int_ => meta.nullable ? 'an integer or null' : 'an integer',
    ConfigFieldType.double_ => meta.nullable ? 'a number or null' : 'a number',
    ConfigFieldType.string => meta.nullable ? 'a string or null' : 'a string',
    ConfigFieldType.bool_ => 'a boolean',
    ConfigFieldType.enum_ => 'a string',
    ConfigFieldType.stringList => 'a list of strings',
    ConfigFieldType.objectList => 'a list of objects',
    ConfigFieldType.objectMap => 'an object map',
  };

  String _elementLabel(FieldMeta meta) => meta.type == ConfigFieldType.stringList ? 'strings' : 'objects';

  String _rangeClause(FieldMeta meta) {
    final min = meta.min;
    final max = meta.max;
    if (min != null && max != null) return 'must be between $min and $max';
    if (min != null) return 'must be >= $min';
    return 'must be <= $max';
  }
}
