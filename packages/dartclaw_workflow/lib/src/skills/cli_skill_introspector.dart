import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart' show ClaudeSettingsBuilder, CodexEnvironment;
import 'package:dartclaw_kernel/dartclaw_kernel.dart';

import '../workflow/skill_introspector.dart';
import 'provider_probe_environment.dart';

typedef SkillProbeRunner = Future<ProcessResult> Function(
  String executable,
  List<String> arguments, {
  Map<String, String>? environment,
});

/// Builds the probe's spawn environment for a provider.
///
/// Asynchronous because presenting a subscription credential can require
/// preparing a dedicated provider home before the probe runs; a builder that
/// cannot present the selected credential throws rather than answering an
/// environment the probe would spawn uncredentialed on. The consumer must
/// call [ProviderProbeEnvironment.dispose] after either success or failure.
typedef SkillProbeEnvironmentBuilder = Future<ProviderProbeEnvironment> Function(String provider);

/// CLI-backed [SkillIntrospector] with in-flight probe coalescing.
final class CliSkillIntrospector implements SkillIntrospector {
  final SkillProbeRunner? _runner;
  final Map<String, String> _environment;
  final SkillProbeEnvironmentBuilder? _environmentForProvider;
  final _cache = <_SkillProbeKey, Future<Set<String>>>{};
  final _pluginReads = <_PluginReadKey, Future<PluginState>>{};

  new({
    SkillProbeRunner? runner,
    Map<String, String> environment = const <String, String>{},
    SkillProbeEnvironmentBuilder? environmentForProvider,
  }) : _runner = runner,
       _environment = Map.unmodifiable(environment),
       _environmentForProvider = environmentForProvider;

  @override
  Future<Set<String>> listAvailable({
    required String provider,
    String? executable,
    Map<String, dynamic> providerOptions = const <String, dynamic>{},
  }) {
    final resolvedExecutable = _resolvedExecutable(provider, executable);
    final inheritUserSettings = ClaudeProviderOptions.inheritUserSettings(providerOptions);
    final probeProvider = _probeProvider(provider, resolvedExecutable, providerOptions);
    final settings = probeProvider == 'claude'
        ? ClaudeSettingsBuilder.buildSettings(
            providerOptions,
            containerManager: null,
            hostWorkingDirectory: Directory.current.path,
          )
        : null;
    final key = _SkillProbeKey(
      providerId: provider,
      probeProvider: probeProvider,
      executable: resolvedExecutable,
      inheritUserSettings: inheritUserSettings,
      settings: settings,
    );
    return _coalesce(
      _cache,
      key,
      () => _probe(
        provider: probeProvider,
        providerId: provider,
        executable: resolvedExecutable,
        inheritUserSettings: inheritUserSettings,
        settings: settings,
      ),
    );
  }

  @override
  Future<PluginState> pluginState({
    required String provider,
    required String pluginId,
    String? executable,
    Map<String, dynamic> providerOptions = const <String, dynamic>{},
  }) async {
    final resolvedExecutable = _resolvedExecutable(provider, executable);
    final family = _probeProvider(provider, resolvedExecutable, providerOptions);
    if (family == ProviderIdentity.claude && !ClaudeProviderOptions.inheritUserSettings(providerOptions)) {
      return const PluginState.hiddenBySettings();
    }
    final key = (provider: provider, executable: resolvedExecutable, family: family, pluginId: pluginId);
    final state = await _coalesce(_pluginReads, key, () => _readPluginState(key));
    // With a stored subscription the option has no effect and the plugin is visible, so only an empty read is hidden.
    final hidden =
        state.visibility == .notInstalled &&
        family == ProviderIdentity.codex &&
        !CodexEnvironment.useSystemHome(providerOptions);
    return hidden ? const PluginState.hiddenBySettings() : state;
  }

  static Future<T> _coalesce<K, T>(Map<K, Future<T>> inFlight, K key, Future<T> Function() start) {
    final cached = inFlight[key];
    if (cached != null) return cached;

    final probe = start();
    inFlight[key] = probe;
    // Drop the cache entry once the probe settles. Use statement bodies so the
    // callbacks return void — an arrow body would hand back the cached future
    // itself, and on a probe rejection that re-adopts the error into the
    // unawaited continuation as an unhandled async error.
    unawaited(
      probe.then<void>(
        (_) {
          inFlight.remove(key);
        },
        onError: (Object error, StackTrace stackTrace) {
          inFlight.remove(key);
        },
      ),
    );
    return probe;
  }

  Future<Set<String>> _probe({
    required String provider,
    required String providerId,
    required String executable,
    required bool inheritUserSettings,
    required String? settings,
  }) async {
    final args = switch (provider) {
      'claude' => <String>[
        // Env-scrub hardening requires an explicit allowlist; this probe uses no tools.
        '--allowedTools',
        '',
        if (!inheritUserSettings) ...['--setting-sources', 'project'],
        if (settings != null) ...['--settings', settings],
        '-p',
        skillIntrospectionPrompt,
      ],
      'codex' => <String>[
        'exec',
        '--skip-git-repo-check',
        '--ephemeral',
        '--sandbox',
        'read-only',
        '-c',
        'approval_policy="never"',
        skillIntrospectionPrompt,
      ],
      _ => throw StateError('No skill introspection command is configured for provider "$provider".'),
    };
    final stdout = await _run(
      executable,
      args,
      provider: providerId,
      environmentOf: (scoped) => scoped.environment,
      // Unlike a local plugin listing, skill discovery waits for a model turn.
      timeout: const Duration(minutes: 2),
      failure: 'Skill introspection failed for provider "$provider"',
    );
    return _parseSkillNames(stdout);
  }

  Future<PluginState> _readPluginState(_PluginReadKey key) async {
    final args = switch (key.family) {
      ProviderIdentity.claude => const ['plugin', 'list', '--json'],
      // Without `-m`, Codex also queries remote marketplaces, which can take minutes.
      ProviderIdentity.codex => ['plugin', 'list', '-m', key.pluginId.split('@').last, '--json'],
      _ => throw StateError('No plugin list command is configured for provider "${key.provider}".'),
    };
    final stdout = await _run(
      key.executable,
      args,
      provider: key.provider,
      environmentOf: (scoped) => scoped.pluginEnvironment,
      failure: 'Plugin list failed for provider "${key.provider}"',
    );
    return _parsePluginState(stdout, family: key.family, pluginId: key.pluginId);
  }

  /// The stdout of one CLI read under [provider]'s probe environment; a
  /// non-zero exit throws, led by [failure].
  Future<String> _run(
    String executable,
    List<String> args, {
    required String provider,
    required Map<String, String> Function(ProviderProbeEnvironment scoped) environmentOf,
    required String failure,
    Duration timeout = ProviderValidator.probeTimeout,
  }) async {
    final scoped = await _environmentForProvider?.call(provider);
    final environment = scoped == null ? _environment : environmentOf(scoped);
    try {
      final result =
          await (_runner?.call(executable, args, environment: environment.isEmpty ? null : environment) ??
              ProviderValidator.runProbe(
                executable,
                args,
                env: EnvPolicy.passthrough(environment: environment),
                timeout: timeout,
              ));
      if (result.exitCode != 0) throw _failedCommand(failure, result);
      return (result.stdout ?? '').toString();
    } on TimeoutException {
      throw StateError('$failure: timed out');
    } finally {
      await scoped?.dispose();
    }
  }

  static PluginState _parsePluginState(String stdout, {required String family, required String pluginId}) {
    Never unrecognised() => throw StateError('Unrecognised plugin list: ${stdout.trim()}');

    final Object? decoded;
    try {
      decoded = jsonDecode(stdout);
    } on FormatException {
      unrecognised();
    }
    final (entries, idKey) = switch (decoded) {
      final List<dynamic> list when family == ProviderIdentity.claude => (list, 'id'),
      {'installed': final List<dynamic> list} when family == ProviderIdentity.codex => (list, 'pluginId'),
      _ => unrecognised(),
    };
    for (final entry in entries) {
      if (entry is! Map || entry[idKey] is! String) unrecognised();
      if (entry[idKey] != pluginId) continue;
      switch (entry) {
        // The read does not run in the run's project, so an install scoped to some project proves nothing for the run.
        case {'scope': 'project' || 'local'} when family == ProviderIdentity.claude:
        case {'installed': false} when family == ProviderIdentity.codex:
          continue;
        case {'errors': [_, ...] && final errors} when family == ProviderIdentity.claude:
          return .broken(errors.join('; '));
        // Claude Code runs a plugin added from a folder from that folder, and `version` stays at the first install.
        case {'readFromFolder': String()} when family == ProviderIdentity.claude && entry['folderVersion'] is! String:
          return .broken('no folderVersion in ${jsonEncode(entry)}');
        case {'version': final String version, 'enabled': final bool enabled}
            when family == ProviderIdentity.claude ? entry['scope'] is String : entry['installed'] == true:
          final folderVersion = entry['readFromFolder'] is String ? entry['folderVersion'] as String : null;
          return .installed(version: folderVersion ?? version, enabled: enabled);
        default:
          unrecognised();
      }
    }
    return const .notInstalled();
  }

  static StateError _failedCommand(String what, ProcessResult result) {
    // The real failure (e.g. an auth error) is reported on stdout; stderr
    // often carries only the benign CLAUDE_CODE_SUBPROCESS_ENV_SCRUB
    // hardening notice. Surface stdout first so a harmless warning never
    // masks the actual cause.
    final raw = (result.stdout ?? '').toString().trim();
    final stdoutText = _extractPlainText(raw).trim();
    // _extractPlainText can blank a JSON envelope whose `result` is empty;
    // never let a non-empty stdout cause vanish behind the benign env-scrub
    // stderr warning.
    final cause = stdoutText.isNotEmpty ? stdoutText : raw;
    final stderr = (result.stderr ?? '').toString().trim();
    final detail = <String>[if (cause.isNotEmpty) cause, if (stderr.isNotEmpty) 'stderr: $stderr'].join('; ');
    return StateError('$what with exit code ${result.exitCode}${detail.isEmpty ? '' : ': $detail'}');
  }

  static Set<String> _parseSkillNames(String stdout) {
    final text = _extractPlainText(stdout).trim();
    if (text.isEmpty) return const <String>{};
    return text.split('\n').map((line) => line.trim()).where((line) => line.isNotEmpty).toSet();
  }

  static String _extractPlainText(String stdout) {
    final trimmed = stdout.trim();
    if (trimmed.isEmpty) return '';
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is Map) {
        final result = decoded['result'];
        if (result is String) return result;
      }
    } on FormatException {
      // Plain text is the expected response shape.
    }
    return stdout;
  }

  static String _resolvedExecutable(String provider, String? executable) {
    final trimmed = executable?.trim();
    return trimmed == null || trimmed.isEmpty ? provider : trimmed;
  }

  static String _probeProvider(String provider, String executable, Map<String, dynamic> providerOptions) {
    return ProviderIdentity.resolveFamily(provider, options: providerOptions, executable: executable);
  }
}

typedef _PluginReadKey = ({String provider, String executable, String family, String pluginId});

final class _SkillProbeKey {
  final String providerId;
  final String probeProvider;
  final String executable;
  final bool inheritUserSettings;
  final String? settings;

  const new({
    required this.providerId,
    required this.probeProvider,
    required this.executable,
    required this.inheritUserSettings,
    required this.settings,
  });

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is _SkillProbeKey &&
          other.providerId == providerId &&
          other.probeProvider == probeProvider &&
          other.executable == executable &&
          other.inheritUserSettings == inheritUserSettings &&
          other.settings == settings;

  @override
  int get hashCode => Object.hash(providerId, probeProvider, executable, inheritUserSettings, settings);
}
