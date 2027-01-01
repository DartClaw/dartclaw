/// Translates DartClaw config values into Codex-native request settings.
class CodexSettings {
  static const Map<String, String> _sandboxTranslations = {
    'read-only': 'readOnly',
    'workspace-write': 'workspaceWrite',
    'danger-full-access': 'dangerFullAccess',
  };

  // Codex answers a category set to false itself, with a refusal the guard chain never sees.
  static const _granularApproval = {
    'granular': {
      'mcp_elicitations': true,
      'request_permissions': true,
      'rules': true,
      'sandbox_approval': true,
      'skill_approval': true,
    },
  };

  static const Map<String, Object> _approvalTranslations = {
    'on-request': 'on-request',
    'unless-allow-listed': _granularApproval,
    'never': 'never',
  };

  static String? translateSandbox(String? yamlValue) {
    return _translate(_sandboxTranslations, yamlValue);
  }

  /// The `approvalPolicy` value for [yamlValue]: a string, or an object for a
  /// policy that names approval categories.
  static Object? translateApproval(String? yamlValue) {
    return _translate(_approvalTranslations, yamlValue);
  }

  /// The `initialize` params the approval in [yamlValue] depends on: Codex
  /// refuses an object policy from a client without `experimentalApi`.
  static Map<String, dynamic> initializeCapabilities(String? yamlValue) => {
    if (translateApproval(yamlValue) is Map) 'capabilities': {'experimentalApi': true},
  };

  static Map<String, dynamic> buildDynamicSettings({
    String? model,
    String? effort,
    String? cwd,
    String? sandbox,
    String? approval,
    List<String> writableRoots = const <String>[],
  }) {
    final translatedSandbox = translateSandbox(sandbox);
    final translatedApproval = translateApproval(approval);
    final trimmedModel = _trimToNull(model);
    final trimmedEffort = _trimToNull(effort);
    final trimmedCwd = _trimToNull(cwd);

    return {
      'model': ?trimmedModel,
      'effort': ?trimmedEffort,
      'cwd': ?trimmedCwd,
      'sandbox': ?translatedSandbox,
      if (translatedSandbox == 'workspaceWrite' && writableRoots.isNotEmpty) 'writable_roots': writableRoots,
      'approval_policy': ?translatedApproval,
    };
  }

  static T? _translate<T>(Map<String, T> translations, String? yamlValue) {
    if (!_hasContent(yamlValue)) {
      return null;
    }

    return translations[yamlValue!.trim()];
  }

  static String? _trimToNull(String? value) {
    if (!_hasContent(value)) {
      return null;
    }

    return value!.trim();
  }

  static bool _hasContent(String? value) {
    return value != null && value.trim().isNotEmpty;
  }
}
