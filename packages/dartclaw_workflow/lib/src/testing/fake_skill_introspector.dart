import '../workflow/skill_introspector.dart';

/// In-memory [SkillIntrospector] fake with call tracking.
///
/// [listAvailable] returns the skills configured for the requested provider in
/// [skillsByProvider] (empty when the provider is absent) and records each
/// invocation in [calls] plus the per-provider options in
/// [providerOptionsByProvider]. [pluginState] answers from [pluginsByProvider]
/// (not installed when the provider is absent) and records each read in
/// [pluginCalls].
final class FakeSkillIntrospector implements SkillIntrospector {
  final Map<String, Set<String>> skillsByProvider;

  final Map<String, PluginState> pluginsByProvider;

  /// Provider/executable pairs captured per [listAvailable] call, in order.
  final calls = <({String provider, String? executable})>[];

  /// Provider/plugin pairs captured per [pluginState] call, in order.
  final pluginCalls = <({String provider, String pluginId})>[];

  /// Latest provider options observed per provider.
  final providerOptionsByProvider = <String, Map<String, dynamic>>{};

  new(this.skillsByProvider, {this.pluginsByProvider = const {}});

  @override
  Future<Set<String>> listAvailable({
    required String provider,
    String? executable,
    Map<String, dynamic> providerOptions = const <String, dynamic>{},
  }) async {
    calls.add((provider: provider, executable: executable));
    providerOptionsByProvider[provider] = providerOptions;
    return skillsByProvider[provider] ?? const <String>{};
  }

  @override
  Future<PluginState> pluginState({
    required String provider,
    required String pluginId,
    String? executable,
    Map<String, dynamic> providerOptions = const <String, dynamic>{},
  }) async {
    pluginCalls.add((provider: provider, pluginId: pluginId));
    providerOptionsByProvider[provider] = providerOptions;
    return pluginsByProvider[provider] ?? const PluginState.notInstalled();
  }
}
