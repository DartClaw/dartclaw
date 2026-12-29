@Tags(['integration'])
library;

import 'dart:convert';
import 'dart:io';

import 'package:dartclaw_core/dartclaw_core.dart';
import 'package:dartclaw_kernel/dartclaw_kernel.dart' show PlatformCapabilities;
import 'package:dartclaw_workflow/dartclaw_workflow.dart' show CliSkillIntrospector, PluginVisibility;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import '_support/workflow_test_paths.dart';

/// Live proof that this checkout's plugin installs on both harnesses and that
/// its skills answer as `dartclaw:<skill>`. Every home it writes is temporary.
///
/// Requires the installed `claude` and `codex` (missing requirements fail,
/// never skip):
/// - `DARTCLAW_LIVE_CLAUDE_TOKEN`: a `claude setup-token` token, because an
///   isolated configuration carries no login.
/// - `CODEX_HOME` (default `$HOME/.codex`): a Codex login, copied into the
///   temporary home.
///
/// Run explicitly: `dart test --run-skipped -t integration
/// packages/dartclaw_workflow/test/workflow/dartclaw_plugin_live_test.dart`.
void main() {
  const pluginId = 'dartclaw@dartclaw';
  const refusal = 'implement-plan accepts the directory of an AndThen plan or the spec file of one story in it.';

  late Directory fixture;
  late Directory workspace;
  late String version;

  setUp(() {
    fixture = Directory.systemTemp.createTempSync('dartclaw_plugin_live_');
    addTearDown(() => fixture.delete(recursive: true));
    workspace = Directory(p.join(fixture.path, 'workspace'))..createSync();
    final manifest = File(p.join(workflowRepositoryRoot(), 'plugin', '.claude-plugin', 'plugin.json'));
    version = (jsonDecode(manifest.readAsStringSync()) as Map<String, dynamic>)['version'] as String;
  });

  Map<String, String> environmentWith(Map<String, String> isolated) => {
    for (final key in const ['PATH', 'HOME', 'USER', 'LOGNAME', 'TMPDIR', 'LANG', 'LC_ALL'])
      key: ?Platform.environment[key],
    ...isolated,
  };

  Future<ProcessResult> run(String executable, List<String> arguments, Map<String, String> environment) => Process.run(
    executable,
    arguments,
    environment: environment,
    includeParentEnvironment: false,
    workingDirectory: workspace.path,
  );

  Future<void> install(String executable, List<List<String>> commands, Map<String, String> environment) async {
    for (final command in commands) {
      final result = await run(executable, command, environment);
      expect(result.exitCode, 0, reason: '$executable ${command.join(' ')}\n${result.stdout}\n${result.stderr}');
    }
  }

  /// Checks the plugin as preflight does, then has a worker activate the
  /// discovery skill on free text and returns its answer.
  Future<String> checkAndActivate(
    String provider, {
    required String activation,
    required String model,
    required Map<String, dynamic> providerOptions,
    required Map<String, String> environment,
  }) async {
    final introspector = CliSkillIntrospector(environment: environment);
    final state = await introspector.pluginState(provider: provider, pluginId: pluginId);
    expect(state.visibility, PluginVisibility.enabled);
    expect(state.version, version);

    // Recorded, not asserted: the lists differ, so preflight does not read them for these skills.
    final listed = await introspector.listAvailable(provider: provider);
    print('$provider lists the dartclaw skills: ${listed.where((name) => name.startsWith('dartclaw:')).toList()}');

    final harness = HarnessFactory().create(
      provider,
      HarnessFactoryConfig(
        cwd: workspace.path,
        executable: provider,
        turnTimeout: const Duration(minutes: 3),
        providerOptions: providerOptions,
        declaredCanonicalTools: const ['file_read'],
        harnessConfig: HarnessLaunchOptions(model: model),
        environment: environment,
        platformCapabilities: PlatformCapabilities(environment: environment),
      ),
    );
    final response = StringBuffer();
    final subscription = harness.events.listen((event) {
      if (event is DeltaEvent) response.write(event.text);
    });
    try {
      await harness.start();
      final result = await harness.turn(
        sessionId: 'dartclaw-plugin-$provider',
        model: model,
        messages: [
          {'role': 'user', 'content': '$activation add a login page'},
        ],
        systemPrompt: '',
        directory: workspace.path,
      );
      expect(result.error, isNull);
      response.write(result.finalText ?? '');
    } finally {
      await subscription.cancel();
      await harness.stop();
      await harness.dispose();
    }
    return response.toString().replaceAll(RegExp(r'\s+'), ' ');
  }

  test('Claude Code installs the plugin and answers its discovery skill', () async {
    final token = Platform.environment['DARTCLAW_LIVE_CLAUDE_TOKEN'];
    if (token == null || token.isEmpty) fail('DARTCLAW_LIVE_CLAUDE_TOKEN is not set; see the header of this file');
    final environment = environmentWith({
      'CLAUDE_CONFIG_DIR': p.join(fixture.path, 'claude-config'),
      'CLAUDE_CODE_OAUTH_TOKEN': token,
    });
    await install('claude', [
      ['plugin', 'marketplace', 'add', workflowRepositoryRoot()],
      ['plugin', 'install', pluginId],
    ], environment);

    final answer = await checkAndActivate(
      'claude',
      activation: '/dartclaw:discover-andthen-plan',
      model: 'haiku',
      providerOptions: const {'permissionMode': 'dontAsk'},
      environment: environment,
    );

    expect(answer, contains(refusal));
  }, timeout: const Timeout(Duration(minutes: 6)));

  test('Codex installs the plugin and answers its discovery skill', () async {
    final sourceHome = Platform.environment['CODEX_HOME'] ?? p.join(Platform.environment['HOME']!, '.codex');
    final sourceAuth = File(p.join(sourceHome, 'auth.json'));
    expect(sourceAuth.existsSync(), isTrue, reason: 'Log in to Codex before running this live canary.');
    final home = Directory(p.join(fixture.path, 'codex-home'))..createSync();
    await secureWriteFile(File(p.join(home.path, 'auth.json')), sourceAuth.readAsStringSync());
    final environment = environmentWith({'CODEX_HOME': home.path});
    await install('codex', [
      ['plugin', 'marketplace', 'add', workflowRepositoryRoot()],
      ['plugin', 'add', pluginId],
    ], environment);

    final answer = await checkAndActivate(
      'codex',
      activation: r'$dartclaw:discover-andthen-plan',
      model: Platform.environment['DARTCLAW_TEST_EXECUTOR_MODEL'] ?? 'gpt-5.6-luna',
      providerOptions: const {'sandbox': 'read-only', 'approval': 'never'},
      environment: environment,
    );

    expect(answer, contains(refusal));
  }, timeout: const Timeout(Duration(minutes: 6)));
}
